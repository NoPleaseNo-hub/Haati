package tests

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import cs "haati:editor/code_studio"
import "haati:engine"
import intel "haati:editor/odin_intel"
import odin_fmt "haati:editor/odin_intel/format"

@(test)
test_m3_odinfmt_ast_formatter_and_idempotence :: proc(t: ^testing.T) {
	messy := `package fmt_demo
import "core:strings"
import "base:runtime"
// Preserve this doc comment!
Foo :: struct{
x:int,
long_field:f32,
}
bar::proc(a:int,b:f32)->int{
raw := ` + "`line1\n\tindented_tab`" + `
_ = raw
_ = strings.clone
_ = runtime.default_allocator
if a>0{return a+int(b)}
return 0
}
`
	f1, ok1 := odin_fmt.format_odin_source(messy, odin_fmt.DEFAULT_FORMAT_CONFIG, "demo.odin", context.temp_allocator)
	testing.expect(t, ok1, "odinfmt must format valid Odin cleanly")
	testing.expect(t, strings.contains(f1, "// Preserve this doc comment!"), "odinfmt must preserve comments")
	testing.expect(t, strings.contains(f1, "\tindented_tab"), "odinfmt must preserve literal tabs inside raw strings")
	testing.expect(t, strings.contains(f1, "a > 0"), "odinfmt must normalize binary operator spacing")

	// Idempotence check: formatting twice yields identical output
	f2, ok2 := odin_fmt.format_odin_source(f1, odin_fmt.DEFAULT_FORMAT_CONFIG, "demo.odin", context.temp_allocator)
	testing.expect(t, ok2, "Second pass of odinfmt must succeed")
	testing.expect_value(t, f2, f1)
}

@(test)
test_m3_semantic_tokens_and_inlay_hints :: proc(t: ^testing.T) {
	idx: intel.Package_Index
	intel.index_init(&idx, context.allocator)
	defer intel.index_destroy(&idx)

	doc: intel.Document
	intel.document_init(&doc, "C:/virtual/m3_sem.odin", context.allocator)
	defer intel.document_destroy(&doc)

	src := `package m3_sem

import "core:fmt"

Mode :: enum { Idle, Run }

Enemy :: struct {
	hp: f32,
}

spawn_enemy :: proc(hp: f32, aggressive: bool, retries: int = 3) -> (^Enemy, bool) {
	return nil, true
}

@(private)
demo :: proc(self: int) {
	_ = fmt.println
	m := Mode.Idle
	_ = m
	e, ok := spawn_enemy(100.0, true)
	_ = e
	_ = ok
	#partial switch m {
	case .Idle:
	}
}
`
	intel.document_update(&doc, src, 1)

	// Inlay hints: parameter names (`hp:`, `aggressive:`), default param (`, retries=3`), AND multi-return inferred types (`: ^Enemy`, `: bool`)!
	hints := intel.compute_inlay_hints(&doc, &idx, nil, 1, 0, intel.DEFAULT_INLAY_HINT_CONFIG, context.temp_allocator)
	has_hp_param, has_agg_param, has_def_param, has_enemy_type, has_bool_type := false, false, false, false, false
	for h in hints {
		if h.kind == .Parameter_Name && h.label == "hp:" do has_hp_param = true
		if h.kind == .Parameter_Name && h.label == "aggressive:" do has_agg_param = true
		if h.kind == .Default_Param && strings.contains(h.label, "retries=3") do has_def_param = true
		if h.kind == .Inferred_Type && strings.contains(h.label, "^Enemy") do has_enemy_type = true
		if h.kind == .Inferred_Type && strings.contains(h.label, "bool") do has_bool_type = true
	}
	testing.expect(t, has_hp_param && has_agg_param, "Inlay hints must emit call parameter names")
	testing.expect(t, has_def_param, "Inlay hints must emit default param ghost hint")
	testing.expect(t, has_enemy_type && has_bool_type, "Inlay hints must infer multi-return variable types")
}

