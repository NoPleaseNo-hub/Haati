package tests

// =============================================================================
// IDE, code_canvas, code_studio, odin_intel, .bodin & Blueprint VM Regression Suite
// =============================================================================

import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"

import "../engine"
import "haati:engine/gfx"
import hot "haati:engine/hot_api"
import cc "haati:editor/code_canvas"
import cs "haati:editor/code_studio"
import intel "haati:editor/odin_intel"
import odin_fmt "haati:editor/odin_intel/format"
import vs "haati:editor/visual_script"
import common "common"

@(private = "file")
_ide_clear_node_pins :: proc(pins: ^[dynamic]engine.VG_Pin_Def) {
	for &p in pins^ {
		if p.name != "" do delete(p.name)
		if p.default_str != "" do delete(p.default_str)
		if p.custom_type_name != "" do delete(p.custom_type_name)
		if p.bound_expr != "" do delete(p.bound_expr)
		if p.enum_variants != "" do delete(p.enum_variants)
		if p.split_parent_name != "" do delete(p.split_parent_name)
	}
	clear(pins)
}

@(test)
test_phase1_strict_autocast_rules_and_v2_transpiler_support :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	raw_p  := engine.VG_Pin_Def{name = "ptr",  pin_type = .Raw_Ptr}
	f64_p  := engine.VG_Pin_Def{name = "x",    pin_type = .F64, is_addressable = true}
	u8_p   := engine.VG_Pin_Def{name = "b",    pin_type = .U8}
	v3_p   := engine.VG_Pin_Def{name = "pos",  pin_type = .Vec3}
	f32_p  := engine.VG_Pin_Def{name = "val",  pin_type = .Float}
	enum_p := engine.VG_Pin_Def{name = "edge", pin_type = .Enum_U8}
	tag_p  := engine.VG_Pin_Def{name = "tag",  pin_type = .Gameplay_Tag}
	str_p  := engine.VG_Pin_Def{name = "msg",  pin_type = .String, custom_type_name = "string"}
	act_p  := engine.VG_Pin_Def{name = "action_name", pin_type = .String}
	tgt_p  := engine.VG_Pin_Def{name = "target_proc", pin_type = .String}

	testing.expect(t, !engine.vg_are_types_autocastable(raw_p, f32_p),  "Raw_Ptr -> Float auto-cast must be banned")
	testing.expect(t, !engine.vg_are_types_autocastable(raw_p, str_p),  "Raw_Ptr -> String auto-cast must be banned")
	testing.expect(t, !engine.vg_are_types_autocastable(f64_p, raw_p),  "addressable -> Raw_Ptr auto-cast must be banned")
	testing.expect(t, !engine.vg_are_types_autocastable(f64_p, enum_p), "F64 -> Enum_U8 auto-cast must be banned")
	testing.expect(t, !engine.vg_are_types_autocastable(u8_p,  tag_p),  "U8 -> Gameplay_Tag auto-cast must be banned")
	testing.expect(t, !engine.vg_are_types_autocastable(v3_p,  f32_p),  "Vec3 -> Float silent truncation must be banned")
	testing.expect(t, !engine.vg_are_types_autocastable(u8_p,  act_p),  "U8 -> action_name auto-cast must be banned")
	testing.expect(t, !engine.vg_are_types_autocastable(u8_p,  tgt_p),  "U8 -> target_proc auto-cast must be banned")
	testing.expect(t, engine.vg_are_types_autocastable(u8_p, f32_p),    "U8 -> Float numeric conversion must remain allowed")
	testing.expect(t, engine.vg_are_types_autocastable(u8_p, str_p),    "U8 -> display msg: string ToString must remain allowed")

	g: engine.Visual_Graph
	g.name = strings.clone("autocast_v2_bp")
	defer engine.vg_destroy_graph(&g)
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("Count"), pin_type = .U8})

	u_init := engine.vg_add_node(&g, .Event_Init, {0, 0})
	u_get  := engine.vg_add_node(&g, .Get_Variable, {100, 120}, "Count")
	u_cast := engine.vg_add_node(&g, .Auto_Cast, {260, 120})
	if cn := engine.vg_find_node(&g, u_cast); cn != nil {
		cn.inputs[0].pin_type  = .U8
		cn.outputs[0].pin_type = .String
		cn.outputs[0].custom_type_name = strings.clone("string")
	}
	u_pr := engine.vg_add_node(&g, .Print_String, {440, 0})
	append(&g.wires,
		engine.VG_Wire{from_uid = u_init, from_pin = 0, to_uid = u_pr,   to_pin = 0},
		engine.VG_Wire{from_uid = u_get,  from_pin = 0, to_uid = u_cast, to_pin = 0},
		engine.VG_Wire{from_uid = u_cast, from_pin = 0, to_uid = u_pr,   to_pin = 1},
	)
	emitted := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "autocast_v2_bp")
	testing.expectf(t, !strings.contains(emitted, "val_") &&
		strings.contains(emitted, `import "core:fmt"`) &&
		strings.contains(emitted, `fmt.tprintf("%v", st.Count)`),
		"V2 transpiler must emit clean fmt.tprintf + core:fmt import for .Auto_Cast:\n%s", emitted)
}

@(test)
test_r2_4_code_canvas_primary_cursor_and_multicursor :: proc(t: ^testing.T) {
	c: cc.Canvas
	cc.canvas_init(&c, "line0\nline1\nline2\n")
	defer cc.canvas_destroy(&c)

	cc.canvas_set_cursor(&c, 12)
	testing.expect_value(t, cc.canvas_primary_cursor(&c).pos, 12)
	append(&c.cursors, cc.Cursor{pos = 0, anchor = 0})
	cc.cursors_normalize(&c)

	testing.expect_value(t, len(c.cursors), 2)
	testing.expect_value(t, c.cursors[0].pos, 0)
	testing.expect_value(t, c.cursors[1].pos, 12)
	testing.expect_value(t, cc.canvas_primary_cursor(&c).pos, 12)

	testing.expect(t, cc.canvas_insert_text(&c, "// ", 1.0, true), "multi-cursor insert should succeed")
	testing.expect_value(t, cc.canvas_text(&c), "// line0\nline1\n// line2\n")
}

@(test)
test_r2_4_folding_unclosed_string_resets_at_newline :: proc(t: ^testing.T) {
	src := "package foo\n// unclosed string below\nx := \"unterminated\nbar :: proc() {\n\ta := 1\n\t_ = a\n}\n"
	regs := cc.detect_odin_fold_regions(src, context.temp_allocator)
	found_bar := false
	for r in regs {
		if r.start_line == 4 && r.end_line == 7 { found_bar = true; break }
	}
	testing.expect(t, found_bar, "unclosed string on line 3 must NOT swallow brace fold on lines 4..7")
}

@(test)
test_r2_4_syntax_nested_block_comments :: proc(t: ^testing.T) {
	src := "/* outer /* inner */ still inside outer */\npackage nested_ok\n"
	testing.expect(t, cs.odin_source_has_package_decl(src), "nested /* /* */ */ comment before package decl must parse cleanly")
}

