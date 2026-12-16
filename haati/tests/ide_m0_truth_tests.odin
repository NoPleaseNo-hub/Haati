package tests

import "core:strings"
import "core:testing"
import cc "haati:editor/code_canvas"
import cs "haati:editor/code_studio"
import vs "haati:editor/visual_script"
import "haati:engine"
import hot "haati:engine/hot_api"

@(test)
test_m0_bind_input_overloads_and_ranking :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	engine.proc_catalog_init_deferred()
	defer engine.proc_catalog_shutdown()

	// 1. Typing `bind_input` ranks `hot.bind_input` #0 (NEVER penalized below `bind_action`)
	src := "package p\non_init :: proc() {\n\tbind_input"
	items, _ := cs.query_autocomplete_suggestions(src, len(src), nil, false, false, context.temp_allocator)
	testing.expect(t, len(items) > 0, "typing bind_input must return completions")
	if len(items) > 0 {
		testing.expectf(t, items[0].label == "hot.bind_input", "expected #0 hot.bind_input, got %q", items[0].label)
	}

	// 2. Call-tip for `hot.bind_input(` surfaces ALL V15 overloads (not remapped to `bind_action`!)
	src_call := "package p\nimport hot \"haati:engine/hot_api\"\non_init :: proc() {\n\thot.bind_input("
	tip, ok_tip := cs.extract_call_tip_info(src_call, len(src_call), context.temp_allocator)
	testing.expect(t, ok_tip, "hot.bind_input( must produce a call-tip")
	testing.expectf(t, len(tip.overloads) >= 4, "hot.bind_input( must preserve multiple overloads, got %d", len(tip.overloads))
	testing.expectf(t, strings.contains(tip.signature, "bind_input("), "bind_input( call-tip must NOT remap to bind_action: %q", tip.signature)

	// 3. Custom import alias `import h "haati:engine/hot_api"` resolves `h.print(` and `h.printf(` with `..any`
	src_al := "package p\nimport h \"haati:engine/hot_api\"\non_init :: proc() {\n\th.printf("
	tip_al, ok_al := cs.extract_call_tip_info(src_al, len(src_al), context.temp_allocator)
	testing.expect(t, ok_al, "aliased h.printf( must resolve call-tip")
	testing.expectf(t, strings.contains(tip_al.signature, "..any"), "hot.printf signature must preserve variadic ..any, got %q", tip_al.signature)

	// 4. `fmt.println(` resolves immediately even before async stdlib scan finishes
	src_fmt := "package p\nimport \"core:fmt\"\non_init :: proc() {\n\tfmt.println("
	tip_fmt, ok_fmt := cs.extract_call_tip_info(src_fmt, len(src_fmt), context.temp_allocator)
	testing.expectf(t, ok_fmt && strings.contains(tip_fmt.signature, "println("), "fmt.println( must resolve immediately, got ok=%v sig=%q", ok_fmt, tip_fmt.signature)
}

@(test)
test_m0_nested_proc_delegate_param_splitting_and_stub :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	sig := "register(id: int, cb: proc(a: int, b: f32) -> bool, color: [4]f32 = {1, 2, 3, 4})"
	params := cs.split_top_level_odin_params(sig, context.temp_allocator)
	testing.expectf(t, len(params) == 3, "expected 3 top-level params, got %d: %v", len(params), params)
	if len(params) == 3 {
		testing.expectf(t, params[1] == "cb: proc(a: int, b: f32) -> bool", "nested proc param must stay intact, got %q", params[1])
		testing.expectf(t, params[2] == "color: [4]f32 = {1, 2, 3, 4}", "composite default must stay intact, got %q", params[2])
	}

	// First-class Odin `proc(...)` delegate argument autocomplete suggests exact inline proc stub
	src := "package p\nregister :: proc(id: int, cb: proc(a: int, b: f32) -> bool) {}\non_init :: proc() {\n\tregister(1, "
	items, _ := cs.query_autocomplete_suggestions(src, len(src), nil, true, false, context.temp_allocator)
	found_inline := false
	for it in items {
		if strings.contains(it.insert_text, "proc(a: int, b: f32) -> bool") {
			found_inline = true
			break
		}
	}
	testing.expect(t, found_inline, "expected autocomplete to generate exact matching inline proc(a: int, b: f32) -> bool delegate")
}

@(test)
test_m0_no_custom_hot_print_and_begin_play_warning :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	engine.proc_catalog_init_deferred()
	defer engine.proc_catalog_shutdown()

	// 1. Inspecting a `.Call_Proc` `hot.print` node must NEVER fabricate `custom_hot_print`!
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	ent, ok_e := engine.proc_catalog_find_entry("haati:engine/hot_api", "print", context.temp_allocator)
	testing.expect(t, ok_e, "hot.print must exist in catalog")
	if ok_e {
		uid := engine.vg_add_call_proc_node(&g, ent, {})
		nd := engine.vg_find_node(&g, uid)
		preview := vs.format_builtin_node_readonly_odin(nd, &g, context.temp_allocator)
		testing.expectf(t, !strings.contains(preview, "custom_hot_print"), "Call_Proc preview must NEVER fabricate custom_hot_print:\n%s", preview)
		testing.expectf(t, strings.contains(preview, "hot.print("), "Call_Proc preview must call real hot.print(:\n%s", preview)
	}

	// 2. Writing `begin_play :: proc() { for {} }` emits explicit unwired lifecycle warning + Quick Fix!
	src_bp := "package p\nbegin_play :: proc() {\n\tfor {}\n}\n"
	diags, _ := cs.check_odin_syntax_in_ram(src_bp, false, context.temp_allocator)
	found_warn := false
	warn_line := 0
	warn_msg := ""
	for d in diags {
		if d.is_warning && strings.contains(d.message, "NOT a Haati lifecycle event") {
			found_warn = true
			warn_line = d.line
			warn_msg = d.message
			break
		}
	}
	testing.expect(t, found_warn, "unwired begin_play :: proc() must emit lifecycle warning")
	if found_warn {
		qfs := cs.build_line_quick_fixes(src_bp, warn_line, warn_msg, false, context.temp_allocator)
		testing.expect(t, len(qfs) >= 2, "begin_play warning must offer @(event = \"init\") and rename-to-on_init Quick Fixes")
	}
}