@(test)
test_m3_workspace_semantic_rename_open_and_closed_files :: proc(t: ^testing.T) {
	eng_root := engine.engine_root(context.temp_allocator)
	if eng_root == "" do eng_root = engine.resolve_repo_root(context.temp_allocator)
	tmp_dir, _ := filepath.join({eng_root, "builds", fmt.tprintf("_m3_rename_%d", os.get_pid())}, context.temp_allocator)
	_ = os.make_directory_all(tmp_dir)
	defer _ = os.remove_all(tmp_dir)

	a_path, _ := filepath.join({tmp_dir, "types.odin"}, context.temp_allocator)
	b_path, _ := filepath.join({tmp_dir, "combat.odin"}, context.temp_allocator)

	a_src := `package m3_ren

Enemy :: struct {
	hp: f32,
}

Item :: struct {
	hp: f32,
}

proc_a :: proc(e: ^Enemy) {
	hp := f32(10)
	e.hp = hp
}

proc_b :: proc(it: ^Item) {
	hp := f32(99)
	it.hp = hp
}
`
	// Closed sibling file on disk referencing BOTH `Enemy.hp` and unrelated `Item.hp`!
	b_src := `package m3_ren

damage_all :: proc(e: ^Enemy, it: ^Item) {
	e.hp -= 5
	other := Enemy{ hp = 50 }
	_ = other
	it.hp -= 1
}
`
	testing.expect(t, os.write_entire_file(a_path, transmute([]u8)a_src) == nil, "Write types.odin")
	testing.expect(t, os.write_entire_file(b_path, transmute([]u8)b_src) == nil, "Write combat.odin")

	idx: intel.Package_Index
	intel.index_init(&idx, context.allocator)
	defer intel.index_destroy(&idx)

	doc_a: intel.Document
	intel.document_init(&doc_a, a_path, context.allocator)
	defer intel.document_destroy(&doc_a)
	intel.document_update(&doc_a, a_src, 1)

	// 1. Renaming local `hp` inside `proc_a` MUST NOT touch `e.hp`, `Enemy.hp`, `Item.hp`, or `proc_b`'s `hp`!
	loc_hp_off := strings.index(a_src, "hp := f32(10)")
	loc_plan, loc_ok := intel.plan_workspace_rename(&doc_a, &idx, nil, loc_hp_off, "dmg_val", nil, nil, context.temp_allocator)
	testing.expect(t, loc_ok && loc_plan.is_local_scope, "Local rename must detect local scope")
	testing.expect_value(t, loc_plan.files_touched, 1)
	testing.expect_value(t, loc_plan.total_edits, 2)
	if eds, has := loc_plan.edits_by_file[a_path]; has {
		res_a := intel.apply_text_edits(a_src, eds, context.temp_allocator)
		testing.expect(t, strings.contains(res_a, "dmg_val := f32(10)"), "Local decl renamed")
		testing.expect(t, strings.contains(res_a, "e.hp = dmg_val"), "Local use renamed while preserving e.hp!")
		testing.expect(t, strings.contains(res_a, "hp := f32(99)"), "proc_b local hp must stay untouched!")
	}

	// 2. Renaming struct field `Enemy.hp` (at `e.hp`) MUST rename across BOTH open `types.odin` AND closed `combat.odin`
	//    while leaving `Item.hp`, `it.hp`, and local `hp` 100% UNTOUCHED!
	fld_off := strings.index(a_src, "e.hp = hp") + len("e.")
	fld_plan, fld_ok := intel.plan_workspace_rename(&doc_a, &idx, nil, fld_off, "health", nil, nil, context.temp_allocator)
	testing.expect(t, fld_ok && !fld_plan.is_local_scope, "Field rename must be non-local")
	testing.expect_value(t, fld_plan.files_touched, 2)
	// Check open file edit
	for fp, eds in fld_plan.edits_by_file {
		if strings.has_suffix(fp, "types.odin") {
			upd := intel.apply_text_edits(a_src, eds, context.temp_allocator)
			testing.expect(t, strings.contains(upd, "Enemy :: struct {\n\thealth: f32,"), "Enemy.hp decl renamed")
			testing.expect(t, strings.contains(upd, "e.health = hp"), "e.hp renamed, local hp untouched")
			testing.expect(t, strings.contains(upd, "Item :: struct {\n\thp: f32,"), "Unrelated Item.hp must NOT be renamed!")
			testing.expect(t, strings.contains(upd, "it.hp = hp"), "Unrelated it.hp must NOT be renamed!")
		} else if strings.has_suffix(fp, "combat.odin") {
			upd := intel.apply_text_edits(b_src, eds, context.temp_allocator)
			testing.expect(t, strings.contains(upd, "e.health -= 5"), "Closed combat.odin e.hp renamed")
			testing.expect(t, strings.contains(upd, "Enemy{ health = 50 }"), "Closed combat.odin comp-lit field renamed")
			testing.expect(t, strings.contains(upd, "it.hp -= 1"), "Closed combat.odin unrelated it.hp must NOT be renamed!")
		}
	}
}