@(test)
test_r2_4_odin_intel_rename_rejects_keywords :: proc(t: ^testing.T) {
	src := "package demo\nfoo :: proc() {\n\tval := 1\n\t_ = val\n}\n"
	doc: intel.Document
	testing.expect(t, intel.document_init(&doc, "demo/main.odin"), "doc init")
	defer intel.document_destroy(&doc)
	intel.document_update(&doc, src, 1)

	off := strings.index(src, "val")
	testing.expect(t, off >= 0, "find val")
	_, ok_if := intel.plan_workspace_rename(&doc, nil, nil, off, "if", nil, nil, context.temp_allocator)
	testing.expect(t, !ok_if, "rename to Odin keyword 'if' must be rejected")
	_, ok_proc := intel.plan_workspace_rename(&doc, nil, nil, off, "proc", nil, nil, context.temp_allocator)
	testing.expect(t, !ok_proc, "rename to Odin keyword 'proc' must be rejected")
	plan, ok_good := intel.plan_workspace_rename(&doc, nil, nil, off, "counter", nil, nil, context.temp_allocator)
	testing.expect(t, ok_good && plan.total_edits == 2, "valid rename should produce 2 edits")
}

@(test)
test_r2_4_odin_intel_struct_layout_no_fake_context_override :: proc(t: ^testing.T) {
	src := "package demo\nHolder :: struct {\n\tc: Context,\n}\n"
	reps := intel.compute_struct_layouts_from_source(src, nil, context.temp_allocator)
	testing.expect_value(t, len(reps), 1)
	if len(reps) == 1 {
		testing.expect(t, reps[0].has_unknown_fields, "unresolved Context must report unknown field")
	}
}

@(test)
test_r2_4_bodin_lifter_else_if_continuation_st_prefix_and_for_bounds :: proc(t: ^testing.T) {
	src := `package hot_scripts

import hot "haati:engine/hot_api"

Demo_State :: struct {
	hp: f32,
	count: i32,
	first: [3]f32,
}

on_tick :: proc(st: ^Demo_State, dt: f32) {
	if st.hp > 10 {
		st.hp = first.x + st.hp
	} else if st.hp > 0 {
		hot.print("mid")
	} else {
		hot.print("low")
	}
	hot.print("after_if")
	for i in 0 ..< st.count {
		hot.print("loop")
	}
}
`
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	_, ok := engine.vg_lift_odin_source_to_graph(&g, src, "demo", context.temp_allocator)
	testing.expect(t, ok, "lift should succeed")

	branch_cnt, seq_cnt := 0, 0
	saw_first_x, saw_mangled_firx, saw_zero_for_loop, saw_raw_for_count: bool
	for n in g.nodes {
		if n.kind == .Branch_If do branch_cnt += 1
		if n.kind == .Sequence  do seq_cnt += 1
		if n.kind == .Math_Expr {
			if strings.contains(n.math_expr, "first.x") do saw_first_x = true
			if strings.contains(n.math_expr, "firx")    do saw_mangled_firx = true
		}
		if n.kind == .For_Loop && len(n.inputs) > 2 && n.inputs[1].default_int == 0 && n.inputs[2].default_int == 0 do saw_zero_for_loop = true
		if n.kind == .Odin_Function_Node && strings.contains(n.odin_body, "st.count") do saw_raw_for_count = true
	}

	testing.expectf(t, branch_cnt == 2, "if + else if must lift into 2 Branch_If nodes, got %d", branch_cnt)
	testing.expectf(t, seq_cnt >= 1, "post-if statement must be sequenced via Sequence node, got %d", seq_cnt)
	testing.expect(t, saw_first_x && !saw_mangled_firx, "st. stripping must preserve 'first.x'")
	testing.expect(t, !saw_zero_for_loop && saw_raw_for_count, "non-literal '0 ..< st.count' must NOT be corrupted into 0..0 For_Loop")
}

@(test)
test_r2_4_transpiler_math_expr_token_boundaries :: proc(t: ^testing.T) {
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	g.name = strings.clone("math_tok_test")
	append(&g.variables,
		engine.VG_Var_Decl{name = strings.clone("x"), pin_type = .Float},
		engine.VG_Var_Decl{name = strings.clone("y"), pin_type = .Float},
		engine.VG_Var_Decl{name = strings.clone("SPIN"), pin_type = .Float},
	)

	ev := engine.vg_add_node(&g, .Event_Tick, {0, 0})
	set_u := engine.vg_add_node(&g, .Set_Variable, {320, 0}, "x")
	m_u := engine.vg_add_node(&g, .Math_Expr, {140, 120}, "asin(x) + atan2(y, x) + SPIN + PI")
	gx := engine.vg_add_node(&g, .Get_Variable, {0, 100}, "x")
	gy := engine.vg_add_node(&g, .Get_Variable, {0, 160}, "y")
	gs := engine.vg_add_node(&g, .Get_Variable, {0, 220}, "SPIN")
	if mn := engine.vg_find_node(&g, m_u); mn != nil {
		for ip, ipi in mn.inputs {
			if ip.name == "x"    do append(&g.wires, engine.VG_Wire{from_uid = gx, from_pin = 0, to_uid = m_u, to_pin = ipi})
			if ip.name == "y"    do append(&g.wires, engine.VG_Wire{from_uid = gy, from_pin = 0, to_uid = m_u, to_pin = ipi})
			if ip.name == "SPIN" do append(&g.wires, engine.VG_Wire{from_uid = gs, from_pin = 0, to_uid = m_u, to_pin = ipi})
		}
	}
	append(&g.wires,
		engine.VG_Wire{from_uid = ev,  from_pin = 0, to_uid = set_u, to_pin = 0},
		engine.VG_Wire{from_uid = m_u, from_pin = 0, to_uid = set_u, to_pin = 1},
	)

	code, _ := vs.transpile_graph_to_odin(&g, context.temp_allocator)
	testing.expect(t, strings.contains(code, "math.asin(st.x)"), "asin(x) must qualify to math.asin(st.x)")
	testing.expect(t, strings.contains(code, "math.atan2(st.y, st.x)"), "atan2(y, x) must qualify to math.atan2(st.y, st.x)")
	testing.expect(t, strings.contains(code, "st.SPIN"), "identifier SPIN must NOT be corrupted by PI replacement")
	testing.expect(t, strings.contains(code, "f32(math.PI)"), "bare PI token must qualify to f32(math.PI)")
	testing.expect(t, !strings.contains(code, "amath.sin") && !strings.contains(code, "amath.tan2"), "must never corrupt asin/atan2")
}

@(test)
test_r2_4_legacy_formats_purged_v3_accepted :: proc(t: ^testing.T) {
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)

	testing.expect(t, !engine.vg_load_from_bytes(&g, transmute([]u8)string(`{"name":"old","nodes":[],"wires":[]}`)), "legacy JSON must be rejected")
	testing.expect(t, !engine.vg_load_from_bytes(&g, transmute([]u8)string("package hot_scripts\n// @BODIN_GRAPH_V1\n// {\"name\":\"old\"}\n// @BODIN_GRAPH_END\n")), "legacy V1 must be rejected")
	testing.expect(t, !engine.vg_load_from_bytes(&g, transmute([]u8)string("bodin 2\nmeta name \"old\" pan 0.00 0.00 zoom 1.00 wire_style 0\n")), "legacy .bodin V2 must be rejected")

	g_src: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g_src)
	g_src.name = strings.clone("v3_clean")
	_ = engine.vg_add_node(&g_src, .Event_Tick, {10, 20})
	v3_bytes := engine.vg_serialize_bodin_v3(&g_src, {}, 1.0, 0, context.temp_allocator)
	testing.expect(t, engine.vg_load_from_bytes(&g, v3_bytes), "zero-JSON .bodin V3 must load cleanly")
	testing.expect_value(t, g.name, "v3_clean")
}

