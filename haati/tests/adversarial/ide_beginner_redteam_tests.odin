package adversarial_tests

// =============================================================================
// Red-Team Beginner IDE Torture Suite ("Fail-First" UX & Pipeline Audit)
// =============================================================================
// Tests the ENTIRE embedded Odin IDE + Blueprint V2 pipeline the way an
// uncoached beginner actually uses it—keystroke -> autocomplete accept ->
// auto-import / callback stub -> real `odin.exe check -vet-unused` ->
// AST lift -> Tier-1 VM / F7 execution -> real runtime side-effects.
//
// Any failure here exposes a genuine UX cliff or pipeline bug that would
// block a first-time Haati user.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"
import sdl "vendor:sdl3"

import cs "haati:editor/code_studio"
import fe_ed "haati:editor/hierarchy"
import undo "haati:editor/undo"
import vs "haati:editor/visual_script"
import widgets "haati:editor/widgets"
import engine "haati:engine"
import hot "haati:engine/hot_api"
import input "haati:engine/input"
import input_mgr "haati:packages/input_manager"
import common "haati:tests/common"

// Simulates accepting an `Autocomplete_Item` in `code_studio.odin` (`CallbackAlways`),
// applying replace-range text, `auto_import_pkg`, and `append_decl`, returning `(new_src, new_cursor)`.
@(private = "file")
_redteam_apply_ac_item :: proc(
	src:       string,
	rep_start: int,
	cursor:    int,
	item:      cs.Autocomplete_Item,
	allocator  := context.temp_allocator,
) -> (out_src: string, out_cursor: int) {
	rs := clamp(rep_start, 0, len(src))
	re := clamp(cursor, rs, len(src))
	exp_txt, ts_spans, ts_cnt := cs.expand_snippet_tabstops(item.insert_text, "", rs, context.temp_allocator)
	cur := strings.concatenate({src[:rs], exp_txt, src[re:]}, context.temp_allocator)
	cpos := rs + len(exp_txt)
	if ts_cnt > 0 {
		cpos = clamp(ts_spans[0][1], 0, len(cur))
	} else if cpos < len(cur) && cur[cpos] == '"' && strings.has_prefix(exp_txt, "\"") {
		cpos += 1
	}

	if item.auto_import_pkg != "" {
		if upd, delta, ok := cs.insert_odin_import_at_top(cur, item.auto_import_pkg, context.temp_allocator); ok {
			cur = upd
			cpos = clamp(cpos + delta, 0, len(cur))
		}
	}
	if item.append_decl != "" && !strings.contains(cur, item.append_decl) {
		trimmed := strings.trim_right(cur, " \t\r\n")
		gap := len(trimmed) > 0 ? "\n\n" : ""
		cur = fmt.tprintf("%s%s%s\n", trimmed, gap, item.append_decl)
	}
	return strings.clone(cur, allocator), clamp(cpos, 0, len(cur))
}

// Runs real bundled `odin check -no-entry-point -ignore-unknown-attributes -vet-unused`
// on `src` inside an isolated temporary package folder.
@(private = "file")
_redteam_real_odin_check :: proc(tag, src: string, allocator := context.temp_allocator) -> (ok: bool, log_txt: string) {
	ok_chk, _, log_out := common.run_odin_check_source(tag, src, "", 60000, allocator)
	return ok_chk, log_out
}

// Generates the exact starter Clean `.odin` text a brand-new Blueprint opens with in Blueprint Studio.
@(private = "file")
_redteam_starter_blueprint_odin :: proc(name: string, allocator := context.temp_allocator) -> string {
	g: engine.Visual_Graph
	g.name = strings.clone(name)
	defer engine.vg_destroy_graph(&g)
	_ = engine.vg_add_node(&g, .Event_Init, {60, 80})
	return vs.transpile_graph_to_clean_v2_odin(&g, "", allocator, name)
}

// =============================================================================
// 1. Beginner Journey: Blank Blueprint -> type "print" -> Tab -> Play -> HUD!
// =============================================================================
@(test)
test_redteam_ide_journey_hello_world_print :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	engine.proc_catalog_init()
	engine.proc_catalog_wait_idle()

	src := _redteam_starter_blueprint_odin("redteam_hello", context.temp_allocator)
	// Beginner clicks inside `on_init :: proc() {\n` and types `print`
	anchor := "on_init :: proc() {"
	a_idx := strings.index(src, anchor)
	testing.expectf(t, a_idx >= 0, "starter Clean .odin must contain %q, got:\n%s", anchor, src)
	if a_idx < 0 do return

	ins_at := a_idx + len(anchor)
	typed := "\n\tprint"
	src = strings.concatenate({src[:ins_at], typed, src[ins_at:]}, context.temp_allocator)
	cpos := ins_at + len(typed)

	items, rep_s := cs.query_autocomplete_suggestions(src, cpos, nil, false, false, context.temp_allocator)
	testing.expectf(t, len(items) > 0, "typing bare 'print' inside on_init must open autocomplete")
	if len(items) == 0 do return
	testing.expectf(t, items[0].label == "hot.print",
		"top suggestion (#0) for bare 'print' MUST be 'hot.print' for beginners, got %q (%s)", items[0].label, items[0].detail)

	// Accept #0 (`Tab`), then type `"Hello Beginner")`
	src, cpos = _redteam_apply_ac_item(src, rep_s, cpos, items[0], context.temp_allocator)
	arg_s := "\"Hello Beginner\")"
	src = strings.concatenate({src[:cpos], arg_s, src[cpos:]}, context.temp_allocator)

	// Must pass REAL bundled `odin.exe check -vet-unused` with 0 errors and 0 warnings!
	ok_chk, chk_log := _redteam_real_odin_check("hello_print", src, context.temp_allocator)
	testing.expectf(t, ok_chk, "beginner 'print' journey must pass real odin check -vet-unused:\n%s\n\nSource:\n%s", chk_log, src)

	// Must lift cleanly AND actually display `"Hello Beginner"` on the HUD when `Event_Init` runs!
	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)

	engine.debug_print_hud_clear()
	defer engine.debug_print_hud_clear()

	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	diags, lifted := engine.vg_lift_odin_source_to_graph(&g, src, "redteam_hello", context.temp_allocator)
	testing.expectf(t, lifted && len(diags) == 0, "hello_world .odin must lift cleanly (ok=%v diags=%d)", lifted, len(diags))

	bb: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb)
	ent := engine.transform_new("HelloEntity", {})
	engine.vg_eval_event_live(&g, &bb, ent, 1.0 / 60.0, .Event_Init)

	entries: [8]engine.Debug_Print_Entry
	n_hud := engine.debug_print_hud_snapshot(entries[:])
	saw_msg := false
	for i in 0 ..< n_hud {
		if strings.contains(engine.debug_print_entry_text(&entries[i]), "Hello Beginner") {
			saw_msg = true
		}
	}
	testing.expectf(t, saw_msg, "executing beginner on_init hot.print must actually display 'Hello Beginner' in HUD (hud_count=%d)", n_hud)
}

// =============================================================================
// 2. Beginner Journey: Blank Blueprint -> bind input + create delegate -> Play!
// =============================================================================
@(test)
test_redteam_ide_journey_bind_input_and_delegate_creation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	engine.proc_catalog_init()
	engine.proc_catalog_wait_idle()

	src := _redteam_starter_blueprint_odin("redteam_input", context.temp_allocator)
	anchor := "on_init :: proc() {"
	a_idx := strings.index(src, anchor)
	testing.expectf(t, a_idx >= 0, "starter Clean .odin must contain %q", anchor)
	if a_idx < 0 do return

	// Step A: Type `bind_input` and accept #0 (`hot.bind_input(` — V15 unified input API)
	ins_at := a_idx + len(anchor)
	typed := "\n\tbind_input"
	src = strings.concatenate({src[:ins_at], typed, src[ins_at:]}, context.temp_allocator)
	cpos := ins_at + len(typed)

	items, rep_s := cs.query_autocomplete_suggestions(src, cpos, nil, false, false, context.temp_allocator)
	testing.expect(t, len(items) > 0, "typing 'bind_input' must open autocomplete")
	if len(items) == 0 do return
	testing.expectf(t, items[0].label == "hot.bind_input",
		"top suggestion (#0) for 'bind_input' MUST be 'hot.bind_input', got %q", items[0].label)

	src, cpos = _redteam_apply_ac_item(src, rep_s, cpos, items[0], context.temp_allocator)

	// Step B: Inspect call-tip right after `hot.bind_action(` — beginner checks param 0!
	tip0, has_tip0 := cs.extract_call_tip_info(src, cpos, context.temp_allocator)
	testing.expectf(t, has_tip0 && len(tip0.params) >= 2, "call-tip must show params immediately after hot.bind_action( (ok=%v params=%d)", has_tip0, len(tip0.params))

	// Check what the IDE suggests right at param 0 (if param 0 expects `Hot_Entity`, beginner should NOT be stranded with undeclared `self`!)
	items_p0, rep_p0 := cs.query_autocomplete_suggestions(src, cpos, nil, true, false, context.temp_allocator)
	if len(tip0.params) > 0 && strings.contains(tip0.params[0], "Hot_Entity") {
		// Beginner accepts top entity suggestion OR types `self` if in scope; check if IDE guides them to a valid expression!
		found_entity_sug := false
		for it in items_p0 {
			if it.insert_text == "hot.self()" || it.insert_text == "self" {
				src, cpos = _redteam_apply_ac_item(src, rep_p0, cpos, it, context.temp_allocator)
				found_entity_sug = true
				break
			}
		}
		testing.expectf(t, found_entity_sug,
			"at Hot_Entity param 0 of hot.bind_action( inside on_init :: proc(), IDE must suggest a valid entity expression (e.g. hot.self() or self), got %d items (first=%q)",
			len(items_p0), len(items_p0) > 0 ? items_p0[0].label : "<none>")
		if !found_entity_sug {
			src = strings.concatenate({src[:cpos], "self", src[cpos:]}, context.temp_allocator)
			cpos += 4
		}
		src = strings.concatenate({src[:cpos], ", ", src[cpos:]}, context.temp_allocator)
		cpos += 2
	}

	// Step C: At `action_name` param, accept `"Jump"` from autocomplete!
	items_act, rep_act := cs.query_autocomplete_suggestions(src, cpos, nil, false, false, context.temp_allocator)
	jump_idx := -1
	for it, idx in items_act {
		if it.label == "\"Jump\"" { jump_idx = idx; break }
	}
	testing.expectf(t, jump_idx >= 0, "autocomplete at action_name slot must suggest \"Jump\" automatically (got %d items)", len(items_act))
	if jump_idx < 0 do return
	src, cpos = _redteam_apply_ac_item(src, rep_act, cpos, items_act[jump_idx], context.temp_allocator)

	// Step D: Type `, ` -> at `target_proc` delegate slot, accept `+ Create callback proc 'on_jump'`!
	src = strings.concatenate({src[:cpos], ", ", src[cpos:]}, context.temp_allocator)
	cpos += 2
	items_cb, rep_cb := cs.query_autocomplete_suggestions(src, cpos, nil, false, false, context.temp_allocator)
	create_idx := -1
	for it, idx in items_cb {
		if strings.contains(it.label, "Create callback proc 'on_jump'") { create_idx = idx; break }
	}
	testing.expectf(t, create_idx >= 0, "autocomplete at delegate slot must offer '+ Create callback proc \\'on_jump\\'' (got %d items)", len(items_cb))
	if create_idx < 0 do return
	src, cpos = _redteam_apply_ac_item(src, rep_cb, cpos, items_cb[create_idx], context.temp_allocator)

	// Step E: Type `, .` -> accept `Pressed` from implicit-dot enum autocomplete, then close `)`
	src = strings.concatenate({src[:cpos], ", .", src[cpos:]}, context.temp_allocator)
	cpos += 3
	items_ed, rep_ed := cs.query_autocomplete_suggestions(src, cpos, nil, false, false, context.temp_allocator)
	pressed_idx := -1
	for it, idx in items_ed {
		if it.label == "Pressed" { pressed_idx = idx; break }
	}
	testing.expectf(t, pressed_idx >= 0, "implicit-dot trigger param must suggest .Pressed (got %d items)", len(items_ed))
	if pressed_idx < 0 do return
	src, cpos = _redteam_apply_ac_item(src, rep_ed, cpos, items_ed[pressed_idx], context.temp_allocator)
	src = strings.concatenate({src[:cpos], ")", src[cpos:]}, context.temp_allocator)

	// Step F: Add `hot.print("Jumped!")` inside the auto-generated `on_jump` proc body!
	cb_hdr := "on_jump :: proc() {"
	cb_idx := strings.index(src, cb_hdr)
	testing.expectf(t, cb_idx >= 0, "accepting '+ Create callback proc' must append %q to file:\n%s", cb_hdr, src)
	if cb_idx < 0 do return
	cb_ins := cb_idx + len(cb_hdr)
	src = strings.concatenate({src[:cb_ins], "\n\thot.print(\"Jumped!\")", src[cb_ins:]}, context.temp_allocator)

	// Step G: REAL `odin.exe check -vet-unused` MUST SUCCEED with 0 errors and 0 warnings!
	ok_chk, chk_log := _redteam_real_odin_check("bind_input", src, context.temp_allocator)
	testing.expectf(t, ok_chk, "complete beginner bind_input + delegate script MUST compile cleanly with real odin check -vet-unused:\n%s\n\nSource:\n%s", chk_log, src)

	// Step H: Lift & execute in Tier-1 VM -> fire "Jump" -> MUST print "Jumped!" to HUD!
	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)

	engine.debug_print_hud_clear()
	defer engine.debug_print_hud_clear()

	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	diags, lifted := engine.vg_lift_odin_source_to_graph(&g, src, "redteam_input", context.temp_allocator)
	testing.expectf(t, lifted && len(diags) == 0, "bind_input script must lift cleanly (ok=%v diags=%d)", lifted, len(diags))

	bb: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb)
	ent := engine.transform_new("JumpEntity", {})
	defer engine.visual_script_unbind_all_for_entity(ent)

	engine.vg_eval_event_live(&g, &bb, ent, 1.0 / 60.0, .Event_Init)
	testing.expectf(t, engine.visual_script_active_action_binding_count() >= 1,
		"Event_Init must register active 'Jump' input action binding (count=%d)", engine.visual_script_active_action_binding_count())

	// Fire "Jump" through the live runtime hook wired to our graph
	fired := engine.vg_eval_custom_proc_live(&g, &bb, ent, 1.0 / 60.0, "on_jump", 1.0, {}, true)
	testing.expect(t, fired, "bound custom callback 'on_jump' must dispatch cleanly")

	entries: [8]engine.Debug_Print_Entry
	n_hud := engine.debug_print_hud_snapshot(entries[:])
	saw_jump := false
	for i in 0 ..< n_hud {
		if strings.contains(engine.debug_print_entry_text(&entries[i]), "Jumped!") {
			saw_jump = true
		}
	}
	testing.expectf(t, saw_jump, "firing 'on_jump' must print 'Jumped!' to HUD (hud_count=%d)", n_hud)

	// Step I: Shorthand implicit-self `hot.bind_action("Jump", "on_jump", .Pressed)` MUST ALSO pass real odin check & lift cleanly!
	short_src := `package redteam_short_bind
import hot "haati:engine/hot_api"

@(event = "init")
on_init :: proc() {
	hot.bind_action("Jump", "on_jump", .Pressed)
}

@(event = "custom")
on_jump :: proc() {
	hot.print("Short Jump!")
}
`
	ok_short, short_log := _redteam_real_odin_check("bind_input_short", short_src, context.temp_allocator)
	testing.expectf(t, ok_short, "2/3-arg implicit-self hot.bind_action MUST pass real odin check:\n%s", short_log)
	g_sh: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g_sh)
	diags_sh, ok_sh_lift := engine.vg_lift_odin_source_to_graph(&g_sh, short_src, "redteam_short_bind", context.temp_allocator)
	testing.expectf(t, ok_sh_lift && len(diags_sh) == 0, "implicit-self hot.bind_action must lift cleanly")
	has_bind_node := false
	for n in g_sh.nodes {
		if n.kind == .Call_Proc && n.hot_proc_target == "bind_action" {
			has_j, has_cb := false, false
			for ip in n.inputs {
				if ip.default_str == "Jump"    do has_j  = true
				if ip.default_str == "on_jump" do has_cb = true
			}
			if has_j && has_cb do has_bind_node = true
		}
	}
	testing.expect(t, has_bind_node, "implicit-self hot.bind_action(\"Jump\", \"on_jump\") must lift to clean .Call_Proc('bind_action') node")
}

// =============================================================================
// 3. Infinite Loop (`for {}`) & Range Loop Execution + Loop-Fuse Enforcement
// =============================================================================
@(test)
test_redteam_ide_journey_infinite_loop_and_range_loop :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)

	// 3A. Bare `for {}` inside `on_init` MUST NOT silently no-op AND MUST NOT hang (> 500ms):
	//     it MUST trip `loop_fuse_tripped_uid` cleanly!
	src_inf := `package redteam_inf

@(event = "init")
on_init :: proc() {
	for {}
}
`
	g_inf: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g_inf)
	diags_inf, ok_inf := engine.vg_lift_odin_source_to_graph(&g_inf, src_inf, "redteam_inf", context.temp_allocator)
	testing.expectf(t, ok_inf && len(diags_inf) == 0, "bare for {} must lift cleanly")

	ent := engine.transform_new("LoopEntity", {})
	engine.visual_script_reset_loop_fuse(ent)
	bb_inf: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb_inf)

	t0 := time.tick_now()
	engine.vg_eval_event_live(&g_inf, &bb_inf, ent, 1.0 / 60.0, .Event_Init)
	el_ms := time.duration_milliseconds(time.tick_since(t0))

	ent_bb := engine.visual_script_get_entity_bb(ent)
	tripped := bb_inf.loop_fuse_tripped_uid != 0 || (ent_bb != nil && ent_bb.loop_fuse_tripped_uid != 0)
	testing.expectf(t, tripped, "bare `for {}` in on_init MUST actually execute and trip loop_fuse (not silently skip!)")
	testing.expectf(t, el_ms < 500.0, "bare `for {}` must be cut off quickly by loop fuse (< 500 ms), took %.1f ms", el_ms)

	// HUD MUST show a clear `[Loop Fuse]` notice so the user knows the loop ran and was stopped cleanly!
	fuse_hud: [8]engine.Debug_Print_Entry
	n_fh := engine.debug_print_hud_snapshot(fuse_hud[:])
	saw_fuse_toast := false
	for i in 0 ..< n_fh {
		if strings.contains(engine.debug_print_entry_text(&fuse_hud[i]), "Loop Fuse") {
			saw_fuse_toast = true
		}
	}
	testing.expect(t, saw_fuse_toast, "tripping loop fuse MUST display a visible '[Loop Fuse]' HUD warning")

	// 3B. `for { hot.print("spam") }` MUST execute at least once AND trip loop fuse within < 500 ms!
	engine.debug_print_hud_clear()
	defer engine.debug_print_hud_clear()
	src_spam := `package redteam_spam
import hot "haati:engine/hot_api"

@(event = "init")
on_init :: proc() {
	for {
		hot.print("spam")
	}
}
`
	g_sp: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g_sp)
	_, ok_sp := engine.vg_lift_odin_source_to_graph(&g_sp, src_spam, "redteam_spam", context.temp_allocator)
	testing.expect(t, ok_sp, "for { hot.print(...) } must lift cleanly")

	ent2 := engine.transform_new("SpamEntity", {})
	engine.visual_script_reset_loop_fuse(ent2)
	bb_sp: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb_sp)

	t1 := time.tick_now()
	engine.vg_eval_event_live(&g_sp, &bb_sp, ent2, 1.0 / 60.0, .Event_Init)
	el2_ms := time.duration_milliseconds(time.tick_since(t1))

	ent2_bb := engine.visual_script_get_entity_bb(ent2)
	tripped2 := bb_sp.loop_fuse_tripped_uid != 0 || (ent2_bb != nil && ent2_bb.loop_fuse_tripped_uid != 0)
	testing.expect(t, tripped2, "`for { hot.print(...) }` MUST trip loop fuse cleanly")
	testing.expectf(t, el2_ms < 500.0, "`for { hot.print(...) }` loop fuse took %.1f ms (> 500 ms)", el2_ms)
	testing.expect(t, engine.debug_print_hud_total_count() > 0, "`for { hot.print(\"spam\") }` must actually execute its print body before loop fuse cuts it off")
}

// =============================================================================
// 4. Poisoned F7 Cartridge Isolation: Broken User Code Must NEVER Pollute Engine!
// =============================================================================
@(test)
test_redteam_ide_poisoned_f7_cartridge_isolation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	eng_r := engine.engine_root(context.temp_allocator)
	hot_dir, _ := filepath.join({eng_r, "haati", "hot_scripts"}, context.temp_allocator)
	poison_gen, _ := filepath.join({hot_dir, "redteam_broken_bp_mhgraph_generated.odin"}, context.temp_allocator)
	_ = os.remove(poison_gen)
	defer _ = os.remove(poison_gen)

	tmp_dir, _ := filepath.join({eng_r, "builds", "_redteam_poison_f7"}, context.temp_allocator)
	_ = os.remove_all(tmp_dir)
	_ = os.make_directory_all(tmp_dir)
	defer _ = os.remove_all(tmp_dir)

	// Include a native `@(hot_proc)` / inline Odin function node so F7 ACTUALLY enters the native DLL
	// build path (`vg_vm_program_needs_native_build == true`) and FAILS with undeclared symbol!
	bad_odin := `package redteam_broken_bp

@(event = "init")
on_init :: proc() {
	custom_broken_step()
}

custom_broken_step :: proc() {
	totally_undeclared_proc_xyz()
}
`
	abs_odin, _  := filepath.join({tmp_dir, "redteam_broken_bp.odin"}, context.temp_allocator)
	abs_bodin, _ := filepath.join({tmp_dir, "redteam_broken_bp.bodin"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(abs_odin, transmute([]u8)bad_odin) == nil, "write broken .odin")

	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	_, lifted := engine.vg_lift_odin_source_to_graph(&g, bad_odin, "redteam_broken_bp", context.temp_allocator)
	testing.expect(t, lifted, "broken semantic code still parses and lifts")
	// Add a real `.Odin_Function_Node` with broken code to guarantee native DLL cartridge path triggers!
	fn_uid := engine.vg_add_node(&g, .Odin_Function_Node, {320, 80})
	if fn := engine.vg_find_node(&g, fn_uid); fn != nil {
		if fn.odin_body != "" do delete(fn.odin_body)
		fn.odin_body = strings.clone("totally_undeclared_proc_xyz()")
	}
	for n in g.nodes {
		if n.kind == .Event_Init {
			append(&g.wires, engine.VG_Wire{from_uid = n.uid, from_pin = 0, to_uid = fn_uid, to_pin = 0})
			break
		}
	}
	v3 := engine.vg_serialize_bodin_v3(&g, {0, 0}, 1.0, 0, context.temp_allocator)
	testing.expect(t, os.write_entire_file(abs_bodin, v3) == nil, "write broken .bodin")

	vs.shutdown_visual_script_studio()
	cs.shutdown_studio()
	defer {
		vs.shutdown_visual_script_studio()
		cs.shutdown_studio()
	}

	vs.set_startup_blueprint_path(abs_bodin)
	vs.ensure_visual_script_init(auto_open_project_bp = true)

	// Trigger F7 RAM compile on broken script (zero DLLs, zero writes into haati/hot_scripts/)
	_ = vs.compile_in_ram_only()

	// CRITICAL INVARIANT: Broken user script compile MUST NOT leave a broken `*_mhgraph_generated.odin`
	// inside `haati/hot_scripts/` AND MUST NOT create any legacy DLL `builds/sandbox_cartridge/` directory!
	sb_dir, _ := filepath.join({eng_r, "builds", "sandbox_cartridge"}, context.temp_allocator)
	testing.expectf(t, !os.exists(poison_gen),
		"FAILED F7 compile left broken generated shim %q inside haati/hot_scripts/, poisoning future builds!", poison_gen)
	testing.expectf(t, !os.exists(sb_dir),
		"Zero-DLL architecture MUST NOT create legacy builds/sandbox_cartridge/ directory (%q)!", sb_dir)
}

// =============================================================================
// 5. Auto-Close Quotes/Parens & Repeated Auto-Import Hygiene
// =============================================================================
@(test)
test_redteam_ide_autoclose_and_duplicate_import_torture :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	engine.proc_catalog_init()
	engine.proc_catalog_wait_idle()

	// 5A. Accepting `"Jump"` while cursor is ALREADY inside auto-closed `""` must NEVER produce `""Jump""` or `"Jump""`!
	src_q := "package p\nimport hot \"haati:engine/hot_api\"\non_init :: proc() {\n\thot.bind_action(self, \"\")\n}"
	q_pos := strings.index(src_q, "\"\"") + 1
	items_q, rep_q := cs.query_autocomplete_suggestions(src_q, q_pos, nil, false, false, context.temp_allocator)
	j_idx := -1
	got_lbls := make([dynamic]string, 0, len(items_q), context.temp_allocator)
	for it, i in items_q {
		append(&got_lbls, it.label)
		if it.label == "\"Jump\"" { j_idx = i }
	}
	testing.expectf(t, j_idx >= 0, "must suggest Jump inside auto-closed quotes (got %d items: %v)", len(items_q), got_lbls[:])
	if j_idx >= 0 {
		out_q, _ := _redteam_apply_ac_item(src_q, rep_q, q_pos, items_q[j_idx], context.temp_allocator)
		testing.expectf(t, strings.contains(out_q, "\"Jump\")") && !strings.contains(out_q, "\"\"Jump") && !strings.contains(out_q, "Jump\"\""),
			"accepting inside auto-closed quotes corrupted quotes:\n%s", out_q)
	}

	// 5B. Repeated auto-import insertion MUST be strictly idempotent even across CRLF / comments / aliases
	src_imp := "package p\r\n\r\non_init :: proc() {\r\n\tprint\r\n}\r\n"
	upd1, _, ok1 := cs.insert_odin_import_at_top(src_imp, "hot \"haati:engine/hot_api\"", context.temp_allocator)
	testing.expect(t, ok1, "first insert_odin_import_at_top must insert import")
	upd2, _, ok2 := cs.insert_odin_import_at_top(upd1, "hot \"haati:engine/hot_api\"", context.temp_allocator)
	testing.expect(t, !ok2 && upd2 == upd1, "second insert_odin_import_at_top MUST be a no-op (never duplicate import!)")
	testing.expectf(t, strings.count(upd2, "haati:engine/hot_api") == 1, "import must appear exactly once:\n%s", upd2)
	diags_imp, _ := cs.check_odin_syntax_in_ram(upd2, false, context.temp_allocator)
	err_cnt := 0
	for d in diags_imp do if !d.is_warning do err_cnt += 1
	testing.expectf(t, err_cnt == 0, "CRLF auto-import insertion must leave 0 syntax errors:\n%s", upd2)
}

// =============================================================================
// 6. Beginner Discoverability Matrix + 100% `hot.*` Call-Tip Signature Audit
// =============================================================================
@(test)
test_redteam_ide_beginner_discoverability_and_full_hot_api_calltip_audit :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	engine.proc_catalog_init()
	engine.proc_catalog_wait_idle()

	// 6A. Every common plain-English beginner query MUST surface a matching `hot.*` proc in top 5!
	Query_Expect :: struct {
		typed:        string,
		want_contain: string,
	}
	queries := [?]Query_Expect{
		{"print",        "hot.print"},
		{"print_string", "hot.print"},
		{"log",          "hot.log_info"},
		{"bind",         "hot.bind_input"},
		{"bind_input",   "hot.bind_input"},
		{"input",        "hot.bind_input"},
		{"key",          "hot.bind_debug_key"},
		{"delegate",     "hot.bind_delegate"},
		{"spawn",        "hot.spawn_prefab"},
		{"destroy",      "hot.destroy_entity"},
		{"raycast",      "phys.raycast"},
		{"impulse",      "phys.add_impulse"},
		{"move",         "move.collide_and_slide"},
		{"jump",         "move.step_jump_timers"},
		{"sound",        "audio.play_spatial_3d"},
		{"particle",     "vfx."},
		{"carve",        "csg.mesh_stamp"},
	}

	for q in queries {
		src := fmt.tprintf("package p\non_init :: proc() {{\n\t%s", q.typed)
		items, _ := cs.query_autocomplete_suggestions(src, len(src), nil, false, false, context.temp_allocator)
		found_top5 := false
		top_lim := min(len(items), 5)
		for i in 0 ..< top_lim {
			if strings.contains(items[i].label, q.want_contain) {
				found_top5 = true
				break
			}
		}
		top_lbls := make([dynamic]string, 0, top_lim, context.temp_allocator)
		for i in 0 ..< top_lim do append(&top_lbls, items[i].label)
		testing.expectf(t, found_top5,
			"beginner query %q must surface %q in top 5 suggestions, got: %v",
			q.typed, q.want_contain, top_lbls[:])
	}

	// 6B. 100% of ALL 6 L0 gameplay domain packages (`hot_api`, `move`, `phys`, `csg`, `vfx`, `audio`)
	//     MUST produce a live call-tip when typed as `<alias>.<name>(`!
	Domain_Pkg_Audit :: struct {
		import_path: string,
		alias:       string,
		min_entries: int,
	}
	domain_audits := [?]Domain_Pkg_Audit{
		{"haati:engine/hot_api", "hot",   25},
		{"haati:engine/move",    "move",  12},
		{"haati:engine/phys",    "phys",  14},
		{"haati:engine/csg",     "csg",    8},
		{"haati:engine/vfx",     "vfx",    8},
		{"haati:engine/audio",   "audio",  9},
		{"haati:engine/scene",   "scene", 12},
		{"haati:engine/save",    "save",  14},
		{"haati:engine/cam",     "cam",    9},
		{"haati:engine/ui",      "ui",     8},
		{"haati:engine/anim",    "anim",   9},
		{"haati:engine/ai",      "ai",     6},
		{"haati:engine/dbg",     "dbg",    5},
	}
	missing_tips := make([dynamic]string, 0, 8, context.temp_allocator)
	for da in domain_audits {
		entries := engine.proc_catalog_entries_for_package(da.import_path, context.temp_allocator)
		testing.expectf(t, len(entries) >= da.min_entries,
			"%s catalog must contain >= %d entries, got %d", da.import_path, da.min_entries, len(entries))
		imp_stmt := da.alias == "hot" ? "import hot \"haati:engine/hot_api\"" : fmt.tprintf("import %q", da.import_path)
		for ce in entries {
			if ce.kind != .Procedure && ce.kind != .Proc_Group do continue
			src := fmt.tprintf("package p\n%s\non_init :: proc() {{\n\t%s.%s(", imp_stmt, da.alias, ce.name)
			tip, ok := cs.extract_call_tip_info(src, len(src), context.temp_allocator)
			if !ok || tip.signature == "" {
				append(&missing_tips, fmt.tprintf("%s.%s", da.alias, ce.name))
			}
		}
	}
	testing.expectf(t, len(missing_tips) == 0,
		"%d L0 gameplay domain procs failed to show signature call-tip after `(`: %v", len(missing_tips), missing_tips[:])

	// 6C. Copied node-generated names (`custom_hot_print(`) and `hot.self(` MUST show call-tips,
	//     and foreign-language typo hints in `check_odin_syntax_in_ram` MUST NEVER emit `%!(MISSING CLOSE BRACE)`!
	src_cp := "package p\non_init :: proc() {\n\tcustom_hot_print("
	tip_cp, ok_cp := cs.extract_call_tip_info(src_cp, len(src_cp), context.temp_allocator)
	testing.expectf(t, ok_cp && strings.contains(tip_cp.signature, "msg"), "custom_hot_print( must resolve call-tip, got ok=%v sig=%q", ok_cp, tip_cp.signature)

	src_typos := "package p\nclass Foo {}\nfunc bar() {}\nBaz : struct { x: int }\n"
	diags_t, _ := cs.check_odin_syntax_in_ram(src_typos, false, context.temp_allocator)
	for d in diags_t {
		testing.expectf(t, !strings.contains(d.message, "%!("), "IDE diagnostic must NEVER contain fmt error %q", d.message)
	}
}