@(test)
test_m3_ast_code_actions_switch_invert_extract_and_imports :: proc(t: ^testing.T) {
	idx: intel.Package_Index
	intel.index_init(&idx, context.allocator)
	defer intel.index_destroy(&idx)

	doc: intel.Document
	intel.document_init(&doc, "C:/virtual/m3_actions.odin", context.allocator)
	defer intel.document_destroy(&doc)

	src := `package m3_act

import "haati:engine/hot_api"
import "core:fmt"
import "base:runtime"

State :: enum { Idle, Patrol, Chase }
Event :: union { int, f32, string }

test_switch :: proc(s: State, ev: Event) {
	switch s {
	case .Idle:
	}
	switch v in ev {
	case int:
		_ = v
	}
}

test_if :: proc(a, b: int) -> int {
	if a < b {
		return a
	} else {
		return b
	}
}

test_extract :: proc(base: f32, mult: f32) -> f32 {
	bonus := base * mult
	total := bonus + 5.0
	return total
}
`
	intel.document_update(&doc, src, 1)

	// 1. Populate missing enum switch cases (Patrol, Chase; skip Idle)
	sw_off := strings.index(src, "switch s {") + 2
	acts_sw := intel.get_code_actions(&doc, &idx, nil, sw_off, -1, -1, context.temp_allocator)
	found_sw := false
	for a in acts_sw {
		if a.kind == .Populate_Switch_Cases {
			found_sw = true
			upd := intel.apply_text_edits(src, a.edits, context.temp_allocator)
			testing.expect(t, strings.contains(upd, "case .Patrol:") && strings.contains(upd, "case .Chase:"), "Must populate missing enum cases")
		}
	}
	testing.expect(t, found_sw, "Must offer Populate_Switch_Cases for enum switch")

	// 2. Populate missing tagged union type-switch cases (f32, string; skip int)
	ts_off := strings.index(src, "switch v in ev") + 2
	acts_ts := intel.get_code_actions(&doc, &idx, nil, ts_off, -1, -1, context.temp_allocator)
	found_ts := false
	for a in acts_ts {
		if a.kind == .Populate_Switch_Cases {
			found_ts = true
			upd := intel.apply_text_edits(src, a.edits, context.temp_allocator)
			testing.expect(t, strings.contains(upd, "case f32:") && strings.contains(upd, "case string:"), "Must populate missing union variants")
		}
	}
	testing.expect(t, found_ts, "Must offer Populate_Switch_Cases for union type-switch")

	// 3. Invert `if a < b { return a } else { return b }` -> `if a >= b { return b } else { return a }`
	if_off := strings.index(src, "if a < b") + 1
	acts_if := intel.get_code_actions(&doc, &idx, nil, if_off, -1, -1, context.temp_allocator)
	found_if := false
	for a in acts_if {
		if a.kind == .Invert_If_Statement {
			found_if = true
			upd := intel.apply_text_edits(src, a.edits, context.temp_allocator)
			testing.expect(t, strings.contains(upd, "if a >= b {"), "Must invert `<` to `>=`")
		}
	}
	testing.expect(t, found_if, "Must offer Invert_If_Statement")

	// 4. Extract Procedure with real inferred param types (`base: f32, mult: f32`) AND return type (`-> f32`)!
	sel_s := strings.index(src, "bonus := base * mult")
	sel_e := strings.index(src, "total := bonus + 5.0") + len("total := bonus + 5.0")
	ext_act, ext_ok := intel.plan_extract_procedure(&doc, &idx, nil, sel_s, sel_e, "calc_total", context.temp_allocator)
	testing.expect(t, ext_ok, "plan_extract_procedure must succeed")
	if ext_ok {
		upd := intel.apply_text_edits(src, ext_act.edits, context.temp_allocator)
		testing.expect(t, strings.contains(upd, "total := calc_total(base, mult)"), "Call site must capture return value total")
		testing.expect(t, strings.contains(upd, "calc_total :: proc(base: f32, mult: f32) -> f32"), "Extracted proc must have inferred param AND return types!")
	}

	// 5. Organize Imports sorts `base:` -> `core:` -> `haati:`!
	org_act, org_ok := intel.plan_organize_imports(&doc, nil, context.temp_allocator)
	testing.expect(t, org_ok, "plan_organize_imports must detect unsorted imports")
	if org_ok {
		upd := intel.apply_text_edits(src, org_act.edits, context.temp_allocator)
		ib := strings.index(upd, `"base:runtime"`)
		ic := strings.index(upd, `"core:fmt"`)
		ih := strings.index(upd, `"haati:engine/hot_api"`)
		testing.expect(t, ib >= 0 && ic > ib && ih > ic, "Imports must be grouped base -> core -> haati")
	}
}