@(test)
test_r3_4_organize_imports_preserves_interleaved_code_and_when :: proc(t: ^testing.T) {
	src := `package demo

import "core:strings"
@(require) import "core:fmt"

MY_CONST :: 42

when ODIN_OS == .Windows {
	import "core:sys/windows"
}

main :: proc() {
	_ = strings.trim_space("ok")
}
`
	doc: intel.Document
	testing.expect(t, intel.document_init(&doc, "test_org.odin", context.allocator), "document_init")
	defer intel.document_destroy(&doc, context.allocator)
	_ = intel.document_update(&doc, src, 1)

	act, ok := intel.plan_organize_imports(&doc, nil, context.temp_allocator)
	testing.expect(t, ok, "should reorder unsorted header imports")
	patched := intel.apply_text_edits(src, act.edits, context.temp_allocator)

	testing.expect(t, strings.contains(patched, "MY_CONST :: 42"), "interleaved const must survive organize imports")
	testing.expect(t, strings.contains(patched, "when ODIN_OS == .Windows"), "when block must survive organize imports")
	testing.expect(t, strings.contains(patched, `import "core:sys/windows"`), "when-nested import must remain inside when block")
	testing.expect(t, strings.contains(patched, `@(require) import "core:fmt"`), "@(require) attribute must be preserved")
	fmt_idx := strings.index(patched, `import "core:fmt"`)
	str_idx := strings.index(patched, `import "core:strings"`)
	testing.expect(t, fmt_idx >= 0 && str_idx > fmt_idx, "core:fmt must sort before core:strings")
}

@(test)
test_r3_4_export_bodin_v3_never_overwrites_odin_with_binary :: proc(t: ^testing.T) {
	tmp_dir := fmt.tprintf("builds/_haati_r3_4_export_%d", os.get_pid())
	_ = os.make_directory_all(tmp_dir)
	defer common.remove_tree(tmp_dir)
	bodin_p, _ := filepath.join({tmp_dir, "demo_bp.bodin"}, context.temp_allocator)
	odin_p, _  := filepath.join({tmp_dir, "demo_bp.odin"}, context.temp_allocator)

	g: engine.Visual_Graph
	g.name = strings.clone("demo_bp")
	defer engine.vg_destroy_graph(&g)
	_ = engine.vg_add_node(&g, .Event_Tick, {0, 0})

	b3 := engine.vg_serialize_bodin_v3(&g, {10, 20}, 1.0, 0, context.temp_allocator)
	testing.expect(t, engine.vg_is_bodin_sidecar_bytes(b3), "serialized bytes must be recognized as V3 sidecar")

	orig_odin := "package demo\n\nState :: struct {\n\thp: f32,\n}\n"
	testing.expect(t, os.write_entire_file(bodin_p, b3) == nil, "write .bodin")
	testing.expect(t, os.write_entire_file(odin_p, transmute([]u8)orig_odin) == nil, "write sibling .odin")

	out_p, ok := vs.export_bodin_to_standalone_odin(bodin_p, context.temp_allocator)
	testing.expect(t, ok && out_p != "", "export_bodin_to_standalone_odin must succeed on V3 sidecar")

	after_bytes, rerr := os.read_entire_file(odin_p, context.temp_allocator)
	testing.expect(t, rerr == nil && !engine.vg_is_bodin_sidecar_bytes(after_bytes) && string(after_bytes) == orig_odin,
		"existing clean sibling .odin must be preserved verbatim")
}

@(test)
test_r3_4_vm_cmp_eq_block_scope_and_int_literals :: proc(t: ^testing.T) {
	g: engine.Visual_Graph
	g.name = strings.clone("vm_scope_test")
	defer engine.vg_destroy_graph(&g)

	uid := engine.vg_add_node(&g, .Odin_Function_Node, {0, 0}, "ScopeTest")
	n := engine.vg_find_node(&g, uid)
	testing.expect(t, n != nil, "node created")
	n.is_pure = true
	_ide_clear_node_pins(&n.inputs)
	_ide_clear_node_pins(&n.outputs)
	append(&n.outputs, engine.VG_Pin_Def{name = strings.clone("out"), pin_type = .Float})
	if n.odin_body != "" do delete(n.odin_body)
	n.odin_body = strings.clone("x := 1_000 + 0x10\nif false {\n\tx := 9999\n\t_ = x\n}\nreturn x")

	bb: engine.VG_Runtime_Blackboard
	defer delete(bb.last_exec_path)
	res, ok := engine.vg_vm_eval_standalone_pure_node(&g, &bb, {}, 0.016, n, 0, 0)
	testing.expect(t, ok, "pure Odin node with hex/underscore ints & shadowed inner block must lower and run on VM")
	testing.expectf(t, hot.slot_read_f32(&res) == 1016.0, "expected outer x == 1016, got %v", hot.slot_read_f32(&res))

	append(&n.outputs, engine.VG_Pin_Def{name = strings.clone("out2"), pin_type = .Float})
	_, ok_pin1 := engine.vg_vm_eval_standalone_pure_node(&g, &bb, {}, 0.016, n, 1, 0)
	testing.expect(t, !ok_pin1, "out_pin_idx=1 on 1-output VM entry must return ok=false")
}

@(test)
test_r3_4_canvas_move_lines_eof_clamp_and_cut_dedup :: proc(t: ^testing.T) {
	c: cc.Canvas
	cc.canvas_init(&c, "line1\nline2\nline3", context.allocator)
	defer cc.canvas_destroy(&c)

	l2_s, _ := cc.pt_line_bounds(&c.pt, 2)
	l3_s, _ := cc.pt_line_bounds(&c.pt, 3)
	cc.canvas_set_cursor(&c, l3_s, l2_s)
	testing.expect(t, cc.canvas_move_lines(&c, +1), "Alt+Down should swap line2 and line3")
	for cur in c.cursors {
		testing.expect(t, cur.pos >= 0 && cur.pos <= cc.pt_len(&c.pt) && cur.anchor >= 0 && cur.anchor <= cc.pt_len(&c.pt), "cursor must stay clamped <= EOF")
	}
	_ = cc.canvas_add_next_occurrence(&c)

	cc.canvas_reset_text(&c, "abc", true)
	cc.canvas_set_cursor(&c, 3)
	_ = cc.canvas_insert_text(&c, "d", 1.0)
	testing.expect(t, cc.canvas_undo(&c), "undo insert")
	cc.canvas_set_cursor(&c, 0)
	testing.expect(t, !cc.canvas_backspace(&c, false, 2.0), "backspace at 0 must be a no-op")
	testing.expect(t, cc.canvas_redo(&c), "redo stack must survive no-op backspace at offset 0")

	cc.canvas_reset_text(&c, "alpha\nbeta\ngamma", true)
	clear(&c.cursors)
	append(&c.cursors, cc.Cursor{anchor = 1, pos = 1}, cc.Cursor{anchor = 3, pos = 3})
	_ = cc.canvas_cut(&c, 3.0, context.temp_allocator)
	testing.expectf(t, cc.canvas_text(&c) == "beta\ngamma", "expected 'beta\\ngamma', got %q", cc.canvas_text(&c))

	cc.canvas_reset_text(&c, "", true)
	testing.expect(t, cc.canvas_insert_snippet(&c, 0, 0, "a := ${1:one}\r\nb := ${2:two}$0", 4.0), "insert CRLF snippet")
	testing.expect(t, c.tabstops.active && c.tabstops.count == 2, "2 tabstops active")
	s0, s1 := c.tabstops.stops[0], c.tabstops.stops[1]
	txt := cc.canvas_text(&c)
	testing.expectf(t, txt[s0.start:s0.end] == "one" && txt[s1.start:s1.end] == "two", "CRLF tabstops misaligned: %q / %q", txt[s0.start:s0.end], txt[s1.start:s1.end])
}