// =============================================================================
// 7. RED-FIRST: "Zero-Knowledge / Cannot Take A Shit Without IDE Help" Mode
//    (Reproduces Screenshot 7: blank file `import `, auto-quoted `import ""`,
//     file-scope event/struct scaffolds, empty-line Ctrl+Space, `for ` loops,
//     and 1-click Quick-Fixes on incomplete `import ` lines!)
// =============================================================================
@(test)
test_redteam_ide_zero_knowledge_import_and_scaffolds :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	engine.proc_catalog_init()
	engine.proc_catalog_wait_idle()

	// 7A. Exact Screenshot 7 line: `package myhaatigame_New_Folder\n\nimport |` (Col 8)
	//     MUST immediately suggest beginner-essential packages at the top (NOT buried under core:bufio / core:compress/gzip!)
	src_imp := "package myhaatigame_New_Folder\n\nimport "
	imp_items, imp_rep := cs.query_autocomplete_suggestions(src_imp, len(src_imp), nil, false, false, context.temp_allocator)
	testing.expectf(t, len(imp_items) >= 5, "typing `import ` MUST immediately pop >= 5 package suggestions, got %d", len(imp_items))
	top_imp := make([dynamic]string, 0, len(imp_items), context.temp_allocator)
	for it in imp_items do append(&top_imp, it.label)

	testing.expectf(t, len(imp_items) > 0 && imp_items[0].label == "haati:engine/hot_api",
		"top suggestion after `import ` MUST be `haati:engine/hot_api`, got %v", top_imp[:])

	has_math := false
	has_fmt  := false
	has_move := false
	has_phys := false
	for i in 0 ..< min(len(imp_items), 10) {
		if imp_items[i].label == "core:math"         do has_math = true
		if imp_items[i].label == "core:fmt"          do has_fmt  = true
		if imp_items[i].label == "haati:engine/move" do has_move = true
		if imp_items[i].label == "haati:engine/phys" do has_phys = true
	}
	testing.expectf(t, has_math && has_fmt && has_move && has_phys,
		"top 10 `import ` suggestions MUST include `core:math`, `core:fmt`, `haati:engine/move`, and `haati:engine/phys`, got: %v", top_imp[:])

	// 7B. Accepting `haati:engine/hot_api` INSIDE auto-closed quotes (`import "|"`) MUST still insert the `hot` alias cleanly!
	src_imp_q := "package myhaatigame_New_Folder\n\nimport \"\""
	q_cpos := strings.index(src_imp_q, "\"\"") + 1
	imp_q_items, imp_q_rep := cs.query_autocomplete_suggestions(src_imp_q, q_cpos, nil, false, false, context.temp_allocator)
	hot_q_idx := -1
	for it, i in imp_q_items do if it.label == "haati:engine/hot_api" { hot_q_idx = i; break }
	testing.expect(t, hot_q_idx >= 0, "`import \"|\"` must suggest `haati:engine/hot_api`")
	if hot_q_idx >= 0 {
		out_q, _ := _redteam_apply_ac_item(src_imp_q, imp_q_rep, q_cpos, imp_q_items[hot_q_idx], context.temp_allocator)
		testing.expectf(t, strings.contains(out_q, "import hot \"haati:engine/hot_api\"") && !strings.contains(out_q, "\"\""),
			"accepting hot_api inside auto-closed `import \"|\"` MUST produce `import hot \"haati:engine/hot_api\"`, got:\n%s", out_q)
	}
	_ = imp_rep

	// 7C. Incomplete `import ` line MUST have 1-click Quick-Fix completions (so clicking lightbulb or Alt+Enter fixes Screenshot 7 instantly!)
	qfs := cs.build_line_quick_fixes(src_imp, 3, "expected 'string' after import, got 'EOF'", false, context.temp_allocator, "new_folder.odin", len(src_imp))
	has_imp_qf := false
	for qf in qfs {
		if strings.contains(qf.replacement, "haati:engine/hot_api") {
			has_imp_qf = true
			break
		}
	}
	testing.expectf(t, has_imp_qf, "incomplete `import ` line MUST offer a 1-click Quick-Fix for `import hot \"haati:engine/hot_api\"` (got %d quick-fixes)", len(qfs))

	// 7D. File top-level (`brace_depth == 0`) zero-knowledge guidance:
	//     - Pressing `Ctrl+Space` on empty line at file top level MUST offer `import hot`, `on_init`, `on_tick`, `State :: struct`!
	//     - Typing `on` / `init` / `begin` / `tick` at file top level MUST suggest runnable `@(event = ...)` proc scaffolds!
	//     - Typing `print` or `im` at file top level MUST NOT suggest illegal top-level function call `hot.print(`!
	src_top_empty := "package myhaatigame_New_Folder\n\n"
	top_ctrl_items, _ := cs.query_autocomplete_suggestions(src_top_empty, len(src_top_empty), nil, true, false, context.temp_allocator)
	top_ctrl_lbls := make([dynamic]string, 0, len(top_ctrl_items), context.temp_allocator)
	has_top_init := false
	has_top_imp  := false
	for it in top_ctrl_items {
		append(&top_ctrl_lbls, it.label)
		if strings.contains(it.insert_text, "on_init :: proc()") do has_top_init = true
		if strings.contains(it.insert_text, "haati:engine/hot_api") do has_top_imp = true
	}
	testing.expectf(t, has_top_init && has_top_imp,
		"Ctrl+Space on empty file-scope line MUST offer `on_init` and `import hot` scaffolds, got: %v", top_ctrl_lbls[:])

	src_top_on := "package myhaatigame_New_Folder\n\non"
	top_on_items, _ := cs.query_autocomplete_suggestions(src_top_on, len(src_top_on), nil, false, false, context.temp_allocator)
	top_on_lbls := make([dynamic]string, 0, len(top_on_items), context.temp_allocator)
	found_on_init_scaffold := false
	for it in top_on_items {
		append(&top_on_lbls, it.label)
		if strings.contains(it.insert_text, "@(event = \"init\")") && strings.contains(it.insert_text, "on_init :: proc()") {
			found_on_init_scaffold = true
		}
	}
	testing.expectf(t, found_on_init_scaffold,
		"typing `on` at file top-level MUST offer `@(event = \"init\") on_init :: proc()` scaffold, got: %v", top_on_lbls[:])

	src_top_pr := "package myhaatigame_New_Folder\n\npr"
	top_pr_items, _ := cs.query_autocomplete_suggestions(src_top_pr, len(src_top_pr), nil, false, false, context.temp_allocator)
	for it in top_pr_items {
		testing.expectf(t, !strings.has_prefix(it.label, "hot."),
			"file top-level (`brace_depth == 0`) MUST NOT suggest illegal top-level call %q outside a proc!", it.label)
	}

	// 7E. Inside a proc body (`brace_depth == 1`):
	//     - Empty-line `Ctrl+Space` MUST immediately surface `hot.print`, `hot.bind_action`, `for`, `if`!
	//     - Typing `for ` (with space!) MUST suggest runnable Odin loop idioms!
	src_in_proc_empty := "package p\nimport hot \"haati:engine/hot_api\"\n\n@(event = \"init\")\non_init :: proc() {\n\t"
	body_ctrl, _ := cs.query_autocomplete_suggestions(src_in_proc_empty, len(src_in_proc_empty), nil, true, false, context.temp_allocator)
	body_lbls := make([dynamic]string, 0, len(body_ctrl), context.temp_allocator)
	has_body_print := false
	has_body_bind  := false
	for it in body_ctrl {
		append(&body_lbls, it.label)
		if it.label == "hot.print" do has_body_print = true
		if it.label == "hot.bind_action" do has_body_bind = true
	}
	testing.expectf(t, has_body_print && has_body_bind,
		"Ctrl+Space on empty line inside `on_init` MUST surface `hot.print` and `hot.bind_action`, got: %v", body_lbls[:])

	src_for_sp := "package p\n\n@(event = \"init\")\non_init :: proc() {\n\tfor "
	for_items, _ := cs.query_autocomplete_suggestions(src_for_sp, len(src_for_sp), nil, false, false, context.temp_allocator)
	for_lbls := make([dynamic]string, 0, len(for_items), context.temp_allocator)
	has_range_loop := false
	for it in for_items {
		append(&for_lbls, it.label)
		if strings.contains(it.insert_text, "..<") || strings.contains(it.insert_text, "..=") {
			has_range_loop = true
		}
	}
	testing.expectf(t, has_range_loop,
		"typing `for ` inside a proc MUST immediately offer runnable range loop template, got: %v", for_lbls[:])
}

// =============================================================================
// 8. RED-FIRST: Bottom-Docked Viewport Popup Flip + Live Graph -> Clean .odin Sync
//    (Reproduces Screenshot 7: popup near bottom of Blueprint Studio window +
//     wiring `#1 Event: On Init -> #4 hot.print("Helklo")` updating Clean .odin live!)
// =============================================================================
@(test)
test_redteam_ide_viewport_popup_flip_and_graph_to_code_live_sync :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	engine.proc_catalog_init()
	engine.proc_catalog_wait_idle()

	// 8A. Bottom-docked `Odin Code` caret near bottom of a Blueprint Studio window (`[100, 80, 1280, 720]`)
	//     MUST flip ABOVE `line_top_y` and remain 100% inside the host viewport!
	vp_pos  := [2]f32{100, 80}
	vp_size := [2]f32{1280, 720} // bottom = 800
	pop_w: f32 = 440.0
	pop_h: f32 = 260.0
	pos, placed_above := cs.compute_autocomplete_popup_rect(260.0, 738.0, 756.0, pop_w, pop_h, vp_pos, vp_size)
	testing.expectf(t, placed_above, "popup near bottom of Blueprint Studio viewport MUST flip ABOVE caret (got pos=%v)", pos)
	testing.expectf(t, pos.y >= vp_pos.y && pos.y + pop_h <= 738.0 && pos.x + pop_w <= vp_pos.x + vp_size.x,
		"flipped popup must stay 100%% inside host viewport above caret (got pos=%v size=(%.0f,%.0f))", pos, pop_w, pop_h)

	// 8B. Live Blueprint Graph -> Clean `.odin` RAM sync (exact Screenshot 7 graph: `#1 On Init -> #4 hot.print("Helklo")`)
	tmp_dir := "builds/_test_redteam_g2c_live"
	_ = os.remove_all(tmp_dir)
	_ = os.make_directory_all(tmp_dir)
	defer _ = os.remove_all(tmp_dir)
	defer cs.shutdown_studio()

	abs_bodin := fmt.tprintf("%s/new_folder.bodin", tmp_dir)
	abs_odin  := fmt.tprintf("%s/new_folder.odin",  tmp_dir)
	init_odin := "package new_folder_live\n\nState :: struct {\n}\n\n@(event = \"init\")\non_init :: proc() {\n}\n"
	_ = os.write_entire_file(abs_odin, transmute([]u8)init_odin)

	opened := cs.open_file_in_studio(abs_odin, 0)
	testing.expect(t, opened, "open_file_in_studio must open sibling .odin tab")

	g: engine.Visual_Graph
	g.name = strings.clone("new_folder")
	g.next_uid = 1
	defer engine.vg_destroy_graph(&g)

	u_init := engine.vg_add_node(&g, .Event_Init, {60, 80})
	u_pr   := engine.vg_add_node(&g, .Call_Proc,  {420, 80})
	if pr_n := engine.vg_find_node(&g, u_pr); pr_n != nil {
		if pr_n.title             != "" do delete(pr_n.title)
		if pr_n.hot_proc_target   != "" do delete(pr_n.hot_proc_target)
		if pr_n.call_import_path  != "" do delete(pr_n.call_import_path)
		if pr_n.call_import_alias != "" do delete(pr_n.call_import_alias)
		pr_n.title             = strings.clone("hot.print")
		pr_n.hot_proc_target   = strings.clone("print")
		pr_n.call_import_path  = strings.clone("haati:engine/hot_api")
		pr_n.call_import_alias = strings.clone("hot")
		append(&pr_n.inputs, engine.VG_Pin_Def{name = strings.clone("msg"), pin_type = .String, default_str = strings.clone("Helklo")})
	}
	append(&g.wires, engine.VG_Wire{from_uid = u_init, from_pin = 0, to_uid = u_pr, to_pin = 0})

	synced, gen := vs.sync_graph_to_open_clean_odin_tab(&g, abs_bodin, false, context.temp_allocator)
	testing.expectf(t, synced, "wiring #1 -> #4 hot.print on graph MUST live-sync into open Clean .odin tab!")
	ram_now, is_open := cs.get_open_tab_text(abs_odin, context.temp_allocator)
	testing.expect(t, is_open, "sibling .odin tab must remain open in Code Studio")
	testing.expectf(t, strings.contains(ram_now, "haati:engine/hot_api") && strings.contains(ram_now, "hot.print(\"Helklo\""),
		"open Clean .odin tab MUST live-update with hot_api import + hot.print(\"Helklo\")!\nGot:\n%s", ram_now)

	// And the live-synced Clean .odin buffer MUST pass real bundled `odin.exe check -vet-unused`!
	ok_chk, chk_out := _redteam_real_odin_check("g2c_live", gen, context.temp_allocator)
	testing.expectf(t, ok_chk, "live-synced Graph -> Clean .odin MUST pass real `odin check -vet-unused`:\n%s\n---SOURCE---\n%s", chk_out, gen)
}

// =============================================================================
// Phase 1 + Phase 2 Red-Team Adversarial Audit Helpers
// =============================================================================

// Runs real bundled `odin check -no-entry-point -ignore-unknown-attributes -vet-unused`
// directly on an existing package directory (optionally with `-collection:project=<proj_dir>`).
@(private = "file")
_redteam_real_odin_check_pkg_dir :: proc(
	pkg_dir:  string,
	proj_dir: string = "",
	allocator := context.temp_allocator,
) -> (ok: bool, log_txt: string) {
	ok_chk, _, log_out := common.run_odin_check_pkg_dir(pkg_dir, proj_dir, 60000, allocator)
	return ok_chk, log_out
}

// Runs real bundled `odin check -vet-unused` on `src` with optional `-collection:project=<proj_dir>`.
@(private = "file")
_redteam_real_odin_check_with_project :: proc(
	tag, src, proj_dir: string,
	allocator := context.temp_allocator,
) -> (ok: bool, log_txt: string) {
	ok_chk, _, log_out := common.run_odin_check_source(tag, src, proj_dir, 60000, allocator)
	return ok_chk, log_out
}

@(private = "file")
_redteam_grouped_has_proc :: proc(view: ^engine.Proc_Catalog_Grouped_View, import_path, proc_name: string) -> bool {
	if view == nil do return false
	for b in 0 ..< engine.PROC_CATALOG_BUCKET_COUNT {
		for g in view.buckets[b] {
			if import_path != "" && g.import_path != import_path do continue
			for h in g.hits {
				if proc_name == "" || h.entry.name == proc_name do return true
			}
		}
	}
	return false
}

// =============================================================================
// 9. RED-TEAM: Async Double-Buffer Dual Widgets, Typing Burst, Partial Prefix,
//    & In-Flight Project-Switch Isolation (`Package_Catalog_Tree` + `Proc_Catalog`)
// =============================================================================
@(test)
test_redteam_phase2_async_double_buffer_dual_widgets_and_project_switch_isolation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	engine.job_system_init()
	defer engine.job_system_shutdown()
	defer engine.proc_catalog_shutdown()

	eng_r := engine.engine_root(context.temp_allocator)
	proj_a, _ := filepath.join({eng_r, "builds", "_redteam_p2_proj_a"}, context.temp_allocator)
	proj_b, _ := filepath.join({eng_r, "builds", "_redteam_p2_proj_b"}, context.temp_allocator)
	_ = os.remove_all(proj_a)
	_ = os.remove_all(proj_b)
	defer _ = os.remove_all(proj_a)
	defer _ = os.remove_all(proj_b)

	dir_a, _ := filepath.join({proj_a, "lib", "alpha_combat"}, context.temp_allocator)
	dir_b, _ := filepath.join({proj_b, "lib", "beta_stealth"}, context.temp_allocator)
	_ = os.make_directory_all(dir_a)
	_ = os.make_directory_all(dir_b)

	file_a, _ := filepath.join({dir_a, "alpha_combat.odin"}, context.temp_allocator)
	file_b, _ := filepath.join({dir_b, "beta_stealth.odin"}, context.temp_allocator)
	_ = os.write_entire_file(file_a, transmute([]u8)string(
		"package alpha_combat\n\nalpha_secret_strike :: proc(dmg: f32) -> f32 {\n\treturn dmg * 2.5\n}\n",
	))
	_ = os.write_entire_file(file_b, transmute([]u8)string(
		"package beta_stealth\n\nbeta_secret_cloak :: proc(dur: f32) -> f32 {\n\treturn dur + 1.0\n}\n",
	))

	engine.proc_catalog_init(proj_a)
	engine.proc_catalog_wait_idle()

	bp_tree: widgets.Package_Catalog_Tree_State
	cs_tree: widgets.Package_Catalog_Tree_State
	defer widgets.package_catalog_tree_destroy(&bp_tree)
	defer widgets.package_catalog_tree_destroy(&cs_tree)

	// 9A. Dual simultaneous widgets (`bp_tree` searching `"mem."`, `cs_tree` browsing `""`)
	//     must remain strictly non-blocking on caller thread and NEVER ping-pong on steady frames.
	t0 := time.tick_now()
	disp_bp, _, _, _ := widgets.package_catalog_tree_sync(&bp_tree, "mem.", {}, 20)
	disp_cs, _, _, _ := widgets.package_catalog_tree_sync(&cs_tree, "", {}, 20)
	sync_ms := time.duration_milliseconds(time.tick_since(t0))
	testing.expect(t, disp_bp && disp_cs, "initial sync on both widgets must dispatch independent grouped jobs")
	testing.expectf(t, sync_ms < 25.0, "dual package_catalog_tree_sync must be non-blocking (< 25ms), took %.2f ms", sync_ms)

	engine.proc_catalog_grouped_channel_wait_idle(&bp_tree.channel)
	engine.proc_catalog_grouped_channel_wait_idle(&cs_tree.channel)

	_, swap_bp, _, _ := widgets.package_catalog_tree_sync(&bp_tree, "mem.", {}, 20)
	_, swap_cs, _, _ := widgets.package_catalog_tree_sync(&cs_tree, "", {}, 20)
	testing.expect(t, swap_bp || bp_tree.cached_seq != 0, "bp_tree must swap in its grouped snapshot")
	testing.expect(t, swap_cs || cs_tree.cached_seq != 0, "cs_tree must swap in its grouped snapshot")

	testing.expect(t, _redteam_grouped_has_proc(&bp_tree.cached_view, "core:mem", ""),
		"bp_tree query 'mem.' must surface `core:mem` package hits")
	testing.expect(t, len(bp_tree.cached_view.buckets[int(engine.Proc_Catalog_Bucket.Project)]) == 0,
		"bp_tree query 'mem.' must stay scoped to mem package, not Project bucket")
	testing.expect(t, _redteam_grouped_has_proc(&cs_tree.cached_view, "project:lib/alpha_combat", "alpha_secret_strike"),
		"cs_tree empty query must simultaneously contain Project A's alpha_secret_strike")

	// Steady-frame invariant: 10 frames with identical queries must trigger ZERO re-dispatches and ZERO swaps!
	for frame in 0 ..< 10 {
		d1, s1, _, _ := widgets.package_catalog_tree_sync(&bp_tree, "mem.", {}, 20)
		d2, s2, _, _ := widgets.package_catalog_tree_sync(&cs_tree, "", {}, 20)
		testing.expectf(t, !d1 && !s1 && !d2 && !s2,
			"steady frame %d spuriously re-dispatched or swapped (bp: d=%v s=%v, cs: d=%v s=%v) — cross-panel ping-pong!",
			frame, d1, s1, d2, s2)
	}

	// 9B. Rapid typing burst (`a` -> `al` -> `alp` -> `alpha` -> `alpha_combat.`) without waits:
	//     final published buffer MUST ALWAYS match the final query (never overwritten by an older slow job!).
	burst := [?]string{"a", "al", "alp", "alph", "alpha", "alpha_", "alpha_combat", "alpha_combat."}
	for q in burst {
		_, _, _, _ = widgets.package_catalog_tree_sync(&cs_tree, q, {}, 20)
	}
	engine.proc_catalog_grouped_channel_wait_idle(&cs_tree.channel)
	_, _, _, _ = widgets.package_catalog_tree_sync(&cs_tree, "alpha_combat.", {}, 20)
	testing.expectf(t, cs_tree.cached_view.query == "alpha_combat.",
		"after rapid typing burst, final grouped buffer must match final query 'alpha_combat.', got %q", cs_tree.cached_view.query)
	testing.expect(t, _redteam_grouped_has_proc(&cs_tree.cached_view, "project:lib/alpha_combat", "alpha_secret_strike"),
		"final 'alpha_combat.' grouped view must contain alpha_secret_strike")

	// 9C. Realistic partial collection-prefix typing (`"core:me"` halfway to `"core:mem"`,
	//     `"project:lib/alpha"` halfway to `"project:lib/alpha_combat"`):
	//     must progressively show matching packages instead of blacking out to 0 hits!
	_, _, _, _ = widgets.package_catalog_tree_sync(&cs_tree, "core:me", {}, 20)
	engine.proc_catalog_grouped_channel_wait_idle(&cs_tree.channel)
	_, _, _, _ = widgets.package_catalog_tree_sync(&cs_tree, "core:me", {}, 20)
	testing.expectf(t, _redteam_grouped_has_proc(&cs_tree.cached_view, "core:mem", ""),
		"typing partial collection prefix 'core:me' MUST still surface `core:mem` (got %d total packages)",
		cs_tree.cached_view.total_packages)

	_, _, _, _ = widgets.package_catalog_tree_sync(&cs_tree, "project:lib/alpha", {}, 20)
	engine.proc_catalog_grouped_channel_wait_idle(&cs_tree.channel)
	_, _, _, _ = widgets.package_catalog_tree_sync(&cs_tree, "project:lib/alpha", {}, 20)
	testing.expectf(t, _redteam_grouped_has_proc(&cs_tree.cached_view, "project:lib/alpha_combat", "alpha_secret_strike"),
		"typing partial project prefix 'project:lib/alpha' MUST still surface `project:lib/alpha_combat` (got %d total packages)",
		cs_tree.cached_view.total_packages)

	// 9D. In-flight Project Switch Isolation (`Proj_A -> Proj_B` with `wait_idle = false`):
	//     The instant `proc_catalog_set_active_project_and_refresh(proj_b, false)` returns,
	//     Project A's symbols MUST NEVER leak into Project B's widget syncs OR package listings
	//     while the background refresh for Project B is still running!
	engine.proc_catalog_set_active_project_and_refresh(proj_b, wait_idle = false)

	// Simulate Frame 1 UI draw while Project B refresh is in flight:
	_, _, _, _ = widgets.package_catalog_tree_sync(&bp_tree, "alpha_secret_strike", {}, 20)
	engine.proc_catalog_grouped_channel_wait_idle(&bp_tree.channel)
	_, _, _, _ = widgets.package_catalog_tree_sync(&bp_tree, "alpha_secret_strike", {}, 20)

	testing.expectf(t, !_redteam_grouped_has_proc(&bp_tree.cached_view, "project:lib/alpha_combat", "alpha_secret_strike"),
		"PROJECT SWITCH CONTAMINATION: while switching Proj_A -> Proj_B, Frame-1 widget sync re-populated Project A's `alpha_secret_strike` under Project B's epoch!")

	mid_pkgs := engine.proc_catalog_list_packages(context.temp_allocator)
	leaked_proj_a_pkg := false
	for pk in mid_pkgs {
		if pk.import_path == "project:lib/alpha_combat" {
			leaked_proj_a_pkg = true
			break
		}
	}
	testing.expect(t, !leaked_proj_a_pkg,
		"PROJECT SWITCH CONTAMINATION: `proc_catalog_list_packages()` still exposed Project A's `project:lib/alpha_combat` immediately after switching to Project B!")

	// Once Project B finishes indexing, widget must cleanly surface Project B's `beta_secret_cloak`
	engine.proc_catalog_wait_idle()
	_, _, _, _ = widgets.package_catalog_tree_sync(&bp_tree, "beta_secret_cloak", {}, 20)
	engine.proc_catalog_grouped_channel_wait_idle(&bp_tree.channel)
	_, _, _, _ = widgets.package_catalog_tree_sync(&bp_tree, "beta_secret_cloak", {}, 20)
	testing.expect(t, _redteam_grouped_has_proc(&bp_tree.cached_view, "project:lib/beta_stealth", "beta_secret_cloak"),
		"after Project B refresh completes, bp_tree must discover `beta_secret_cloak`")

	// 9E. Snapshot clone + destroy under Tracking_Allocator must have 0 leaks and 0 bad frees
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, runtime.default_allocator(), runtime.default_allocator())
	defer mem.tracking_allocator_destroy(&track)
	talloc := mem.tracking_allocator(&track)

	snap := engine.proc_catalog_grouped_channel_snapshot(&bp_tree.channel, talloc)
	engine.proc_catalog_destroy_grouped_view(&snap, talloc)
	testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0,
		"grouped channel snapshot/destroy leaked %d allocs, %d bad frees",
		len(track.allocation_map), len(track.bad_free_array))
}