@(test)
test_m0_bind_input_lifts_and_multicursor_selection_replace :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. `hot.bind_input(hot.self(), "Jump", "on_jump")` lifts directly to `.Bind_Input_Action`
	src := `package p
import hot "haati:engine/hot_api"
@(event = "init")
on_init :: proc() {
	hot.bind_input(hot.self(), "Jump", "on_jump", .Pressed)
	hot.bind_move(hot.self(), "on_move")
}
@(event = "custom")
on_jump :: proc() {}
@(event = "custom")
on_move :: proc() {}
`
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	_, ok_lift := engine.vg_lift_odin_source_to_graph(&g, src, "m0_bind_test", context.temp_allocator)
	testing.expect(t, ok_lift, "V15 bind_input + bind_move script must lift cleanly")
	has_act, has_vec, saw_legacy_hardcoded := false, false, false
	for n in g.nodes {
		if n.kind == .Bind_Input_Action || n.kind == .Bind_Input_Vector do saw_legacy_hardcoded = true
		if n.kind == .Call_Proc && n.hot_proc_target == "bind_input" {
			has_j, has_cb := false, false
			for ip in n.inputs {
				if ip.default_str == "Jump"    do has_j  = true
				if ip.default_str == "on_jump" do has_cb = true
			}
			if has_j && has_cb do has_act = true
		}
		if n.kind == .Call_Proc && n.hot_proc_target == "bind_move" {
			for ip in n.inputs {
				if ip.default_str == "on_move" do has_vec = true
			}
		}
	}
	testing.expect(t, !saw_legacy_hardcoded, "hot.bind_input / hot.bind_move must NEVER be replaced by legacy hardcoded Bind_Input_Action/Vector nodes")
	testing.expect(t, has_act, "hot.bind_input must lift to clean Call_Proc('bind_input') with Jump + on_jump pins")
	testing.expect(t, has_vec, "hot.bind_move must lift to clean Call_Proc('bind_move') with on_move pin")

	// 2. Native code_canvas single-cursor selection replacement works cleanly
	c: cc.Canvas
	cc.canvas_init(&c, "hello world")
	defer cc.canvas_destroy(&c)
	cc.canvas_set_cursor(&c, 5, 0)
	_ = cc.canvas_insert_text(&c, "hi")
	upd := cc.canvas_text(&c)
	new_p := cc.canvas_primary_cursor(&c).pos
	testing.expectf(t, upd == "hi world" && new_p == 2, "expected 'hi world' (cursor 2), got %q (%d)", upd, new_p)

	// 3. CodeLens `[Blueprint]` badge only marks procs that actually have `@(event`/`@(bp_node`, not plain helpers!
	cl_src := "package p\n@(event = \"init\")\non_init :: proc() {}\nhelper_fn :: proc() {}\n"
	badges := cs.compute_eol_codelens_badges(cl_src, context.temp_allocator)
	testing.expect(t, badges[3].is_bp, "on_init with @(event) must be marked [Blueprint]")
	testing.expect(t, !badges[4].is_bp, "plain helper_fn must NOT inherit [Blueprint] from whole file")

	// 4. `.Call_Proc` for `hot.print` actually executes live in Tier-1 graph evaluation!
	engine.debug_print_hud_clear()
	defer engine.debug_print_hud_clear()
	engine.proc_catalog_init_deferred()
	defer engine.proc_catalog_shutdown()
	g2: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g2)
	ev_u := engine.vg_add_node(&g2, .Event_Init, {})
	if p_ent, ok_p := engine.proc_catalog_find_entry("haati:engine/hot_api", "print", context.temp_allocator); ok_p {
		cp_u := engine.vg_add_call_proc_node(&g2, p_ent, {200, 0})
		if cn := engine.vg_find_node(&g2, cp_u); cn != nil && len(cn.inputs) > 1 {
			if cn.inputs[1].default_str != "" do delete(cn.inputs[1].default_str)
			cn.inputs[1].default_str = strings.clone("M0_CALL_PROC_LIVE_OK")
		}
		append(&g2.wires, engine.VG_Wire{from_uid = ev_u, from_pin = 0, to_uid = cp_u, to_pin = 0})
		bb: engine.VG_Runtime_Blackboard
		defer engine.vg_destroy_blackboard(&bb)
		engine.vg_eval_event_live(&g2, &bb, {}, 0.016, .Event_Init)
		snap_buf: [24]engine.Debug_Print_Entry
		snap_n := engine.debug_print_hud_snapshot(snap_buf[:])
		found_msg := false
		for i in 0 ..< snap_n {
			if strings.contains(engine.debug_print_entry_text(&snap_buf[i]), "M0_CALL_PROC_LIVE_OK") {
				found_msg = true
				break
			}
		}
		testing.expect(t, found_msg, ".Call_Proc for hot.print must execute live in Tier-1 and reach debug_print_hud")
	}
	_ = hot.Hot_Pin_Type.Float
}