@(test)
test_r3_4_printer_odinfmt_disable_at_offset_zero :: proc(t: ^testing.T) {
	src := "// odinfmt:disable\npackage demo\n\tx := 1\n\t// odinfmt:enable\ny := 2\n"
	out, ok := odin_fmt.format_odin_source(src, allocator = context.temp_allocator)
	testing.expect(t, ok && len(out) > 0, "formatting file with odinfmt:disable at offset 0 must succeed without OOB panic")
}

@(test)
test_r3_4_bodin_v3_bitfields_primary_state_and_corrupt_varint_zero_leak :: proc(t: ^testing.T) {
	g: engine.Visual_Graph
	g.name               = strings.clone("hero_bp")
	g.primary_state_name = strings.clone("Hero_State")
	bf := engine.VG_Bit_Field_Decl{name = strings.clone("Hero_Flags"), backing_type = strings.clone("u16")}
	append(&bf.fields,
		engine.VG_Bit_Field_Member{name = strings.clone("grounded"), type_name = strings.clone("bool"), bit_width = 1},
		engine.VG_Bit_Field_Member{name = strings.clone("combo"),    type_name = strings.clone("u8"),   bit_width = 4},
	)
	append(&g.bit_fields, bf)
	defer engine.vg_destroy_graph(&g)

	blob := engine.vg_serialize_bodin_v3(&g, {1, 2}, 1.25, 1, context.temp_allocator)
	g2: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g2)
	_, _, _, ok := engine.vg_parse_bodin_v3(&g2, blob)
	testing.expect(t, ok, "vg_parse_bodin_v3 must succeed")
	testing.expect_value(t, g2.primary_state_name, "Hero_State")
	testing.expect(t, len(g2.bit_fields) == 1 && g2.bit_fields[0].name == "Hero_Flags" &&
		len(g2.bit_fields[0].fields) == 2 && g2.bit_fields[0].fields[1].bit_width == 4, "bit_fields must round-trip in V3")

	bad_payload := make([dynamic]u8, 0, 32, context.temp_allocator)
	append(&bad_payload, 1, 2, 'o', 'k', 0, 0, 1, 0)
	for _ in 0 ..< 13 do append(&bad_payload, 0)
	for _ in 0 ..< 9 do append(&bad_payload, 0xFF)
	append(&bad_payload, 0x01)

	bad_file := make([dynamic]u8, 0, 24 + len(bad_payload), context.temp_allocator)
	append(&bad_file, ..transmute([]u8)string(engine.BODIN_V3_MAGIC))
	append(&bad_file, 3, 0, 3, 0)
	pl := u32(len(bad_payload))
	append(&bad_file, u8(pl), u8(pl >> 8), u8(pl >> 16), u8(pl >> 24))
	chk: u64 = 14695981039346656037
	for b in bad_payload do chk = (chk ~ u64(b)) * 1099511628211
	for s in 0 ..< u64(8) do append(&bad_file, u8(chk >> (s * 8)))
	append(&bad_file, ..bad_payload[:])

	g_bad: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g_bad)
	_, _, _, ok_bad := engine.vg_parse_bodin_v3(&g_bad, bad_file[:])
	testing.expect(t, !ok_bad, "corrupt uvarint >= 1<<63 must fail cleanly without OOB panic or leaks")
}

@(test)
test_r3_4_bodin_lifter_do_bodies_backtick_strings_and_state_name :: proc(t: ^testing.T) {
	src := `package demo

Player_State :: struct {
	hp: f32,
}

on_tick :: proc(st: ^Player_State, dt: f32) {
	if st.hp > 0 do st.hp -= dt
}

banner :: proc() -> string {
	s := ` + "`line0\nline1\nline2`" + `
	return s
}
`
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	_, ok := engine.vg_lift_odin_source_to_graph(&g, src, "demo", context.temp_allocator)
	testing.expect(t, ok, "lift must succeed")
	found_set := false
	for n in g.nodes {
		if n.kind == .Set_Variable && n.var_name == "hp" { found_set = true; break }
	}
	testing.expect(t, found_set, "single-statement `if ... do ...` body must be lifted")

	sliced, sok := cs.slice_odin_procedure(src, "banner", context.temp_allocator)
	testing.expect(t, sok, "slice_odin_procedure")
	spliced, spok := cs.splice_odin_procedure_body(src, "banner", sliced.body_text, context.temp_allocator)
	testing.expect(t, spok && strings.contains(spliced, "`line0\nline1\nline2`"), "multiline raw string must not gain tabs on splice")

	patched_p, pok := engine.vg_patch_odin_proc_body_only(src, "banner", sliced.body_text, context.temp_allocator)
	testing.expect(t, pok && strings.contains(patched_p, "`line0\nline1\nline2`"), "multiline raw string must not gain tabs in vg_patch_odin_proc_body_only")

	testing.expect(t, engine.vg_has_odin_struct_decl(src, "Player_State"), "Player_State must be found")
	testing.expect(t, !engine.vg_has_odin_struct_decl(src, "State"), "State must NOT falsely substring-match Player_State")
}