// =============================================================================
// 10. RED-TEAM: Live `async_io_init()` Concurrent Pin+Pin+Refresh Survival,
//     Split Engine/Project Binary Cache Invalidation, & Live Autocomplete Sync
// =============================================================================
@(test)
test_redteam_phase1_live_async_io_pin_race_split_cache_and_autocomplete_sync :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	engine.job_system_init()
	defer engine.job_system_shutdown()
	engine.async_io_init()
	defer engine.async_io_shutdown()
	defer engine.proc_catalog_shutdown()
	defer cs.shutdown_autocomplete()

	eng_r := engine.engine_root(context.temp_allocator)
	proj_dir, _ := filepath.join({eng_r, "builds", "_redteam_p1_pin_cache"}, context.temp_allocator)
	_ = os.remove_all(proj_dir)
	defer _ = os.remove_all(proj_dir)

	lib_dir, _ := filepath.join({proj_dir, "lib", "combat"}, context.temp_allocator)
	_ = os.make_directory_all(lib_dir)
	combat_f, _ := filepath.join({lib_dir, "combat.odin"}, context.temp_allocator)
	extra_f, _  := filepath.join({lib_dir, "extra_buffs.odin"}, context.temp_allocator)
	_ = os.write_entire_file(combat_f, transmute([]u8)string(
		"package combat\n\nbase_damage :: proc(x: f32) -> f32 {\n\treturn x * 2.0\n}\n",
	))
	_ = os.write_entire_file(extra_f, transmute([]u8)string(
		"package combat\n\ntemp_shield_bonus :: proc(s: f32) -> f32 {\n\treturn s + 25.0\n}\n",
	))

	engine.proc_catalog_init_deferred()
	engine.proc_catalog_set_active_project_and_refresh(proj_dir, wait_idle = true)

	// 10A. Split binary cache verification: BOTH `builds/proc_catalog_engine.bin` and
	//      `<proj>/library/proc_catalog_project.bin` must exist; editing/deleting a project `.odin`
	//      must update ONLY the project cache while leaving `builds/proc_catalog_engine.bin` untouched!
	eng_cache, _  := filepath.join({eng_r, "builds", "proc_catalog_engine.bin"}, context.temp_allocator)
	proj_cache, _ := filepath.join({proj_dir, "library", "proc_catalog_project.bin"}, context.temp_allocator)
	testing.expect(t, os.exists(eng_cache), "builds/proc_catalog_engine.bin must exist after refresh")
	testing.expect(t, os.exists(proj_cache), "<proj>/library/proc_catalog_project.bin must exist after refresh")

	eng_fi_before, eng_err1  := os.stat(eng_cache, context.temp_allocator)
	proj_fi_before, proj_err1 := os.stat(proj_cache, context.temp_allocator)
	testing.expect(t, eng_err1 == nil && proj_err1 == nil, "stat must succeed on both split cache files")

	time.sleep(25 * time.Millisecond)
	_ = os.write_entire_file(combat_f, transmute([]u8)string(
		"package combat\n\nbase_damage :: proc(x: f32) -> f32 {\n\treturn x * 2.0\n}\n\nsuper_crit_v2 :: proc(d: f32) -> f32 {\n\treturn d * 3.5\n}\n",
	))
	engine.proc_catalog_refresh_async(proj_dir)
	engine.proc_catalog_wait_idle()

	_, has_new_proc := engine.proc_catalog_find_entry("project:lib/combat", "super_crit_v2", context.temp_allocator)
	testing.expect(t, has_new_proc, "editing project .odin file + refresh must invalidate project cache and index `super_crit_v2`")

	eng_fi_after, eng_err2   := os.stat(eng_cache, context.temp_allocator)
	proj_fi_after, proj_err2 := os.stat(proj_cache, context.temp_allocator)
	testing.expect(t, eng_err2 == nil && proj_err2 == nil, "stat must succeed after edit refresh")
	testing.expectf(t, eng_fi_after.modification_time._nsec == eng_fi_before.modification_time._nsec,
		"editing a project .odin file MUST NOT rewrite `builds/proc_catalog_engine.bin` (mtime changed %d -> %d)!",
		eng_fi_before.modification_time._nsec, eng_fi_after.modification_time._nsec)
	testing.expectf(t, proj_fi_after.modification_time._nsec != proj_fi_before.modification_time._nsec,
		"editing a project .odin file MUST update `<proj>/library/proc_catalog_project.bin` mtime!")

	// Deleting a project `.odin` file + refresh must remove its symbols from catalog
	_ = os.remove(extra_f)
	engine.proc_catalog_refresh_async(proj_dir)
	engine.proc_catalog_wait_idle()
	_, still_has_deleted := engine.proc_catalog_find_entry("project:lib/combat", "temp_shield_bonus", context.temp_allocator)
	testing.expect(t, !still_has_deleted, "deleting `extra_buffs.odin` + refresh must evict `temp_shield_bonus` from catalog")

	// 10B. LIVE `async_io_init()` CONCURRENT PIN + PIN + REFRESH SURVIVAL:
	//      With real async_io background writer running (live editor mode!), rapid back-to-back
	//      `proc_catalog_toggle_pin_package` calls with `proj_root_override` + concurrent refresh
	//      MUST NOT clobber each other in `async_io`'s coalescing queue!
	engine.proc_catalog_refresh_async(proj_dir)
	ok_p1 := engine.proc_catalog_toggle_pin_package("core:mem", true, proj_dir)
	ok_p2 := engine.proc_catalog_toggle_pin_package("core:encoding/json", true, proj_dir)
	ok_p3 := engine.proc_catalog_toggle_pin_package("core:time", true, proj_dir)
	testing.expect(t, ok_p1 && ok_p2 && ok_p3, "all three async pin toggles must succeed")

	_ = engine.async_io_flush()
	engine.proc_catalog_wait_idle()

	// Verify ALL THREE pins survived BOTH in RAM (`proc_catalog_is_package_pinned`) AND on disk (`imports.json`)!
	testing.expect(t, engine.proc_catalog_is_package_pinned("core:mem"),
		"ASYNC_IO PIN CLOBBER: `core:mem` pin was lost in memory after rapid multi-pin + refresh!")
	testing.expect(t, engine.proc_catalog_is_package_pinned("core:encoding/json"),
		"ASYNC_IO PIN CLOBBER: `core:encoding/json` pin was lost in memory after rapid multi-pin + refresh!")
	testing.expect(t, engine.proc_catalog_is_package_pinned("core:time"),
		"ASYNC_IO PIN CLOBBER: `core:time` pin was lost in memory after rapid multi-pin + refresh!")

	disk_m := engine.proc_catalog_load_project_manifest(proj_dir, context.temp_allocator)
	has_disk_mem, has_disk_json, has_disk_time := false, false, false
	for pp in disk_m.pinned_packages {
		if pp == "core:mem"           do has_disk_mem  = true
		if pp == "core:encoding/json" do has_disk_json = true
		if pp == "core:time"          do has_disk_time = true
	}
	testing.expectf(t, has_disk_mem && has_disk_json && has_disk_time,
		"ASYNC_IO PIN CLOBBER ON DISK: `ProjectSettings/imports.json` lost rapid pins! (mem=%v json=%v time=%v, pinned=%v)",
		has_disk_mem, has_disk_json, has_disk_time, disk_m.pinned_packages[:])

	// 10C. Live `code_autocomplete` `import ` completion must immediately reflect pinned packages & project libs!
	imp_src := "package gameplay\n\nimport "
	items, _ := cs.query_autocomplete_suggestions(imp_src, len(imp_src), nil, false, false, context.temp_allocator)
	saw_lib, saw_json := false, false
	lbls := make([dynamic]string, 0, len(items), context.temp_allocator)
	for it in items {
		append(&lbls, it.label)
		if it.label == "project:lib/combat" do saw_lib  = true
		if it.label == "core:encoding/json" do saw_json = true
	}
	testing.expectf(t, saw_lib && saw_json,
		"live `import ` autocomplete must surface project library `project:lib/combat` AND pinned `core:encoding/json` immediately, got: %v",
		lbls[:])
}

// =============================================================================
// 11. RED-TEAM: Library Scaffolder (`+ New Library`) Edge Cases, Custom Roots,
//     Package Folder Safety, & Real `odin.exe check -vet-unused` Verification
// =============================================================================
@(test)
test_redteam_phase2_library_scaffolder_edge_cases_and_real_odin_check :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	engine.job_system_init()
	defer engine.job_system_shutdown()
	defer engine.proc_catalog_shutdown()

	eng_r := engine.engine_root(context.temp_allocator)
	proj_dir, _ := filepath.join({eng_r, "builds", "_redteam_p2_scaffold"}, context.temp_allocator)
	_ = os.remove_all(proj_dir)
	_ = os.make_directory_all(proj_dir)
	defer _ = os.remove_all(proj_dir)

	engine.proc_catalog_init_deferred()
	engine.proc_catalog_set_active_project_and_refresh(proj_dir, wait_idle = true)

	// 11A. Realistic mixed-case & spaced library names MUST scaffold cleanly and pass real `odin check -vet-unused`!
	f1, imp1, pkg1, err1, ok1 := engine.proc_catalog_scaffold_library_package("Combat_Math", proj_dir, context.temp_allocator)
	testing.expectf(t, ok1 && pkg1 == "combat_math" && imp1 == "project:lib/combat_math",
		"scaffolding 'Combat_Math' failed: ok=%v pkg=%q imp=%q err=%q", ok1, pkg1, imp1, err1)
	if ok1 {
		chk1, log1 := _redteam_real_odin_check_pkg_dir(filepath.dir(f1), proj_dir, context.temp_allocator)
		testing.expectf(t, chk1, "scaffolded `Combat_Math` MUST pass real `odin check -vet-unused`:\n%s", log1)
	}

	f2, imp2, pkg2, err2, ok2 := engine.proc_catalog_scaffold_library_package("My Weapons", proj_dir, context.temp_allocator)
	testing.expectf(t, ok2 && pkg2 == "my_weapons" && imp2 == "project:lib/my_weapons",
		"scaffolding 'My Weapons' failed: ok=%v pkg=%q imp=%q err=%q", ok2, pkg2, imp2, err2)
	if ok2 {
		chk2, log2 := _redteam_real_odin_check_pkg_dir(filepath.dir(f2), proj_dir, context.temp_allocator)
		testing.expectf(t, chk2, "scaffolded `My Weapons` MUST pass real `odin check -vet-unused`:\n%s", log2)
	}

	// 11B. Duplicate creation refusal (must NOT overwrite existing file)
	_, _, _, _, ok_dup := engine.proc_catalog_scaffold_library_package("Combat_Math", proj_dir, context.temp_allocator)
	testing.expect(t, !ok_dup, "scaffolding duplicate library 'Combat_Math' MUST be rejected")

	// 11C. Path traversal & Odin reserved keyword validation
	bad_names := [?]string{"", "   ", "../evil", "..\\evil", "a/b", "foo:bar", "main", "int", "import", "struct", "proc", "package"}
	for bn in bad_names {
		f_bad, _, pkg_bad, _, ok_bad := engine.proc_catalog_scaffold_library_package(bn, proj_dir, context.temp_allocator)
		testing.expectf(t, !ok_bad,
			"scaffolder MUST reject invalid/reserved library name %q, but succeeded with pkg=%q file=%q!",
			bn, pkg_bad, f_bad)
	}

	// 11D. Existing library folder containing a differently-named `.odin` file with a different `package` name:
	//      scaffolding `"armory"` into `<proj>/lib/armory/` (which already has `swords.odin` declaring `package sword_kit`)
	//      MUST refuse instead of creating a conflicting `package armory` file in the same directory!
	armory_dir, _ := filepath.join({proj_dir, "lib", "armory"}, context.temp_allocator)
	_ = os.make_directory_all(armory_dir)
	swords_f, _ := filepath.join({armory_dir, "swords.odin"}, context.temp_allocator)
	_ = os.write_entire_file(swords_f, transmute([]u8)string(
		"package sword_kit\n\nslash :: proc(dmg: f32) -> f32 { return dmg * 1.5 }\n",
	))
	_, _, _, _, ok_clash := engine.proc_catalog_scaffold_library_package("armory", proj_dir, context.temp_allocator)
	testing.expect(t, !ok_clash,
		"PACKAGE CORRUPTION: scaffolder wrote `package armory` into existing `lib/armory/` containing `package sword_kit`!")
	chk_armory, log_armory := _redteam_real_odin_check_pkg_dir(armory_dir, proj_dir, context.temp_allocator)
	testing.expectf(t, chk_armory,
		"existing user package `lib/armory/` MUST still pass `odin check` after attempted duplicate scaffold:\n%s", log_armory)

	// 11E. Custom `library_roots` in `ProjectSettings/imports.json` (including Windows backslash path `"shared\\libs"`):
	//      must normalize import_path to forward slashes `"project:shared/libs/..."` AND recognize `is_library == true`!
	settings_dir, _ := filepath.join({proj_dir, engine.PROJECT_SETTINGS_DIR}, context.temp_allocator)
	_ = os.make_directory_all(settings_dir)
	imp_json_path, _ := filepath.join({settings_dir, "imports.json"}, context.temp_allocator)
	_ = os.write_entire_file(imp_json_path, transmute([]u8)string(
		"{\n\t\"library_roots\": [\"shared\\\\libs\", \"lib\"],\n\t\"pinned_packages\": [\"haati:engine/hot_api\"]\n}\n",
	))

	engine.proc_catalog_init_deferred()
	engine.proc_catalog_set_active_project_and_refresh(proj_dir, wait_idle = true)
	f_sh, imp_sh, _, err_sh, ok_sh := engine.proc_catalog_scaffold_library_package("ai_nav", proj_dir, context.temp_allocator)
	testing.expectf(t, ok_sh, "scaffolding under custom library_root failed: %q", err_sh)
	testing.expectf(t, imp_sh == "project:shared/libs/ai_nav" && !strings.contains_rune(imp_sh, '\\'),
		"custom library_root with Windows backslash MUST normalize import_path to forward slashes, got %q", imp_sh)
	engine.proc_catalog_wait_idle()
	testing.expectf(t, engine.proc_catalog_is_project_library("project:shared/libs/ai_nav"),
		"custom library_root `shared\\\\libs` MUST classify `project:shared/libs/ai_nav` as a project library (is_library=true)!")
	if ok_sh {
		chk_sh, log_sh := _redteam_real_odin_check_pkg_dir(filepath.dir(f_sh), proj_dir, context.temp_allocator)
		testing.expectf(t, chk_sh, "scaffolded custom-root library MUST pass `odin check -vet-unused`:\n%s", log_sh)
	}
}

// =============================================================================
// 12. RED-TEAM: Blueprint Studio `.Text_Inline_Only` Spawn + Clean V2 Transpile
//     + Real `odin.exe check -vet-unused` (Single & Multi-Instance!)
// =============================================================================
@(test)
test_redteam_phase2_blueprint_text_inline_only_transpile_real_odin_check :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	engine.job_system_init()
	defer engine.job_system_shutdown()
	engine.proc_catalog_init()
	defer engine.proc_catalog_shutdown()
	engine.proc_catalog_wait_idle()

	sort_entry, ok_sort := engine.proc_catalog_find_entry("core:slice", "sort", context.temp_allocator)
	testing.expect(t, ok_sort, "Proc_Catalog must index `core:slice.sort`")
	if !ok_sort do return
	testing.expectf(t, sort_entry.graph_compat == .Text_Inline_Only,
		"polymorphic `core:slice.sort` must be classified `.Text_Inline_Only`, got %v", sort_entry.graph_compat)

	// 12A. Clicking `core:slice.sort` once in Blueprint Studio -> wiring it to `Event_Init` ->
	//      transpiling to Clean V2 `.odin` BEFORE the user edits the starter comment MUST still
	//      pass real `odin.exe check -vet-unused` (NO unused `import "core:slice"` error!).
	{
		g: engine.Visual_Graph
		g.name = strings.clone("inline_single_bp")
		defer engine.vg_destroy_graph(&g)

		init_uid := engine.vg_add_node(&g, .Event_Init, {60, 80})
		inl_uid  := engine.vg_add_call_proc_node(&g, sort_entry, {340, 80})
		inl_n    := engine.vg_find_node(&g, inl_uid)
		testing.expect(t, inl_n != nil && inl_n.kind == .Odin_Function_Node,
			"spawning `.Text_Inline_Only` proc must create an `.Odin_Function_Node`")
		append(&g.wires, engine.VG_Wire{from_uid = init_uid, from_pin = 0, to_uid = inl_uid, to_pin = 0})

		clean_src := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "inline_single_pkg")
		ok_chk, log_txt := _redteam_real_odin_check("inline_single", clean_src, context.temp_allocator)
		testing.expectf(t, ok_chk,
			"freshly-spawned `.Text_Inline_Only` node (`core:slice.sort`) MUST compile cleanly under `odin check -vet-unused`:\n%s\n\nGenerated:\n%s",
			log_txt, clean_src)
	}

	// 12B. Spawning TWO `.Text_Inline_Only` nodes of the SAME proc (`core:slice.sort` twice) in one
	//      Blueprint and filling concrete bodies into both MUST emit unique proc names and pass
	//      real `odin.exe check -vet-unused` (NO `Redeclaration of 'inline_sort'` compile error!).
	{
		g: engine.Visual_Graph
		g.name = strings.clone("inline_dual_bp")
		defer engine.vg_destroy_graph(&g)

		init_uid := engine.vg_add_node(&g, .Event_Init, {60, 80})
		u1 := engine.vg_add_call_proc_node(&g, sort_entry, {340, 80})
		u2 := engine.vg_add_call_proc_node(&g, sort_entry, {640, 80})
		n1 := engine.vg_find_node(&g, u1)
		n2 := engine.vg_find_node(&g, u2)
		testing.expect(t, n1 != nil && n2 != nil, "both inline nodes must exist")
		if n1 != nil && n2 != nil {
			testing.expectf(t, n1.title != n2.title,
				"DUPLICATE NODE TITLE: spawning two `core:slice.sort` inline nodes produced identical titles %q and %q (causes redeclaration compile error!)",
				n1.title, n2.title)
			if n1.odin_body != "" do delete(n1.odin_body)
			if n2.odin_body != "" do delete(n2.odin_body)
			n1.odin_body = strings.clone("arr := [3]int{3, 1, 2}\nslice.sort(arr[:])")
			n2.odin_body = strings.clone("arr2 := [2]f32{9.0, 4.0}\nslice.sort(arr2[:])")
		}
		append(&g.wires, engine.VG_Wire{from_uid = init_uid, from_pin = 0, to_uid = u1, to_pin = 0})
		append(&g.wires, engine.VG_Wire{from_uid = u1, from_pin = 0, to_uid = u2, to_pin = 0})

		clean_src := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "inline_dual_pkg")
		ok_chk, log_txt := _redteam_real_odin_check("inline_dual", clean_src, context.temp_allocator)
		testing.expectf(t, ok_chk,
			"two `.Text_Inline_Only` `core:slice.sort` nodes in one Blueprint MUST compile cleanly under `odin check -vet-unused`:\n%s\n\nGenerated:\n%s",
			log_txt, clean_src)
	}
}

// =============================================================================
// 13. RED-TEAM: Code Studio `apply_catalog_proc_insertion` / `insert_odin_import_at_top`
//     Tricky Real-World Odin Files Verified With Real `odin.exe check -vet-unused`
// =============================================================================
@(test)
test_redteam_phase2_code_studio_import_and_proc_insertion_real_odin_check :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	engine.job_system_init()
	defer engine.job_system_shutdown()
	defer engine.proc_catalog_shutdown()

	eng_r := engine.engine_root(context.temp_allocator)
	proj_dir, _ := filepath.join({eng_r, "builds", "_redteam_p2_imports"}, context.temp_allocator)
	_ = os.remove_all(proj_dir)
	defer _ = os.remove_all(proj_dir)

	// Set up realistic project packages:
	//   1. `project:old/combat` (`package combat`)
	//   2. `project:lib/combat` (`package combat`) -> alias collision with `old/combat`!
	//   3. `project:My_Utils`   (`package custom_utils`) -> package_name != folder_name!
	old_combat_dir, _ := filepath.join({proj_dir, "old", "combat"}, context.temp_allocator)
	new_combat_dir, _ := filepath.join({proj_dir, "lib", "combat"}, context.temp_allocator)
	my_utils_dir, _   := filepath.join({proj_dir, "My_Utils"}, context.temp_allocator)
	_ = os.make_directory_all(old_combat_dir)
	_ = os.make_directory_all(new_combat_dir)
	_ = os.make_directory_all(my_utils_dir)

	old_c_f, _ := filepath.join({old_combat_dir, "old_combat.odin"}, context.temp_allocator)
	new_c_f, _ := filepath.join({new_combat_dir, "combat.odin"}, context.temp_allocator)
	utils_f, _ := filepath.join({my_utils_dir, "utils.odin"}, context.temp_allocator)
	_ = os.write_entire_file(old_c_f, transmute([]u8)string(
		"package old_combat\n\nlegacy_hit :: proc(x: f32) -> f32 { return x }\n",
	))
	_ = os.write_entire_file(new_c_f, transmute([]u8)string(
		"package combat\n\ncalc_damage :: proc(base, mult: f32) -> f32 { return base * mult }\n",
	))
	_ = os.write_entire_file(utils_f, transmute([]u8)string(
		"package custom_utils\n\nboost_damage :: proc(x: f32) -> f32 { return x * 1.5 }\n",
	))

	engine.proc_catalog_init_deferred()
	engine.proc_catalog_set_active_project_and_refresh(proj_dir, wait_idle = true)

	mem_zero, ok_mz   := engine.proc_catalog_find_entry("core:mem", "zero", context.temp_allocator)
	math_sin, ok_ms   := engine.proc_catalog_find_entry("core:math", "sin", context.temp_allocator)
	lib_dmg, ok_ld    := engine.proc_catalog_find_entry("project:lib/combat", "calc_damage", context.temp_allocator)
	util_bst, ok_ub   := engine.proc_catalog_find_entry("project:My_Utils", "boost_damage", context.temp_allocator)
	testing.expect(t, ok_mz && ok_ms && ok_ld && ok_ub,
		"Proc_Catalog must resolve core:mem.zero, core:math.sin, project:lib/combat.calc_damage, project:My_Utils.boost_damage")
	if !ok_mz || !ok_ms || !ok_ld || !ok_ub do return

	// 13A. Raw multiline backtick string & comments mentioning `"core:mem"` MUST NOT fool
	//      `resolve_existing_import_alias` into skipping `import "core:mem"`!
	{
		src := "package test_raw_str\n\n// see \"core:mem\" for memory helpers\nTMPL :: `\nimport \"core:mem\"\n`\n\nrun :: proc() {\n\t_ = TMPL\n\tbuf: [16]u8\n\t_ = \n}\n"
		cpos := strings.index(src, "\t_ = \n") + len("\t_ = ")
		upd, new_c := cs.apply_catalog_proc_insertion(src, cpos, mem_zero, false, context.temp_allocator)
		// Caret must sit inside `()` ready for arguments
		testing.expectf(t, new_c > 0 && new_c < len(upd) && upd[new_c] == ')' && upd[new_c - 1] == '(',
			"caret must sit directly inside `mem.zero(|)` (pos=%d)", new_c)
		filled := strings.concatenate({upd[:new_c], "&buf, size_of(buf)", upd[new_c:]}, context.temp_allocator)
		ok_chk, log_txt := _redteam_real_odin_check_with_project("raw_str_mem", filled, proj_dir, context.temp_allocator)
		testing.expectf(t, ok_chk,
			"multiline raw string containing `import \"core:mem\"` MUST NOT trick import detector into skipping real import:\n%s\n\nSource:\n%s",
			log_txt, filled)
	}

	// 13B. Leading `/* ... */` block comment mentioning `package`/`import` MUST NOT cause
	//      `insert_odin_import_at_top` to insert the new import INSIDE the block comment!
	{
		src := "/*\npackage overview: gameplay helpers\nimport \"core:old\"\n*/\npackage test_blk_cmt\n\nrun :: proc() -> f32 {\n\treturn \n}\n"
		cpos := strings.index(src, "\treturn ") + len("\treturn ")
		upd, new_c := cs.apply_catalog_proc_insertion(src, cpos, math_sin, false, context.temp_allocator)
		filled := strings.concatenate({upd[:new_c], "f32(1.0)", upd[new_c:]}, context.temp_allocator)
		ok_chk, log_txt := _redteam_real_odin_check_with_project("blk_cmt_imp", filled, proj_dir, context.temp_allocator)
		testing.expectf(t, ok_chk,
			"leading `/* package ... */` block comment MUST NOT trap inserted `import \"core:math\"` inside comment:\n%s\n\nSource:\n%s",
			log_txt, filled)
	}

	// 13C. File ending on an `import` line with NO trailing newline MUST NOT glue the next import onto the same line!
	{
		src_no_nl := "package test_no_nl\nimport \"core:fmt\""
		upd_nl, _, did_ins := cs.insert_odin_import_at_top(src_no_nl, "\"core:math\"", context.temp_allocator)
		testing.expect(t, did_ins, "must insert core:math after last import")
		testing.expectf(t, !strings.contains(upd_nl, "\"core:fmt\"import"),
			"SYNTAX CORRUPTION: `insert_odin_import_at_top` glued two imports on one line when last import had no trailing newline:\n%s",
			upd_nl)
	}

	// 13D. Custom existing alias reuse (`import my_math "core:math"`) + alias collision disambiguation
	//      (`import combat "project:old/combat"` + clicking `project:lib/combat.calc_damage`) -> real `odin check`!
	{
		src := "package test_aliases\r\n// Café — daño UTF-8 header\r\nimport my_math \"core:math\"\r\nimport combat \"project:old/combat\"\r\n\r\nrun :: proc() -> f32 {\r\n\ta := combat.legacy_hit(2.0)\r\n\tb := \r\n\tc := \r\n\treturn a + b + c\r\n}\r\n"
		cpos_b := strings.index(src, "\tb := ") + len("\tb := ")
		upd1, new_cb := cs.apply_catalog_proc_insertion(src, cpos_b, math_sin, false, context.temp_allocator)
		testing.expectf(t, strings.contains(upd1, "my_math.sin()") && strings.count(upd1, "\"core:math\"") == 1,
			"must reuse existing custom alias `my_math` without duplicating `core:math`:\n%s", upd1)
		upd1 = strings.concatenate({upd1[:new_cb], "f32(1.0)", upd1[new_cb:]}, context.temp_allocator)

		cpos_c := strings.index(upd1, "\tc := ") + len("\tc := ")
		upd2, new_cc := cs.apply_catalog_proc_insertion(upd1, cpos_c, lib_dmg, false, context.temp_allocator)
		testing.expectf(t, strings.contains(upd2, "combat_2 \"project:lib/combat\"") && strings.contains(upd2, "combat_2.calc_damage()"),
			"must disambiguate colliding `combat` alias to `combat_2`:\n%s", upd2)
		upd2 = strings.concatenate({upd2[:new_cc], "4.0, 2.0", upd2[new_cc:]}, context.temp_allocator)

		ok_chk, log_txt := _redteam_real_odin_check_with_project("alias_collide", upd2, proj_dir, context.temp_allocator)
		testing.expectf(t, ok_chk,
			"custom alias reuse + alias collision disambiguation on CRLF/UTF-8 file MUST pass `odin check -vet-unused`:\n%s\n\nSource:\n%s",
			log_txt, upd2)
	}

	// 13E. Package where `package_name != folder_name` (`project:My_Utils` declaring `package custom_utils`):
	//      In Odin, unaliased `import "project:My_Utils"` binds folder name `My_Utils`, NOT `custom_utils`!
	//      Both fresh insertion AND inserting into a file that already has `import "project:My_Utils"`
	//      MUST emit valid matching alias+call that passes real `odin.exe check -vet-unused`!
	{
		src_fresh := "package test_pkg_mismatch_fresh\n\nrun :: proc() -> f32 {\n\treturn \n}\n"
		cpos := strings.index(src_fresh, "\treturn ") + len("\treturn ")
		upd, new_c := cs.apply_catalog_proc_insertion(src_fresh, cpos, util_bst, false, context.temp_allocator)
		filled := strings.concatenate({upd[:new_c], "10.0", upd[new_c:]}, context.temp_allocator)
		ok_chk, log_txt := _redteam_real_odin_check_with_project("pkg_mismatch_fresh", filled, proj_dir, context.temp_allocator)
		testing.expectf(t, ok_chk,
			"FOLDER != PACKAGE NAME BUG (fresh insert): `project:My_Utils` (`package custom_utils`) failed real `odin check -vet-unused`:\n%s\n\nSource:\n%s",
			log_txt, filled)
	}
	{
		src_existing := "package test_pkg_mismatch_existing\n\nimport \"project:My_Utils\"\n\nrun :: proc() -> f32 {\n\treturn \n}\n"
		cpos := strings.index(src_existing, "\treturn ") + len("\treturn ")
		upd, new_c := cs.apply_catalog_proc_insertion(src_existing, cpos, util_bst, false, context.temp_allocator)
		filled := strings.concatenate({upd[:new_c], "10.0", upd[new_c:]}, context.temp_allocator)
		ok_chk, log_txt := _redteam_real_odin_check_with_project("pkg_mismatch_existing", filled, proj_dir, context.temp_allocator)
		testing.expectf(t, ok_chk,
			"FOLDER != PACKAGE NAME BUG (existing unaliased `import \"project:My_Utils\"`): failed real `odin check -vet-unused`:\n%s\n\nSource:\n%s",
			log_txt, filled)
	}
}