@(test)
test_m5_zero_json_binary_snippets_and_dirty_tabs_persistence :: proc(t: ^testing.T) {
	eng_root := engine.engine_root(context.temp_allocator)
	if eng_root == "" do eng_root = engine.resolve_repo_root(context.temp_allocator)
	tmp_dir, _ := filepath.join({eng_root, "builds", fmt.tprintf("_m5_bin_%d", os.get_pid())}, context.temp_allocator)
	_ = os.make_directory_all(tmp_dir)
	defer _ = os.remove_all(tmp_dir)

	// 1. Binary `HTSNP001` custom snippet save/load round-trip (zero JSON!)
	snip_path, _ := filepath.join({tmp_dir, "custom.htsnp"}, context.temp_allocator)
	testing.expect(t, cs.user_snippets_upsert("M5 Test Snip", "m5snip", "hot.bind_input(self, \"Jump\", \"on_jump\")", true, snip_path), "user_snippets_upsert must persist binary HTSNP001")
	raw_snip, serr := os.read_entire_file(snip_path, context.temp_allocator)
	testing.expect(t, serr == nil && len(raw_snip) > 8 && string(raw_snip[:8]) == "HTSNP001", "Snippet file must use binary HTSNP001 header (zero JSON)")

	cs.user_snippets_shutdown()
	testing.expect(t, cs.user_snippets_load_from_path(snip_path), "user_snippets_load_from_path must decode binary HTSNP001")
	snips := cs.user_snippets_snapshot(context.temp_allocator)
	found_custom := false
	found_modern_bind := false
	for sn in snips {
		if sn.name == "M5 Test Snip" && sn.trigger == "m5snip" do found_custom = true
		if sn.trigger == "bindinp" && strings.contains(sn.body, "hot.bind_input(self,") && !strings.contains(sn.body, "(api,") {
			found_modern_bind = true
		}
	}
	testing.expect(t, found_custom, "Custom binary snippet must survive reload")
	testing.expect(t, found_modern_bind, "Built-in bindinp snippet must use modern V15 implicit-context signature (no api arg)")
	cs.user_snippets_shutdown()

	// 2. Binary `HTDTB001` dirty tab export/restore round-trip (zero JSON!)
	tab_path, _ := filepath.join({tmp_dir, "wip_script.odin"}, context.temp_allocator)
	_ = os.write_entire_file(tab_path, transmute([]u8)string("package wip\n"))
	wip_src := "package wip\nfoo :: proc() {\n\t// unsaved tab\tkept\n}\n"
	testing.expect(t, cs.open_file_in_studio(tab_path, 1), "open_file_in_studio must open wip_script.odin")
	cs.upsert_open_tab_ram_text(tab_path, wip_src)
	bin_tabs := cs.export_dirty_tabs_bin(context.temp_allocator)
	testing.expect(t, len(bin_tabs) > 8 && string(bin_tabs[:8]) == "HTDTB001", "Dirty tabs must serialize as binary HTDTB001 (zero JSON)")
	cs.shutdown_studio()

	restored := cs.restore_dirty_tabs_bin(bin_tabs)
	testing.expect_value(t, restored, 1)
	got_txt, is_open := cs.get_open_tab_text(tab_path, context.temp_allocator)
	testing.expect(t, is_open && got_txt == wip_src, "Restored dirty tab must match verbatim including literal tabs")
	cs.shutdown_studio()
}