@(test)
test_r3_4_odin_intel_pointer_caret_ranges_rename_extract_and_pack :: proc(t: ^testing.T) {
	src_types := `package demo

Foo :: struct { x: f32 }
Foo_Ptr :: ^Foo

test_loops :: proc(items: []Foo, text: string) {
	for i in 0..<10 { _ = i }
	for ch in text { _ = ch }
	for &it in items { _ = it }
}
`
	doc: intel.Document
	testing.expect(t, intel.document_init(&doc, "types_test.odin", context.allocator), "doc init")
	defer intel.document_destroy(&doc, context.allocator)
	_ = intel.document_update(&doc, src_types, 1)

	hr_fp, ok_fp := intel.get_hover_info(&doc, nil, nil, strings.index(src_types, "Foo_Ptr") + 1, context.temp_allocator)
	testing.expect(t, ok_fp && !strings.contains(hr_fp.title, "^^Foo"), "Foo_Ptr :: ^Foo must NOT produce ^^Foo")

	hr_i, ok_i := intel.get_hover_info(&doc, nil, nil, strings.index(src_types, "_ = i") + 4, context.temp_allocator)
	testing.expectf(t, ok_i && strings.contains(hr_i.title, "int"), "expected `i` -> `int`, got %q", hr_i.title)

	hr_ch, ok_ch := intel.get_hover_info(&doc, nil, nil, strings.index(src_types, "_ = ch") + 4, context.temp_allocator)
	testing.expectf(t, ok_ch && strings.contains(hr_ch.title, "rune"), "expected `ch` -> `rune`, got %q", hr_ch.title)

	hr_it, ok_it := intel.get_hover_info(&doc, nil, nil, strings.index(src_types, "_ = it") + 4, context.temp_allocator)
	testing.expectf(t, ok_it && strings.contains(hr_it.title, "^Foo"), "expected `&it` -> `^Foo`, got %q", hr_it.title)

	src_ren := "package demo\nMyType :: struct { a: int }\nHolder :: struct { val: MyType }\n"
	doc_r: intel.Document
	testing.expect(t, intel.document_init(&doc_r, "ren_test.odin", context.allocator), "doc_r init")
	defer intel.document_destroy(&doc_r, context.allocator)
	_ = intel.document_update(&doc_r, src_ren, 1)
	rplan, rok := intel.plan_workspace_rename(&doc_r, nil, nil, strings.index(src_ren, "val: MyType") + 5, "BetterType", nil, nil, context.temp_allocator)
	testing.expectf(t, rok && rplan.total_edits == 2, "renaming MyType from field type position must update 2 sites, got %d", rplan.total_edits)

	src_ext := "package demo\ndo_work :: proc() {\n\tscore: int = 0\n\tscore += 10\n\t_ = score\n}\n"
	doc_e: intel.Document
	testing.expect(t, intel.document_init(&doc_e, "ext_test.odin", context.allocator), "doc_e init")
	defer intel.document_destroy(&doc_e, context.allocator)
	_ = intel.document_update(&doc_e, src_ext, 1)
	sel_s := strings.index(src_ext, "score += 10")
	ext_act, eok := intel.plan_extract_procedure(&doc_e, nil, nil, sel_s, sel_s + len("score += 10"), "bump_score", context.temp_allocator)
	testing.expect(t, eok, "plan_extract_procedure must succeed")
	ext_res := intel.apply_text_edits(src_ext, ext_act.edits, context.temp_allocator)
	testing.expectf(t, strings.contains(ext_res, "score: ^int") && strings.contains(ext_res, "bump_score(&score)") && strings.contains(ext_res, "score^ += 10"),
		"mutated outer local must be passed as ^int:\n%s", ext_res)

	src_pack := "package demo\nPadded :: struct {\n\t// Flag comment\n\ta: u8,\n\tb: u64,\n\tc: u8 // trailing comment without comma\n}\n"
	reports := intel.compute_struct_layouts_from_source(src_pack, nil, context.temp_allocator)
	defer intel.destroy_struct_layout_reports(reports, context.temp_allocator)
	testing.expect_value(t, len(reports), 1)
	packed_src, pok := intel.build_pack_struct_fields_edit(src_pack, reports[0], context.temp_allocator)
	testing.expect(t, pok && strings.contains(packed_src, "c: u8, // trailing comment"), "comma must precede `//`")
	flag_i := strings.index(packed_src, "// Flag comment")
	a_i    := strings.index(packed_src, "a: u8")
	testing.expect(t, flag_i >= 0 && a_i > flag_i && a_i - flag_i < 24, "doc comment must stay attached above field `a`")
}