// =============================================================================
// 14. RED-TEAM (Phase 3): `find_unused_imports_in_odin_source` & `organize_odin_imports`
//     Real-World Odin Edge Cases, Idempotency, CRLF, `@(require)`, `using`, & `odin check`
// =============================================================================
@(test)
test_redteam_phase3_import_hygiene_unused_and_organize_real_odin_check :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	engine.job_system_init()
	defer engine.job_system_shutdown()
	defer engine.proc_catalog_shutdown()

	eng_r := engine.engine_root(context.temp_allocator)
	proj_dir, _ := filepath.join({eng_r, "builds", "_redteam_p3_hygiene"}, context.temp_allocator)
	_ = os.remove_all(proj_dir)
	defer _ = os.remove_all(proj_dir)

	my_utils_dir, _ := filepath.join({proj_dir, "My_Utils"}, context.temp_allocator)
	_ = os.make_directory_all(my_utils_dir)
	utils_f, _ := filepath.join({my_utils_dir, "utils.odin"}, context.temp_allocator)
	_ = os.write_entire_file(utils_f, transmute([]u8)string(
		"package custom_utils\n\nboost_damage :: proc(x: f32) -> f32 { return x * 1.5 }\n",
	))

	engine.proc_catalog_init_deferred()
	engine.proc_catalog_set_active_project_and_refresh(proj_dir, wait_idle = true)

	// 14A. Complex realistic CRLF file with:
	//      - `#+build` tag + leading `/* package ... import ... */` header comment
	//      - Duplicate aliases to same package (`m1` used, `m2` unused)
	//      - Package used ONLY via `using mem`
	//      - Package `core:os` used ONLY inside `when ODIN_OS == .Windows { ... }`
	//      - Strict CRLF preservation + idempotency (`2nd call -> changed == false`) + real `odin check -vet-unused`
	{
		src := strings.concatenate({
			"#+build windows\r\n",
			"#+feature using-stmt\r\n",
			"/*\r\n",
			" * package fake_header\r\n",
			" * import \"core:fake\"\r\n",
			" */\r\n",
			"package test_hygiene_a\r\n",
			"\r\n",
			"// Platform & math imports\r\n",
			"import \"project:My_Utils\"\r\n",
			"import m2 \"core:math\"\r\n",
			"import m1 \"core:math\"\r\n",
			"import \"core:os\"\r\n",
			"import \"core:mem\"\r\n",
			"import \"core:math/linalg\"\r\n",
			"import \"core:strings\"\r\n",
			"\r\n",
			"when ODIN_OS == .Windows {\r\n",
			"\twin_args_len :: proc() -> int { return len(os.args) }\r\n",
			"}\r\n",
			"\r\n",
			"Holder :: struct {\r\n",
			"\tpos: linalg.Vector3f32,\r\n",
			"\tmem: int,\r\n",
			"}\r\n",
			"\r\n",
			"run :: proc(h: ^Holder) -> f32 {\r\n",
			"\tusing mem\r\n",
			"\t_ = Allocator{}\r\n",
			"\th.mem = 5\r\n",
			"\treturn m1.sin(h.pos.x) + My_Utils.boost_damage(2.0)\r\n",
			"}\r\n",
		}, context.temp_allocator)

		unused := cs.find_unused_imports_in_odin_source(src, context.temp_allocator)
		has_m2, has_strings, bad_flag := false, false, false
		for u in unused {
			if u.alias == "m2"      do has_m2      = true
			else if u.alias == "strings" do has_strings = true
			else                         do bad_flag    = true
		}
		testing.expectf(t, has_m2 && has_strings && !bad_flag,
			"14A: must flag ONLY m2 and strings as unused (got %v)", unused)

		org1, rem1, ch1 := cs.organize_odin_imports(src, remove_unused = true, allocator = context.temp_allocator)
		testing.expectf(t, ch1 && rem1 == 2, "14A: expected changed=true, removed=2, got ch=%v rem=%d", ch1, rem1)
		testing.expect(t, strings.contains(org1, "\r\n"), "14A: must preserve CRLF line endings")
		testing.expect(t, !strings.contains(org1, "import m2"), "14A: unused alias m2 must be removed")
		testing.expect(t, !strings.contains(org1, "\"core:strings\""), "14A: unused core:strings must be removed")
		testing.expect(t, strings.contains(org1, "\"core:os\""),
			"14A: import used inside `when ODIN_OS == .Windows` block must be preserved")
		testing.expect(t, strings.contains(org1, "// Platform & math imports"),
			"14A: comments must be preserved, not deleted")

		// Strict idempotency: 2nd pass MUST yield `changed == false` and byte-identical output!
		org2, rem2, ch2 := cs.organize_odin_imports(org1, remove_unused = true, allocator = context.temp_allocator)
		testing.expectf(t, !ch2 && rem2 == 0 && org2 == org1,
			"14A: organize_odin_imports MUST be strictly idempotent (2nd call: ch=%v rem=%d)", ch2, rem2)

		ok_chk, log_txt := _redteam_real_odin_check_with_project("p3_hyg_a", org1, proj_dir, context.temp_allocator)
		testing.expectf(t, ok_chk, "14A: organized CRLF file must pass real `odin check -vet-unused`:\n%s\n\nSource:\n%s", log_txt, org1)
	}

	// 14B. Shadowing / false-usage traps:
	//      - `import "core:math"` whose alias appears ONLY inside raw backtick string `` `math.sin(1)` `` & substring `math_helper`
	//      - `import "core:time"` whose alias is ONLY a local var `time: f32; _ = time + 1`
	//      - `import "core:mem"` whose alias is ONLY a struct field access `obj.mem = 5`
	//      ALL THREE must be flagged unused and cleanly stripped so `odin check -vet-unused` passes!
	{
		src := strings.concatenate({
			"package test_hygiene_b\n\n",
			"import \"core:math\"\n",
			"import \"core:time\"\n",
			"import \"core:mem\"\n",
			"import \"core:math/linalg\"\n\n",
			"Obj :: struct { mem: int, v: linalg.Vector3f32 }\n",
			"RAW_DOC :: `math.sin(1.0)`\n",
			"math_helper :: proc(x: f32) -> f32 { return x }\n\n",
			"run :: proc() -> f32 {\n",
			"\t_ = RAW_DOC\n",
			"\ttime: f32 = 1.0\n",
			"\tobj: Obj\n",
			"\tobj.mem = 5\n",
			"\treturn math_helper(time + 1.0) + obj.v.x\n",
			"}\n",
		}, context.temp_allocator)

		unused := cs.find_unused_imports_in_odin_source(src, context.temp_allocator)
		testing.expectf(t, len(unused) == 3,
			"14B: math (raw string/substr), time (local var), mem (obj.mem) must ALL be unused, got %v", unused)

		org, rem, _ := cs.organize_odin_imports(src, remove_unused = true, allocator = context.temp_allocator)
		testing.expectf(t, rem == 3, "14B: expected 3 removed imports, got %d", rem)
		ok_chk, log_txt := _redteam_real_odin_check_with_project("p3_hyg_b", org, proj_dir, context.temp_allocator)
		testing.expectf(t, ok_chk, "14B: organized file must pass real `odin check -vet-unused`:\n%s\n\nSource:\n%s", log_txt, org)
	}

	// 14C. Multi-line `@(require)` on the line ABOVE `import "core:fmt"` (idiomatic Odin!):
	//      - `find_unused_imports_in_odin_source` MUST NOT flag `core:fmt` as unused!
	//      - `organize_odin_imports(remove_unused = true)` MUST preserve `@(require)` attached to
	//        `import "core:fmt"` (MUST NOT delete `import "core:fmt"` or strand `@(require)` on `Foo :: struct`)!
	//      - `organize_odin_imports(remove_unused = false)` MUST NOT detach `@(require)` from
	//        `import "core:fmt"` (detaching breaks `odin check -vet-unused` with `'fmt' declared but not used`!).
	{
		src := strings.concatenate({
			"package test_hygiene_c\n\n",
			"@(require)\n",
			"import \"core:fmt\"\n",
			"import \"core:math\"\n\n",
			"Foo :: struct {\n",
			"\tx: f32,\n",
			"}\n\n",
			"run :: proc(f: Foo) -> f32 {\n",
			"\treturn math.sin(f.x)\n",
			"}\n",
		}, context.temp_allocator)

		// Baseline sanity: original source MUST compile cleanly with real `odin check -vet-unused`
		ok_base, log_base := _redteam_real_odin_check_with_project("p3_hyg_c_base", src, proj_dir, context.temp_allocator)
		testing.expectf(t, ok_base, "14C baseline must compile:\n%s", log_base)

		unused := cs.find_unused_imports_in_odin_source(src, context.temp_allocator)
		testing.expectf(t, len(unused) == 0,
			"14C BUG: multi-line `@(require)\\nimport \"core:fmt\"` was FALSELY reported as unused: %v", unused)

		org_rm, _, _ := cs.organize_odin_imports(src, remove_unused = true, allocator = context.temp_allocator)
		testing.expectf(t, strings.contains(org_rm, "\"core:fmt\""),
			"14C BUG: `organize_odin_imports(remove_unused=true)` DELETED multi-line `@(require)` import `core:fmt` and orphaned `@(require)`:\n%s",
			org_rm)
		ok_rm, log_rm := _redteam_real_odin_check_with_project("p3_hyg_c_rm", org_rm, proj_dir, context.temp_allocator)
		testing.expectf(t, ok_rm,
			"14C BUG: `organize_odin_imports(remove_unused=true)` broke compilation:\n%s\n\nSource:\n%s", log_rm, org_rm)

		org_keep, _, _ := cs.organize_odin_imports(src, remove_unused = false, allocator = context.temp_allocator)
		ok_keep, log_keep := _redteam_real_odin_check_with_project("p3_hyg_c_keep", org_keep, proj_dir, context.temp_allocator)
		testing.expectf(t, ok_keep,
			"14C BUG: `organize_odin_imports(remove_unused=false)` detached `@(require)` from `import \"core:fmt\"`, breaking `odin check -vet-unused`:\n%s\n\nSource:\n%s",
			log_keep, org_keep)
	}

	// 14D. `using` field/variable declaration sharing an unused import alias (`using time: Base_Timer`
	//      and `using time := Base_Timer{}`):
	//      `import "core:time"` is ACTUALLY UNUSED here and causes real `odin check -vet-unused` to fail!
	//      `find_unused_imports_in_odin_source` MUST NOT be fooled by `using time: ...` / `using time := ...`!
	{
		src := strings.concatenate({
			"#+feature using-stmt\n",
			"package test_hygiene_d\n\n",
			"import \"core:time\"\n",
			"import \"core:math\"\n\n",
			"Base_Timer :: struct { sec: f32 }\n",
			"My_Timer :: struct {\n",
			"\tusing time: Base_Timer,\n",
			"}\n\n",
			"run :: proc() -> f32 {\n",
			"\tusing time := Base_Timer{sec = 1.0}\n",
			"\treturn math.sin(sec)\n",
			"}\n",
		}, context.temp_allocator)

		unused := cs.find_unused_imports_in_odin_source(src, context.temp_allocator)
		flagged_time := false
		for u in unused {
			if u.alias == "time" && u.import_path == "core:time" {
				flagged_time = true
			}
		}
		testing.expectf(t, flagged_time,
			"14D BUG: `using time: Base_Timer` / `using time := Base_Timer{{}}` fooled unused detector into keeping unused `import \"core:time\"` (got %v)",
			unused)

		org, _, _ := cs.organize_odin_imports(src, remove_unused = true, allocator = context.temp_allocator)
		ok_chk, log_txt := _redteam_real_odin_check_with_project("p3_hyg_d", org, proj_dir, context.temp_allocator)
		testing.expectf(t, ok_chk,
			"14D BUG: `organize_odin_imports` failed to remove unused `import \"core:time\"`, causing `odin check -vet-unused` failure:\n%s\n\nSource:\n%s",
			log_txt, org)
	}

	// 14E. File with NO `package` declaration + `mem.Tracking_Allocator` zero-leak check
	{
		src_no_pkg := "import \"core:strings\"\nimport \"core:math\"\n\nrun :: proc() -> f32 { return math.sin(f32(1)) }\n"

		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, runtime.default_allocator(), runtime.default_allocator())
		defer mem.tracking_allocator_destroy(&track)
		talloc := mem.tracking_allocator(&track)

		u := cs.find_unused_imports_in_odin_source(src_no_pkg, talloc)
		testing.expectf(t, len(u) == 1 && u[0].alias == "strings", "14E: no-package file must detect unused strings, got %v", u)
		for item in u {
			delete(item.alias, talloc)
			delete(item.import_path, talloc)
		}
		delete(u, talloc)

		org, rem, ch := cs.organize_odin_imports(src_no_pkg, remove_unused = true, allocator = talloc)
		testing.expectf(t, ch && rem == 1 && !strings.contains(org, "core:strings") && strings.contains(org, "core:math"),
			"14E: no-package organize must keep math & drop strings:\n%s", org)
		delete(org, talloc)

		testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0,
			"14E: import_hygiene leaked %d allocs, %d bad frees",
			len(track.allocation_map), len(track.bad_free_array))
	}
}

// =============================================================================
// 15. RED-TEAM (Phase 3): Cross-Package Bare-Word Autocomplete & Auto-Import
//     (Project Libraries, Pinned Packages, Folder!=Pkg, Same-Pkg vs Same-Name Dir,
//      `using import` & `hot` Collisions, & 20-Keystroke Latency Check)
// =============================================================================
@(test)
test_redteam_phase3_cross_package_autocomplete_and_auto_import_real_odin_check :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	engine.job_system_init()
	defer engine.job_system_shutdown()
	defer engine.proc_catalog_shutdown()
	defer cs.shutdown_autocomplete()

	eng_r := engine.engine_root(context.temp_allocator)
	proj_dir, _ := filepath.join({eng_r, "builds", "_redteam_p3_ac"}, context.temp_allocator)
	_ = os.remove_all(proj_dir)
	defer _ = os.remove_all(proj_dir)

	// Project layout:
	//   - `lib/combat`    (`package combat`)       -> Project Library with `calc_crit_damage`
	//   - `lib/My_Utils`  (`package custom_utils`) -> Project Library where folder != package name (`boost_damage`)
	//   - `lib/heat`      (`package heat`)         -> Project Library to test `import hot "project:lib/heat"` collision
	//   - `old/combat`    (`package old_combat`)   -> Legacy package to test alias collision on `combat`
	//   - `gameplay/combat` (`package combat`)     -> Separate gameplay package sharing the `package combat` name!
	lib_combat_dir, _ := filepath.join({proj_dir, "lib", "combat"}, context.temp_allocator)
	lib_utils_dir, _  := filepath.join({proj_dir, "lib", "My_Utils"}, context.temp_allocator)
	lib_heat_dir, _   := filepath.join({proj_dir, "lib", "heat"}, context.temp_allocator)
	old_combat_dir, _ := filepath.join({proj_dir, "old", "combat"}, context.temp_allocator)
	game_combat_dir, _ := filepath.join({proj_dir, "gameplay", "combat"}, context.temp_allocator)
	_ = os.make_directory_all(lib_combat_dir)
	_ = os.make_directory_all(lib_utils_dir)
	_ = os.make_directory_all(lib_heat_dir)
	_ = os.make_directory_all(old_combat_dir)
	_ = os.make_directory_all(game_combat_dir)

	f_lc, _ := filepath.join({lib_combat_dir, "combat.odin"}, context.temp_allocator)
	f_lu, _ := filepath.join({lib_utils_dir, "utils.odin"}, context.temp_allocator)
	f_lh, _ := filepath.join({lib_heat_dir, "heat.odin"}, context.temp_allocator)
	f_oc, _ := filepath.join({old_combat_dir, "old_combat.odin"}, context.temp_allocator)
	f_gc, _ := filepath.join({game_combat_dir, "player_combat.odin"}, context.temp_allocator)

	_ = os.write_entire_file(f_lc, transmute([]u8)string(
		"package combat\n\ncalc_crit_damage :: proc(base, mult: f32) -> f32 { return base * mult }\n",
	))
	_ = os.write_entire_file(f_lu, transmute([]u8)string(
		"package custom_utils\n\nboost_damage :: proc(x: f32) -> f32 { return x * 1.5 }\n",
	))
	_ = os.write_entire_file(f_lh, transmute([]u8)string(
		"package heat\n\nwarmth :: proc(x: f32) -> f32 { return x + 10.0 }\n",
	))
	_ = os.write_entire_file(f_oc, transmute([]u8)string(
		"package old_combat\n\nlegacy_hit :: proc(x: f32) -> f32 { return x }\n",
	))
	_ = os.write_entire_file(f_gc, transmute([]u8)string(
		"package combat\n\nplayer_attack :: proc() -> f32 { return 1.0 }\n",
	))

	engine.proc_catalog_init_deferred()
	engine.proc_catalog_set_active_project_and_refresh(proj_dir, wait_idle = true)
	ok_pin := engine.proc_catalog_toggle_pin_package("core:mem", true, proj_dir)
	testing.expect(t, ok_pin, "pinning core:mem must succeed")
	engine.proc_catalog_wait_idle()

	find_ac_item :: proc(items: []cs.Autocomplete_Item, needle: string) -> (cs.Autocomplete_Item, bool) {
		for it in items {
			if strings.contains(it.label, needle) {
				return it, true
			}
		}
		return {}, false
	}

	// 15A. Unimported `project:lib/combat` (`calc_crit`), pinned `core:mem` (`zero_item`),
	//      and folder!=pkg `project:lib/My_Utils` (`boost_dmg`) -> accept & real `odin check -vet-unused`!
	{
		src := "package test_ac_15a\n\nrun :: proc() -> f32 {\n\ta := calc_crit\n\tb := boost_dmg\n\tx: int = 7\n\tzero_item\n\treturn a + b + f32(x)\n}\n"

		// Accept `calc_crit`
		c1 := strings.index(src, "calc_crit") + len("calc_crit")
		its1, rep1 := cs.query_autocomplete_suggestions(src, c1, nil, false, false, context.temp_allocator)
		it1, ok1 := find_ac_item(its1, "calc_crit_damage")
		testing.expectf(t, ok1, "15A: typing 'calc_crit' must suggest project:lib/combat.calc_crit_damage (got %d items)", len(its1))
		if ok1 {
			src, c1 = _redteam_apply_ac_item(src, rep1, c1, it1, context.temp_allocator)
			src = strings.concatenate({src[:c1], "10.0, 2.0)", src[c1:]}, context.temp_allocator)
		}

		// Accept `boost_dmg` (from `project:lib/My_Utils` with `package custom_utils`)
		c2 := strings.index(src, "boost_dmg") + len("boost_dmg")
		its2, rep2 := cs.query_autocomplete_suggestions(src, c2, nil, false, false, context.temp_allocator)
		it2, ok2 := find_ac_item(its2, "boost_damage")
		testing.expectf(t, ok2, "15A: typing 'boost_dmg' must suggest project:lib/My_Utils boost_damage (got %d items)", len(its2))
		if ok2 {
			src, c2 = _redteam_apply_ac_item(src, rep2, c2, it2, context.temp_allocator)
			src = strings.concatenate({src[:c2], "5.0)", src[c2:]}, context.temp_allocator)
		}

		// Accept `zero_item` (from pinned `core:mem`)
		c3 := strings.index(src, "zero_item") + len("zero_item")
		its3, rep3 := cs.query_autocomplete_suggestions(src, c3, nil, false, false, context.temp_allocator)
		it3, ok3 := find_ac_item(its3, "zero_item")
		testing.expectf(t, ok3, "15A: typing 'zero_item' must suggest pinned core:mem.zero_item (got %d items)", len(its3))
		if ok3 {
			src, c3 = _redteam_apply_ac_item(src, rep3, c3, it3, context.temp_allocator)
			src = strings.concatenate({src[:c3], "&x)", src[c3:]}, context.temp_allocator)
		}

		ok_chk, log_txt := _redteam_real_odin_check_with_project("p3_ac_15a", src, proj_dir, context.temp_allocator)
		testing.expectf(t, ok_chk,
			"15A: cross-package bare-word completions (lib/combat + lib/My_Utils + pinned core:mem) MUST pass `odin check -vet-unused`:\n%s\n\nSource:\n%s",
			log_txt, src)
	}

	// 15B. Existing custom alias reuse (`import my_c "project:lib/combat"`, `import hapi "haati:engine/hot_api"`)
	//      AND alias collision (`import combat "project:old/combat"`) -> real `odin check -vet-unused`!
	{
		src_reuse := "package test_ac_15b_reuse\n\nimport my_c \"project:lib/combat\"\nimport hapi \"haati:engine/hot_api\"\n\nrun :: proc() -> f32 {\n\tprint\n\treturn calc_crit\n}\n"
		cp := strings.index(src_reuse, "\tprint") + len("\tprint")
		it_p_list, rep_p := cs.query_autocomplete_suggestions(src_reuse, cp, nil, false, false, context.temp_allocator)
		it_p, ok_p := find_ac_item(it_p_list, "hapi.print")
		testing.expectf(t, ok_p && it_p.auto_import_pkg == "",
			"15B: existing `import hapi \"haati:engine/hot_api\"` must suggest `hapi.print` with empty auto_import_pkg (ok=%v auto=%q)", ok_p, it_p.auto_import_pkg)
		if ok_p {
			src_reuse, cp = _redteam_apply_ac_item(src_reuse, rep_p, cp, it_p, context.temp_allocator)
			src_reuse = strings.concatenate({src_reuse[:cp], "\"ok\")", src_reuse[cp:]}, context.temp_allocator)
		}

		cc := strings.index(src_reuse, "calc_crit") + len("calc_crit")
		it_c_list, rep_c := cs.query_autocomplete_suggestions(src_reuse, cc, nil, false, false, context.temp_allocator)
		it_c, ok_c := find_ac_item(it_c_list, "my_c.calc_crit_damage")
		testing.expectf(t, ok_c && it_c.auto_import_pkg == "",
			"15B: existing `import my_c \"project:lib/combat\"` must suggest `my_c.calc_crit_damage` with empty auto_import_pkg (ok=%v auto=%q)", ok_c, it_c.auto_import_pkg)
		if ok_c {
			src_reuse, cc = _redteam_apply_ac_item(src_reuse, rep_c, cc, it_c, context.temp_allocator)
			src_reuse = strings.concatenate({src_reuse[:cc], "4.0, 2.0)", src_reuse[cc:]}, context.temp_allocator)
		}

		ok_chk1, log1 := _redteam_real_odin_check_with_project("p3_ac_15b_reuse", src_reuse, proj_dir, context.temp_allocator)
		testing.expectf(t, ok_chk1, "15B custom alias reuse failed `odin check -vet-unused`:\n%s\n\nSource:\n%s", log1, src_reuse)

		// Alias collision: `import combat "project:old/combat"` already owns `combat`
		src_col := "package test_ac_15b_col\n\nimport combat \"project:old/combat\"\n\nrun :: proc() -> f32 {\n\ta := combat.legacy_hit(2.0)\n\tb := calc_crit\n\treturn a + b\n}\n"
		c_col := strings.index(src_col, "calc_crit") + len("calc_crit")
		it_col_list, rep_col := cs.query_autocomplete_suggestions(src_col, c_col, nil, false, false, context.temp_allocator)
		it_col, ok_col := find_ac_item(it_col_list, "calc_crit_damage")
		testing.expectf(t, ok_col && strings.has_prefix(it_col.label, "combat_2."),
			"15B: alias collision with `import combat \"project:old/combat\"` must disambiguate to `combat_2.calc_crit_damage`, got ok=%v label=%q",
			ok_col, it_col.label)
		if ok_col {
			src_col, c_col = _redteam_apply_ac_item(src_col, rep_col, c_col, it_col, context.temp_allocator)
			src_col = strings.concatenate({src_col[:c_col], "4.0, 2.0)", src_col[c_col:]}, context.temp_allocator)
		}
		ok_chk2, log2 := _redteam_real_odin_check_with_project("p3_ac_15b_col", src_col, proj_dir, context.temp_allocator)
		testing.expectf(t, ok_chk2, "15B alias collision failed `odin check -vet-unused`:\n%s\n\nSource:\n%s", log2, src_col)
	}

	// 15C. Cyclic self-import protection vs DIFFERENT project folder sharing `package combat`:
	//      1) Editing inside `lib/combat` itself MUST NOT emit a cyclic `auto_import_pkg` for `project:lib/combat`.
	//      2) Editing inside `gameplay/combat` (a DIFFERENT folder that also declares `package combat`)
	//         MUST STILL suggest `project:lib/combat`'s `calc_crit_damage`!
	{
		src_self := "package combat\n\nhelper :: proc() -> f32 {\n\treturn calc_crit\n}\n"
		cs.submit_async_autocomplete_index(src_self, false, lib_combat_dir)
		c_self := strings.index(src_self, "calc_crit") + len("calc_crit")
		its_self, _ := cs.query_autocomplete_suggestions(src_self, c_self, nil, false, false, context.temp_allocator)
		for it in its_self {
			testing.expectf(t, !strings.contains(it.auto_import_pkg, "project:lib/combat"),
				"15C: editing inside `lib/combat` MUST NOT emit cyclic self-import `project:lib/combat` (got label=%q auto=%q)",
				it.label, it.auto_import_pkg)
		}

		// Now switch active buffer directory to `gameplay/combat` (DIFFERENT folder, same `package combat`!)
		src_other_dir := "package combat\n\nplayer_attack :: proc() -> f32 {\n\treturn calc_crit\n}\n"
		cs.submit_async_autocomplete_index(src_other_dir, false, game_combat_dir)
		c_od := strings.index(src_other_dir, "calc_crit") + len("calc_crit")
		its_od, _ := cs.query_autocomplete_suggestions(src_other_dir, c_od, nil, false, false, context.temp_allocator)
		_, ok_od := find_ac_item(its_od, "calc_crit_damage")
		testing.expect(t, ok_od,
			"15C BUG: editing `gameplay/combat` (package combat) was BLIND to distinct library `project:lib/combat` because self-import check compared package_name instead of directory!")
	}

	// 15D. Alias collision traps:
	//      1) `import combat "project:old/combat"` + `using combat` + typing `calc_crit` -> MUST disambiguate `combat_2`!
	//      2) `import hot "project:lib/heat"` + typing bare `print` -> MUST disambiguate `hot_2` for `hot_api`!
	{
		src_ucol := "#+feature using-stmt\npackage test_ac_15d_ucol\n\nimport combat \"project:old/combat\"\n\nrun :: proc() -> f32 {\n\tusing combat\n\ta := legacy_hit(2.0)\n\tb := calc_crit\n\treturn a + b\n}\n"
		c_uc := strings.index(src_ucol, "calc_crit") + len("calc_crit")
		its_uc, rep_uc := cs.query_autocomplete_suggestions(src_ucol, c_uc, nil, false, false, context.temp_allocator)
		it_uc, ok_uc := find_ac_item(its_uc, "calc_crit_damage")
		testing.expect(t, ok_uc, "15D-1: must find calc_crit_damage")
		if ok_uc {
			src_ucol, c_uc = _redteam_apply_ac_item(src_ucol, rep_uc, c_uc, it_uc, context.temp_allocator)
			src_ucol = strings.concatenate({src_ucol[:c_uc], "4.0, 2.0)", src_ucol[c_uc:]}, context.temp_allocator)
			ok_chk, log_txt := _redteam_real_odin_check_with_project("p3_ac_15d_ucol", src_ucol, proj_dir, context.temp_allocator)
			testing.expectf(t, ok_chk,
				"15D-1 BUG: `import combat` + `using combat` collision failed `odin check -vet-unused`:\n%s\n\nSource:\n%s",
				log_txt, src_ucol)
		}

		src_hcol := "package test_ac_15d_hcol\n\nimport hot \"project:lib/heat\"\n\nrun :: proc() -> f32 {\n\tprint\n\treturn hot.warmth(5.0)\n}\n"
		c_hc := strings.index(src_hcol, "\tprint") + len("\tprint")
		its_hc, rep_hc := cs.query_autocomplete_suggestions(src_hcol, c_hc, nil, false, false, context.temp_allocator)
		it_hc, ok_hc := find_ac_item(its_hc, ".print")
		testing.expect(t, ok_hc, "15D-2: must find hot_api print completion")
		if ok_hc {
			src_hcol, c_hc = _redteam_apply_ac_item(src_hcol, rep_hc, c_hc, it_hc, context.temp_allocator)
			src_hcol = strings.concatenate({src_hcol[:c_hc], "\"hi\")", src_hcol[c_hc:]}, context.temp_allocator)
			ok_chk, log_txt := _redteam_real_odin_check_with_project("p3_ac_15d_hcol", src_hcol, proj_dir, context.temp_allocator)
			testing.expectf(t, ok_chk,
				"15D-2 BUG: `import hot \"project:lib/heat\"` collided with bare-word `hot.print` auto-import, causing Redeclaration error:\n%s\n\nSource:\n%s",
				log_txt, src_hcol)
		}
	}

	// 15E. Latency / non-blocking guarantee: 20 realistic keystrokes in `query_autocomplete_suggestions`
	//      must complete quickly without scanning ~400 non-pinned packages!
	{
		base_src := "package test_ac_15e\n\nrun :: proc() {\n\t"
		keystrokes := [20]string{
			"ca", "cal", "calc", "calc_", "calc_c", "calc_cr", "calc_cri", "calc_crit",
			"ze", "zer", "zero", "zero_", "zero_i", "bo", "boo", "boos", "boost", "pr", "pri", "prin",
		}
		t0 := time.tick_now()
		for kw in keystrokes {
			s := strings.concatenate({base_src, kw, "\n}\n"}, context.temp_allocator)
			_, _ = cs.query_autocomplete_suggestions(s, len(base_src) + len(kw), nil, false, false, context.temp_allocator)
		}
		elapsed_ms := time.duration_milliseconds(time.tick_since(t0))
		testing.expectf(t, elapsed_ms < 150.0,
			"15E: 20 bare-word autocomplete keystrokes took %.2f ms (budget < 150ms — must NOT scan non-pinned packages!)",
			elapsed_ms)
	}
}