@(test)
test_r4_4_odin_intel_uaf_and_nesting_depth_guard :: proc(t: ^testing.T) {
	base_tmp, _ := os.temp_directory(context.temp_allocator)
	tmp_dir_raw, _ := filepath.join({base_tmp, fmt.tprintf("haati_r4_4_pkg_uaf_%d", os.get_pid())}, context.temp_allocator)
	_ = os.make_directory_all(tmp_dir_raw)
	defer common.remove_tree(tmp_dir_raw)
	file_p, _ := filepath.join({tmp_dir_raw, "sample.odin"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(file_p, transmute([]u8)string("package sample\n\nHelper :: proc() -> int { return 7 }\n")) == nil, "write sample.odin")

	idx: intel.Package_Index
	intel.index_init(&idx, context.allocator)
	defer intel.index_destroy(&idx)

	norm_tmp, _ := strings.replace_all(tmp_dir_raw, "\\", "/", context.temp_allocator)
	pkg := intel.index_acquire_package(&idx, norm_tmp)
	testing.expect(t, pkg != nil, "acquire package")
	defer intel.index_release_package(pkg)

	free_all(context.temp_allocator)
	_ = strings.repeat("Z", 4096, context.temp_allocator)
	expected_tail := fmt.tprintf("haati_r4_4_pkg_uaf_%d", os.get_pid())
	testing.expect(t, strings.has_suffix(pkg.dir_path, expected_tail), "pkg.dir_path must not dangle in temp_allocator")
	if sym, ok_s := intel.package_lookup_symbol(pkg, "Helper"); ok_s {
		testing.expect(t, strings.has_suffix(sym.pkg_dir, expected_tail), "sym.pkg_dir must not dangle in temp_allocator")
	} else {
		testing.expect(t, false, "Helper symbol must exist")
	}

	poisoned := strings.concatenate({"package p\ns := \"unclosed\nx := ", strings.repeat("(", 180, context.temp_allocator), "1", strings.repeat(")", 180, context.temp_allocator), "\n"}, context.temp_allocator)
	exceeds_depth, _, _ := engine.odin_exceeds_parse_nesting_depth(poisoned)
	testing.expect(t, exceeds_depth, "engine nesting guard must catch deep parens after unclosed quote")

	doc: intel.Document
	testing.expect(t, intel.document_init(&doc, "poison.odin", context.allocator), "doc init")
	defer intel.document_destroy(&doc, context.allocator)
	testing.expect(t, !intel.document_update(&doc, poisoned, 1), "odin_intel document_update must safely reject 180-deep nesting")

	_, fmt_ok := odin_fmt.format_odin_source(poisoned, odin_fmt.DEFAULT_FORMAT_CONFIG, "poison.odin", context.temp_allocator)
	testing.expect(t, !fmt_ok, "odin_fmt must safely reject 180-deep nesting without crashing")
}

@(test)
test_r4_4_odin_intel_rename_shadow_and_sig_brace :: proc(t: ^testing.T) {
	src := `package demo

Vec :: struct { x, y: f32 }

calc :: proc(val: int) -> int {
	out := val
	if val := 10; val > 0 { out += val }
	for val := 0; val < 3; val += 1 { out += val }
	inner := proc(val: int) -> int { return val + 1 }
	_ = inner(val)
	return out + val
}

make_v :: proc() { _ = Vec{1, 2} }
`
	doc: intel.Document
	testing.expect(t, intel.document_init(&doc, "shadow.odin", context.allocator), "doc init")
	defer intel.document_destroy(&doc, context.allocator)
	testing.expect(t, intel.document_update(&doc, src, 1), "doc update")

	param_off := strings.index(src, "val: int")
	_, ok_blank := intel.plan_workspace_rename(&doc, nil, nil, param_off, "_", nil, nil, context.temp_allocator)
	testing.expect(t, !ok_blank, "rename to blank identifier '_' must be rejected")

	plan, ok_ren := intel.plan_workspace_rename(&doc, nil, nil, param_off, "amount", nil, nil, context.temp_allocator)
	testing.expect(t, ok_ren && len(plan.edits_by_file) == 1, "rename plan must succeed")
	renamed := src
	for _, edits in plan.edits_by_file {
		renamed = intel.apply_text_edits(src, edits, context.temp_allocator)
		break
	}
	testing.expect(t, strings.contains(renamed, "calc :: proc(amount: int)") &&
		strings.contains(renamed, "out := amount") &&
		strings.contains(renamed, "return out + amount") &&
		strings.contains(renamed, "if val := 10; val > 0") &&
		strings.contains(renamed, "for val := 0; val < 3; val += 1") &&
		strings.contains(renamed, "inner := proc(val: int) -> int"), "rename must skip shadowed locals")

	sig, ok_sig := intel.get_signature_help(&doc, nil, nil, strings.index(src, "Vec{1,") + 5, context.temp_allocator)
	testing.expect(t, ok_sig && len(sig.overloads) > 0, "signature help on Vec{...}")
	if len(sig.overloads) > 0 {
		lbl := sig.overloads[0].label
		testing.expect(t, strings.has_suffix(lbl, "}") && !strings.has_suffix(lbl, "}}"), "composite literal signature must emit single '}'")
	}
}

@(test)
test_r4_4_vm_sequence_join_and_string_defaults :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	tH := engine.transform_new("VMTestEntity", engine.Transform_Handle(tc.scene.root.handle))
	g: engine.Visual_Graph
	g.name = strings.clone("seq_join_test")
	defer engine.vg_destroy_graph(&g)
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("hits"), pin_type = .Int, default_int = 0})

	u_tick := engine.vg_add_node(&g, .Event_Tick, {0, 0})
	u_seq  := engine.vg_add_node(&g, .Sequence, {100, 0})
	u_join := engine.vg_add_node(&g, .Set_Variable, {300, 0}, "hits")
	u_get  := engine.vg_add_node(&g, .Get_Variable, {100, 100}, "hits")
	u_add  := engine.vg_add_node(&g, .Math_Float, {200, 100})
	if na := engine.vg_find_node(&g, u_add); na != nil && len(na.inputs) >= 2 {
		na.math_op = .Add
		na.inputs[1].default_f32 = 1.0
	}
	append(&g.wires,
		engine.VG_Wire{from_uid = u_tick, from_pin = 0, to_uid = u_seq,  to_pin = 0},
		engine.VG_Wire{from_uid = u_seq,  from_pin = 0, to_uid = u_join, to_pin = 0},
		engine.VG_Wire{from_uid = u_seq,  from_pin = 1, to_uid = u_join, to_pin = 0},
		engine.VG_Wire{from_uid = u_get,  from_pin = 0, to_uid = u_add,  to_pin = 0},
		engine.VG_Wire{from_uid = u_add,  from_pin = 0, to_uid = u_join, to_pin = 1},
	)
	bb: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb)
	engine.vg_eval_from_entry_uid(&g, &bb, tH, 0.016, u_tick)
	testing.expect_value(t, bb.slots[0].val_int, i32(2))

	g2: engine.Visual_Graph
	g2.name = strings.clone("str_default_test")
	defer engine.vg_destroy_graph(&g2)
	LONG_STR :: "hello_haati_vm_world_long_string_that_exceeds_64_bytes_to_test_heap_copy"
	append(&g2.variables, engine.VG_Var_Decl{name = strings.clone("label"), pin_type = .String, default_str = strings.clone("")})
	u2_tick := engine.vg_add_node(&g2, .Event_Tick, {0, 0})
	u2_set  := engine.vg_add_node(&g2, .Set_Variable, {100, 0}, "label")
	u2_lit  := engine.vg_add_node(&g2, .Make_Literal, {50, 100})
	if nl := engine.vg_find_node(&g2, u2_lit); nl != nil {
		_ide_clear_node_pins(&nl.inputs)
		_ide_clear_node_pins(&nl.outputs)
		append(&nl.inputs, engine.VG_Pin_Def{name = strings.clone("Value"), pin_type = .String, default_str = strings.clone(LONG_STR)})
		append(&nl.outputs, engine.VG_Pin_Def{name = strings.clone("Out"), pin_type = .String})
	}
	append(&g2.wires,
		engine.VG_Wire{from_uid = u2_tick, from_pin = 0, to_uid = u2_set, to_pin = 0},
		engine.VG_Wire{from_uid = u2_lit,  from_pin = 0, to_uid = u2_set, to_pin = 1},
	)
	bb2: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb2)
	engine.vg_eval_from_entry_uid(&g2, &bb2, tH, 0.016, u2_tick)
	free_all(context.temp_allocator)
	_ = strings.repeat("Q", 4096, context.temp_allocator)
	testing.expect_value(t, hot.slot_read_string(&bb2.slots[0]), LONG_STR)
	if lp, has_lp := bb2.live_pin_values[(u64(u32(u2_set)) << 16) | 1]; has_lp {
		lp_copy := lp
		testing.expect_value(t, hot.slot_read_string(&lp_copy), LONG_STR)
	} else {
		testing.expect(t, false, "live pin value must be recorded")
	}
}

@(test)
test_r4_4_vm_loop_fuse_i32_max_and_recursion_cap :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	tH := engine.transform_new("VMTestEntity", engine.Transform_Handle(tc.scene.root.handle))
	g: engine.Visual_Graph
	g.name = strings.clone("loop_fuse_test")
	defer engine.vg_destroy_graph(&g)
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("cnt"), pin_type = .Int, default_int = 0})

	u_tick := engine.vg_add_node(&g, .Event_Tick, {0, 0})
	u_loop := engine.vg_add_node(&g, .For_Loop, {100, 0})
	u_set  := engine.vg_add_node(&g, .Set_Variable, {300, 0}, "cnt")
	u_get  := engine.vg_add_node(&g, .Get_Variable, {100, 120}, "cnt")
	u_add  := engine.vg_add_node(&g, .Math_Float, {200, 120})
	if nl := engine.vg_find_node(&g, u_loop); nl != nil && len(nl.inputs) >= 3 {
		nl.for_mode = .Range_Inclusive
		nl.inputs[1].default_int = 0
		nl.inputs[2].default_int = 50_000
	}
	if na := engine.vg_find_node(&g, u_add); na != nil && len(na.inputs) >= 2 {
		na.math_op = .Add
		na.inputs[1].default_f32 = 1.0
	}
	append(&g.wires,
		engine.VG_Wire{from_uid = u_tick, from_pin = 0, to_uid = u_loop, to_pin = 0},
		engine.VG_Wire{from_uid = u_loop, from_pin = 0, to_uid = u_set,  to_pin = 0},
		engine.VG_Wire{from_uid = u_get,  from_pin = 0, to_uid = u_add,  to_pin = 0},
		engine.VG_Wire{from_uid = u_add,  from_pin = 0, to_uid = u_set,  to_pin = 1},
	)

	bb: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb)
	engine.vg_eval_from_entry_uid(&g, &bb, tH, 0.016, u_tick)
	testing.expect_value(t, bb.slots[0].val_int, i32(engine.VG_MAX_LOOP_ITERATIONS))
	testing.expect(t, len(bb.last_exec_path) <= engine.VG_VM_MAX_EXEC_PATH, "last_exec_path must stay capped")

	if nl := engine.vg_find_node(&g, u_loop); nl != nil && len(nl.inputs) >= 3 {
		nl.inputs[1].default_int = max(i32) - 2
		nl.inputs[2].default_int = max(i32)
	}
	bb_max: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb_max)
	engine.vg_eval_from_entry_uid(&g, &bb_max, tH, 0.016, u_tick)
	testing.expect_value(t, bb_max.slots[0].val_int, i32(3))

	gr: engine.Visual_Graph
	gr.name = strings.clone("rec_test")
	defer engine.vg_destroy_graph(&gr)
	u_rec  := engine.vg_add_node(&gr, .Custom_Proc_Entry, {0, 0}, "Recurse")
	u_call := engine.vg_add_node(&gr, .Call_Blueprint_Proc, {120, 0}, "Recurse")
	if nr := engine.vg_find_node(&gr, u_rec); nr != nil {
		if nr.hot_proc_target != "" do delete(nr.hot_proc_target)
		nr.hot_proc_target = strings.clone("Recurse")
	}
	if nc := engine.vg_find_node(&gr, u_call); nc != nil {
		if nc.hot_proc_target != "" do delete(nc.hot_proc_target)
		nc.hot_proc_target = strings.clone("Recurse")
	}
	append(&gr.wires, engine.VG_Wire{from_uid = u_rec, from_pin = 1, to_uid = u_call, to_pin = 0})

	bb_rec: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb_rec)
	engine.vg_eval_from_entry_uid(&gr, &bb_rec, tH, 0.016, u_rec)
	testing.expect(t, true, "self-recursive Custom_Proc_Entry returned cleanly")
}

@(test)
test_r4_4_vm_verifier_math_depth_and_odin_semantics :: proc(t: ^testing.T) {
	bad1 := engine.VG_VM_Program{}; defer delete(bad1.code)
	append(&bad1.code, engine.VG_VM_Instr{op = .Copy_Reg, a = 256, b = 0})
	testing.expect(t, !engine.vg_vm_verify_program(&bad1), "OOB reg a=256 must fail verify")

	bad2 := engine.VG_VM_Program{}; defer delete(bad2.code)
	append(&bad2.code, engine.VG_VM_Instr{op = .Range_Loop_Init, a = 254, b = 0, c = 1})
	testing.expect(t, !engine.vg_vm_verify_program(&bad2), "Range_Loop_Init a+2>=256 must fail verify")

	bad3 := engine.VG_VM_Program{}; defer { delete(bad3.code); delete(bad3.strings_pool) }
	append(&bad3.strings_pool, "dummy")
	append(&bad3.code, engine.VG_VM_Instr{op = .Call_Hot_Proc, a = 0, b = 250, c = 10, imm = 0})
	testing.expect(t, !engine.vg_vm_verify_program(&bad3), "Call_Hot_Proc b+c>256 must fail verify")

	bad4 := engine.VG_VM_Program{}; defer delete(bad4.code)
	append(&bad4.code, engine.VG_VM_Instr{op = .Jump, imm = 999})
	testing.expect(t, !engine.vg_vm_verify_program(&bad4), "OOB Jump target must fail verify")

	g_deep: engine.Visual_Graph
	g_deep.name = strings.clone("deep_math")
	defer engine.vg_destroy_graph(&g_deep)
	u_me := engine.vg_add_node(&g_deep, .Math_Expr, {0, 0})
	if nm := engine.vg_find_node(&g_deep, u_me); nm != nil {
		if nm.math_expr != "" do delete(nm.math_expr)
		nm.math_expr = strings.concatenate({strings.repeat("(", 128, context.temp_allocator), "1", strings.repeat(")", 128, context.temp_allocator)})
	}
	prog_deep, _ := engine.vg_vm_compile(&g_deep)
	defer engine.vg_vm_destroy(prog_deep)
	testing.expect(t, !(u_me in prog_deep.pure_node_entries), "128-deep Math_Expr must be rejected safely")

	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)
	tH := engine.transform_new("VMTestEntity", engine.Transform_Handle(tc.scene.root.handle))

	g_sem: engine.Visual_Graph
	g_sem.name = strings.clone("odin_sem")
	defer engine.vg_destroy_graph(&g_sem)
	u_fn := engine.vg_add_node(&g_sem, .Odin_Function_Node, {0, 0}, "IntCalc")
	if nf := engine.vg_find_node(&g_sem, u_fn); nf != nil {
		nf.is_pure = true
		_ide_clear_node_pins(&nf.inputs)
		_ide_clear_node_pins(&nf.outputs)
		append(&nf.outputs, engine.VG_Pin_Def{name = strings.clone("res"), pin_type = .Int})
		if nf.odin_body != "" do delete(nf.odin_body)
		nf.odin_body = strings.clone("i := 10 / 3\nfor i := 0; i < 2; i += 1 {\n}\nreturn i\n")
	}
	bb_sem: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb_sem)
	if nf := engine.vg_find_node(&g_sem, u_fn); nf != nil {
		slot, ok_eval := engine.vg_vm_eval_standalone_pure_node(&g_sem, &bb_sem, tH, 0.016, nf, 0, 0)
		testing.expect(t, ok_eval, "pure Odin_Function_Node must compile and execute on VM")
		testing.expect_value(t, slot.pin_type, hot.Hot_Pin_Type.Int)
		testing.expect_value(t, slot.val_int, i32(3))
	}
}

@(test)
test_r4_4_transpiler_injection_and_ident_hygiene :: proc(t: ^testing.T) {
	testing.expect_value(t, cs.sanitize_odin_ident("for", context.temp_allocator), "for_var")
	testing.expect_value(t, cs.sanitize_odin_ident("map", context.temp_allocator), "map_var")
	testing.expect_value(t, cs.sanitize_odin_ident("proc", context.temp_allocator), "proc_var")
	testing.expect_value(t, cs.sanitize_odin_ident("_", context.temp_allocator), "unnamed")
	testing.expect_value(t, cs.sanitize_odin_ident("1", context.temp_allocator), "_1")

	g: engine.Visual_Graph
	g.name = strings.clone("inject_test")
	defer engine.vg_destroy_graph(&g)

	append(&g.variables,
		engine.VG_Var_Decl{name = strings.clone("bad_float"), pin_type = .Float, default_f32 = math.nan_f32(), instance_editable = true},
		engine.VG_Var_Decl{name = strings.clone("tag_str"),   pin_type = .String, default_str = strings.clone("a`b"), instance_editable = true},
	)

	u_fn := engine.vg_add_node(&g, .Odin_Function_Node, {0, 0}, "RawStrNode")
	if nf := engine.vg_find_node(&g, u_fn); nf != nil {
		nf.is_pure = true
		_ide_clear_node_pins(&nf.inputs)
		_ide_clear_node_pins(&nf.outputs)
		if nf.odin_body != "" do delete(nf.odin_body)
		nf.odin_body = strings.clone("s := `line1\nline2`\n_ = s")
	}

	u_cp := engine.vg_add_node(&g, .Custom_Proc_Entry, {0, 120}, "DoThing")
	if ncp := engine.vg_find_node(&g, u_cp); ncp != nil {
		append(&ncp.outputs, engine.VG_Pin_Def{name = strings.clone("st"), pin_type = .Float})
	}
	append(&g.bit_fields, engine.VG_Bit_Field_Decl{name = strings.clone("Flags"), backing_type = strings.clone("u32 { } // injected")})

	out := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "demo")
	testing.expect(t, !strings.contains(out, "NaN"), "NaN float must never be emitted verbatim")
	testing.expect(t, !strings.contains(out, "`default:\"a`b\"`"), "backtick in default must use double-quoted struct tag")
	testing.expect(t, strings.contains(out, "\tline1\nline2`") || strings.contains(out, "`line1\nline2`"), "multiline raw string line2 must NOT have tab injected")
	testing.expect(t, !strings.contains(out, "\n\tline2`"), "raw string continuation line must not gain leading tab")
	testing.expect(t, strings.contains(out, "st_1: f32"), "colliding Custom_Proc_Entry param 'st' must rename to st_1")
	testing.expect(t, strings.contains(out, "Flags :: bit_field u32"), "invalid bit_field backing_type must fall back to u32")
}