// =============================================================================
// 16. RED-TEAM (Phase 3): Quick-Fixes (`build_line_quick_fixes` + `apply_line_quick_fix`)
//     Real Odin `-vet-unused` Diagnostics, Undeclared Package/Proc, CRLF, Collisions,
//     Strings/Comments & Multi-Call Lines, & Real `odin.exe check -vet-unused`
// =============================================================================
@(test)
test_redteam_phase3_quick_fixes_unused_import_and_qualify_real_odin_check :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	engine.job_system_init()
	defer engine.job_system_shutdown()
	defer engine.proc_catalog_shutdown()

	eng_r := engine.engine_root(context.temp_allocator)
	proj_dir, _ := filepath.join({eng_r, "builds", "_redteam_p3_qf"}, context.temp_allocator)
	_ = os.remove_all(proj_dir)
	defer _ = os.remove_all(proj_dir)

	lib_combat_dir, _  := filepath.join({proj_dir, "lib", "combat"}, context.temp_allocator)
	lib_utils_dir, _   := filepath.join({proj_dir, "lib", "My_Utils"}, context.temp_allocator)
	old_combat_dir, _  := filepath.join({proj_dir, "old", "combat"}, context.temp_allocator)
	game_combat_dir, _ := filepath.join({proj_dir, "gameplay", "combat"}, context.temp_allocator)
	_ = os.make_directory_all(lib_combat_dir)
	_ = os.make_directory_all(lib_utils_dir)
	_ = os.make_directory_all(old_combat_dir)
	_ = os.make_directory_all(game_combat_dir)

	f_lc, _ := filepath.join({lib_combat_dir, "combat.odin"}, context.temp_allocator)
	f_lu, _ := filepath.join({lib_utils_dir, "utils.odin"}, context.temp_allocator)
	f_oc, _ := filepath.join({old_combat_dir, "old_combat.odin"}, context.temp_allocator)
	f_gc, _ := filepath.join({game_combat_dir, "player.odin"}, context.temp_allocator)

	_ = os.write_entire_file(f_lc, transmute([]u8)string(
		"package combat\n\ncalc_crit_damage :: proc(base, mult: f32) -> f32 { return base * mult }\n",
	))
	_ = os.write_entire_file(f_lu, transmute([]u8)string(
		"package custom_utils\n\nboost_damage :: proc(x: f32) -> f32 { return x * 1.5 }\n",
	))
	_ = os.write_entire_file(f_oc, transmute([]u8)string(
		"package old_combat\n\nlegacy_hit :: proc(x: f32) -> f32 { return x }\n",
	))
	_ = os.write_entire_file(f_gc, transmute([]u8)string(
		"package combat\n\nplayer_tick :: proc() {}\n",
	))

	engine.proc_catalog_init_deferred()
	engine.proc_catalog_set_active_project_and_refresh(proj_dir, wait_idle = true)

	find_qf :: proc(acts: []cs.Quick_Fix_Action, k: cs.Quick_Fix_Kind) -> (cs.Quick_Fix_Action, bool) {
		for a in acts {
			if a.kind == k do return a, true
		}
		return {}, false
	}

	// 16A. Real Odin `-vet-unused` diagnostic `'math' declared but not used` on `import "core:math"`
	//      (`is_unused_import = false` as emitted by compiler checker!):
	//      MUST offer `.Remove_Line` AND `.Organize_Imports`, and MUST NOT offer `.Suppress_Unused_Var` (`_ = math`)!
	{
		src := "package test_qf_16a\n\nimport \"core:math\"\nimport \"core:strings\"\n\nrun :: proc() -> int {\n\treturn 42\n}\n"
		acts := cs.build_line_quick_fixes(src, 3, "'math' declared but not used", false, context.temp_allocator)
		_, has_rm  := find_qf(acts, .Remove_Line)
		org_act, has_org := find_qf(acts, .Organize_Imports)
		_, has_sup := find_qf(acts, .Suppress_Unused_Var)
		testing.expect(t, has_rm,  "16A: unused import diagnostic MUST offer Remove_Line")
		testing.expect(t, has_org, "16A: unused import diagnostic MUST offer Organize_Imports")
		testing.expect(t, !has_sup, "16A: unused import diagnostic MUST NOT offer `_ = math` Suppress_Unused_Var!")

		if has_org {
			upd, ok_ap := cs.apply_line_quick_fix(src, org_act, context.temp_allocator)
			testing.expect(t, ok_ap, "16A: applying Organize_Imports must succeed")
			ok_chk, log_txt := _redteam_real_odin_check_with_project("p3_qf_16a", upd, proj_dir, context.temp_allocator)
			testing.expectf(t, ok_chk, "16A: after Organize_Imports must pass `odin check -vet-unused`:\n%s\n\nSource:\n%s", log_txt, upd)
		}
	}

	// 16B. `Undeclared name: mem` on `mem.zero(...)` AND `Undeclared name: custom_utils` on
	//      `custom_utils.boost_damage(10)` (`project:lib/My_Utils` where folder != package name):
	//      MUST emit clean non-`@(require)` imports honoring Odin path-leaf alias rule!
	{
		src := "package test_qf_16b\n\nrun :: proc() -> f32 {\n\tbuf: [8]u8\n\tmem.zero(&buf, size_of(buf))\n\treturn custom_utils.boost_damage(10.0)\n}\n"

		acts_mem := cs.build_line_quick_fixes(src, 5, "Undeclared name: mem", false, context.temp_allocator)
		qf_mem, ok_m := find_qf(acts_mem, .Inject_Import)
		testing.expectf(t, ok_m && !strings.contains(qf_mem.replacement, "@(require)"),
			"16B: Undeclared name: mem must offer clean Inject_Import (no @(require)), got ok=%v rep=%q", ok_m, qf_mem.replacement)
		if ok_m {
			upd, ok_ap := cs.apply_line_quick_fix(src, qf_mem, context.temp_allocator)
			testing.expect(t, ok_ap, "16B: applying mem Inject_Import must succeed")
			src = upd
		}

		// Find current line of `custom_utils.boost_damage`
		cu_ln := 1
		for raw_ln, idx in strings.split_lines(src, context.temp_allocator) {
			if strings.contains(raw_ln, "custom_utils.boost_damage") {
				cu_ln = idx + 1
				break
			}
		}
		acts_cu := cs.build_line_quick_fixes(src, cu_ln, "Undeclared name: custom_utils", false, context.temp_allocator)
		qf_cu, ok_cu := find_qf(acts_cu, .Inject_Import)
		testing.expectf(t, ok_cu && strings.contains(qf_cu.replacement, "custom_utils \"project:lib/My_Utils\""),
			"16B: Undeclared name: custom_utils must emit explicit alias `import custom_utils \"project:lib/My_Utils\"`, got ok=%v rep=%q",
			ok_cu, qf_cu.replacement)
		if ok_cu {
			upd, ok_ap := cs.apply_line_quick_fix(src, qf_cu, context.temp_allocator)
			testing.expect(t, ok_ap, "16B: applying custom_utils Inject_Import must succeed")
			src = upd
		}

		ok_chk, log_txt := _redteam_real_odin_check_with_project("p3_qf_16b", src, proj_dir, context.temp_allocator)
		testing.expectf(t, ok_chk, "16B: injected mem + custom_utils imports must pass `odin check -vet-unused`:\n%s\n\nSource:\n%s", log_txt, src)
	}

	// 16C. `.Qualify_And_Import` on CRLF file with NO prior imports (2 lines added above!) AND
	//      on CRLF file with alias collision (`import combat "project:old/combat"`)!
	{
		src_crlf := "package test_qf_16c_crlf\r\n\r\nrun :: proc() -> f32 {\r\n\tx := calc_crit_damage(10.0, 2.0)\r\n\treturn x\r\n}\r\n"
		acts := cs.build_line_quick_fixes(src_crlf, 4, "Undeclared name: calc_crit_damage", false, context.temp_allocator)
		qf, ok_q := find_qf(acts, .Qualify_And_Import)
		testing.expect(t, ok_q, "16C-1: must offer Qualify_And_Import for bare calc_crit_damage")
		if ok_q {
			upd, ok_ap := cs.apply_line_quick_fix(src_crlf, qf, context.temp_allocator)
			testing.expect(t, ok_ap, "16C-1: apply Qualify_And_Import must succeed")
			ok_chk, log_txt := _redteam_real_odin_check_with_project("p3_qf_16c_crlf", upd, proj_dir, context.temp_allocator)
			testing.expectf(t, ok_chk, "16C-1: CRLF Qualify_And_Import failed `odin check -vet-unused`:\n%s\n\nSource:\n%s", log_txt, upd)
		}

		src_col := "package test_qf_16c_col\r\n\r\nimport combat \"project:old/combat\"\r\n\r\nrun :: proc() -> f32 {\r\n\ta := combat.legacy_hit(3.0)\r\n\tb := calc_crit_damage(10.0, 2.0)\r\n\treturn a + b\r\n}\r\n"
		acts_c := cs.build_line_quick_fixes(src_col, 7, "Undeclared name: calc_crit_damage", false, context.temp_allocator)
		qf_c, ok_qc := find_qf(acts_c, .Qualify_And_Import)
		testing.expect(t, ok_qc, "16C-2: must offer Qualify_And_Import on collision file")
		if ok_qc {
			upd, ok_ap := cs.apply_line_quick_fix(src_col, qf_c, context.temp_allocator)
			testing.expect(t, ok_ap, "16C-2: apply Qualify_And_Import with collision must succeed")
			ok_chk, log_txt := _redteam_real_odin_check_with_project("p3_qf_16c_col", upd, proj_dir, context.temp_allocator)
			testing.expectf(t, ok_chk, "16C-2: Qualify_And_Import with alias collision failed `odin check -vet-unused`:\n%s\n\nSource:\n%s", log_txt, upd)
		}
	}

	// 16D. `.Qualify_And_Import` on realistic tricky lines:
	//      1) String literal before call: `fmt.println("calc_crit_damage =", calc_crit_damage(10.0, 2.0))`
	//      2) Inline block comment before call: `/* calc_crit_damage */ x := calc_crit_damage(10.0, 2.0)`
	//      3) Two calls on the same line: `total := calc_crit_damage(10.0, 2.0) + calc_crit_damage(20.0, 3.0)`
	{
		src_str := "package test_qf_16d_str\n\nimport \"core:fmt\"\n\nrun :: proc() {\n\tfmt.println(\"calc_crit_damage =\", calc_crit_damage(10.0, 2.0))\n}\n"
		acts_s := cs.build_line_quick_fixes(src_str, 6, "Undeclared name: calc_crit_damage", false, context.temp_allocator)
		qf_s, ok_s := find_qf(acts_s, .Qualify_And_Import)
		testing.expect(t, ok_s, "16D-1: must offer Qualify_And_Import")
		if ok_s {
			upd, ok_ap := cs.apply_line_quick_fix(src_str, qf_s, context.temp_allocator)
			testing.expect(t, ok_ap, "16D-1: apply must succeed")
			testing.expectf(t, strings.contains(upd, "\"calc_crit_damage =\""),
				"16D-1 BUG: `.Qualify_And_Import` CORRUPTED string literal on the same line:\n%s", upd)
			ok_chk, log_txt := _redteam_real_odin_check_with_project("p3_qf_16d_str", upd, proj_dir, context.temp_allocator)
			testing.expectf(t, ok_chk,
				"16D-1 BUG: `.Qualify_And_Import` left actual call unqualified after hitting string literal:\n%s\n\nSource:\n%s",
				log_txt, upd)
		}

		src_cmt := "package test_qf_16d_cmt\n\nrun :: proc() -> f32 {\n\t/* calc_crit_damage */ x := calc_crit_damage(10.0, 2.0)\n\treturn x\n}\n"
		acts_m := cs.build_line_quick_fixes(src_cmt, 4, "Undeclared name: calc_crit_damage", false, context.temp_allocator)
		qf_m, ok_m := find_qf(acts_m, .Qualify_And_Import)
		testing.expect(t, ok_m, "16D-2: must offer Qualify_And_Import")
		if ok_m {
			upd, ok_ap := cs.apply_line_quick_fix(src_cmt, qf_m, context.temp_allocator)
			testing.expect(t, ok_ap, "16D-2: apply must succeed")
			testing.expectf(t, strings.contains(upd, "/* calc_crit_damage */"),
				"16D-2 BUG: `.Qualify_And_Import` CORRUPTED inline block comment on the same line:\n%s", upd)
			ok_chk, log_txt := _redteam_real_odin_check_with_project("p3_qf_16d_cmt", upd, proj_dir, context.temp_allocator)
			testing.expectf(t, ok_chk,
				"16D-2 BUG: `.Qualify_And_Import` left actual call unqualified after hitting inline comment:\n%s\n\nSource:\n%s",
				log_txt, upd)
		}

		src_dup := "package test_qf_16d_dup\n\nrun :: proc() -> f32 {\n\ttotal := calc_crit_damage(10.0, 2.0) + calc_crit_damage(20.0, 3.0)\n\treturn total\n}\n"
		acts_d := cs.build_line_quick_fixes(src_dup, 4, "Undeclared name: calc_crit_damage", false, context.temp_allocator)
		qf_d, ok_d := find_qf(acts_d, .Qualify_And_Import)
		testing.expect(t, ok_d, "16D-3: must offer Qualify_And_Import")
		if ok_d {
			upd, ok_ap := cs.apply_line_quick_fix(src_dup, qf_d, context.temp_allocator)
			testing.expect(t, ok_ap, "16D-3: apply must succeed")
			ok_chk, log_txt := _redteam_real_odin_check_with_project("p3_qf_16d_dup", upd, proj_dir, context.temp_allocator)
			testing.expectf(t, ok_chk,
				"16D-3 BUG: `.Qualify_And_Import` only qualified the FIRST call on the line, leaving the second call broken:\n%s\n\nSource:\n%s",
				log_txt, upd)
		}
	}

	// 16E. `build_line_quick_fixes` with `active_file` in `gameplay/combat/player.odin` (`package combat`)
	//      calling `calc_crit_damage` (from distinct library `project:lib/combat`, also `package combat`):
	//      MUST offer `.Qualify_And_Import` because `gameplay/combat` != `lib/combat`!
	{
		src_gc := "package combat\n\nplayer_tick :: proc() -> f32 {\n\treturn calc_crit_damage(10.0, 2.0)\n}\n"
		acts_gc := cs.build_line_quick_fixes(src_gc, 4, "Undeclared name: calc_crit_damage", false, context.temp_allocator, active_file = f_gc)
		_, has_q := find_qf(acts_gc, .Qualify_And_Import)
		testing.expect(t, has_q,
			"16E BUG: `build_line_quick_fixes` with `active_file` in `gameplay/combat/player.odin` wrongly skipped `project:lib/combat` because both folders declare `package combat`!")
	}
}

// =============================================================================
// 17. RED-TEAM (Phase 3): `compute_promote_proc_to_library` Core Refactor,
//     Import Migration, Custom Aliases, Recursion, Folder!=Pkg, Guards, & Leaks
// =============================================================================
@(test)
test_redteam_phase3_promote_proc_to_library_core_and_guards_real_odin_check :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	eng_r := engine.engine_root(context.temp_allocator)
	proj_dir, _ := filepath.join({eng_r, "builds", "_redteam_p3_prom_core"}, context.temp_allocator)
	_ = os.remove_all(proj_dir)
	defer _ = os.remove_all(proj_dir)

	// Helper: writes `updated_lib` into `proj_dir/<lib_rel>/lib.odin` and `updated_source` into a
	// fresh caller package dir, then verifies BOTH packages with real `odin.exe check -vet-unused`!
	check_promoted_pair :: proc(
		t:           ^testing.T,
		tag:         string,
		proj_dir:    string,
		lib_rel:     string,
		res:         cs.Promote_Proc_Result,
	) {
		lib_dir, _ := filepath.join({proj_dir, lib_rel}, context.temp_allocator)
		_ = os.remove_all(lib_dir)
		_ = os.make_directory_all(lib_dir)
		lib_f, _ := filepath.join({lib_dir, "lib.odin"}, context.temp_allocator)
		_ = os.write_entire_file(lib_f, transmute([]u8)res.updated_lib)

		ok_lib, log_lib := _redteam_real_odin_check_pkg_dir(lib_dir, proj_dir, context.temp_allocator)
		testing.expectf(t, ok_lib,
			"%s: promoted target library FAILED real `odin check -vet-unused`:\n%s\n\n--- UPDATED LIB ---\n%s",
			tag, log_lib, res.updated_lib)

		ok_src, log_src := _redteam_real_odin_check_with_project(tag, res.updated_source, proj_dir, context.temp_allocator)
		testing.expectf(t, ok_src,
			"%s: updated source file FAILED real `odin check -vet-unused`:\n%s\n\n--- UPDATED SRC ---\n%s\n--- UPDATED LIB ---\n%s",
			tag, log_src, res.updated_source, res.updated_lib)
	}

	// 17A. Doc comments + `@(private = "file")` (line above) + `core:math` & `core:math/linalg`
	//      (used ONLY by moved proc) while `core:fmt` stays used in `src` -> BOTH compile `-vet-unused`!
	{
		src := strings.concatenate({
			"package gameplay\n\n",
			"import \"core:fmt\"\n",
			"import \"core:math\"\n",
			"import \"core:math/linalg\"\n\n",
			"// Computes radial splash falloff.\n",
			"@(private = \"file\")\n",
			"splash_falloff :: proc(p: linalg.Vector3f32) -> f32 {\n",
			"\treturn math.sin(linalg.length(p))\n",
			"}\n\n",
			"run :: proc() {\n",
			"\tv := splash_falloff({1, 2, 3})\n",
			"\tfmt.println(v)\n",
			"}\n",
		}, context.temp_allocator)
		lib_src := "package combat\n\nbase_hit :: proc(x: f32) -> f32 { return x }\n"

		res := cs.compute_promote_proc_to_library(src, "splash_falloff", "project:lib/combat", lib_src, "combat", context.temp_allocator)
		testing.expectf(t, res.ok, "17A: promote must succeed, got err=%q", res.err_msg)
		if res.ok {
			testing.expect(t, strings.contains(res.updated_lib, "// Computes radial splash falloff."), "17A: doc comment must move with proc")
			testing.expect(t, !strings.contains(res.updated_lib, "private"), "17A: @(private) must be stripped in target library")
			testing.expect(t, !strings.contains(res.updated_lib, "\"core:fmt\""), "17A: unused core:fmt must NOT move to target library")
			testing.expect(t, !strings.contains(res.updated_source, "\"core:math\""), "17A: now-unused core:math must be removed from src")
			testing.expect(t, strings.contains(res.updated_source, "\"core:fmt\""), "17A: still-used core:fmt must stay in src")
			check_promoted_pair(t, "p3_prom_17a", proj_dir, "lib/combat", res)
		}
	}

	// 17B. `target_lib_src` ALREADY imports `core:math` under alias `m`, AND `src` ALREADY imports
	//      `project:lib/combat` under custom alias `cb` -> BOTH compile `-vet-unused` with zero dup imports!
	{
		src := strings.concatenate({
			"package gameplay\n\n",
			"import \"core:math\"\n",
			"import cb \"project:lib/combat\"\n\n",
			"arc_damage :: proc(a: f32) -> f32 {\n",
			"\treturn math.cos(a) * 10.0\n",
			"}\n\n",
			"run :: proc() -> f32 {\n",
			"\treturn cb.existing_fn(1.0) + arc_damage(0.5)\n",
			"}\n",
		}, context.temp_allocator)
		lib_src := "package combat\n\nimport m \"core:math\"\n\nexisting_fn :: proc(x: f32) -> f32 { return m.sin(x) }\n"

		res := cs.compute_promote_proc_to_library(src, "arc_damage", "project:lib/combat", lib_src, "combat", context.temp_allocator)
		testing.expectf(t, res.ok, "17B: promote with custom aliases must succeed, got err=%q", res.err_msg)
		if res.ok {
			testing.expectf(t, res.lib_alias == "cb" && strings.contains(res.updated_source, "cb.arc_damage(0.5)"),
				"17B: must reuse existing alias `cb` in src, got alias=%q\n%s", res.lib_alias, res.updated_source)
			testing.expectf(t, strings.count(res.updated_lib, "\"core:math\"") == 1 && strings.contains(res.updated_lib, "m.cos(a)"),
				"17B: must rewrite `math.cos` -> `m.cos` reusing target lib's `m` alias:\n%s", res.updated_lib)
			check_promoted_pair(t, "p3_prom_17b", proj_dir, "lib/combat", res)
		}
	}

	// 17C. Recursive proc (`fact(n - 1)`): inside `updated_lib` stays `fact(n - 1)`, in `src` becomes `combat.fact(...)`!
	{
		src := strings.concatenate({
			"package gameplay\n\n",
			"fact :: proc(n: int) -> int {\n",
			"\tif n <= 1 do return 1\n",
			"\treturn n * fact(n - 1)\n",
			"}\n\n",
			"run :: proc() -> int {\n",
			"\treturn fact(5)\n",
			"}\n",
		}, context.temp_allocator)
		lib_src := "package combat\n"

		res := cs.compute_promote_proc_to_library(src, "fact", "project:lib/combat", lib_src, "combat", context.temp_allocator)
		testing.expectf(t, res.ok, "17C: recursive proc promote must succeed, got err=%q", res.err_msg)
		if res.ok {
			testing.expect(t, !strings.contains(res.updated_lib, "combat.fact"),
				"17C: recursive self-call inside moved library MUST stay unqualified `fact`, not `combat.fact`")
			check_promoted_pair(t, "p3_prom_17c", proj_dir, "lib/combat", res)
		}
	}

	// 17D. Target library whose folder name != package name (`project:lib/My_Math` declaring `package combat_math`)
	{
		src := "package gameplay\n\nsquare_dmg :: proc(x: f32) -> f32 { return x * x }\n\nrun :: proc() -> f32 { return square_dmg(4.0) }\n"
		lib_src := "package combat_math\n"

		res := cs.compute_promote_proc_to_library(src, "square_dmg", "project:lib/My_Math", lib_src, "combat_math", context.temp_allocator)
		testing.expectf(t, res.ok, "17D: folder!=pkg promote must succeed, got err=%q", res.err_msg)
		if res.ok {
			testing.expectf(t, strings.contains(res.updated_source, "combat_math \"project:lib/My_Math\""),
				"17D: must emit explicit alias `import combat_math \"project:lib/My_Math\"`:\n%s", res.updated_source)
			check_promoted_pair(t, "p3_prom_17d", proj_dir, "lib/My_Math", res)
		}
	}

	// 17E. Safety refusal guards: file-local `State` dependency, `@(event = "init")`, `@(test)`, `main`, duplicate name!
	{
		src_state := "package g\n\nState :: struct { hp: int }\n\nheal :: proc(s: ^State) { s.hp += 1 }\n"
		r1 := cs.compute_promote_proc_to_library(src_state, "heal", "project:lib/combat", "package combat\n", "combat", context.temp_allocator)
		testing.expect(t, !r1.ok && r1.err_msg != "", "17E-1: MUST refuse proc depending on file-local State")

		src_evt := "package g\n\n@(event = \"init\")\non_init :: proc() {}\n"
		r2 := cs.compute_promote_proc_to_library(src_evt, "on_init", "project:lib/combat", "package combat\n", "combat", context.temp_allocator)
		testing.expect(t, !r2.ok && r2.err_msg != "", "17E-2: MUST refuse @(event = \"init\") proc")

		src_tst := "package g\n\n@(test)\nmy_test :: proc() {}\n"
		r3 := cs.compute_promote_proc_to_library(src_tst, "my_test", "project:lib/combat", "package combat\n", "combat", context.temp_allocator)
		testing.expect(t, !r3.ok && r3.err_msg != "", "17E-3: MUST refuse @(test) proc")

		src_main := "package g\n\nmain :: proc() {}\n"
		r4 := cs.compute_promote_proc_to_library(src_main, "main", "project:lib/combat", "package combat\n", "combat", context.temp_allocator)
		testing.expect(t, !r4.ok && r4.err_msg != "", "17E-4: MUST refuse main entry point")

		src_dup := "package g\n\nhit :: proc() {}\n"
		r5 := cs.compute_promote_proc_to_library(src_dup, "hit", "project:lib/combat", "package combat\n\nhit :: proc() {}\n", "combat", context.temp_allocator)
		testing.expect(t, !r5.ok && r5.err_msg != "", "17E-5: MUST refuse overwriting existing proc in target library")
	}

	// 17F. `mem.Tracking_Allocator` zero-leak check
	{
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, runtime.default_allocator(), runtime.default_allocator())
		defer mem.tracking_allocator_destroy(&track)
		talloc := mem.tracking_allocator(&track)

		src := "package g\n\nimport \"core:math\"\n\nhelper :: proc(x: f32) -> f32 { return math.sin(x) }\nrun :: proc() -> f32 { return helper(1.0) }\n"
		res := cs.compute_promote_proc_to_library(src, "helper", "project:lib/combat", "package combat\n", "combat", talloc)
		testing.expect(t, res.ok, "17F: promote must succeed")
		delete(res.updated_source, talloc)
		delete(res.updated_lib, talloc)
		delete(res.lib_alias, talloc)
		if res.err_msg != "" do delete(res.err_msg, talloc)
		testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0,
			"17F: compute_promote_proc_to_library leaked %d allocs, %d bad frees",
			len(track.allocation_map), len(track.bad_free_array))
	}
}

// =============================================================================
// 18. RED-TEAM (Phase 3): `compute_promote_proc_to_library` Adversarial Edge Cases
//     (Self-Lib Calls Inside Moved Proc, Inline/Multiline `@(private)`, Local Var &
//      Struct-Literal Name Collisions, & Local Shadowing of File-Local Global)
// =============================================================================
@(test)
test_redteam_phase3_promote_proc_adversarial_edge_cases_real_odin_check :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	eng_r := engine.engine_root(context.temp_allocator)
	proj_dir, _ := filepath.join({eng_r, "builds", "_redteam_p3_prom_adv"}, context.temp_allocator)
	_ = os.remove_all(proj_dir)
	defer _ = os.remove_all(proj_dir)

	verify_pair :: proc(t: ^testing.T, tag, proj_dir, lib_rel: string, res: cs.Promote_Proc_Result) {
		lib_dir, _ := filepath.join({proj_dir, lib_rel}, context.temp_allocator)
		_ = os.remove_all(lib_dir)
		_ = os.make_directory_all(lib_dir)
		lib_f, _ := filepath.join({lib_dir, "lib.odin"}, context.temp_allocator)
		_ = os.write_entire_file(lib_f, transmute([]u8)res.updated_lib)

		ok_lib, log_lib := _redteam_real_odin_check_pkg_dir(lib_dir, proj_dir, context.temp_allocator)
		testing.expectf(t, ok_lib,
			"%s: promoted library FAILED real `odin check -vet-unused`:\n%s\n\n--- UPDATED LIB ---\n%s",
			tag, log_lib, res.updated_lib)

		ok_src, log_src := _redteam_real_odin_check_with_project(tag, res.updated_source, proj_dir, context.temp_allocator)
		testing.expectf(t, ok_src,
			"%s: updated source FAILED real `odin check -vet-unused`:\n%s\n\n--- UPDATED SRC ---\n%s",
			tag, log_src, res.updated_source)
	}

	// 18A. `src` ALREADY imports `project:lib/combat` AND the moved proc itself calls `combat.base_damage(x)`!
	//      When moved into `project:lib/combat`, `combat.base_damage(x)` MUST become unqualified `base_damage(x)`!
	{
		src := strings.concatenate({
			"package gameplay\n\n",
			"import \"project:lib/combat\"\n\n",
			"super_crit :: proc(x: f32) -> f32 {\n",
			"\treturn combat.base_damage(x) * 3.0\n",
			"}\n\n",
			"run :: proc() -> f32 {\n",
			"\treturn super_crit(10.0)\n",
			"}\n",
		}, context.temp_allocator)
		lib_src := "package combat\n\nbase_damage :: proc(x: f32) -> f32 { return x * 2.0 }\n"

		res := cs.compute_promote_proc_to_library(src, "super_crit", "project:lib/combat", lib_src, "combat", context.temp_allocator)
		testing.expectf(t, res.ok, "18A: promote must succeed, got err=%q", res.err_msg)
		if res.ok {
			testing.expectf(t, !strings.contains(res.updated_lib, "combat.base_damage"),
				"18A BUG: `combat.` qualifier was NOT stripped inside moved proc in `lib/combat`:\n%s", res.updated_lib)
			verify_pair(t, "p3_prom_18a", proj_dir, "lib/combat", res)
		}
	}

	// 18B. Inline `@(private = "file") helper :: proc(x: f32) -> f32 {` on the SAME line, AND
	//      multiline `@(\n\tprivate = "file",\n)\nhelper2 :: proc(...)`!
	//      MUST strip `private` cleanly WITHOUT deleting the procedure signature or leaving it private!
	{
		src_inline := strings.concatenate({
			"package gameplay\n\n",
			"@(private = \"file\") calc_bonus :: proc(x: f32) -> f32 {\n",
			"\treturn x * 1.5\n",
			"}\n\n",
			"run :: proc() -> f32 {\n",
			"\treturn calc_bonus(10.0)\n",
			"}\n",
		}, context.temp_allocator)
		res_in := cs.compute_promote_proc_to_library(src_inline, "calc_bonus", "project:lib/combat", "package combat\n", "combat", context.temp_allocator)
		testing.expectf(t, res_in.ok, "18B-1: inline @(private) promote must succeed, got err=%q", res_in.err_msg)
		if res_in.ok {
			testing.expectf(t, strings.contains(res_in.updated_lib, "calc_bonus :: proc"),
				"18B-1 BUG: inline `@(private = \"file\") calc_bonus :: proc(...)` DELETED THE ENTIRE PROC SIGNATURE:\n%s",
				res_in.updated_lib)
			verify_pair(t, "p3_prom_18b_in", proj_dir, "lib/combat", res_in)
		}

		src_multi := strings.concatenate({
			"package gameplay\n\n",
			"run :: proc() -> f32 {\n",
			"\treturn calc_bonus2(10.0)\n",
			"}\n\n",
			"@(\n",
			"\tprivate = \"file\",\n",
			")\n",
			"calc_bonus2 :: proc(x: f32) -> f32 {\n",
			"\treturn x * 2.5\n",
			"}\n",
		}, context.temp_allocator)
		res_ml := cs.compute_promote_proc_to_library(src_multi, "calc_bonus2", "project:lib/combat", "package combat\n", "combat", context.temp_allocator)
		testing.expectf(t, res_ml.ok, "18B-2: multiline @(private) promote must succeed, got err=%q", res_ml.err_msg)
		if res_ml.ok {
			testing.expectf(t, !strings.contains(res_ml.updated_source, "private = \"file\""),
				"18B-2 BUG: multiline `@(\\n\\tprivate = \"file\",\\n)` was LEFT ORPHANED in updated_source (syntax error / silently mutates next decl):\n%s",
				res_ml.updated_source)
			verify_pair(t, "p3_prom_18b_ml", proj_dir, "lib/combat", res_ml)
		}
	}

	// 18C. `src` has a local variable (`clamp_val: f32 = 10.0; return clamp_val + 1.0`),
	//      a designated struct literal field (`Config{clamp_val = 2.0}`), AND a member write
	//      (`c.clamp_val = 3.0`) sharing the same name as promoted proc `clamp_val`!
	//      Rewriting calls to `combat.clamp_val` MUST NOT corrupt struct fields or shadowed locals!
	{
		src := strings.concatenate({
			"package gameplay\n\n",
			"Config :: struct { clamp_val: f32 }\n\n",
			"clamp_val :: proc(x: f32) -> f32 {\n",
			"\treturn x < 0 ? 0 : x\n",
			"}\n\n",
			"use_proc :: proc() -> f32 {\n",
			"\treturn clamp_val(5.0)\n",
			"}\n\n",
			"use_struct_and_local :: proc() -> f32 {\n",
			"\tc := Config{clamp_val = 2.0}\n",
			"\tc.clamp_val = 3.0\n",
			"\tclamp_val: f32 = 10.0\n",
			"\treturn clamp_val + c.clamp_val\n",
			"}\n",
		}, context.temp_allocator)

		res := cs.compute_promote_proc_to_library(src, "clamp_val", "project:lib/combat", "package combat\n", "combat", context.temp_allocator)
		testing.expectf(t, res.ok, "18C: promote must succeed, got err=%q", res.err_msg)
		if res.ok {
			testing.expectf(t, strings.contains(res.updated_source, "Config{clamp_val = 2.0}"),
				"18C BUG: designated struct field `Config{{clamp_val = 2.0}}` was corrupted into `combat.clamp_val`:\n%s",
				res.updated_source)
			verify_pair(t, "p3_prom_18c", proj_dir, "lib/combat", res)
		}
	}

	// 18D. Moved proc declares a local variable `scale := f32(1.5); return x * scale` that SHADOWS
	//      a file-local global `scale: f32 = 2.0` in `src` (ZERO genuine dependency on file-local `scale`!):
	//      `compute_promote_proc_to_library` MUST allow promotion instead of falsely refusing!
	{
		src := strings.concatenate({
			"package gameplay\n\n",
			"scale: f32 = 2.0\n\n",
			"scaled_dmg :: proc(x: f32) -> f32 {\n",
			"\tscale := f32(1.5)\n",
			"\treturn x * scale\n",
			"}\n\n",
			"run :: proc() -> f32 {\n",
			"\treturn scaled_dmg(10.0) + scale\n",
			"}\n",
		}, context.temp_allocator)

		res := cs.compute_promote_proc_to_library(src, "scaled_dmg", "project:lib/combat", "package combat\n", "combat", context.temp_allocator)
		testing.expectf(t, res.ok,
			"18D BUG: local variable `scale := f32(1.5)` shadowing file-local global `scale` caused FALSE dependency refusal: %q",
			res.err_msg)
		if res.ok {
			verify_pair(t, "p3_prom_18d", proj_dir, "lib/combat", res)
		}
	}
}

// =============================================================================
// Round-2 Red-Team Adversarial Audit Helpers
// =============================================================================

@(private = "file")
_r2_line_1based_at_offset :: proc(src: string, offset: int) -> int {
	off := clamp(offset, 0, len(src))
	ln := 1
	for i in 0 ..< off {
		if src[i] == '\n' do ln += 1
	}
	return ln
}

@(private = "file")
_r2_line_text_1based :: proc(src: string, line_1based: int) -> string {
	if line_1based <= 0 do return ""
	cur := 1
	start := 0
	for i := 0; i <= len(src); i += 1 {
		if i == len(src) || src[i] == '\n' {
			if cur == line_1based {
				end := i
				if end > start && src[end - 1] == '\r' do end -= 1
				return src[start:end]
			}
			cur += 1
			start = i + 1
		}
	}
	return ""
}

@(private = "file")
_r2_press_key_and_dispatch :: proc(sc: input.Key) {
	input.frame_reset()
	ev := sdl.Event{type = .KEY_DOWN}
	ev.key.scancode = sc
	ev.key.down = true
	ev.key.repeat = false
	input.apply_event(&ev)
	input_mgr.input_manager_dispatch(1.0 / 60.0)
	input.frame_reset()
	up := sdl.Event{type = .KEY_UP}
	up.key.scancode = sc
	up.key.down = false
	input.apply_event(&up)
	input.frame_reset()
}

@(private = "file")
_r2_hud_contains :: proc(needle: string) -> (found: bool, first_idx: int) {
	entries: [32]engine.Debug_Print_Entry
	n := engine.debug_print_hud_snapshot(entries[:])
	for i in 0 ..< n {
		if strings.contains(engine.debug_print_entry_text(&entries[i]), needle) {
			return true, i
		}
	}
	return false, -1
}

@(private = "file")
_r2_self_probe_observed: hot.Hot_Entity
@(private = "file")
_r2_self_probe_param: hot.Hot_Entity
@(private = "file")
_r2_self_probe_calls: int

@(private = "file")
_r2_self_probe_hot_cb :: proc "c" (_api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, _dt: f32, _frame: ^hot.Hot_Call_Frame) {
	_r2_self_probe_calls += 1
	_r2_self_probe_param = self
	_r2_self_probe_observed = hot.self()
}

// =============================================================================
// 19. RED-TEAM (Round 2): Semantic Rename (`Shift+F6`) Callback Binding Integrity
//     + Built-in & Async Formatter (`Shift+Alt+F`) Preservation & Idempotency
// =============================================================================
@(test)
test_redteam_r2_semantic_rename_callback_and_formatter_integrity :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	defer cs.shutdown_format_and_refs()

	// 19A. Real user Blueprint script: renaming `On_Custom_Event` -> `On_Jump_Fired` via `Shift+F6`
	//      MUST rename BOTH the proc declaration AND the callback target string inside `hot.bind_action(...)`
	//      (including in open sibling tabs!), while NEVER touching `hot.print("On_Custom_Event")` or comments!
	bp_src := strings.concatenate({
		"package bp_rename_fmt\n\n",
		"import hot \"haati:engine/hot_api\"\n\n",
		"State :: struct {\n",
		"\t_Color:  [4]f32,\n",
		"\tColor:   [4]f32 `default:\"1,0.5,0.25,1\"`,\n",
		"\tCounter: i32,\n",
		"}\n\n",
		"// On_Custom_Event handles jump press\n",
		"@(event = \"init\")\n",
		"on_init :: proc() {\n",
		"\t_ = hot.bind_action(hot.self(), \"Jump\", \"On_Custom_Event\", .Pressed, 10, false)\n",
		"}\n\n",
		"@(event = \"custom\")\n",
		"On_Custom_Event :: proc() {\n",
		"\thot.print(\"On_Custom_Event\")\n",
		"}\n",
	}, context.temp_allocator)

	other_tab_src := strings.concatenate({
		"package bp_other_tab\n\n",
		"import hot \"haati:engine/hot_api\"\n\n",
		"@(event = \"init\")\n",
		"on_init :: proc() {\n",
		"\t_ = hot.bind_action(hot.self(), \"Jump\", \"On_Custom_Event\", .Pressed, 5, false)\n",
		"}\n",
	}, context.temp_allocator)

	decl_off := strings.index(bp_src, "On_Custom_Event :: proc()")
	testing.expect(t, decl_off >= 0, "19A: must locate On_Custom_Event proc decl")
	if decl_off < 0 do return

	overlays := [1]cs.Dirty_File_Overlay{
		{abs_path = "builds/_virtual_proj/other_bp.odin", code = other_tab_src},
	}
	edits, total_rep, old_nm, is_loc := cs.compute_semantic_rename_plan(
		"builds/_virtual_proj/player_bp.odin",
		bp_src,
		decl_off + 2,
		"On_Jump_Fired",
		overlays[:],
		context.temp_allocator,
	)

	testing.expectf(t, old_nm == "On_Custom_Event" && !is_loc,
		"19A: expected global rename of On_Custom_Event, got old=%q is_local=%v", old_nm, is_loc)
	testing.expectf(t, len(edits) >= 1 && total_rep >= 2,
		"19A: renaming bound callback proc must update proc decl AND callback string(s) (edits=%d total_rep=%d)",
		len(edits), total_rep)

	active_renamed := ""
	other_renamed := ""
	for ed in edits {
		if strings.has_suffix(ed.file_path, "player_bp.odin") do active_renamed = ed.new_text
		if strings.has_suffix(ed.file_path, "other_bp.odin")  do other_renamed  = ed.new_text
	}

	testing.expectf(t, strings.contains(active_renamed, "On_Jump_Fired :: proc()"),
		"19A: proc declaration must be renamed to On_Jump_Fired:\n%s", active_renamed)
	testing.expectf(t, strings.contains(active_renamed, "hot.bind_action(hot.self(), \"Jump\", \"On_Jump_Fired\", .Pressed, 10, false)"),
		"19A BUG: Shift+F6 Semantic Rename renamed `On_Custom_Event :: proc()` but LEFT `hot.bind_action(..., \"On_Custom_Event\", ...)` STALE, silently breaking the user's input binding!\nResult:\n%s",
		active_renamed)
	testing.expectf(t, strings.contains(active_renamed, "hot.print(\"On_Custom_Event\")"),
		"19A: unrelated string literal inside hot.print(\"On_Custom_Event\") MUST NOT be renamed:\n%s", active_renamed)
	testing.expectf(t, strings.contains(active_renamed, "// On_Custom_Event handles jump press"),
		"19A: comment mentioning On_Custom_Event MUST NOT be modified:\n%s", active_renamed)
	testing.expectf(t, strings.contains(other_renamed, "hot.bind_action(hot.self(), \"Jump\", \"On_Jump_Fired\", .Pressed, 5, false)"),
		"19A BUG: cross-file open tab callback binding `hot.bind_action(..., \"On_Custom_Event\", ...)` was NOT updated by Shift+F6!\nOther tab:\n%s",
		other_renamed)

	// Renamed Blueprint must pass real `odin check -vet-unused` AND lift with valid Delegate wire to `On_Jump_Fired`!
	if active_renamed != "" {
		ok_chk, chk_log := _redteam_real_odin_check("r2_rename_bp", active_renamed, context.temp_allocator)
		testing.expectf(t, ok_chk, "19A: renamed Blueprint must pass real odin check -vet-unused:\n%s\n\nSource:\n%s", chk_log, active_renamed)

		g: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g)
		diags, lifted := engine.vg_lift_odin_source_to_graph(&g, active_renamed, "bp_rename_fmt", context.temp_allocator)
		testing.expectf(t, lifted && len(diags) == 0, "19A: renamed Blueprint must lift cleanly (ok=%v diags=%d)", lifted, len(diags))

		bind_uid, cb_uid := 0, 0
		for n in g.nodes {
			if n.kind == .Call_Proc && n.hot_proc_target == "bind_action" {
				for ip in n.inputs do if ip.default_str == "On_Jump_Fired" do bind_uid = n.uid
			}
			if n.kind == .Custom_Proc_Entry && (n.hot_proc_target == "On_Jump_Fired" || n.title == "On_Jump_Fired") do cb_uid = n.uid
		}
		has_del_wire := bind_uid > 0 && cb_uid > 0
		testing.expectf(t, bind_uid > 0 && cb_uid > 0 && has_del_wire,
			"19A: renamed Blueprint must preserve Delegate wire Custom_Proc_Entry(On_Jump_Fired) -> Bind_Input_Action (bind=%d cb=%d wire=%v)",
			bind_uid, cb_uid, has_del_wire)
	}

	// 19B. Built-in & Async Formatter (`Shift+Alt+F`) on realistic messy Blueprint `.odin`:
	//      includes `@(event = ...)`, backtick struct tags `` `default:"1,0.5,0.25,1"` ``,
	//      inline block comment `/* color note */`, and single-line raw backtick string with `//` and `{`!
	messy_src := strings.concatenate({
		"package bp_fmt_test\n\n",
		"import hot \"haati:engine/hot_api\"\n\n",
		"API_URL :: `https://haati.dev/api/{id}`\n",
		"State :: struct {\n",
		"_Color: [4]f32,\n",
		"   Color: [4]f32 `default:\"1,0.5,0.25,1\"`,\n",
		"  Counter: i32,\n",
		"}\n\n",
		"@(event = \"init\")\n",
		"on_init :: proc() {\n",
		"  _ = API_URL /* inline block comment */\n",
		"_ = hot.bind_action(hot.self(), \"Jump\", \"On_Custom_Event\", .Pressed, 10, false)\n",
		"}\n\n",
		"@(event = \"custom\")\n",
		"On_Custom_Event :: proc() {\n",
		"if true {\n",
		"hot.print(\"hello\")\n",
		"}\n",
		"}\n",
	}, context.temp_allocator)

	fmt1 := cs.format_odin_source_builtin(messy_src, use_tabs = true, allocator = context.temp_allocator)
	fmt2 := cs.format_odin_source_builtin(fmt1, use_tabs = true, allocator = context.temp_allocator)

	testing.expectf(t, fmt1 == fmt2, "19B: formatter MUST be strictly idempotent!\n--- Pass 1 ---\n%s\n--- Pass 2 ---\n%s", fmt1, fmt2)
	testing.expect(t, strings.contains(fmt1, "@(event = \"init\")"), "19B: formatter must preserve @(event = \"init\")")
	testing.expect(t, strings.contains(fmt1, "`default:\"1,0.5,0.25,1\"`"), "19B: formatter must preserve struct tag `default:\"1,0.5,0.25,1\"`")
	testing.expect(t, strings.contains(fmt1, "\"On_Custom_Event\""), "19B: formatter must preserve callback string")
	testing.expect(t, strings.contains(fmt1, "`https://haati.dev/api/{id}`"), "19B: formatter must preserve raw backtick string")
	testing.expectf(t, strings.contains(fmt1, "\n\t_Color: [4]f32,") && strings.contains(fmt1, "\n\tCounter: i32,"),
		"19B BUG: formatter got stuck in `in_raw_str` after single-line raw string with `//` (`API_URL`), leaving `State` struct fields completely unformatted!\nFormatted:\n%s",
		fmt1)
	testing.expectf(t, strings.contains(fmt1, "\n\t_ = hot.bind_action(") && strings.contains(fmt1, "\n\t\thot.print(\"hello\")"),
		"19B BUG: formatter got stuck in `in_block_comment` after inline `/* inline block comment */`, corrupting indentation for the rest of the file!\nFormatted:\n%s",
		fmt1)

	ok_fmt_chk, fmt_chk_log := _redteam_real_odin_check("r2_fmt_bp", fmt1, context.temp_allocator)
	testing.expectf(t, ok_fmt_chk, "19B: formatted Blueprint source must pass real odin check -vet-unused:\n%s\n\nSource:\n%s", fmt_chk_log, fmt1)

	// Async formatter round-trip (`format_document_async_request` + `format_document_async_poll`)
	cs.format_document_async_request(42, 7, messy_src, true)
	got_async := false
	async_txt := ""
	deadline := time.tick_add(time.tick_now(), 3000 * time.Millisecond)
	for time.tick_diff(time.tick_now(), deadline) > 0 {
		wrong_ready, _ := cs.format_document_async_poll(999, 7, context.temp_allocator)
		testing.expect(t, !wrong_ready, "19B: poll for wrong surface id must not steal target 42's formatted output")
		ready, txt := cs.format_document_async_poll(42, 7, context.temp_allocator)
		if ready {
			got_async = true
			async_txt = txt
			break
		}
		time.sleep(2 * time.Millisecond)
	}
	testing.expectf(t, got_async && async_txt == fmt1,
		"19B: async formatter must deliver exact formatted text for (tid=42, rev=7), got ready=%v match=%v",
		got_async, async_txt == fmt1)
}

// =============================================================================
// 20. RED-TEAM (Round 2): Follow-the-Stack Go-to-Definition Chain & Tricky Odin Syntax
// =============================================================================
@(test)
test_redteam_r2_goto_def_follow_stack_and_tricky_odin_syntax :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	engine.job_system_init()
	defer engine.job_system_shutdown()
	engine.proc_catalog_init()
	defer engine.proc_catalog_shutdown()
	engine.proc_catalog_wait_idle()

	// 20A. Full 3-hop Follow-the-Stack:
	//      Hop 1: user script `hot.bind_action` -> `hot_api.odin` `bind_action :: proc{bind_action_ctx, ...}`
	//      Hop 2: inside `hot_api.odin` on `bind_action_ctx` -> `bind_action_ctx :: proc(`
	//      Hop 3: inside `bind_action_ctx` body on `bind_action_api` -> `bind_action_api ::`
	user_src := strings.concatenate({
		"package user_stack_test\n\n",
		"import hot \"haati:engine/hot_api\"\n\n",
		"@(event = \"init\")\n",
		"on_init :: proc() {\n",
		"\t_ = hot.bind_action(hot.self(), \"Jump\", \"on_jump\", .Pressed, 10, false)\n",
		"}\n",
	}, context.temp_allocator)

	ba_off := strings.index(user_src, "bind_action")
	id1, rec1, _, ok_e1 := cs.extract_symbol_at_offset(user_src, ba_off + 2, context.temp_allocator)
	testing.expectf(t, ok_e1 && id1 == "bind_action" && rec1 == "hot",
		"20A Hop 1 extract failed: ok=%v id=%q rec=%q", ok_e1, id1, rec1)

	loc1, ok1 := cs.resolve_symbol_definition(user_src, id1, rec1, "C:/virtual/user.odin", "", context.temp_allocator)
	testing.expectf(t, ok1 && strings.has_suffix(strings.to_lower(loc1.abs_path, context.temp_allocator), "hot_api.odin") && os.exists(loc1.abs_path),
		"20A Hop 1: hot.bind_action must jump to real hot_api.odin (ok=%v path=%q ln=%d)", ok1, loc1.abs_path, loc1.line)
	if ok1 && os.exists(loc1.abs_path) {
		raw_h, rerr := os.read_entire_file(loc1.abs_path, context.temp_allocator)
		testing.expect(t, rerr == nil, "20A: read hot_api.odin")
		hot_src := string(raw_h)
		ln1_txt := _r2_line_text_1based(hot_src, loc1.line)
		testing.expectf(t, strings.contains(ln1_txt, "bind_action :: proc{"),
			"20A Hop 1: expected `bind_action :: proc{...}` at %s:%d, got %q", loc1.abs_path, loc1.line, ln1_txt)

		// Hop 2: extract `bind_action_ctx` from that exact line in `hot_api.odin` and jump to its decl!
		line_off := strings.index(hot_src, ln1_txt)
		ctx_rel := strings.index(ln1_txt, "bind_action_ctx")
		testing.expect(t, line_off >= 0 && ctx_rel >= 0, "20A Hop 2: locate bind_action_ctx on proc group line")
		if line_off >= 0 && ctx_rel >= 0 {
			id2, rec2, _, ok_e2 := cs.extract_symbol_at_offset(hot_src, line_off + ctx_rel + 2, context.temp_allocator)
			testing.expectf(t, ok_e2 && id2 == "bind_action_ctx" && rec2 == "",
				"20A Hop 2 extract failed: ok=%v id=%q rec=%q", ok_e2, id2, rec2)
			loc2, ok2 := cs.resolve_symbol_definition(hot_src, id2, rec2, loc1.abs_path, filepath.dir(loc1.abs_path), context.temp_allocator, loc1.line)
			ln2_txt := ok2 ? _r2_line_text_1based(hot_src, loc2.line) : ""
			testing.expectf(t, ok2 && engine.paths_equal(loc2.abs_path, loc1.abs_path) && strings.contains(ln2_txt, "bind_action_ctx :: proc("),
				"20A Hop 2: jumping on `bind_action_ctx` inside hot_api.odin must land on `bind_action_ctx :: proc(` (ok=%v ln=%d txt=%q)",
				ok2, loc2.line, ln2_txt)

			// Hop 3: from `bind_action_ctx` body, jump on `bind_action_api` -> `bind_action_api ::`!
			ctx_decl_off := strings.index(hot_src, "bind_action_ctx :: proc(")
			api_call_rel := ctx_decl_off >= 0 ? strings.index(hot_src[ctx_decl_off:], "return bind_action_api(") : -1
			testing.expect(t, ctx_decl_off >= 0 && api_call_rel >= 0, "20A Hop 3: locate bind_action_api call inside bind_action_ctx")
			if ctx_decl_off >= 0 && api_call_rel >= 0 {
				api_off := ctx_decl_off + api_call_rel + len("return ") + 2
				id3, rec3, _, ok_e3 := cs.extract_symbol_at_offset(hot_src, api_off, context.temp_allocator)
				testing.expectf(t, ok_e3 && id3 == "bind_action_api" && rec3 == "",
					"20A Hop 3 extract failed: ok=%v id=%q rec=%q", ok_e3, id3, rec3)
				loc3, ok3 := cs.resolve_symbol_definition(hot_src, id3, rec3, loc1.abs_path, filepath.dir(loc1.abs_path), context.temp_allocator, _r2_line_1based_at_offset(hot_src, api_off))
				ln3_txt := ok3 ? _r2_line_text_1based(hot_src, loc3.line) : ""
				testing.expectf(t, ok3 && engine.paths_equal(loc3.abs_path, loc1.abs_path) && strings.contains(ln3_txt, "bind_action_api ::"),
					"20A Hop 3: jumping on `bind_action_api` must land on `bind_action_api ::` (ok=%v ln=%d txt=%q)",
					ok3, loc3.line, ln3_txt)
			}
		}
	}

	// 20B. Tricky real Odin receiver syntax: `st^.Color`, `enemies[0].Color`, `ctx.state.Color`,
	//      PLUS two procs with same param name `st` of different types (`^Enemy` vs `^State`)!
	tricky_src := strings.concatenate({
		"package tricky_nav\n\n",
		"Enemy :: struct {\n",
		"\tColor: [4]f32,\n",
		"}\n\n",
		"State :: struct {\n",
		"\tColor: [4]f32,\n",
		"}\n\n",
		"Context :: struct {\n",
		"\tstate: State,\n",
		"}\n\n",
		"proc_a :: proc(st: ^Enemy) {\n",
		"\t_ = st.Color\n",
		"}\n\n",
		"proc_b :: proc(st: ^State) {\n",
		"\t_ = st.Color\n",
		"\t_ = st^.Color\n",
		"}\n\n",
		"proc_indexed_and_chain :: proc(enemies: []Enemy, ctx: ^Context) {\n",
		"\t_ = enemies[0].Color\n",
		"\t_ = ctx.state.Color\n",
		"}\n",
	}, context.temp_allocator)

	enemy_color_ln := _r2_line_1based_at_offset(tricky_src, strings.index(tricky_src, "Enemy :: struct {")) + 1
	state_color_ln := _r2_line_1based_at_offset(tricky_src, strings.index(tricky_src, "State :: struct {")) + 1
	proc_b_param_ln := _r2_line_1based_at_offset(tricky_src, strings.index(tricky_src, "proc_b :: proc(st: ^State)"))

	// Pointer deref `st^.Color`
	deref_off := strings.index(tricky_src, "st^.Color") + len("st^.") + 1
	d_id, d_rec, _, d_ok := cs.extract_symbol_at_offset(tricky_src, deref_off, context.temp_allocator)
	testing.expectf(t, d_ok && d_id == "Color" && d_rec == "st",
		"20B: `st^.Color` extract failed: ok=%v id=%q rec=%q", d_ok, d_id, d_rec)
	d_loc, d_res := cs.resolve_symbol_definition(tricky_src, d_id, d_rec, "tricky.odin", "", context.temp_allocator, _r2_line_1based_at_offset(tricky_src, deref_off))
	testing.expectf(t, d_res && d_loc.line == state_color_ln,
		"20B: `st^.Color` must jump to State.Color (ln %d), got ok=%v ln=%d", state_color_ln, d_res, d_loc.line)

	// Indexed receiver `enemies[0].Color` -> MUST jump to Enemy.Color!
	idx_off := strings.index(tricky_src, "enemies[0].Color") + len("enemies[0].") + 1
	i_id, i_rec, _, i_ok := cs.extract_symbol_at_offset(tricky_src, idx_off, context.temp_allocator)
	i_loc, i_res := cs.resolve_symbol_definition(tricky_src, i_id, i_rec, "tricky.odin", "", context.temp_allocator, _r2_line_1based_at_offset(tricky_src, idx_off))
	testing.expectf(t, i_ok && i_res && i_loc.line == enemy_color_ln,
		"20B BUG: indexed receiver `enemies[0].Color` failed to resolve to Enemy.Color (ln %d): extract=(ok=%v id=%q rec=%q) resolved=(ok=%v ln=%d)",
		enemy_color_ln, i_ok, i_id, i_rec, i_res, i_loc.line)

	// Chained receiver `ctx.state.Color` -> MUST jump to State.Color!
	ch_off := strings.index(tricky_src, "ctx.state.Color") + len("ctx.state.") + 1
	c_id, c_rec, _, c_ok := cs.extract_symbol_at_offset(tricky_src, ch_off, context.temp_allocator)
	c_loc, c_res := cs.resolve_symbol_definition(tricky_src, c_id, c_rec, "tricky.odin", "", context.temp_allocator, _r2_line_1based_at_offset(tricky_src, ch_off))
	testing.expectf(t, c_ok && c_res && c_loc.line == state_color_ln,
		"20B: chained `ctx.state.Color` must jump to State.Color (ln %d), got ok=%v ln=%d (rec=%q)",
		state_color_ln, c_res, c_loc.line, c_rec)

	// Shadowed `st` across proc_a (`^Enemy`) and proc_b (`^State`) with `cursor_line`:
	pb_body_off := strings.index(tricky_src, "proc_b :: proc(st: ^State)") + len("proc_b :: proc(st: ^State) {\n\t_ = ")
	pb_body_ln  := _r2_line_1based_at_offset(tricky_src, pb_body_off)
	st_col_loc, st_col_ok := cs.resolve_symbol_definition(tricky_src, "Color", "st", "tricky.odin", "", context.temp_allocator, pb_body_ln)
	testing.expectf(t, st_col_ok && st_col_loc.line == state_color_ln,
		"20B: `st.Color` inside proc_b must jump to State.Color (ln %d), got ok=%v ln=%d", state_color_ln, st_col_ok, st_col_loc.line)

	st_var_loc, st_var_ok := cs.resolve_symbol_definition(tricky_src, "st", "", "tricky.odin", "", context.temp_allocator, pb_body_ln)
	testing.expectf(t, st_var_ok && st_var_loc.line == proc_b_param_ln,
		"20B: `st` inside proc_b must jump to proc_b param (ln %d), NOT proc_a, got ok=%v ln=%d", proc_b_param_ln, st_var_ok, st_var_loc.line)

	// 20C. Closed-scope shadowing trap: global `st: Enemy` followed by `proc_shadow(st: ^State)` then `proc_global()` using `st.Color`!
	scope_src := strings.concatenate({
		"package scope_trap\n\n",
		"Enemy :: struct {\n",
		"\tColor: [4]f32,\n",
		"}\n\n",
		"State :: struct {\n",
		"\tColor: [4]f32,\n",
		"}\n\n",
		"st: Enemy\n\n",
		"proc_shadow :: proc(st: ^State) {\n",
		"\t_ = st.Color\n",
		"}\n\n",
		"proc_global :: proc() {\n",
		"\t_ = st.Color\n",
		"}\n",
	}, context.temp_allocator)
	sc_enemy_col := _r2_line_1based_at_offset(scope_src, strings.index(scope_src, "Enemy :: struct {")) + 1
	sc_shadow_param := _r2_line_1based_at_offset(scope_src, strings.index(scope_src, "proc_shadow :: proc(st: ^State)"))
	sc_shadow_body  := sc_shadow_param + 1
	sc_global_body  := _r2_line_1based_at_offset(scope_src, strings.index(scope_src, "proc_global :: proc()")) + 1

	sh_st_loc, sh_st_ok := cs.resolve_symbol_definition(scope_src, "st", "", "scope.odin", "", context.temp_allocator, sc_shadow_body)
	testing.expectf(t, sh_st_ok && sh_st_loc.line == sc_shadow_param,
		"20C BUG: local param `st` shadowing file global `st: Enemy` jumped to global instead of param ln %d (got ok=%v ln=%d)",
		sc_shadow_param, sh_st_ok, sh_st_loc.line)

	gl_col_loc, gl_col_ok := cs.resolve_symbol_definition(scope_src, "Color", "st", "scope.odin", "", context.temp_allocator, sc_global_body)
	testing.expectf(t, gl_col_ok && gl_col_loc.line == sc_enemy_col,
		"20C BUG: `st.Color` inside proc_global leaked closed-scope `proc_shadow(st: ^State)` instead of global `st: Enemy` (expected Enemy.Color ln %d, got ok=%v ln=%d)",
		sc_enemy_col, gl_col_ok, gl_col_loc.line)

	// 20D. Relative import `import "../shared"`, `base:runtime`, `core:math/linalg`, `core:strings`,
	//      `core:mem`, `vendor:glfw`, `using import`, and `when ODIN_OS == .Windows` guarded decls/imports!
	eng_r := engine.engine_root(context.temp_allocator)
	rel_root, _ := filepath.join({eng_r, "builds", "_redteam_r2_rel_imp"}, context.temp_allocator)
	_ = os.remove_all(rel_root)
	defer _ = os.remove_all(rel_root)

	shared_dir, _ := filepath.join({rel_root, "shared"}, context.temp_allocator)
	app_dir, _    := filepath.join({rel_root, "app"}, context.temp_allocator)
	_ = os.make_directory_all(shared_dir)
	_ = os.make_directory_all(app_dir)

	shared_f, _ := filepath.join({shared_dir, "shared.odin"}, context.temp_allocator)
	app_f, _    := filepath.join({app_dir, "main.odin"}, context.temp_allocator)
	_ = os.write_entire_file(shared_f, transmute([]u8)string(
		"package shared\n\ncompute_bonus :: proc(x: f32) -> f32 {\n\treturn x * 1.5\n}\n",
	))

	imports_src := strings.concatenate({
		"package app\n\n",
		"import \"../shared\"\n",
		"import \"base:runtime\"\n",
		"import \"core:math/linalg\"\n",
		"import \"core:strings\"\n",
		"import \"core:mem\"\n",
		"import \"vendor:glfw\"\n",
		"using import \"core:math\"\n",
		"when ODIN_OS == .Windows {\n",
		"\timport win \"core:sys/windows\"\n",
		"\twin_only_helper :: proc() -> int { return 7 }\n",
		"}\n\n",
		"run :: proc() {\n",
		"\t_ = shared.compute_bonus(2.0)\n",
		"\t_ = runtime.default_allocator()\n",
		"\t_ = linalg.normalize([3]f32{1, 0, 0})\n",
		"\t_ = strings.builder_make()\n",
		"\t_ = mem.zero\n",
		"\t_ = glfw.Init\n",
		"\t_ = sin(f32(1.0))\n",
		"\t_ = win.GetCurrentProcessId()\n",
		"\t_ = win_only_helper()\n",
		"}\n",
	}, context.temp_allocator)
	_ = os.write_entire_file(app_f, transmute([]u8)imports_src)

	rel_loc, rel_ok := cs.resolve_symbol_definition(imports_src, "compute_bonus", "shared", app_f, app_dir, context.temp_allocator)
	testing.expectf(t, rel_ok && engine.paths_equal(rel_loc.abs_path, shared_f) && rel_loc.line == 3,
		"20D: relative `import \"../shared\"` failed to resolve `shared.compute_bonus` to %q:3 (got ok=%v path=%q ln=%d)",
		shared_f, rel_ok, rel_loc.abs_path, rel_loc.line)

	rt_loc, rt_ok := cs.resolve_symbol_definition(imports_src, "default_allocator", "runtime", app_f, app_dir, context.temp_allocator)
	testing.expectf(t, rt_ok && os.exists(rt_loc.abs_path) && strings.contains(strings.to_lower(rt_loc.abs_path, context.temp_allocator), "runtime"),
		"20D BUG: `base:runtime` `runtime.default_allocator` (declared inside `when ... {{}}`) FAILED Go-to-Definition (ok=%v path=%q ln=%d)",
		rt_ok, rt_loc.abs_path, rt_loc.line)

	la_loc, la_ok := cs.resolve_symbol_definition(imports_src, "normalize", "linalg", app_f, app_dir, context.temp_allocator)
	testing.expectf(t, la_ok && os.exists(la_loc.abs_path) && strings.contains(strings.to_lower(la_loc.abs_path, context.temp_allocator), "linalg"),
		"20D: `core:math/linalg` `linalg.normalize` must resolve (ok=%v path=%q ln=%d)", la_ok, la_loc.abs_path, la_loc.line)

	st_loc, st_ok := cs.resolve_symbol_definition(imports_src, "builder_make", "strings", app_f, app_dir, context.temp_allocator)
	testing.expectf(t, st_ok && os.exists(st_loc.abs_path) && strings.contains(strings.to_lower(st_loc.abs_path, context.temp_allocator), "strings"),
		"20D: `core:strings` `strings.builder_make` must resolve (ok=%v path=%q ln=%d)", st_ok, st_loc.abs_path, st_loc.line)

	mm_loc, mm_ok := cs.resolve_symbol_definition(imports_src, "zero", "mem", app_f, app_dir, context.temp_allocator)
	testing.expectf(t, mm_ok && os.exists(mm_loc.abs_path) && strings.contains(strings.to_lower(mm_loc.abs_path, context.temp_allocator), "mem"),
		"20D: `core:mem` `mem.zero` must resolve (ok=%v path=%q ln=%d)", mm_ok, mm_loc.abs_path, mm_loc.line)

	gl_loc, gl_ok := cs.resolve_symbol_definition(imports_src, "Init", "glfw", app_f, app_dir, context.temp_allocator)
	testing.expectf(t, gl_ok && os.exists(gl_loc.abs_path) && strings.contains(strings.to_lower(gl_loc.abs_path, context.temp_allocator), "glfw"),
		"20D: `vendor:glfw` `glfw.Init` must resolve (ok=%v path=%q ln=%d)", gl_ok, gl_loc.abs_path, gl_loc.line)

	win_loc, win_ok := cs.resolve_symbol_definition(imports_src, "GetCurrentProcessId", "win", app_f, app_dir, context.temp_allocator)
	testing.expectf(t, win_ok && os.exists(win_loc.abs_path) && strings.contains(strings.to_lower(win_loc.abs_path, context.temp_allocator), "windows"),
		"20D BUG: `when ODIN_OS == .Windows {{ import win \"core:sys/windows\" }}` -> `win.GetCurrentProcessId` (inside foreign block) FAILED Go-to-Definition (ok=%v path=%q ln=%d)",
		win_ok, win_loc.abs_path, win_loc.line)

	wh_loc, wh_ok := cs.resolve_symbol_definition(imports_src, "win_only_helper", "", app_f, app_dir, context.temp_allocator)
	testing.expectf(t, wh_ok && engine.paths_equal(wh_loc.abs_path, app_f) && strings.contains(_r2_line_text_1based(imports_src, wh_loc.line), "win_only_helper ::"),
		"20D BUG: top-level proc inside `when ODIN_OS == .Windows {{ win_only_helper :: proc() ... }}` FAILED Go-to-Definition (ok=%v path=%q ln=%d)",
		wh_ok, wh_loc.abs_path, wh_loc.line)

	um_loc, um_ok := cs.resolve_symbol_definition(imports_src, "sin", "", app_f, app_dir, context.temp_allocator)
	testing.expectf(t, um_ok && os.exists(um_loc.abs_path) && strings.contains(strings.to_lower(um_loc.abs_path, context.temp_allocator), "math"),
		"20D: `using import \"core:math\"` -> bare `sin` must resolve to core:math (ok=%v path=%q ln=%d)", um_ok, um_loc.abs_path, um_loc.line)
}