@(test)
test_r4_4_hot_cartridge_probation_double_swap_and_frame_cap :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	good_fn :: proc "c" (_: ^hot.Engine_Hot_API, _: hot.Hot_Entity, _: f32, frame: ^hot.Hot_Call_Frame) {
		if frame != nil { frame.outputs[0] = {pin_type = .Int, val_int = 111}; frame.output_count = 1 }
	}
	unproven_fn :: proc "c" (_: ^hot.Engine_Hot_API, _: hot.Hot_Entity, _: f32, frame: ^hot.Hot_Call_Frame) {
		if frame != nil { frame.outputs[0] = {pin_type = .Int, val_int = 222}; frame.output_count = 1 }
	}
	gen3_fn :: proc "c" (_: ^hot.Engine_Hot_API, _: hot.Hot_Entity, _: f32, frame: ^hot.Hot_Call_Frame) {
		if frame != nil { frame.outputs[0] = {pin_type = .Int, val_int = 333}; frame.output_count = 1 }
	}

	proc_nm := "r4_4_probation_test_proc"
	engine.hot_proc_register_static(proc_nm, good_fn)
	defer engine.hot_cartridge_unload_all()

	prev_pf := engine.hot_cartridge_is_preflight_enabled()
	engine.hot_cartridge_set_preflight_enabled(false)
	defer engine.hot_cartridge_set_preflight_enabled(prev_pf)

	names := [1]string{proc_nm}
	fns2  := [1]hot.Hot_Proc_Fn{unproven_fn}
	_, ok2 := engine.hot_cartridge_apply_proc_patch(names[:], fns2[:], true)
	testing.expect(t, ok2, "swap to Gen 2")

	prev_frame := gfx.frame_index
	defer gfx.frame_index = prev_frame
	gfx.frame_index = 500
	tH := engine.transform_new("VMTestEntity", engine.Transform_Handle(tc.scene.root.handle))
	for _ in 0 ..< 10 {
		fr: hot.Hot_Call_Frame
		_ = engine.hot_proc_invoke(proc_nm, tH, 0.016, &fr)
		testing.expect_value(t, fr.outputs[0].val_int, i32(222))
	}

	fns3 := [1]hot.Hot_Proc_Fn{gen3_fn}
	_, ok3 := engine.hot_cartridge_apply_proc_patch(names[:], fns3[:], true)
	testing.expect(t, ok3, "swap to Gen 3 during probation")
	fr3: hot.Hot_Call_Frame
	_ = engine.hot_proc_invoke(proc_nm, tH, 0.016, &fr3)
	testing.expect_value(t, fr3.outputs[0].val_int, i32(333))
}

@(test)
test_r4_4_code_canvas_undo_multicursor_and_union_switch :: proc(t: ^testing.T) {
	c: cc.Canvas
	cc.canvas_init(&c, "alpha", context.allocator)
	defer cc.canvas_destroy(&c)

	cc.canvas_set_cursor(&c, 5)
	_ = cc.canvas_insert_text(&c, "1", 1.0, false)
	_ = cc.canvas_insert_text(&c, "2", 2.0, false)
	testing.expect_value(t, cc.canvas_text(&c), "alpha12")
	testing.expect(t, cc.canvas_undo(&c), "undo 2")
	testing.expect_value(t, cc.canvas_text(&c), "alpha1")
	_ = cc.canvas_insert_text(&c, "X", 2.05, false)
	testing.expect_value(t, cc.canvas_text(&c), "alpha1X")
	testing.expect(t, cc.canvas_undo(&c), "undo X must restore alpha1, not alpha")
	testing.expect_value(t, cc.canvas_text(&c), "alpha1")

	testing.expect(t, cc.canvas_replace_all_text(&c, "formatted_alpha1", 0, 3.0), "replace all text")
	testing.expect_value(t, cc.canvas_text(&c), "formatted_alpha1")
	testing.expect(t, cc.canvas_undo(&c), "undo replace_all")
	testing.expect_value(t, cc.canvas_text(&c), "alpha1")
	testing.expect(t, cc.canvas_undo(&c), "prior typing undo still intact")
	testing.expect_value(t, cc.canvas_text(&c), "alpha")

	cc.canvas_reset_text(&c, "line_one\nline_two")
	clear(&c.cursors)
	append(&c.cursors, cc.Cursor{pos = 1, anchor = 1}, cc.Cursor{pos = 5, anchor = 5})
	testing.expect(t, cc.canvas_duplicate_lines(&c, 4.0), "duplicate lines")
	testing.expect_value(t, cc.canvas_text(&c), "line_one\nline_one\nline_two")

	cc.canvas_reset_text(&c, "foo bar")
	clear(&c.cursors)
	append(&c.cursors, cc.Cursor{pos = 5, anchor = 5}, cc.Cursor{pos = 7, anchor = 7})
	testing.expect(t, cc.canvas_backspace(&c, true, 5.0), "word backspace")
	testing.expect_value(t, cc.canvas_text(&c), "foo ")

	u_src := "package demo\nAlpha :: struct { a: int }\nBeta  :: struct { b: int }\nVal   :: union { Alpha, Beta }\nf :: proc(v: Val) {\n\tswitch _ in v {\n\tcase Alpha:\n\t}\n}\n"
	sw_ln := 0
	for ln_txt, li in strings.split_lines(u_src, context.temp_allocator) {
		if strings.contains(ln_txt, "switch _ in v") { sw_ln = li + 1; break }
	}
	csv, _, close_ln, ok_sw := cs.build_exhaustive_switch_fix(u_src, sw_ln, context.temp_allocator)
	testing.expect(t, ok_sw && strings.contains(csv, "Beta"), "union switch fix detects Beta")
	upd_u, _, ok_app := cs.apply_exhaustive_switch_fix(u_src, close_ln, csv, context.temp_allocator)
	testing.expect(t, ok_app && strings.contains(upd_u, "case Beta:") && !strings.contains(upd_u, "case .Beta:"), "union switch fix must emit 'case Beta:'")
}