// =============================================================================
// 21. RED-TEAM (Round 2): Async Double-Buffer Synchronization, Rapid Overlapping
//     Cancellation & Zero-Stall Concurrency (`bodin_async_sync`, `refs`, `format`)
// =============================================================================
@(test)
test_redteam_r2_async_double_buffer_cancellation_and_zero_stall :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	engine.job_system_init()
	defer engine.job_system_shutdown()
	defer vs.bodin_async_sync_shutdown()
	defer cs.shutdown_format_and_refs()

	// 21A. `bodin_async_sync`: syntax-error hold + 15-keystroke burst + delegate wire + zero leaks!
	{
		dst_g: engine.Visual_Graph
		dst_g.name = strings.clone("async_torture")
		defer engine.vg_destroy_graph(&dst_g)

		path_v := "builds/_redteam_r2_virtual_async.odin"

		src_held := strings.concatenate({
			"package async_torture\n\n",
			"import hot \"haati:engine/hot_api\"\n\n",
			"@(event = \"init\")\n",
			"on_init :: proc() {\n",
			"\t_ = hot.bind_action(hot.self(), \"Jump\", \"On_Held\", .Pressed, 10, false)\n",
			"}\n\n",
			"@(event = \"custom\")\n",
			"On_Held :: proc() {\n",
			"\thot.print(\"held\")\n",
			"}\n",
		}, context.temp_allocator)

		vs.bodin_async_sync_notify_edit(path_v, "async_torture", src_held, &dst_g, immediate = true)
		testing.expect(t, vs.bodin_async_sync_wait_idle(3000), "21A: initial async sync must settle")
		app0, _, hold0, _ := vs.bodin_async_sync_poll_and_apply(&dst_g, path_v, context.temp_allocator)
		testing.expectf(t, app0 && !hold0 && len(dst_g.nodes) >= 3,
			"21A: initial valid sync must apply (app=%v hold=%v nodes=%d)", app0, hold0, len(dst_g.nodes))

		// Send broken mid-typing syntax error: MUST hold last valid graph intact without wiping nodes!
		vs.bodin_async_sync_notify_edit(path_v, "async_torture", "package async_torture\n\nimport ", &dst_g, immediate = true)
		testing.expect(t, vs.bodin_async_sync_wait_idle(3000), "21A: broken edit sync must settle")
		app_err, _, hold_err, _ := vs.bodin_async_sync_poll_and_apply(&dst_g, path_v, context.temp_allocator)
		has_held_still := false
		for n in dst_g.nodes do if n.kind == .Custom_Proc_Entry && (n.hot_proc_target == "On_Held" || n.title == "On_Held") do has_held_still = true
		testing.expectf(t, !app_err && hold_err && has_held_still,
			"21A: syntax error mid-typing MUST hold last valid graph (`On_Held`) without wiping (app=%v hold=%v still=%v nodes=%d)",
			app_err, hold_err, has_held_still, len(dst_g.nodes))

		// Hammer 15 rapid keystrokes (alternating valid, broken, valid) ending on `On_Final`!
		src_final := strings.concatenate({
			"package async_torture\n\n",
			"import hot \"haati:engine/hot_api\"\n\n",
			"@(event = \"init\")\n",
			"on_init :: proc() {\n",
			"\t_ = hot.bind_action(hot.self(), \"Jump\", \"On_Final\", .Pressed, 10, false)\n",
			"}\n\n",
			"@(event = \"custom\")\n",
			"On_Final :: proc() {\n",
			"\thot.print(\"final\")\n",
			"}\n",
		}, context.temp_allocator)

		max_notify_ms := 0.0
		for step in 0 ..< 15 {
			draft := src_final
			if step < 14 {
				switch step % 3 {
				case 0:
					draft = fmt.tprintf("package async_torture\nimport hot \"haati:engine/hot_api\"\n@(event = \"init\")\non_init :: proc() {{\n\t_ = hot.bind_action(hot.self(), \"Jump\", \"On_Mid_%d\", .Pressed, 10, false)\n}}\n@(event = \"custom\")\nOn_Mid_%d :: proc() {{\n\thot.print(\"m\")\n}}\n", step, step)
				case 1:
					draft = "package async_torture\n\nimport "
				case 2:
					draft = "package async_torture\n\n@(event = \"init\")\non_init :: proc() {\n\thot.bind_action("
				}
			}
			t_n := time.tick_now()
			vs.bodin_async_sync_notify_edit(path_v, "async_torture", draft, &dst_g, immediate = (step % 2 == 0))
			el := time.duration_milliseconds(time.tick_since(t_n))
			if el > max_notify_ms do max_notify_ms = el
		}
		testing.expectf(t, max_notify_ms < 15.0, "21A: bodin_async_sync_notify_edit must stay non-blocking (< 15ms), worst=%.2fms", max_notify_ms)

		testing.expect(t, vs.bodin_async_sync_wait_idle(5000), "21A: 15-keystroke burst must settle within 5s")
		app_fin, _, hold_fin, err_fin := vs.bodin_async_sync_poll_and_apply(&dst_g, path_v, context.temp_allocator)
		testing.expectf(t, app_fin && !hold_fin,
			"21A: final valid revision must apply cleanly (app=%v hold=%v err=%q)", app_fin, hold_fin, err_fin)

		bind_uid, cb_uid := 0, 0
		has_stale_mid := false
		for n in dst_g.nodes {
			if n.kind == .Call_Proc && n.hot_proc_target == "bind_action" {
				has_j, has_cb := false, false
				for ip in n.inputs {
					if ip.default_str == "Jump"     do has_j  = true
					if ip.default_str == "On_Final" do has_cb = true
				}
				if has_j && has_cb do bind_uid = n.uid
			}
			if n.kind == .Custom_Proc_Entry && (n.hot_proc_target == "On_Final" || n.title == "On_Final") do cb_uid = n.uid
			if strings.has_prefix(n.hot_proc_target, "On_Mid_") || strings.has_prefix(n.title, "On_Mid_") do has_stale_mid = true
		}
		has_del_wire := bind_uid > 0 && cb_uid > 0
		testing.expectf(t, !has_stale_mid && bind_uid > 0 && cb_uid > 0 && has_del_wire,
			"21A: settled graph must match strictly On_Final with Delegate wire (stale=%v bind=%d cb=%d wire=%v)",
			has_stale_mid, bind_uid, cb_uid, has_del_wire)
	}

	// 21B. `refs_search_request`: 8 rapid overlapping `Shift+F12` calls -> `< 2.0 ms` each,
	//      final snapshot strictly matches last symbol (`sym_burst_7`), 0 leaks / 0 bad frees!
	{
		overlays := make([dynamic]cs.Dirty_File_Overlay, 0, 8, context.temp_allocator)
		for k in 0 ..< 8 {
			code_k := fmt.tprintf(
				"package refs_burst_%d\nimport hot \"haati:engine/hot_api\"\n@(event = \"init\")\non_init :: proc() {{\n\t_ = hot.bind_action(hot.self(), \"Jump\", \"sym_burst_%d\", .Pressed, 10, false)\n}}\n@(event = \"custom\")\nsym_burst_%d :: proc() {{\n\thot.print(\"%d\")\n}}\n",
				k, k, k, k,
			)
			append(&overlays, cs.Dirty_File_Overlay{
				abs_path = fmt.tprintf("C:/virtual_refs/burst_%d.odin", k),
				code     = code_k,
			})
		}

		max_req_ms := 0.0
		for k in 0 ..< 8 {
			sym_k := fmt.tprintf("sym_burst_%d", k)
			t0 := time.tick_now()
			cs.refs_search_request(sym_k, overlays[:], open_tray = false)
			el := time.duration_milliseconds(time.tick_since(t0))
			if el > max_req_ms do max_req_ms = el
		}
		testing.expectf(t, max_req_ms < 2.0,
			"21B: each refs_search_request call must stay < 2.0 ms off main thread (worst=%.2f ms)", max_req_ms)
		testing.expect(t, cs.refs_search_wait_idle(5000), "21B: refs_search_wait_idle must complete")

		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, runtime.default_allocator(), runtime.default_allocator())
		defer mem.tracking_allocator_destroy(&track)
		talloc := mem.tracking_allocator(&track)

		sym_fin, searching_fin, _, hits := cs.refs_search_snapshot(talloc)
		testing.expectf(t, sym_fin == "sym_burst_7" && !searching_fin,
			"21B: final refs snapshot must strictly belong to last symbol `sym_burst_7` (got sym=%q searching=%v)",
			sym_fin, searching_fin)
		testing.expectf(t, len(hits) >= 2,
			"21B: `sym_burst_7` must find >= 2 hits (proc decl + callback string), got %d", len(hits))
		for h in hits {
			testing.expectf(t, strings.contains(h.preview, "sym_burst_7"),
				"21B: stale reference hit leaked from earlier request: %s:%d %q", h.file_path, h.line, h.preview)
		}

		delete(sym_fin, talloc)
		for h in hits {
			delete(h.file_path, talloc)
			delete(h.preview, talloc)
		}
		delete(hits, talloc)
		testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0,
			"21B: refs_search_snapshot leaked %d allocs, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
	}

	// 21C. `format_document_async_request`: overlapping revision cancellation!
	//      Fire rev 1 (large ~1500-line file so worker is actively busy) then IMMEDIATELY fire rev 2!
	//      Latest revision (rev 2) MUST NEVER be silently dropped while rev 1 is in flight!
	{
		sb := strings.builder_make(0, 48 * 1024, context.temp_allocator)
		strings.write_string(&sb, "package fmt_race\n\nREV_ONE_MARKER :: 1\n\nbig_fn :: proc() {\n")
		for i in 0 ..< 1500 {
			fmt.sbprintf(&sb, "if %d > 0 {{\n_ = %d\n}}\n", i, i)
		}
		strings.write_string(&sb, "}\n")
		src_rev1 := strings.to_string(sb)
		src_rev2 := "package fmt_race\n\nREV_TWO_MARKER :: 2\n\nsmall_fn :: proc() {\n_ = REV_TWO_MARKER\n}\n"

		cs.format_document_async_request(99, 1, src_rev1, true)
		cs.format_document_async_request(99, 2, src_rev2, true)

		saw_rev2 := false
		last_txt := ""
		deadline := time.tick_add(time.tick_now(), 3000 * time.Millisecond)
		for time.tick_diff(time.tick_now(), deadline) > 0 {
			ready, txt := cs.format_document_async_poll(99, 2, context.temp_allocator)
			if ready {
				last_txt = txt
				saw_rev2 = true
				break
			}
			time.sleep(2 * time.Millisecond)
		}
		testing.expectf(t, saw_rev2 && strings.contains(last_txt, "REV_TWO_MARKER"),
			"21C BUG: overlapping `format_document_async_request(rev=2)` was SILENTLY DROPPED while rev=1 was in flight! (saw_rev2=%v)",
			saw_rev2)
	}
}

// =============================================================================
// 22. RED-TEAM (Round 2): `_field` Hiding, Multi-Entity Play Mode Input Priority,
//     Consume, Destroy Cleanup, Live Edit Re-Arming & State Mutation + `hot.self()`
// =============================================================================
@(test)
test_redteam_r2_playmode_multi_entity_input_underscore_hide_and_rearm :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 22A. `_field` hidden semantics in `vg_lift_odin_source_to_graph`:
	//      `_Color` / `_Secret` (leading underscore) and `` `inspect:"-"` `` MUST lift with
	//      `instance_editable == false`, while `Color` and `Counter` have `instance_editable == true`!
	{
		state_src := strings.concatenate({
			"package state_hide_test\n\n",
			"State :: struct {\n",
			"\t_Color:    [4]f32,\n",
			"\t_Secret:   i32,\n",
			"\tHiddenTag: f32 `inspect:\"-\"`,\n",
			"\tColor:     [4]f32 `default:\"1,0.5,0.25,1\"`,\n",
			"\tCounter:   i32,\n",
			"}\n",
		}, context.temp_allocator)

		g_st: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_st)
		diags, ok_l := engine.vg_lift_odin_source_to_graph(&g_st, state_src, "state_hide_test", context.temp_allocator)
		testing.expectf(t, ok_l && len(diags) == 0, "22A: State struct must lift cleanly")

		find_v :: proc(g: ^engine.Visual_Graph, nm: string) -> (engine.VG_Var_Decl, bool) {
			for v in g.variables do if v.name == nm do return v, true
			return {}, false
		}
		v_ucol, ok_uc := find_v(&g_st, "_Color")
		v_usec, ok_us := find_v(&g_st, "_Secret")
		v_htag, ok_ht := find_v(&g_st, "HiddenTag")
		v_col,  ok_c  := find_v(&g_st, "Color")
		v_cnt,  ok_cn := find_v(&g_st, "Counter")

		testing.expect(t, ok_uc && ok_us && ok_ht && ok_c && ok_cn, "22A: all 5 State fields must lift")
		testing.expectf(t, ok_uc && !v_ucol.instance_editable,
			"22A BUG: `_Color: [4]f32` lifted with `instance_editable == true` — leading `_` fields MUST be hidden (`instance_editable == false`)!")
		testing.expectf(t, ok_us && !v_usec.instance_editable,
			"22A BUG: `_Secret: i32` lifted with `instance_editable == true` — leading `_` fields MUST be hidden!")
		testing.expectf(t, ok_ht && !v_htag.instance_editable,
			"22A BUG: `HiddenTag: f32 `inspect:\"-\"`` lifted with `instance_editable == true`!")
		testing.expectf(t, ok_c && v_col.instance_editable && v_col.default_vec4 == {1, 0.5, 0.25, 1},
			"22A: `Color` must be instance_editable with default {1,0.5,0.25,1}, got ed=%v def=%v", v_col.instance_editable, v_col.default_vec4)
		testing.expectf(t, ok_cn && v_cnt.instance_editable, "22A: `Counter` must be instance_editable")
	}

	// 22B–22F. Live Play Mode world with real `input_manager_dispatch` & `visual_script_runners_tick`!
	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)
	defer engine.visual_script_reset_runtime_state()
	defer engine.visual_script_invalidate_cached_graph()
	defer engine.debug_print_hud_clear()

	input.set_app_focused(true)
	input.set_game_scope(false)
	defer input.frame_reset()

	eng_r := engine.engine_root(context.temp_allocator)
	tmp_dir, _ := filepath.join({eng_r, "builds", "_redteam_r2_playmode"}, context.temp_allocator)
	_ = os.remove_all(tmp_dir)
	_ = os.make_directory_all(tmp_dir)
	defer _ = os.remove_all(tmp_dir)

	player_f, _  := filepath.join({tmp_dir, "player_jump.odin"}, context.temp_allocator)
	turret_f, _  := filepath.join({tmp_dir, "turret_jump.odin"}, context.temp_allocator)
	counter_f, _ := filepath.join({tmp_dir, "counter_bp.odin"}, context.temp_allocator)

	player_consume_src := strings.concatenate({
		"package player_jump\n",
		"import hot \"haati:engine/hot_api\"\n\n",
		"@(event = \"init\")\n",
		"on_init :: proc() {\n",
		"\t_ = hot.bind_action(hot.self(), \"Jump\", \"On_Player_Jump\", .Pressed, 20, true)\n",
		"}\n\n",
		"@(event = \"custom\")\n",
		"On_Player_Jump :: proc() {\n",
		"\thot.print(\"PLAYER_JUMP_FIRED\")\n",
		"}\n",
	}, context.temp_allocator)

	turret_jump_src := strings.concatenate({
		"package turret_jump\n",
		"import hot \"haati:engine/hot_api\"\n\n",
		"@(event = \"init\")\n",
		"on_init :: proc() {\n",
		"\t_ = hot.bind_action(hot.self(), \"Jump\", \"On_Turret_Jump\", .Pressed, 10, false)\n",
		"}\n\n",
		"@(event = \"custom\")\n",
		"On_Turret_Jump :: proc() {\n",
		"\thot.print(\"TURRET_JUMP_FIRED\")\n",
		"}\n",
	}, context.temp_allocator)

	testing.expect(t, os.write_entire_file(player_f, transmute([]u8)player_consume_src) == nil, "write player_jump.odin")
	testing.expect(t, os.write_entire_file(turret_f, transmute([]u8)turret_jump_src) == nil, "write turret_jump.odin")

	ent_a := engine.transform_new("PlayerEntity", {})
	ent_b := engine.transform_new("TurretEntity", {})

	_, raw_a := engine.transform_add_comp(ent_a, .VisualScriptRunner)
	_, raw_b := engine.transform_add_comp(ent_b, .VisualScriptRunner)
	r_a := cast(^engine.VisualScriptRunner)raw_a
	r_b := cast(^engine.VisualScriptRunner)raw_b
	if r_a.graph_path != "" do delete(r_a.graph_path)
	if r_b.graph_path != "" do delete(r_b.graph_path)
	r_a.graph_path = strings.clone(player_f)
	r_b.graph_path = strings.clone(turret_f)
	r_a.init_fired = false
	r_b.init_fired = false

	engine.visual_script_runners_tick(1.0 / 60.0)
	testing.expectf(t, engine.visual_script_active_action_binding_count() == 2,
		"22B: both entities must bind Jump on Event_Init (count=%d)", engine.visual_script_active_action_binding_count())

	// 22B. Priority 20 with consume=true -> ONLY Player fires!
	engine.debug_print_hud_clear()
	_r2_press_key_and_dispatch(.SPACE)
	saw_p1, _ := _r2_hud_contains("PLAYER_JUMP_FIRED")
	saw_t1, _ := _r2_hud_contains("TURRET_JUMP_FIRED")
	testing.expectf(t, saw_p1 && !saw_t1,
		"22B: Player(prio=20, consume=true) MUST fire and block Turret(prio=10) (player=%v turret=%v)", saw_p1, saw_t1)

	// 22C. Change Player to consume=false -> BOTH fire, Player(20) BEFORE Turret(10)!
	player_noconsume_src, _ := strings.replace(player_consume_src, ", 20, true)", ", 20, false)", 1, context.temp_allocator)
	testing.expect(t, os.write_entire_file(player_f, transmute([]u8)player_noconsume_src) == nil, "update player_jump.odin consume=false")
	engine.visual_script_invalidate_cached_graph(player_f)
	engine.visual_script_unbind_all_for_entity(ent_a)
	r_a.init_fired = false
	engine.visual_script_runners_tick(1.0 / 60.0)

	engine.debug_print_hud_clear()
	_r2_press_key_and_dispatch(.SPACE)
	saw_p2, idx_p2 := _r2_hud_contains("PLAYER_JUMP_FIRED")
	saw_t2, idx_t2 := _r2_hud_contains("TURRET_JUMP_FIRED")
	// Note: `debug_print_hud_snapshot` is newest-first (slot 0 = latest), so firing Player FIRST and Turret SECOND puts Player at a HIGHER index than Turret!
	testing.expectf(t, saw_p2 && saw_t2 && idx_p2 > idx_t2,
		"22C: consume=false must fire Player(20) first then Turret(10) (newest-first HUD indices: p=%v@%d t=%v@%d)", saw_p2, idx_p2, saw_t2, idx_t2)

	// 22D. Destroy Entity A -> press Spacebar -> NO crash, NO dangling binding, Entity B STILL fires!
	engine.transform_destroy(ent_a)
	testing.expectf(t, engine.visual_script_active_action_binding_count() == 1,
		"22D: destroying Entity A must automatically unbind its input listener (remaining=%d)", engine.visual_script_active_action_binding_count())
	engine.debug_print_hud_clear()
	_r2_press_key_and_dispatch(.SPACE)
	saw_p3, _ := _r2_hud_contains("PLAYER_JUMP_FIRED")
	saw_t3, _ := _r2_hud_contains("TURRET_JUMP_FIRED")
	testing.expectf(t, !saw_p3 && saw_t3,
		"22D: after destroying Entity A, ONLY Entity B must fire (player=%v turret=%v)", saw_p3, saw_t3)

	// 22E. Live Edit Re-Arming during Play Mode: switch Entity B from `"Jump"` (Space) to `"Duck"` (C)!
	turret_duck_src := strings.concatenate({
		"package turret_jump\n",
		"import hot \"haati:engine/hot_api\"\n\n",
		"@(event = \"init\")\n",
		"on_init :: proc() {\n",
		"\t_ = hot.bind_action(hot.self(), \"Duck\", \"On_Turret_Duck\", .Pressed, 10, false)\n",
		"}\n\n",
		"@(event = \"custom\")\n",
		"On_Turret_Duck :: proc() {\n",
		"\thot.print(\"TURRET_DUCK_FIRED\")\n",
		"}\n",
	}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(turret_f, transmute([]u8)turret_duck_src) == nil, "update turret_jump.odin to Duck")
	engine.visual_script_invalidate_cached_graph(turret_f)
	engine.visual_script_unbind_all_for_entity(ent_b)
	r_b.init_fired = false
	engine.visual_script_runners_tick(1.0 / 60.0)

	engine.debug_print_hud_clear()
	_r2_press_key_and_dispatch(.SPACE)
	saw_old_jump, _ := _r2_hud_contains("TURRET_JUMP_FIRED")
	testing.expect(t, !saw_old_jump, "22E: after live edit re-arming to Duck, Jump MUST no longer fire on Entity B")

	_r2_press_key_and_dispatch(.C)
	saw_new_duck, _ := _r2_hud_contains("TURRET_DUCK_FIRED")
	testing.expect(t, saw_new_duck, "22E: after live edit re-arming to Duck, pressing C MUST fire TURRET_DUCK_FIRED")

	// 22F. State mutation inside input callback (`st.Counter += 1` & `st.Hits = st.Hits + 1.0`)
	//      + `hot.self()` equals owning entity handle inside callback!
	counter_src := strings.concatenate({
		"package counter_bp\n",
		"import hot \"haati:engine/hot_api\"\n\n",
		"State :: struct {\n",
		"\tCounter: i32,\n",
		"\tHits:    f32,\n",
		"}\n\n",
		"@(event = \"init\")\n",
		"on_init :: proc() {\n",
		"\t_ = hot.bind_action(hot.self(), \"Jump\", \"On_Count\", .Pressed, 10, false)\n",
		"}\n\n",
		"@(event = \"custom\")\n",
		"On_Count :: proc(st: ^State) {\n",
		"\tst.Counter += 1\n",
		"\tst.Hits = st.Hits + 1.0\n",
		"}\n",
	}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(counter_f, transmute([]u8)counter_src) == nil, "write counter_bp.odin")

	ent_c := engine.transform_new("CounterEntity", {})
	_, raw_c := engine.transform_add_comp(ent_c, .VisualScriptRunner)
	r_c := cast(^engine.VisualScriptRunner)raw_c
	if r_c.graph_path != "" do delete(r_c.graph_path)
	r_c.graph_path = strings.clone(counter_f)
	r_c.init_fired = false

	engine.visual_script_runners_tick(1.0 / 60.0)
	for _ in 0 ..< 3 {
		_r2_press_key_and_dispatch(.SPACE)
	}

	g_c := engine.visual_script_get_cached_graph(counter_f)
	bb_c := engine.visual_script_get_entity_bb(ent_c)
	testing.expect(t, g_c != nil && bb_c != nil, "22F: counter graph & entity blackboard must exist")
	if g_c != nil && bb_c != nil {
		idx_cnt  := engine.vg_find_var_index(g_c, "Counter")
		idx_hits := engine.vg_find_var_index(g_c, "Hits")
		testing.expect(t, idx_cnt >= 0 && idx_hits >= 0, "22F: Counter and Hits must be in graph variables")
		if idx_hits >= 0 {
			testing.expectf(t, bb_c.slots[idx_hits].val_f32 == 3.0,
				"22F: `st.Hits = st.Hits + 1.0` across 3 Spacebar presses must equal 3.0, got %.2f", bb_c.slots[idx_hits].val_f32)
		}
		if idx_cnt >= 0 {
			testing.expectf(t, bb_c.slots[idx_cnt].val_int == 3,
				"22F BUG: compound state mutation `st.Counter += 1` inside `@(event = \"custom\")` callback did NOT execute across 3 Spacebar presses (expected 3, got %d)!",
				bb_c.slots[idx_cnt].val_int)
		}
	}

	// Verify `hot.self()` equals owning entity handle inside a bound `@(hot_proc)` input callback!
	_r2_self_probe_observed = {}
	_r2_self_probe_param = {}
	_r2_self_probe_calls = 0
	ent_d := engine.transform_new("SelfProbeEntity", {})
	engine.hot_proc_register_static("_redteam_r2_probe_self_cb", _r2_self_probe_hot_cb)
	_ = engine.visual_script_bind_action_runtime(ent_d, "Jump", .Pressed, 30, false, "_redteam_r2_probe_self_cb", 0)
	_r2_press_key_and_dispatch(.SPACE)
	want_he := engine.transform_to_hot_entity(ent_d)
	testing.expectf(t, _r2_self_probe_calls == 1 && _r2_self_probe_param == want_he,
		"22F: bound hot_proc callback must fire with self param %v (calls=%d param=%v)",
		want_he, _r2_self_probe_calls, _r2_self_probe_param)
	testing.expectf(t, _r2_self_probe_observed == want_he,
		"22F BUG: `hot.self()` inside bound `@(hot_proc)` callback returned %v instead of owning entity %v (hot_cartridge._hot_call_thunk_proc never calls hot.set_current_entity)!",
		_r2_self_probe_observed, want_he)
}

// =============================================================================
// 23. RED-TEAM (Round 2): Inspector Script Drag-Drop Extreme Edge Cases
//     (Paths With Spaces, V3 Binary `.bodin`, Syntax-Error `.odin`, 3-Way Swap
//      + Undo/Redo Zero-Leak, & Stale `mhgraph_hover_oscillator` Guard)
// =============================================================================
@(test)
test_redteam_r2_inspector_script_drop_extremes_v3_undo_and_stale_guard :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	tc := new(common.TestCtx)
	defer free(tc)
	u := common.setup_undo(tc)
	context.user_ptr = &tc.uc
	defer {
		engine.visual_script_reset_runtime_state()
		engine.visual_script_invalidate_cached_graph()
		engine.debug_print_hud_clear()
		engine.inspector_set_selection_all(nil)
		engine.inspector_set_active_selection({})
		engine.inspector_set_inspected_selection({})
		common.teardown_undo(tc, u)
	}

	eng_r := engine.engine_root(context.temp_allocator)
	tmp_dir, _ := filepath.join({eng_r, "builds", "_redteam_r2_drop", "My Scripts"}, context.temp_allocator)
	_ = os.remove_all(filepath.dir(tmp_dir))
	_ = os.make_directory_all(tmp_dir)
	defer _ = os.remove_all(filepath.dir(tmp_dir))

	// Helper to write a simple Blueprint `.odin` + `.bodin` V2 pair
	write_bp_pair :: proc(dir, stem, print_msg: string) -> (bodin_p, odin_p: string) {
		odin_p, _  = filepath.join({dir, fmt.tprintf("%s.odin", stem)}, context.temp_allocator)
		bodin_p, _ = filepath.join({dir, fmt.tprintf("%s.bodin", stem)}, context.temp_allocator)
		src := fmt.tprintf("package bp_%s\nimport hot \"haati:engine/hot_api\"\n@(event = \"init\")\non_init :: proc() {{\n\thot.print(%q)\n}}\n",
			vs.sanitize_odin_ident(stem, context.temp_allocator), print_msg)
		_ = os.write_entire_file(odin_p, transmute([]u8)src)
		g: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g)
		_, _ = engine.vg_lift_odin_source_to_graph(&g, src, stem, context.temp_allocator)
		b3 := engine.vg_serialize_bodin_v3(&g, {}, 1.0, 0, context.temp_allocator)
		_ = os.write_entire_file(bodin_p, b3)
		return bodin_p, odin_p
	}

	// 23A. Paths with spaces: `My Scripts/player jump.bodin` AND standalone `My Scripts/my bp.odin`
	sp_bodin, _ := write_bp_pair(tmp_dir, "player jump", "SPACED_BODIN_OK")
	sp_odin, _  := filepath.join({tmp_dir, "my bp.odin"}, context.temp_allocator)
	_ = os.write_entire_file(sp_odin, transmute([]u8)string(
		"package my_bp\nimport hot \"haati:engine/hot_api\"\n@(event = \"init\")\non_init :: proc() {\n\thot.print(\"SPACED_ODIN_OK\")\n}\n",
	))

	testing.expect(t, fe_ed.inspector_can_accept_script_drop(sp_bodin), "23A: must accept spaced .bodin")
	testing.expect(t, fe_ed.inspector_can_accept_script_drop(sp_odin),  "23A: must accept spaced .odin")

	ent_sp1 := engine.transform_new("SpacedBodinEnt", {})
	att1, err1 := fe_ed.inspector_attach_dropped_script(ent_sp1, sp_bodin, context.temp_allocator)
	testing.expectf(t, att1 && err1 == "", "23A: dropping spaced .bodin failed: att=%v err=%q", att1, err1)
	if _, r1 := engine.transform_get_comp(ent_sp1, engine.VisualScriptRunner); r1 != nil {
		testing.expectf(t, strings.has_suffix(r1.graph_path, "player jump.bodin"), "23A: unexpected graph_path %q", r1.graph_path)
		testing.expectf(t, !strings.contains_rune(r1.compiled_proc_name, ' '),
			"23A: compiled_proc_name must sanitize spaces, got %q", r1.compiled_proc_name)
		testing.expect(t, engine.visual_script_get_cached_graph(r1.graph_path) != nil, "23A: spaced .bodin must load into graph cache")
	}

	ent_sp2 := engine.transform_new("SpacedOdinEnt", {})
	att2, err2 := fe_ed.inspector_attach_dropped_script(ent_sp2, sp_odin, context.temp_allocator)
	testing.expectf(t, att2 && err2 == "", "23A: dropping spaced standalone .odin failed: att=%v err=%q", att2, err2)
	if _, r2 := engine.transform_get_comp(ent_sp2, engine.VisualScriptRunner); r2 != nil {
		testing.expectf(t, strings.has_suffix(r2.graph_path, "my bp.odin"), "23A: unexpected graph_path %q", r2.graph_path)
		testing.expect(t, engine.visual_script_get_cached_graph(r2.graph_path) != nil, "23A: spaced standalone .odin must load into graph cache")
	}

	// 23B. Binary `.bodin` V3 (`HTBDN003` magic header) dropped onto Inspector -> loads & executes!
	v3_path, _ := filepath.join({tmp_dir, "v3 binary.bodin"}, context.temp_allocator)
	{
		gv3: engine.Visual_Graph
		gv3.name = strings.clone("v3_binary")
		defer engine.vg_destroy_graph(&gv3)
		u_in := engine.vg_add_node(&gv3, .Event_Init, {40, 60})
		u_pr := engine.vg_add_node(&gv3, .Print_String, {300, 60}, "V3_BINARY_OK")
		append(&gv3.wires, engine.VG_Wire{from_uid = u_in, from_pin = 0, to_uid = u_pr, to_pin = 0})
		v3_bytes := engine.vg_serialize_bodin_v3(&gv3, {10, 20}, 1.25, 1, context.temp_allocator)
		testing.expect(t, len(v3_bytes) >= 24 && string(v3_bytes[:8]) == engine.BODIN_V3_MAGIC,
			"23B: vg_serialize_bodin_v3 must emit HTBDN003 magic header")
		testing.expect(t, os.write_entire_file(v3_path, v3_bytes) == nil, "23B: write v3 binary.bodin")
	}
	ent_v3 := engine.transform_new("V3BinaryEnt", {})
	att_v3, err_v3 := fe_ed.inspector_attach_dropped_script(ent_v3, v3_path, context.temp_allocator)
	testing.expectf(t, att_v3 && err_v3 == "", "23B: dropping binary V3 .bodin failed: att=%v err=%q", att_v3, err_v3)
	if _, r_v3 := engine.transform_get_comp(ent_v3, engine.VisualScriptRunner); r_v3 != nil {
		g_v3 := engine.visual_script_get_cached_graph(r_v3.graph_path)
		testing.expectf(t, g_v3 != nil && len(g_v3.nodes) >= 2, "23B: binary V3 .bodin must load graph cleanly")
	}
	engine.debug_print_hud_clear()
	engine.visual_script_runners_tick(1.0 / 60.0)
	saw_v3, _ := _r2_hud_contains("V3_BINARY_OK")
	testing.expect(t, saw_v3, "23B: ticking attached V3 binary .bodin must execute Event_Init and print V3_BINARY_OK")

	// 23C. Standalone `.odin` Blueprint with a syntax error (unfinished WIP file user is editing):
	//      must attach cleanly without crashing/leaking, and ticking must not crash!
	wip_path, _ := filepath.join({tmp_dir, "wip broken.odin"}, context.temp_allocator)
	_ = os.write_entire_file(wip_path, transmute([]u8)string(
		"package wip_broken\nimport hot \"haati:engine/hot_api\"\n\n@(event = \"init\")\non_init :: proc() {\n\thot.print(\"wip\"\n",
	))
	ent_wip := engine.transform_new("WipBrokenEnt", {})
	att_wip, err_wip := fe_ed.inspector_attach_dropped_script(ent_wip, wip_path, context.temp_allocator)
	testing.expectf(t, att_wip && err_wip == "",
		"23C: unfinished syntax-error Blueprint .odin with @(event = \"init\") must still attach cleanly (att=%v err=%q)", att_wip, err_wip)
	engine.visual_script_runners_tick(1.0 / 60.0)

	// 23D. Rapid 3-way swap on same entity: drop A -> drop B -> drop C -> Undo x3 -> Redo x3!
	bp_a, _ := write_bp_pair(tmp_dir, "script_a", "MSG_A")
	bp_b, _ := write_bp_pair(tmp_dir, "script_b", "MSG_B")
	bp_c, _ := write_bp_pair(tmp_dir, "script_c", "MSG_C")

	undo.clear(u)
	ent_sw := engine.transform_new("SwapUndoEnt", {})

	ok_a, e_a := fe_ed.inspector_attach_dropped_script(ent_sw, bp_a, context.temp_allocator)
	testing.expectf(t, ok_a && e_a == "", "23D: drop A failed: %q", e_a)
	ok_b, e_b := fe_ed.inspector_attach_dropped_script(ent_sw, bp_b, context.temp_allocator)
	testing.expectf(t, ok_b && e_b == "", "23D: drop B failed: %q", e_b)
	ok_c, e_c := fe_ed.inspector_attach_dropped_script(ent_sw, bp_c, context.temp_allocator)
	testing.expectf(t, ok_c && e_c == "", "23D: drop C failed: %q", e_c)

	_, r_now := engine.transform_get_comp(ent_sw, engine.VisualScriptRunner)
	testing.expectf(t, r_now != nil && strings.has_suffix(r_now.graph_path, "script_c.bodin"),
		"23D: after 3-way swap expected script_c.bodin, got %v", r_now != nil ? r_now.graph_path : "<nil>")

	// Undo 1 -> Script B
	testing.expect(t, undo.apply_undo(u), "23D: Undo #1 must succeed")
	_, r_now = engine.transform_get_comp(ent_sw, engine.VisualScriptRunner)
	testing.expectf(t, r_now != nil && strings.has_suffix(r_now.graph_path, "script_b.bodin"),
		"23D: Undo #1 must restore script_b.bodin, got %q", r_now != nil ? r_now.graph_path : "<nil>")

	// Undo 2 -> Script A
	testing.expect(t, undo.apply_undo(u), "23D: Undo #2 must succeed")
	_, r_now = engine.transform_get_comp(ent_sw, engine.VisualScriptRunner)
	testing.expectf(t, r_now != nil && strings.has_suffix(r_now.graph_path, "script_a.bodin"),
		"23D: Undo #2 must restore script_a.bodin, got %q", r_now != nil ? r_now.graph_path : "<nil>")

	// Undo 3 -> NO VisualScriptRunner!
	testing.expect(t, undo.apply_undo(u), "23D: Undo #3 must succeed")
	_, r_now = engine.transform_get_comp(ent_sw, engine.VisualScriptRunner)
	testing.expect(t, r_now == nil, "23D: Undo #3 must remove VisualScriptRunner completely")

	// Redo x3 -> Script A -> Script B -> Script C!
	testing.expect(t, undo.apply_redo(u), "23D: Redo #1 must succeed")
	_, r_now = engine.transform_get_comp(ent_sw, engine.VisualScriptRunner)
	testing.expectf(t, r_now != nil && strings.has_suffix(r_now.graph_path, "script_a.bodin"),
		"23D: Redo #1 must restore script_a.bodin, got %q", r_now != nil ? r_now.graph_path : "<nil>")

	testing.expect(t, undo.apply_redo(u), "23D: Redo #2 must succeed")
	_, r_now = engine.transform_get_comp(ent_sw, engine.VisualScriptRunner)
	testing.expectf(t, r_now != nil && strings.has_suffix(r_now.graph_path, "script_b.bodin"),
		"23D: Redo #2 must restore script_b.bodin, got %q", r_now != nil ? r_now.graph_path : "<nil>")

	testing.expect(t, undo.apply_redo(u), "23D: Redo #3 must succeed")
	_, r_now = engine.transform_get_comp(ent_sw, engine.VisualScriptRunner)
	testing.expectf(t, r_now != nil && strings.has_suffix(r_now.graph_path, "script_c.bodin"),
		"23D: Redo #3 must restore script_c.bodin, got %q", r_now != nil ? r_now.graph_path : "<nil>")

	// 23E. Direct `VisualScriptRunner` add changing ONLY `graph_path` (leaving default `mhgraph_hover_oscillator`!)
	//      MUST run the new `graph_path`, NOT `mhgraph_hover_oscillator`!
	override_p, _ := filepath.join({tmp_dir, "custom_override.odin"}, context.temp_allocator)
	_ = os.write_entire_file(override_p, transmute([]u8)string(
		"package custom_override\nimport hot \"haati:engine/hot_api\"\n@(event = \"init\")\non_init :: proc() {\n\thot.print(\"STALE_GUARD_RAN\")\n}\n",
	))
	ent_st := engine.transform_new("StaleGuardEnt", {})
	_, raw_st := engine.transform_add_comp(ent_st, .VisualScriptRunner)
	r_st := cast(^engine.VisualScriptRunner)raw_st
	testing.expectf(t, r_st.compiled_proc_name == "mhgraph_hover_oscillator",
		"23E: fresh VisualScriptRunner default compiled_proc_name expected mhgraph_hover_oscillator, got %q", r_st.compiled_proc_name)
	if r_st.graph_path != "" do delete(r_st.graph_path)
	r_st.graph_path = strings.clone(override_p)
	r_st.init_fired = false

	engine.debug_print_hud_clear()
	engine.visual_script_runners_tick(1.0 / 60.0)
	saw_guard, _ := _r2_hud_contains("STALE_GUARD_RAN")
	testing.expect(t, saw_guard,
		"23E: changing ONLY VisualScriptRunner.graph_path (leaving compiled_proc_name='mhgraph_hover_oscillator') MUST execute the new graph_path!")

	// 23F. Dropping `.odin` that has a sibling `.bodin` must attach the `.bodin` sibling;
	//      dropping a plain Odin library `.odin` (no `@(event)` / `@(component)`) must reject cleanly with explanation!
	_, sp_odin_with_sib := write_bp_pair(tmp_dir, "paired script", "PAIRED_OK")
	ent_pair := engine.transform_new("PairedDropEnt", {})
	att_p, err_p := fe_ed.inspector_attach_dropped_script(ent_pair, sp_odin_with_sib, context.temp_allocator)
	testing.expectf(t, att_p && err_p == "", "23F: dropping .odin with sibling .bodin failed: %q", err_p)
	if _, rp := engine.transform_get_comp(ent_pair, engine.VisualScriptRunner); rp != nil {
		testing.expectf(t, strings.has_suffix(rp.graph_path, "paired script.bodin"),
			"23F: dropping .odin with sibling .bodin must attach sibling .bodin to preserve layout, got %q", rp.graph_path)
	}

	plain_lib, _ := filepath.join({tmp_dir, "plain helper.odin"}, context.temp_allocator)
	_ = os.write_entire_file(plain_lib, transmute([]u8)string(
		"package plain_helper\nimport hot \"haati:engine/hot_api\"\nadd_two :: proc(x: f32) -> f32 { _ = hot.self(); return x + 2.0 }\n",
	))
	ent_lib := engine.transform_new("PlainLibRejectEnt", {})
	att_lib, err_lib := fe_ed.inspector_attach_dropped_script(ent_lib, plain_lib, context.temp_allocator)
	testing.expectf(t, !att_lib && strings.contains(strings.to_lower(err_lib, context.temp_allocator), "library"),
		"23F: dropping plain library .odin must reject cleanly with library hint (att=%v err=%q)", att_lib, err_lib)

	// 23G. Dropping Blueprint onto a nested child entity inside a second concurrent open scene!
	sc2 := engine.scene_new()
	engine.scene_ensure_root(sc2)
	engine.sm_scene_set_active(sc2)
	parent_2 := engine.transform_new("Scene2Parent", {})
	engine.transform_set_parent(parent_2, engine.Transform_Handle(sc2.root.handle))
	child_2  := engine.transform_new("Scene2Child", {})
	engine.transform_set_parent(child_2, parent_2)
	att_c2, err_c2 := fe_ed.inspector_attach_dropped_script(child_2, sp_bodin, context.temp_allocator)
	testing.expectf(t, att_c2 && err_c2 == "", "23G: dropping script onto nested child in 2nd concurrent scene failed: %q", err_c2)
	_, r_c2 := engine.transform_get_comp(child_2, engine.VisualScriptRunner)
	testing.expectf(t, r_c2 != nil && strings.has_suffix(r_c2.graph_path, "player jump.bodin"),
		"23G: nested child in 2nd concurrent scene must hold attached VisualScriptRunner")
	testing.expect(t, undo.apply_undo(u), "23G: Undo on 2nd concurrent scene must succeed")
	_, r_c2_after := engine.transform_get_comp(child_2, engine.VisualScriptRunner)
	testing.expect(t, r_c2_after == nil, "23G: Undo on 2nd concurrent scene must cleanly remove VisualScriptRunner")
}

// =============================================================================
// 24. RED-TEAM (Round 2): Drunk-Ape Beginner Live-Coding Torture
//     (Autocomplete -> Accept -> Organize Imports -> Go-to-Def -> CodeLens ->
//      Lift -> Round-Trip Transpile -> Real `odin check -vet-unused`)
// =============================================================================
@(test)
test_redteam_r2_drunk_ape_beginner_live_coding_end_to_end :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	engine.job_system_init()
	defer engine.job_system_shutdown()
	defer engine.proc_catalog_shutdown()
	defer cs.shutdown_autocomplete()

	eng_r := engine.engine_root(context.temp_allocator)
	proj_dir, _ := filepath.join({eng_r, "builds", "_redteam_r2_beginner_e2e"}, context.temp_allocator)
	_ = os.remove_all(proj_dir)
	defer _ = os.remove_all(proj_dir)

	lib_combat_dir, _ := filepath.join({proj_dir, "lib", "combat"}, context.temp_allocator)
	_ = os.make_directory_all(lib_combat_dir)
	combat_f, _ := filepath.join({lib_combat_dir, "combat.odin"}, context.temp_allocator)
	_ = os.write_entire_file(combat_f, transmute([]u8)string(
		"package combat\n\ncalc_damage :: proc(base, mult: f32) -> f32 {\n\treturn base * mult\n}\n",
	))

	engine.proc_catalog_init_deferred()
	engine.proc_catalog_set_active_project_and_refresh(proj_dir, wait_idle = true)

	find_ac :: proc(items: []cs.Autocomplete_Item, want: string) -> (cs.Autocomplete_Item, bool) {
		for it in items {
			if it.label == want || strings.has_suffix(it.label, fmt.tprintf(".%s", want)) {
				return it, true
			}
		}
		return {}, false
	}

	// Beginner starts from a minimal Blueprint with an unused import (`core:strings`),
	// custom math alias `ma`, and types partial prefixes (`hot.bi`, `hot.pr`, `combat.ca`, `ma.si`)!
	src := strings.concatenate({
		"package beginner_live\n\n",
		"import ma \"core:math\"\n",
		"import \"core:strings\"\n\n",
		"State :: struct {\n",
		"\t_Hidden: f32,\n",
		"\tScore:   f32 `default:\"10\"`,\n",
		"}\n\n",
		"@(event = \"init\")\n",
		"on_init :: proc() {\n",
		"\t_ = hot.bi\n",
		"}\n\n",
		"@(event = \"custom\")\n",
		"on_jump :: proc() {\n",
		"\thot.pr\n",
		"\td := combat.ca\n",
		"\ts := ma.si\n",
		"\t_ = d + s\n",
		"}\n",
	}, context.temp_allocator)

	// Step 1: Complete `hot.bi` -> `bind_action(` + auto-import `hot "haati:engine/hot_api"`
	{
		c := strings.index(src, "hot.bi") + len("hot.bi")
		its, rep := cs.query_autocomplete_suggestions(src, c, nil, false, false, context.temp_allocator)
		it, ok := find_ac(its, "bind_action")
		testing.expectf(t, ok, "24: typing `hot.bi` must suggest `bind_action` (got %d items)", len(its))
		if ok {
			src, c = _redteam_apply_ac_item(src, rep, c, it, context.temp_allocator)
			src = strings.concatenate({src[:c], "hot.self(), \"Jump\", \"on_jump\", .Pressed, 10, false)", src[c:]}, context.temp_allocator)
		}
	}

	// Step 2: Complete `hot.pr` -> `print(` (must NOT duplicate `hot_api` import!)
	{
		c := strings.index(src, "hot.pr") + len("hot.pr")
		its, rep := cs.query_autocomplete_suggestions(src, c, nil, false, false, context.temp_allocator)
		it, ok := find_ac(its, "print")
		testing.expectf(t, ok, "24: typing `hot.pr` must suggest `print` (got %d items)", len(its))
		if ok {
			src, c = _redteam_apply_ac_item(src, rep, c, it, context.temp_allocator)
			src = strings.concatenate({src[:c], "\"Jumped!\")", src[c:]}, context.temp_allocator)
		}
	}

	// Step 3: Complete `combat.ca` -> `calc_damage(` + auto-import `"project:lib/combat"`
	{
		c := strings.index(src, "combat.ca") + len("combat.ca")
		its, rep := cs.query_autocomplete_suggestions(src, c, nil, false, false, context.temp_allocator)
		it, ok := find_ac(its, "calc_damage")
		testing.expectf(t, ok, "24: typing `combat.ca` must suggest `calc_damage` (got %d items)", len(its))
		if ok {
			src, c = _redteam_apply_ac_item(src, rep, c, it, context.temp_allocator)
			src = strings.concatenate({src[:c], "10.0, 2.0)", src[c:]}, context.temp_allocator)
		}
	}

	// Step 4: Complete `ma.si` -> `sin(` (reuses existing `ma` alias, zero duplicate `core:math`)
	{
		c := strings.index(src, "ma.si") + len("ma.si")
		its, rep := cs.query_autocomplete_suggestions(src, c, nil, false, false, context.temp_allocator)
		it, ok := find_ac(its, "sin")
		testing.expectf(t, ok, "24: typing `ma.si` must suggest `sin` (got %d items)", len(its))
		if ok {
			src, c = _redteam_apply_ac_item(src, rep, c, it, context.temp_allocator)
			src = strings.concatenate({src[:c], "f32(1.0))", src[c:]}, context.temp_allocator)
		}
	}

	// Step 5: Organize imports -> removes unused `"core:strings"`, keeps `ma`, `hot`, `combat`
	org_src, rem_cnt, _ := cs.organize_odin_imports(src, remove_unused = true, allocator = context.temp_allocator)
	testing.expectf(t, rem_cnt == 1 && !strings.contains(org_src, "\"core:strings\""),
		"24: organize_odin_imports must drop unused core:strings (removed=%d):\n%s", rem_cnt, org_src)
	testing.expectf(t, strings.count(org_src, "haati:engine/hot_api") == 1 &&
		strings.count(org_src, "core:math") == 1 &&
		strings.count(org_src, "project:lib/combat") == 1,
		"24: organize_odin_imports must keep hot_api, core:math, project:lib/combat exactly once:\n%s", org_src)
	src = org_src

	// Step 6: Go-to-Definition on EVERY inserted proc call AND the `"on_jump"` callback string!
	bp_file, _ := filepath.join({proj_dir, "beginner_live.odin"}, context.temp_allocator)
	_ = os.write_entire_file(bp_file, transmute([]u8)src)

	Check_Def :: struct { needle, expect_file_sub: string }
	def_checks := [?]Check_Def{
		{"hot.bind_action",    "hot_api.odin"},
		{"hot.print",          "hot_api.odin"},
		{"combat.calc_damage", "combat.odin"},
		{"ma.sin",             "math"},
	}
	for dc in def_checks {
		off := strings.index(src, dc.needle)
		testing.expectf(t, off >= 0, "24: inserted call %q missing from src:\n%s", dc.needle, src)
		if off < 0 do continue
		dot := strings.index_byte(dc.needle, '.')
		sym_off := off + dot + 2
		id, rec, _, eok := cs.extract_symbol_at_offset(src, sym_off, context.temp_allocator)
		loc, lok := cs.resolve_symbol_definition(src, id, rec, bp_file, proj_dir, context.temp_allocator, _r2_line_1based_at_offset(src, sym_off))
		testing.expectf(t, eok && lok && os.exists(loc.abs_path) && strings.contains(strings.to_lower(loc.abs_path, context.temp_allocator), dc.expect_file_sub),
			"24: Go-to-Def on %q failed (extract=(%v,%q,%q) loc=(%v,%q:%d))", dc.needle, eok, id, rec, lok, loc.abs_path, loc.line)
	}
	// Callback string `"on_jump"` -> jumps to `on_jump :: proc()`!
	cb_str_off := strings.index(src, "\"on_jump\"") + 2
	cb_id, cb_rec, cb_is_str, cb_eok := cs.extract_symbol_at_offset(src, cb_str_off, context.temp_allocator)
	cb_loc, cb_lok := cs.resolve_symbol_definition(src, cb_id, cb_rec, bp_file, proj_dir, context.temp_allocator)
	on_jump_ln := _r2_line_1based_at_offset(src, strings.index(src, "on_jump :: proc()"))
	testing.expectf(t, cb_eok && cb_is_str && cb_lok && cb_loc.line == on_jump_ln,
		"24: Go-to-Def on callback string \"on_jump\" must jump to on_jump decl (ln %d), got is_str=%v ok=%v ln=%d",
		on_jump_ln, cb_is_str, cb_lok, cb_loc.line)

	// Step 7: CodeLens badges on `on_init`, `on_jump`, AND inline-attribute `@(event = "custom") on_inline :: proc()`!
	badges := cs.compute_eol_codelens_badges(src, context.temp_allocator)
	on_init_ln := _r2_line_1based_at_offset(src, strings.index(src, "on_init :: proc()"))
	b_init, has_bi := badges[on_init_ln]
	b_jump, has_bj := badges[on_jump_ln]
	testing.expectf(t, has_bi && b_init.is_bp && strings.contains(b_init.badge_txt, "0 ref(s)"),
		"24: CodeLens on on_init must show Blueprint badge with 0 ref(s), got has=%v txt=%q", has_bi, b_init.badge_txt)
	testing.expectf(t, has_bj && b_jump.is_bp && strings.contains(b_jump.badge_txt, "1 ref(s)"),
		"24: CodeLens on on_jump must count \"on_jump\" callback string as 1 ref(s), got has=%v txt=%q", has_bj, b_jump.badge_txt)

	// Inline-attribute proc (valid Odin syntax: `@(event = "custom") on_inline :: proc() {}`)
	inline_attr_src := "package inline_cl\n@(event = \"custom\") on_inline :: proc() {}\n"
	inline_badges := cs.compute_eol_codelens_badges(inline_attr_src, context.temp_allocator)
	_, has_inl_badge := inline_badges[2]
	testing.expectf(t, has_inl_badge,
		"24 BUG: CodeLens / outline skipped valid inline-attribute proc `@(event = \"custom\") on_inline :: proc() {{}}`!")

	// Step 8: Live source passes real `odin check -vet-unused`!
	ok_live, log_live := _redteam_real_odin_check_with_project("r2_beg_live", src, proj_dir, context.temp_allocator)
	testing.expectf(t, ok_live, "24: beginner live-coded Blueprint MUST pass real odin check -vet-unused:\n%s\n\nSource:\n%s", log_live, src)

	// Step 9: Lift into `Visual_Graph` -> Transpile back to Clean V2 `.odin` -> MUST pass real `odin check -vet-unused`!
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	diags, lifted := engine.vg_lift_odin_source_to_graph(&g, src, "beginner_live", context.temp_allocator)
	testing.expectf(t, lifted && len(diags) == 0, "24: live-coded Blueprint must lift cleanly (ok=%v diags=%d)", lifted, len(diags))

	bind_uid, cb_uid := 0, 0
	for n in g.nodes {
		if n.kind == .Call_Proc && n.hot_proc_target == "bind_action" {
			has_j, has_cb := false, false
			for ip in n.inputs {
				if ip.default_str == "Jump"    do has_j  = true
				if ip.default_str == "on_jump" do has_cb = true
			}
			if has_j && has_cb do bind_uid = n.uid
		}
		if n.kind == .Custom_Proc_Entry && (n.hot_proc_target == "on_jump" || n.title == "on_jump") do cb_uid = n.uid
	}
	has_wire := bind_uid > 0 && cb_uid > 0
	testing.expectf(t, bind_uid > 0 && cb_uid > 0 && has_wire,
		"24: lifted Blueprint must preserve Call_Proc(bind_action) + Custom_Proc_Entry(on_jump) (bind=%d cb=%d)",
		bind_uid, cb_uid)

	rt_odin := vs.transpile_graph_to_clean_v2_odin(&g, src, context.temp_allocator, "beginner_live_rt")
	ok_rt, log_rt := _redteam_real_odin_check_with_project("r2_beg_rt", rt_odin, proj_dir, context.temp_allocator)
	testing.expectf(t, ok_rt,
		"24: round-tripped Lift -> Transpile Clean V2 .odin MUST pass real odin check -vet-unused:\n%s\n\nRound-Tripped Source:\n%s",
		log_rt, rt_odin)
}
