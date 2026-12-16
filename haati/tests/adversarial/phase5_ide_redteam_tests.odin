package adversarial_tests

// =============================================================================
// Phase 5 Red-Team QA Torture Suite (Blueprint Studio & Code Studio Audit)
// =============================================================================
// Ruthless, fair end-to-end audit targeting all 5 Phase 5 attack surfaces:
//   1. Inline Pin Binding (`bound_expr`) & Unified Expression Lifting
//   2. Signature-Driven Custom Events & Real V2 Clean `.odin` `Delay`
//   3. Graph Clipboard (`Ctrl+C`/`Ctrl+V`/`Ctrl+D`) & Bare-`C` Comment Guard
//   4. Code Studio Smart Hover Cards (`resolve_hover_card_at_offset`)
//   5. Code Studio Bulletproof Autocomplete (`scan_buffer_top_decls_fast` +
//      `query_autocomplete_suggestions`)
//
// Zero weakened assertions: any legitimate failure stays red to expose real bugs.

import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"

import cs "haati:editor/code_studio"
import nc "haati:editor/node_canvas"
import vs "haati:editor/visual_script"
import engine "haati:engine"
import common "haati:tests/common"

@(private = "file")
_p5_real_odin_check :: proc(tag, src: string, allocator := context.temp_allocator) -> (ok: bool, log_txt: string) {
	ok_chk, _, log_out := common.run_odin_check_source(tag, src, "", 60000, allocator)
	return ok_chk, log_out
}

@(private = "file")
_p5_hud_count_containing :: proc(needle: string) -> (count: int, last_entry: engine.Debug_Print_Entry) {
	entries: [32]engine.Debug_Print_Entry
	n := engine.debug_print_hud_snapshot(entries[:])
	for i in 0 ..< n {
		if strings.contains(engine.debug_print_entry_text(&entries[i]), needle) {
			count += 1
			last_entry = entries[i]
		}
	}
	return count, last_entry
}

@(private = "file")
_p5_rgb_u8_near :: proc(a, b: [3]u8, tol: int = 1) -> bool {
	return abs(int(a[0]) - int(b[0])) <= tol &&
	       abs(int(a[1]) - int(b[1])) <= tol &&
	       abs(int(a[2]) - int(b[2])) <= tol
}

@(private = "file")
_p5_find_first_node_of_kind :: proc(g: ^engine.Visual_Graph, kind: engine.VG_Node_Kind) -> ^engine.VG_Node {
	for &n in g.nodes {
		if n.kind == kind do return &n
	}
	return nil
}

@(private = "file")
_p5_find_ac_item :: proc(items: []cs.Autocomplete_Item, label: string) -> (item: cs.Autocomplete_Item, ok: bool) {
	for it in items {
		if it.label == label do return it, true
	}
	return {}, false
}

// =============================================================================
// SURFACE 1A: Exact User Bug Repro — `st.Color` Inline Pin Binding Round-Trip
// =============================================================================
@(test)
test_p5_rt_inline_pin_binding_roundtrip_and_idempotence :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	src := `package p5_color_repro
import hot "haati:engine/hot_api"

State :: struct {
	Color: [3]u8,
}

@(event = "init")
on_init :: proc(st: ^State) {
	hot.print("hello", true, true, f32(3), st.Color)
}
`
	// 1. Lift .odin -> Visual_Graph #1
	g1: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g1)
	d1, ok1 := engine.vg_lift_odin_source_to_graph(&g1, src, "p5_color_repro", context.temp_allocator)
	testing.expectf(t, ok1 && len(d1) == 0, "1A: lift must succeed cleanly (ok=%v diags=%d)", ok1, len(d1))

	col_vi := engine.vg_find_var_index(&g1, "Color")
	testing.expectf(t, col_vi >= 0 && g1.variables[col_vi].pin_type == .Vec3 && g1.variables[col_vi].custom_type_name == "[3]u8",
		"1A: State.Color must lift as [3]u8 RGB variable (idx=%d)", col_vi)

	pn1 := _p5_find_first_node_of_kind(&g1, .Print_String)
	testing.expect(t, pn1 != nil, "1A: hot.print must lift to .Print_String")
	if pn1 == nil do return
	testing.expectf(t, len(pn1.inputs) >= 6, "1A: Print_String must have 6 inputs (got %d)", len(pn1.inputs))
	if len(pn1.inputs) < 6 do return

	testing.expectf(t, pn1.inputs[1].default_str == "hello", "1A: Text pin must be 'hello', got %q", pn1.inputs[1].default_str)
	testing.expectf(t, math.abs(pn1.inputs[4].default_f32 - 3.0) < 1e-4, "1A: Duration pin must be 3.0, got %v", pn1.inputs[4].default_f32)
	testing.expectf(t, pn1.inputs[5].bound_expr == "st.Color",
		"1A: Print_String Color pin (pin 5) MUST preserve bound_expr == \"st.Color\" (NOT dropped to cyan!), got %q", pn1.inputs[5].bound_expr)

	// Verify `vg_pin_bound_var_name` and `vg_pin_can_bind_var`
	bvar, bok := engine.vg_pin_bound_var_name(&g1, pn1.inputs[5].bound_expr)
	testing.expectf(t, bok && bvar == "Color", "1A: vg_pin_bound_var_name must resolve 'st.Color' -> 'Color', got (%v, %q)", bok, bvar)
	testing.expect(t, engine.vg_pin_can_bind_var(pn1.inputs[5], g1.variables[col_vi]), "1A: [3]u8 Color var must be bindable to Color pin")
	testing.expect(t, !engine.vg_pin_can_bind_var(pn1.inputs[0], g1.variables[col_vi]), "1A: Exec pin MUST NOT allow variable binding")
	testing.expect(t, !engine.vg_pin_can_bind_var(pn1.inputs[1], g1.variables[col_vi]), "1A: String pin MUST NOT allow Color variable binding")
	arr_var := engine.VG_Var_Decl{name = "Colors", pin_type = .Vec3, custom_type_name = "[3]u8", container_kind = .Fixed_Array, is_array = true, array_count = 4}
	testing.expect(t, !engine.vg_pin_can_bind_var(pn1.inputs[5], arr_var), "1A: Fixed_Array var MUST NOT bind to Single pin")

	// 2. Transpile back to Clean V2 .odin -> MUST STILL emit `st.Color` and NEVER collapse to `hot.print("hello")`!
	odin1 := vs.transpile_graph_to_clean_v2_odin(&g1, "", context.temp_allocator, "p5_color_repro")
	testing.expectf(t, strings.contains(odin1, "st.Color"),
		"1A: Clean V2 transpile MUST keep st.Color on hot.print (never collapse to hot.print(\"hello\")!):\n%s", odin1)
	testing.expectf(t, !strings.contains(odin1, "hot.print(\"hello\")"),
		"1A: Clean V2 transpile collapsed bound Color call to 1-arg hot.print(\"hello\"):\n%s", odin1)

	ok_chk, chk_log := _p5_real_odin_check("p5_color_v2", odin1, context.temp_allocator)
	testing.expectf(t, ok_chk, "1A: Clean V2 transpiled st.Color script MUST pass real odin check -vet-unused:\n%s\n\nSource:\n%s", chk_log, odin1)

	// 3. Re-lift a 2nd time -> strict idempotence!
	g2: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g2)
	d2, ok2 := engine.vg_lift_odin_source_to_graph(&g2, odin1, "p5_color_repro", context.temp_allocator)
	testing.expectf(t, ok2 && len(d2) == 0, "1A: 2nd lift must succeed cleanly (ok=%v diags=%d)", ok2, len(d2))
	pn2 := _p5_find_first_node_of_kind(&g2, .Print_String)
	testing.expectf(t, pn2 != nil && len(pn2.inputs) >= 6 && pn2.inputs[5].bound_expr == "st.Color",
		"1A: 2nd lift MUST remain idempotent with bound_expr == \"st.Color\", got %q",
		pn2 != nil && len(pn2.inputs) >= 6 ? pn2.inputs[5].bound_expr : "<missing>")

	odin2 := vs.transpile_graph_to_clean_v2_odin(&g2, "", context.temp_allocator, "p5_color_repro")
	testing.expectf(t, odin2 == odin1, "1A: 2nd transpile MUST be byte-identical to 1st transpile!\n--- 1st ---\n%s\n--- 2nd ---\n%s", odin1, odin2)
}

// =============================================================================
// SURFACE 1B: `.bodin` V2 Text & V3 Binary Round-Trip of `bound_expr`
// =============================================================================
@(test)
test_p5_rt_bound_expr_bodin_v2_v3_and_special_chars :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	g: engine.Visual_Graph
	g.name = strings.clone("p5_bind_ser")
	defer engine.vg_destroy_graph(&g)

	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("Color"), pin_type = .Vec4, default_vec4 = {1, 0, 0, 1}})
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("Speed"), pin_type = .Float, default_f32 = 12.5})

	u_init := engine.vg_add_node(&g, .Event_Init, {0, 0})
	u_pr   := engine.vg_add_node(&g, .Print_String, {260, 0}, "fallback")
	u_dest := engine.vg_add_node(&g, .Destroy_Entity, {520, 0})
	append(&g.wires, engine.VG_Wire{from_uid = u_init, from_pin = 0, to_uid = u_pr, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = u_pr, from_pin = 0, to_uid = u_dest, to_pin = 0})

	pn := engine.vg_find_node(&g, u_pr)
	dn := engine.vg_find_node(&g, u_dest)
	testing.expect(t, pn != nil && dn != nil, "1B: nodes must exist")
	if pn == nil || dn == nil do return

	// Test repeated overwrite + clear hygiene (zero leaks!)
	engine.vg_pin_set_bound_expr(&pn.inputs[1], "temporary_expr")
	engine.vg_pin_set_bound_expr(&pn.inputs[1], "")
	testing.expect(t, pn.inputs[1].bound_expr == "", "1B: clearing bound_expr must produce empty string")

	// Set diverse expressions including spaces, arithmetic, and nested quoted call!
	expr_msg  := `hot.get_label("hero")`
	expr_dur  := `st.Speed * 2.0`
	expr_col  := `st.Color`
	expr_self := `self`

	engine.vg_pin_set_bound_expr(&pn.inputs[1], expr_msg)
	engine.vg_pin_set_bound_expr(&pn.inputs[4], expr_dur)
	engine.vg_pin_set_bound_expr(&pn.inputs[5], expr_col)
	engine.vg_pin_set_bound_expr(&dn.inputs[1], expr_self)

	// `.bodin` V3 binary round-trip
	v3_bytes := engine.vg_serialize_bodin_v3(&g, {10, 20}, 1.25, 1, context.temp_allocator)
	g_v3: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g_v3)
	_, _, _, ok_v3 := engine.vg_parse_bodin_v3(&g_v3, v3_bytes)
	testing.expect(t, ok_v3, "1B: V3 binary parse must succeed")
	pn_v3 := engine.vg_find_node(&g_v3, u_pr)
	dn_v3 := engine.vg_find_node(&g_v3, u_dest)
	testing.expectf(t, pn_v3 != nil && pn_v3.inputs[1].bound_expr == expr_msg,
		"1B: V3 must preserve quoted/call bound_expr %q, got %q", expr_msg, pn_v3 != nil ? pn_v3.inputs[1].bound_expr : "<nil>")
	testing.expectf(t, pn_v3 != nil && pn_v3.inputs[4].bound_expr == expr_dur,
		"1B: V3 must preserve arithmetic bound_expr %q, got %q", expr_dur, pn_v3 != nil ? pn_v3.inputs[4].bound_expr : "<nil>")
	testing.expectf(t, pn_v3 != nil && pn_v3.inputs[5].bound_expr == expr_col,
		"1B: V3 must preserve st.Color bound_expr %q, got %q", expr_col, pn_v3 != nil ? pn_v3.inputs[5].bound_expr : "<nil>")
	testing.expectf(t, dn_v3 != nil && dn_v3.inputs[1].bound_expr == expr_self,
		"1B: V3 must preserve self bound_expr %q, got %q", expr_self, dn_v3 != nil ? dn_v3.inputs[1].bound_expr : "<nil>")
}

// =============================================================================
// SURFACE 1C: Live VM Execution, Cache Invalidation, Wire Precedence & Broken Refs
// =============================================================================
@(test)
test_p5_rt_bound_expr_live_vm_mutated_state_wire_precedence_and_invalidation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)
	defer engine.visual_script_reset_runtime_state()

	engine.debug_print_hud_clear()
	defer engine.debug_print_hud_clear()

	// 1. Live mutated runtime `st.Color`, `st.Msg`, `st.Dur` read via `bound_expr`!
	g: engine.Visual_Graph
	g.name = strings.clone("p5_live_bind")
	defer engine.vg_destroy_graph(&g)

	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("Color"),    pin_type = .Vec4,   default_vec4 = {0.1, 0.2, 0.3, 1.0}})
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("Msg"),      pin_type = .String, default_str  = strings.clone("DEFAULT_MSG")})
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("Dur"),      pin_type = .Float,  default_f32  = 1.0})
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("Speed"),    pin_type = .Float,  default_f32  = 10.0})
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("OutSpeed"), pin_type = .Float,  default_f32  = 0.0})

	u_init := engine.vg_add_node(&g, .Event_Init, {0, 0})
	u_set  := engine.vg_add_node(&g, .Set_Variable, {220, 0}, "OutSpeed")
	u_pr   := engine.vg_add_node(&g, .Print_String, {440, 0}, "STATIC_FALLBACK")
	append(&g.wires, engine.VG_Wire{from_uid = u_init, from_pin = 0, to_uid = u_set, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = u_set,  from_pin = 0, to_uid = u_pr,  to_pin = 0})

	set_n := engine.vg_find_node(&g, u_set)
	pr_n  := engine.vg_find_node(&g, u_pr)
	engine.vg_pin_set_bound_expr(&set_n.inputs[1], "st.Speed")
	engine.vg_pin_set_bound_expr(&pr_n.inputs[1], "st.Msg")
	engine.vg_pin_set_bound_expr(&pr_n.inputs[4], "st.Dur")
	engine.vg_pin_set_bound_expr(&pr_n.inputs[5], "st.Color")

	bb: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb)
	engine.vg_sync_blackboard(&g, &bb)

	// Mutate live blackboard values (distinct from defaults!) BEFORE running VM
	engine.vg_apply_instance_overrides(&g, &bb, "Color=0.95,0.12,0.33,1.0;Msg=LIVE_MUTATED_MSG;Dur=7.5;Speed=42.5")

	ent := engine.transform_new("LiveBindEnt", {})
	engine.vg_eval_event_live(&g, &bb, ent, 1.0 / 60.0, .Event_Init)

	out_vi := engine.vg_find_var_index(&g, "OutSpeed")
	testing.expectf(t, math.abs(bb.slots[out_vi].val_f32 - 42.5) < 1e-4,
		"1C: Register VM Set_Variable with bound_expr='st.Speed' MUST read live mutated 42.5, got %v", bb.slots[out_vi].val_f32)

	cnt, hud_e := _p5_hud_count_containing("LIVE_MUTATED_MSG")
	testing.expectf(t, cnt == 1, "1C: Print_String bound_expr='st.Msg' MUST display mutated 'LIVE_MUTATED_MSG' (cnt=%d)", cnt)
	testing.expectf(t, _p5_rgb_u8_near(hud_e.color, {242, 31, 84}),
		"1C: Print_String bound_expr='st.Color' MUST use mutated RGB {242,31,84}, got %v", hud_e.color)
	testing.expectf(t, math.abs(hud_e.total - 7.5) < 1e-3,
		"1C: Print_String bound_expr='st.Dur' MUST use mutated 7.5s, got %v", hud_e.total)

	// Mutate a 2nd time -> VM MUST read fresh mutated values (not baked constants)!
	engine.debug_print_hud_clear()
	engine.vg_apply_instance_overrides(&g, &bb, "Color=0.25,0.85,0.15,1.0;Msg=MUTATED_V2;Speed=99.25")
	engine.vg_eval_event_live(&g, &bb, ent, 1.0 / 60.0, .Event_Init)
	testing.expectf(t, math.abs(bb.slots[out_vi].val_f32 - 99.25) < 1e-4,
		"1C: 2nd run MUST read newly mutated Speed=99.25, got %v", bb.slots[out_vi].val_f32)
	cnt2, hud_e2 := _p5_hud_count_containing("MUTATED_V2")
	testing.expectf(t, cnt2 == 1 && _p5_rgb_u8_near(hud_e2.color, {64, 217, 38}),
		"1C: 2nd run MUST read newly mutated Color {64,217,38}, got cnt=%d col=%v", cnt2, hud_e2.color)

	// 2. Live VM bytecode cache invalidation when `bound_expr` is added/changed/cleared on an ALREADY-compiled graph!
	g_inv: engine.Visual_Graph
	g_inv.name = strings.clone("p5_vm_inv")
	defer engine.vg_destroy_graph(&g_inv)
	append(&g_inv.variables, engine.VG_Var_Decl{name = strings.clone("Speed"), pin_type = .Float, default_f32 = 77.0})
	append(&g_inv.variables, engine.VG_Var_Decl{name = strings.clone("Out"),   pin_type = .Float, default_f32 = 0.0})
	u_i0 := engine.vg_add_node(&g_inv, .Event_Init, {0, 0})
	u_s0 := engine.vg_add_node(&g_inv, .Set_Variable, {220, 0}, "Out")
	append(&g_inv.wires, engine.VG_Wire{from_uid = u_i0, from_pin = 0, to_uid = u_s0, to_pin = 0})
	s0 := engine.vg_find_node(&g_inv, u_s0)
	s0.inputs[1].default_f32 = 5.0

	bb_inv: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb_inv)
	engine.vg_eval_event_live(&g_inv, &bb_inv, ent, 1.0 / 60.0, .Event_Init)
	testing.expectf(t, math.abs(bb_inv.slots[1].val_f32 - 5.0) < 1e-4,
		"1C-INV: initial unwired constant must produce 5.0, got %v", bb_inv.slots[1].val_f32)

	// Now bind `st.Speed` (77.0) onto the SAME already-compiled graph without manually freeing `g_inv.vm_prog`!
	engine.vg_pin_set_bound_expr(&s0.inputs[1], "st.Speed")
	engine.vg_eval_event_live(&g_inv, &bb_inv, ent, 1.0 / 60.0, .Event_Init)
	testing.expectf(t, math.abs(bb_inv.slots[1].val_f32 - 77.0) < 1e-4,
		"1C-INV BUG: adding bound_expr='st.Speed' on an already-compiled VM graph MUST invalidate cached VM bytecode and read 77.0, got %v (stale cached bytecode!)",
		bb_inv.slots[1].val_f32)

	// 3. Dragged wire precedence: when BOTH a wire AND `bound_expr` exist, wire MUST WIN in eval AND transpile!
	engine.debug_print_hud_clear()
	u_col_lit := engine.vg_add_node(&g, .Make_Color, {220, 180})
	if cn := engine.vg_find_node(&g, u_col_lit); cn != nil && len(cn.inputs) > 0 {
		cn.inputs[0].default_vec4 = {0.0, 1.0, 0.0, 1.0}
	}
	u_spd_lit := engine.vg_add_node(&g, .Make_Literal, {100, 180})
	if ln := engine.vg_find_node(&g, u_spd_lit); ln != nil && len(ln.inputs) > 0 {
		ln.inputs[0].pin_type    = .Float
		ln.inputs[0].default_f32 = 123.0
	}
	append(&g.wires, engine.VG_Wire{from_uid = u_col_lit, from_pin = 0, to_uid = u_pr,  to_pin = 5})
	append(&g.wires, engine.VG_Wire{from_uid = u_spd_lit, from_pin = 0, to_uid = u_set, to_pin = 1})

	engine.vg_eval_event_live(&g, &bb, ent, 1.0 / 60.0, .Event_Init)
	testing.expectf(t, math.abs(bb.slots[out_vi].val_f32 - 123.0) < 1e-4,
		"1C-WIRE: dragged wire (123.0) MUST override bound_expr 'st.Speed' (99.25) in live VM, got %v", bb.slots[out_vi].val_f32)
	_, hud_w := _p5_hud_count_containing("MUTATED_V2")
	testing.expectf(t, _p5_rgb_u8_near(hud_w.color, {0, 255, 0}),
		"1C-WIRE: dragged wire color {0,255,0} MUST override bound_expr 'st.Color' {64,217,38}, got %v", hud_w.color)

	v2_wire := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "p5_wire_wins")
	testing.expectf(t, strings.contains(v2_wire, "st.OutSpeed = 123") && strings.contains(v2_wire, "[4]f32{0, 1, 0, 1}"),
		"1C-WIRE: Clean V2 transpile MUST prefer dragged wires over bound_expr:\n%s", v2_wire)

	// 4. Dangling / deleted variable & complex expression (`st.DeletedVar`, `st.Speed + 1.0`, `hot.self()`): zero crash/leak!
	g_bad: engine.Visual_Graph
	g_bad.name = strings.clone("p5_bad_bind")
	defer engine.vg_destroy_graph(&g_bad)
	append(&g_bad.variables, engine.VG_Var_Decl{name = strings.clone("Speed"), pin_type = .Float, default_f32 = 5.0})
	bi := engine.vg_add_node(&g_bad, .Event_Init, {0, 0})
	bp := engine.vg_add_node(&g_bad, .Print_String, {220, 0}, "FALLBACK_SAFE")
	bs := engine.vg_add_node(&g_bad, .Set_Transform_Euler, {440, 0})
	append(&g_bad.wires, engine.VG_Wire{from_uid = bi, from_pin = 0, to_uid = bp, to_pin = 0})
	append(&g_bad.wires, engine.VG_Wire{from_uid = bp, from_pin = 0, to_uid = bs, to_pin = 0})
	bpn := engine.vg_find_node(&g_bad, bp)
	bsn := engine.vg_find_node(&g_bad, bs)
	engine.vg_pin_set_bound_expr(&bpn.inputs[1], "st.DeletedVar")
	engine.vg_pin_set_bound_expr(&bpn.inputs[4], "st.Speed + 1.0")
	engine.vg_pin_set_bound_expr(&bsn.inputs[1], "hot.self()")

	bb_bad: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb_bad)
	engine.debug_print_hud_clear()
	engine.vg_eval_event_live(&g_bad, &bb_bad, ent, 1.0 / 60.0, .Event_Init)
	// Must safely fall back without crashing or leaking, and V2 transpile preserves expressions cleanly
	v2_bad := vs.transpile_graph_to_clean_v2_odin(&g_bad, "", context.temp_allocator, "p5_bad_bind")
	testing.expectf(t, strings.contains(v2_bad, "st.DeletedVar") && strings.contains(v2_bad, "st.Speed + 1.0"),
		"1C-BROKEN: V2 transpile must preserve verbatim complex/dangling bound_expr without crashing:\n%s", v2_bad)
}

// =============================================================================
// SURFACE 2A: Signature-Driven Custom Events (Zero Phantom Pins + Forward Params)
// =============================================================================
@(test)
test_p5_rt_custom_event_zero_phantom_pins_and_forward_params :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)
	defer engine.visual_script_reset_runtime_state()
	engine.debug_print_hud_clear()
	defer engine.debug_print_hud_clear()

	// 2A-1: Zero-param custom event MUST have ZERO phantom `Payload` / `Input Vec2` / `Pressed` pins!
	src_empty := `package p5_empty_ev
import hot "haati:engine/hot_api"

State :: struct {
	Count: i32,
}

@(event = "init")
on_init :: proc(st: ^State) {
	On_Empty(st)
}

@(event = "custom")
On_Empty :: proc(st: ^State) {
	hot.print("empty_ok")
}
`
	g_emp: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g_emp)
	de, oke := engine.vg_lift_odin_source_to_graph(&g_emp, src_empty, "p5_empty_ev", context.temp_allocator)
	testing.expectf(t, oke && len(de) == 0, "2A: empty custom event must lift cleanly (ok=%v diags=%d)", oke, len(de))

	ev_emp := engine.vg_find_custom_proc_node(&g_emp, "On_Empty")
	testing.expect(t, ev_emp != nil, "2A: Custom_Proc_Entry 'On_Empty' must exist")
	if ev_emp != nil {
		testing.expectf(t, len(ev_emp.outputs) == 2 && ev_emp.outputs[0].pin_type == .Delegate && ev_emp.outputs[1].pin_type == .Exec,
			"2A: On_Empty :: proc(st: ^State) MUST have EXACTLY 2 outputs (Delegate, Exec) and ZERO phantom pins! got %d outputs",
			len(ev_emp.outputs))
	}
	call_emp := _p5_find_first_node_of_kind(&g_emp, .Call_Blueprint_Proc)
	testing.expect(t, call_emp != nil, "2A: forward Call_Blueprint_Proc 'On_Empty' must exist")
	if call_emp != nil {
		testing.expectf(t, len(call_emp.inputs) == 1 && call_emp.inputs[0].pin_type == .Exec,
			"2A: Call_Blueprint_Proc('On_Empty') MUST have EXACTLY 1 input (Exec) and ZERO phantom Payload! got %d inputs",
			len(call_emp.inputs))
	}

	// Also check fresh `vg_add_node` directly
	u_fresh_ev := engine.vg_add_node(&g_emp, .Custom_Proc_Entry, {}, "On_Fresh")
	u_fresh_cl := engine.vg_add_node(&g_emp, .Call_Blueprint_Proc, {}, "On_Fresh")
	fev := engine.vg_find_node(&g_emp, u_fresh_ev)
	fcl := engine.vg_find_node(&g_emp, u_fresh_cl)
	testing.expectf(t, fev != nil && len(fev.outputs) == 2, "2A: fresh vg_add_node Custom_Proc_Entry must have 2 outputs, got %d", fev != nil ? len(fev.outputs) : -1)
	testing.expectf(t, fcl != nil && len(fcl.inputs) == 1, "2A: fresh vg_add_node Call_Blueprint_Proc must have 1 input, got %d", fcl != nil ? len(fcl.inputs) : -1)

	// 2A-2: Forward-referenced custom event WITH user params (`dmg: f32, tag: string, hit_pos: [3]f32`)
	//       called with BOTH `st.<Var>` inline binding AND literals!
	src_params := `package p5_custom_params
import hot "haati:engine/hot_api"

State :: struct {
	BonusDmg: f32,
	LastDmg:  f32,
}

@(event = "init")
on_init :: proc(st: ^State) {
	On_Damage(st, st.BonusDmg, "CRIT_HIT", [3]f32{4, 5, 6})
}

@(event = "custom")
On_Damage :: proc(st: ^State, dmg: f32, tag: string, hit_pos: [3]f32) {
	hot.print_3d(tag, hit_pos)
	hot.print(tag)
	st.LastDmg = dmg
}
`
	// Input source itself MUST be 100% valid Odin
	ok_in, log_in := _p5_real_odin_check("p5_params_in", src_params, context.temp_allocator)
	testing.expectf(t, ok_in, "2A: test input src_params must itself be valid Odin:\n%s", log_in)

	g1: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g1)
	d1, ok1 := engine.vg_lift_odin_source_to_graph(&g1, src_params, "p5_custom_params", context.temp_allocator)
	testing.expectf(t, ok1 && len(d1) == 0, "2A: forward custom event with params must lift cleanly (ok=%v diags=%d)", ok1, len(d1))

	ev_dmg := engine.vg_find_custom_proc_node(&g1, "On_Damage")
	testing.expect(t, ev_dmg != nil, "2A: Custom_Proc_Entry 'On_Damage' must exist")
	if ev_dmg != nil {
		testing.expectf(t, len(ev_dmg.outputs) == 5,
			"2A: On_Damage must have 5 outputs (Delegate, Exec, dmg, tag, hit_pos), got %d", len(ev_dmg.outputs))
		if len(ev_dmg.outputs) >= 5 {
			testing.expectf(t, ev_dmg.outputs[2].name == "dmg" && ev_dmg.outputs[2].pin_type == .Float, "2A: out[2] must be dmg: Float")
			testing.expectf(t, ev_dmg.outputs[3].name == "tag" && ev_dmg.outputs[3].pin_type == .String, "2A: out[3] must be tag: String")
			testing.expectf(t, ev_dmg.outputs[4].name == "hit_pos" && ev_dmg.outputs[4].pin_type == .Vec3, "2A: out[4] must be hit_pos: Vec3")
		}
	}

	cl_dmg := _p5_find_first_node_of_kind(&g1, .Call_Blueprint_Proc)
	testing.expect(t, cl_dmg != nil, "2A: forward Call_Blueprint_Proc 'On_Damage' must exist")
	if cl_dmg != nil {
		testing.expectf(t, len(cl_dmg.inputs) == 4,
			"2A: forward Call_Blueprint_Proc('On_Damage') must have 4 inputs (Exec, dmg, tag, hit_pos), got %d", len(cl_dmg.inputs))
		if len(cl_dmg.inputs) >= 4 {
			testing.expectf(t, cl_dmg.inputs[1].bound_expr == "st.BonusDmg",
				"2A: forward call arg 0 must preserve bound_expr 'st.BonusDmg', got %q", cl_dmg.inputs[1].bound_expr)
			testing.expectf(t, cl_dmg.inputs[2].default_str == "CRIT_HIT",
				"2A: forward call arg 1 must preserve literal 'CRIT_HIT', got %q", cl_dmg.inputs[2].default_str)
			testing.expectf(t, cl_dmg.inputs[3].default_vec3 == ([3]f32{4, 5, 6}),
				"2A: forward call arg 2 must preserve literal [3]f32{4, 5, 6}, got %v", cl_dmg.inputs[3].default_vec3)
		}
	}

	// Round-trip: transpile g1 -> Clean V2 .odin -> MUST pass real `odin check -vet-unused`!
	odin_rt := vs.transpile_graph_to_clean_v2_odin(&g1, "", context.temp_allocator, "p5_custom_params")
	testing.expectf(t, strings.contains(odin_rt, "On_Damage(st, st.BonusDmg, \"CRIT_HIT\", [3]f32{4, 5, 6})"),
		"2A: transpiled forward call must preserve st.BonusDmg + literals:\n%s", odin_rt)
	ok_rt, log_rt := _p5_real_odin_check("p5_params_rt", odin_rt, context.temp_allocator)
	testing.expectf(t, ok_rt,
		"2A: round-tripped custom event with (dmg: f32, tag: string, hit_pos: [3]f32) MUST compile with real odin check -vet-unused:\n%s\n\nTranspiled:\n%s",
		log_rt, odin_rt)

	// Re-lift odin_rt -> g2 -> check pins survive 2nd round-trip!
	g2: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g2)
	d2, ok2 := engine.vg_lift_odin_source_to_graph(&g2, odin_rt, "p5_custom_params", context.temp_allocator)
	testing.expectf(t, ok2 && len(d2) == 0, "2A: 2nd lift of custom event params must succeed (ok=%v diags=%d)", ok2, len(d2))
	cl2 := _p5_find_first_node_of_kind(&g2, .Call_Blueprint_Proc)
	testing.expectf(t, cl2 != nil && len(cl2.inputs) == 4 && cl2.inputs[1].bound_expr == "st.BonusDmg" && cl2.inputs[2].default_str == "CRIT_HIT",
		"2A: 2nd lift must keep all 4 inputs & st.BonusDmg binding on Call_Blueprint_Proc")

	// 2A-3: Live execution — FIRST test manually wired Blueprint graph (Custom_Proc_Entry output pins -> Print_String / Set_Variable)
	g_man: engine.Visual_Graph
	g_man.name = strings.clone("p5_man_params")
	defer engine.vg_destroy_graph(&g_man)
	append(&g_man.variables, engine.VG_Var_Decl{name = strings.clone("BonusDmg"), pin_type = .Float, default_f32 = 42.5})
	append(&g_man.variables, engine.VG_Var_Decl{name = strings.clone("LastDmg"),  pin_type = .Float, default_f32 = 0.0})
	append(&g_man.variables, engine.VG_Var_Decl{name = strings.clone("LastPos"),  pin_type = .Vec3,  default_vec3 = {}})

	u_ev := engine.vg_add_node(&g_man, .Custom_Proc_Entry, {0, 200}, "On_Damage")
	if evn := engine.vg_find_node(&g_man, u_ev); evn != nil {
		append(&evn.outputs, engine.VG_Pin_Def{name = strings.clone("dmg"),     pin_type = .Float})
		append(&evn.outputs, engine.VG_Pin_Def{name = strings.clone("tag"),     pin_type = .String, custom_type_name = strings.clone("string")})
		append(&evn.outputs, engine.VG_Pin_Def{name = strings.clone("hit_pos"), pin_type = .Vec3})
	}
	u_mi  := engine.vg_add_node(&g_man, .Event_Init, {0, 0})
	u_mcl := engine.vg_add_node(&g_man, .Call_Blueprint_Proc, {220, 0}, "On_Damage")
	if mcl := engine.vg_find_node(&g_man, u_mcl); mcl != nil && len(mcl.inputs) >= 4 {
		engine.vg_pin_set_bound_expr(&mcl.inputs[1], "st.BonusDmg")
		if mcl.inputs[2].default_str != "" do delete(mcl.inputs[2].default_str)
		mcl.inputs[2].default_str  = strings.clone("MANUAL_CRIT")
		mcl.inputs[3].default_vec3 = {7, 8, 9}
	}
	u_mset := engine.vg_add_node(&g_man, .Set_Variable, {240, 200}, "LastDmg")
	u_mpos := engine.vg_add_node(&g_man, .Set_Variable, {460, 200}, "LastPos")
	u_mpr  := engine.vg_add_node(&g_man, .Print_String, {680, 200}, "WRONG_DEFAULT")

	append(&g_man.wires, engine.VG_Wire{from_uid = u_mi,   from_pin = 0, to_uid = u_mcl,  to_pin = 0})
	append(&g_man.wires, engine.VG_Wire{from_uid = u_ev,   from_pin = 1, to_uid = u_mset, to_pin = 0})
	append(&g_man.wires, engine.VG_Wire{from_uid = u_mset, from_pin = 0, to_uid = u_mpos, to_pin = 0})
	append(&g_man.wires, engine.VG_Wire{from_uid = u_mpos, from_pin = 0, to_uid = u_mpr,  to_pin = 0})
	append(&g_man.wires, engine.VG_Wire{from_uid = u_ev,   from_pin = 2, to_uid = u_mset, to_pin = 1}) // dmg -> LastDmg
	append(&g_man.wires, engine.VG_Wire{from_uid = u_ev,   from_pin = 3, to_uid = u_mpr,  to_pin = 1}) // tag -> Print.Text
	append(&g_man.wires, engine.VG_Wire{from_uid = u_ev,   from_pin = 4, to_uid = u_mpos, to_pin = 1}) // hit_pos -> LastPos

	ent := engine.transform_new("CustomParamEnt", {})
	bb_m: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb_m)
	engine.vg_eval_event_live(&g_man, &bb_m, ent, 1.0 / 60.0, .Event_Init)

	testing.expectf(t, math.abs(bb_m.slots[1].val_f32 - 42.5) < 1e-4,
		"2A-MAN: live Call_Blueprint_Proc MUST pass dmg=42.5 into On_Damage -> LastDmg, got %v", bb_m.slots[1].val_f32)
	testing.expectf(t, bb_m.slots[2].val_vec3 == ([3]f32{7, 8, 9}),
		"2A-MAN: live Call_Blueprint_Proc MUST pass hit_pos={7,8,9} into On_Damage -> LastPos, got %v", bb_m.slots[2].val_vec3)
	mcnt, _ := _p5_hud_count_containing("MANUAL_CRIT")
	testing.expectf(t, mcnt == 1, "2A-MAN: live Call_Blueprint_Proc MUST pass tag='MANUAL_CRIT' into On_Damage -> Print_String (cnt=%d)", mcnt)

	// 2A-4: Live execution of the LIFTED `.odin -> graph` `g1`!
	//       When a user writes `On_Damage :: proc(st: ^State, dmg: f32, tag: string, hit_pos: [3]f32)` in Odin
	//       and runs Play (Tier-1 VM), `On_Damage` MUST actually receive `dmg=77.5` and `tag="CRIT_HIT"`!
	engine.debug_print_hud_clear()
	bb_l: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb_l)
	engine.vg_sync_blackboard(&g1, &bb_l)
	engine.vg_apply_instance_overrides(&g1, &bb_l, "BonusDmg=77.5")
	engine.vg_eval_event_live(&g1, &bb_l, ent, 1.0 / 60.0, .Event_Init)

	ldmg_vi := engine.vg_find_var_index(&g1, "LastDmg")
	testing.expectf(t, ldmg_vi >= 0 && math.abs(bb_l.slots[ldmg_vi].val_f32 - 77.5) < 1e-4,
		"2A-LIFTED BUG: executing lifted On_Damage(st, st.BonusDmg, \"CRIT_HIT\", ...) MUST pass dmg=77.5 to st.LastDmg, got %v",
		ldmg_vi >= 0 ? bb_l.slots[ldmg_vi].val_f32 : -1.0)
	lcnt, _ := _p5_hud_count_containing("CRIT_HIT")
	testing.expectf(t, lcnt >= 1,
		"2A-LIFTED BUG: executing lifted On_Damage MUST pass tag=\"CRIT_HIT\" to hot.print(tag) (hud_cnt=%d)", lcnt)
}

// =============================================================================
// SURFACE 2B: Real V2 Clean `.odin` `Delay` Round-Trip & Pass 3b Splicing
// =============================================================================
@(test)
test_p5_rt_v2_delay_roundtrip_and_chained_splice :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Single Delay: Event_Init -> Delay_Timer(0.05s) -> Print_String("AFTER_DELAY") (NO Event_Tick!)
	g1: engine.Visual_Graph
	g1.name = strings.clone("p5_delay_rt")
	defer engine.vg_destroy_graph(&g1)

	u_init := engine.vg_add_node(&g1, .Event_Init, {0, 0})
	u_del  := engine.vg_add_node(&g1, .Delay_Timer, {240, 0})
	u_pr   := engine.vg_add_node(&g1, .Print_String, {480, 0}, "AFTER_DELAY")
	if dn := engine.vg_find_node(&g1, u_del); dn != nil && len(dn.inputs) > 1 {
		dn.inputs[1].default_f32 = 0.05
	}
	append(&g1.wires, engine.VG_Wire{from_uid = u_init, from_pin = 0, to_uid = u_del, to_pin = 0})
	append(&g1.wires, engine.VG_Wire{from_uid = u_del,  from_pin = 1, to_uid = u_pr,  to_pin = 0}) // Completed -> Print

	odin1 := vs.transpile_graph_to_clean_v2_odin(&g1, "", context.temp_allocator, "p5_delay_rt")
	testing.expectf(t, strings.contains(odin1, "hot.delay(self, f32(0.05), \"after_delay_"),
		"2B: V2 transpile must emit hot.delay(self, f32(0.05), \"after_delay_...\"):\n%s", odin1)
	testing.expectf(t, strings.contains(odin1, "@(event = \"custom\")\nafter_delay_"),
		"2B: V2 transpile must emit @(event = \"custom\") after_delay_* continuation:\n%s", odin1)
	testing.expectf(t, !strings.contains(odin1, "on_tick"),
		"2B: Delay graph without Event_Tick MUST NOT invent an on_tick proc:\n%s", odin1)

	ok_chk1, log1 := _p5_real_odin_check("p5_delay_v2", odin1, context.temp_allocator)
	testing.expectf(t, ok_chk1, "2B: V2 Delay Clean .odin MUST pass real odin check -vet-unused:\n%s\n\nSource:\n%s", log1, odin1)

	// Lift back -> Pass 3b MUST splice `after_delay_*` onto `Delay_Timer.Completed` (pin 1) with ZERO orphaned custom entry!
	g2: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g2)
	d2, ok2 := engine.vg_lift_odin_source_to_graph(&g2, odin1, "p5_delay_rt", context.temp_allocator)
	testing.expectf(t, ok2 && len(d2) == 0, "2B: lifting V2 Delay .odin must succeed (ok=%v diags=%d)", ok2, len(d2))

	orphan_cnt := 0
	for n in g2.nodes {
		if n.kind == .Custom_Proc_Entry && strings.has_prefix(n.hot_proc_target, "after_delay_") {
			orphan_cnt += 1
		}
	}
	testing.expectf(t, orphan_cnt == 0, "2B: Pass 3b MUST splice after_delay_* back onto Delay_Timer (found %d orphaned entries!)", orphan_cnt)

	del2 := _p5_find_first_node_of_kind(&g2, .Delay_Timer)
	pr2  := _p5_find_first_node_of_kind(&g2, .Print_String)
	testing.expect(t, del2 != nil && pr2 != nil, "2B: lifted graph must contain Delay_Timer and Print_String")
	if del2 != nil && pr2 != nil {
		testing.expectf(t, del2.hot_proc_target == "", "2B: spliced Delay_Timer must clear hot_proc_target, got %q", del2.hot_proc_target)
		testing.expectf(t, pr2.owner_proc == "", "2B: spliced Print_String must be reparented to EventGraph (owner_proc==''), got %q", pr2.owner_proc)
		spliced_wire := false
		for w in g2.wires {
			if w.from_uid == del2.uid && w.from_pin == 1 && w.to_uid == pr2.uid && w.to_pin == 0 {
				spliced_wire = true
			}
		}
		testing.expect(t, spliced_wire, "2B: Delay_Timer.Completed (pin 1) MUST be wired directly to Print_String.Exec (pin 0)")
	}

	// Transpile a 2nd time -> stable round-trip!
	odin2 := vs.transpile_graph_to_clean_v2_odin(&g2, "", context.temp_allocator, "p5_delay_rt")
	testing.expectf(t, strings.contains(odin2, "hot.delay(self, f32(0.05), \"after_delay_") && strings.contains(odin2, "hot.print(\"AFTER_DELAY\")"),
		"2B: 2nd transpile must stay stable:\n%s", odin2)
	ok_chk2, log2 := _p5_real_odin_check("p5_delay_v2_rt2", odin2, context.temp_allocator)
	testing.expectf(t, ok_chk2, "2B: 2nd round-trip Delay .odin MUST pass real odin check:\n%s", log2)

	// 2. Chained Delays: Event_Init -> Delay1(0.05s) -> Delay2(0.08s) -> Print("CHAINED")
	gc: engine.Visual_Graph
	gc.name = strings.clone("p5_delay_chain")
	defer engine.vg_destroy_graph(&gc)
	ci := engine.vg_add_node(&gc, .Event_Init, {0, 0})
	cd1 := engine.vg_add_node(&gc, .Delay_Timer, {220, 0})
	cd2 := engine.vg_add_node(&gc, .Delay_Timer, {440, 0})
	cpr := engine.vg_add_node(&gc, .Print_String, {660, 0}, "CHAINED_OK")
	if d := engine.vg_find_node(&gc, cd1); d != nil do d.inputs[1].default_f32 = 0.05
	if d := engine.vg_find_node(&gc, cd2); d != nil do d.inputs[1].default_f32 = 0.08
	append(&gc.wires, engine.VG_Wire{from_uid = ci,  from_pin = 0, to_uid = cd1, to_pin = 0})
	append(&gc.wires, engine.VG_Wire{from_uid = cd1, from_pin = 1, to_uid = cd2, to_pin = 0})
	append(&gc.wires, engine.VG_Wire{from_uid = cd2, from_pin = 1, to_uid = cpr, to_pin = 0})

	odin_c := vs.transpile_graph_to_clean_v2_odin(&gc, "", context.temp_allocator, "p5_delay_chain")
	ok_cc, log_cc := _p5_real_odin_check("p5_delay_chain", odin_c, context.temp_allocator)
	testing.expectf(t, ok_cc, "2B-CHAIN: chained Delay V2 .odin MUST pass real odin check:\n%s\n\nSource:\n%s", log_cc, odin_c)

	gc2: engine.Visual_Graph
	defer engine.vg_destroy_graph(&gc2)
	dc2, okc2 := engine.vg_lift_odin_source_to_graph(&gc2, odin_c, "p5_delay_chain", context.temp_allocator)
	testing.expectf(t, okc2 && len(dc2) == 0, "2B-CHAIN: chained Delay .odin must lift cleanly")
	chain_orphans := 0
	delay_nodes := 0
	for n in gc2.nodes {
		if n.kind == .Custom_Proc_Entry && strings.has_prefix(n.hot_proc_target, "after_delay_") do chain_orphans += 1
		if n.kind == .Delay_Timer do delay_nodes += 1
	}
	testing.expectf(t, chain_orphans == 0 && delay_nodes == 2,
		"2B-CHAIN: chained Delay lift must leave 0 orphaned after_delay_* entries and 2 Delay_Timer nodes (orphans=%d delays=%d)",
		chain_orphans, delay_nodes)
}

// =============================================================================
// SURFACE 2C: Live Runtime `Delay` Stress (No Tick, Destroy Before Expiry,
//             0s Delay, Re-Arming, and Sequential Chained Delays)
// =============================================================================
@(test)
test_p5_rt_live_delay_runtime_stress :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	eng_r := engine.engine_root(context.temp_allocator)
	tmp_dir, _ := filepath.join({eng_r, "builds", "_redteam_p5_delay_rt"}, context.temp_allocator)
	_ = os.remove_all(tmp_dir)
	_ = os.make_directory_all(tmp_dir)
	defer _ = os.remove_all(tmp_dir)

	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)
	defer {
		engine.visual_script_reset_runtime_state()
		engine.visual_script_invalidate_cached_graph("")
		engine.debug_print_hud_clear()
	}

	save_graph_v3 :: proc(g: ^engine.Visual_Graph, path: string) -> bool {
		bytes := engine.vg_serialize_bodin_v3(g, {}, 1.0, 0, context.temp_allocator)
		return os.write_entire_file(path, bytes) == nil
	}

	attach_runner :: proc(name: string, bodin_path: string) -> (engine.Transform_Handle, ^engine.VisualScriptRunner) {
		ent := engine.transform_new(name, {})
		_, raw := engine.transform_add_comp(ent, .VisualScriptRunner)
		r := cast(^engine.VisualScriptRunner)raw
		if r.graph_path != "" do delete(r.graph_path)
		if r.compiled_proc_name != "" do delete(r.compiled_proc_name)
		r.graph_path         = strings.clone(bodin_path)
		r.compiled_proc_name = strings.clone("")
		r.live_preview       = false
		r.init_fired         = false
		return ent, r
	}

	// --- 2C-A: NO Event_Tick, ONLY Event_Init -> Delay(0.05s) -> Print("FIRED_ONCE") ---
	g_once: engine.Visual_Graph
	g_once.name = strings.clone("delay_once")
	defer engine.vg_destroy_graph(&g_once)
	{
		ui := engine.vg_add_node(&g_once, .Event_Init, {0, 0})
		ud := engine.vg_add_node(&g_once, .Delay_Timer, {220, 0})
		up := engine.vg_add_node(&g_once, .Print_String, {440, 0}, "FIRED_ONCE")
		engine.vg_find_node(&g_once, ud).inputs[1].default_f32 = 0.05
		append(&g_once.wires, engine.VG_Wire{from_uid = ui, from_pin = 0, to_uid = ud, to_pin = 0})
		append(&g_once.wires, engine.VG_Wire{from_uid = ud, from_pin = 1, to_uid = up, to_pin = 0})
	}
	p_once, _ := filepath.join({tmp_dir, "delay_once.bodin"}, context.temp_allocator)
	testing.expect(t, save_graph_v3(&g_once, p_once), "2C-A: write delay_once.bodin")

	engine.debug_print_hud_clear()
	ent_a, _ := attach_runner("DelayOnceEnt", p_once)
	defer engine.transform_destroy(ent_a)

	// Step 1 (0.02s): Event_Init runs and arms Delay(0.05s) -> MUST NOT fire yet!
	engine.visual_script_runners_tick(0.02)
	c1, _ := _p5_hud_count_containing("FIRED_ONCE")
	testing.expectf(t, c1 == 0, "2C-A: after 0.02s (< 0.05s) delay MUST NOT fire yet (cnt=%d)", c1)

	// Step 2 (0.04s total): STILL MUST NOT fire yet!
	engine.visual_script_runners_tick(0.02)
	c2, _ := _p5_hud_count_containing("FIRED_ONCE")
	testing.expectf(t, c2 == 0, "2C-A: after 0.04s (< 0.05s) delay MUST NOT fire yet (cnt=%d)", c2)

	// Step 3 (0.06s >= 0.05s): MUST fire ONCE!
	engine.visual_script_runners_tick(0.02)
	c3, _ := _p5_hud_count_containing("FIRED_ONCE")
	testing.expectf(t, c3 == 1, "2C-A: after 0.06s (>= 0.05s) delay MUST fire ONCE even with NO Event_Tick (cnt=%d)", c3)

	// Step 5 more frames: MUST NOT double-fire!
	for _ in 0 ..< 5 {
		engine.visual_script_runners_tick(0.02)
	}
	c4, _ := _p5_hud_count_containing("FIRED_ONCE")
	testing.expectf(t, c4 == 1, "2C-A: 5 extra frames MUST NOT double-fire Delay (cnt=%d)", c4)

	// --- 2C-B: Entity destroyed BEFORE delay expires -> MUST NOT fire, crash, or leak! ---
	g_kill: engine.Visual_Graph
	g_kill.name = strings.clone("delay_kill")
	defer engine.vg_destroy_graph(&g_kill)
	{
		ui := engine.vg_add_node(&g_kill, .Event_Init, {0, 0})
		ud := engine.vg_add_node(&g_kill, .Delay_Timer, {220, 0})
		up := engine.vg_add_node(&g_kill, .Print_String, {440, 0}, "ZOMBIE_DELAY_BOOM")
		engine.vg_find_node(&g_kill, ud).inputs[1].default_f32 = 0.10
		append(&g_kill.wires, engine.VG_Wire{from_uid = ui, from_pin = 0, to_uid = ud, to_pin = 0})
		append(&g_kill.wires, engine.VG_Wire{from_uid = ud, from_pin = 1, to_uid = up, to_pin = 0})
	}
	p_kill, _ := filepath.join({tmp_dir, "delay_kill.bodin"}, context.temp_allocator)
	testing.expect(t, save_graph_v3(&g_kill, p_kill), "2C-B: write delay_kill.bodin")

	ent_b1, _ := attach_runner("KillTransformEnt", p_kill)
	ent_b2, _ := attach_runner("KillStateEnt", p_kill)
	engine.visual_script_runners_tick(0.02) // both armed
	engine.visual_script_runners_tick(0.02) // still < 0.10s

	// Destroy ent_b1 via transform_destroy and ent_b2 via visual_script_destroy_entity_state
	engine.transform_destroy(ent_b1)
	engine.visual_script_destroy_entity_state(ent_b2)
	defer engine.transform_destroy(ent_b2)

	// Step well past 0.10s!
	for _ in 0 ..< 6 {
		engine.visual_script_runners_tick(0.05)
	}
	cz, _ := _p5_hud_count_containing("ZOMBIE_DELAY_BOOM")
	testing.expectf(t, cz == 0, "2C-B: destroyed entity's pending Delay MUST NEVER fire (cnt=%d)", cz)

	// --- 2C-C: 0-second delay (`visual_script_delay_runtime` & `Delay_Timer(0.0)`) + Re-arming ---
	g_zero: engine.Visual_Graph
	g_zero.name = strings.clone("delay_zero_rearm")
	defer engine.vg_destroy_graph(&g_zero)
	{
		ui := engine.vg_add_node(&g_zero, .Event_Init, {0, 0})
		ud0 := engine.vg_add_node(&g_zero, .Delay_Timer, {220, 0})
		up0 := engine.vg_add_node(&g_zero, .Print_String, {440, 0}, "ZERO_TIMER_OK")
		engine.vg_find_node(&g_zero, ud0).inputs[1].default_f32 = 0.0
		append(&g_zero.wires, engine.VG_Wire{from_uid = ui,  from_pin = 0, to_uid = ud0, to_pin = 0})
		append(&g_zero.wires, engine.VG_Wire{from_uid = ud0, from_pin = 1, to_uid = up0, to_pin = 0})

		uev_z := engine.vg_add_node(&g_zero, .Custom_Proc_Entry, {0, 200}, "On_Zero")
		upz   := engine.vg_add_node(&g_zero, .Print_String, {240, 200}, "HOT_DELAY_ZERO_OK")
		append(&g_zero.wires, engine.VG_Wire{from_uid = uev_z, from_pin = 1, to_uid = upz, to_pin = 0})

		uev_r := engine.vg_add_node(&g_zero, .Custom_Proc_Entry, {0, 380}, "On_Rearm")
		udr   := engine.vg_add_node(&g_zero, .Delay_Timer, {240, 380})
		upr   := engine.vg_add_node(&g_zero, .Print_String, {480, 380}, "REARM_FIRED")
		engine.vg_find_node(&g_zero, udr).inputs[1].default_f32 = 0.04
		append(&g_zero.wires, engine.VG_Wire{from_uid = uev_r, from_pin = 1, to_uid = udr, to_pin = 0})
		append(&g_zero.wires, engine.VG_Wire{from_uid = udr,   from_pin = 1, to_uid = upr, to_pin = 0})
	}
	p_zero, _ := filepath.join({tmp_dir, "delay_zero.bodin"}, context.temp_allocator)
	testing.expect(t, save_graph_v3(&g_zero, p_zero), "2C-C: write delay_zero.bodin")

	engine.debug_print_hud_clear()
	ent_z, _ := attach_runner("ZeroDelayEnt", p_zero)
	defer engine.transform_destroy(ent_z)

	engine.visual_script_runners_tick(0.016)
	cz0, _ := _p5_hud_count_containing("ZERO_TIMER_OK")
	testing.expectf(t, cz0 == 1, "2C-C: Delay_Timer(0.0) MUST fire immediately on Init (cnt=%d)", cz0)

	// Direct `visual_script_delay_runtime(ent_z, 0.0, "On_Zero")`
	engine.visual_script_delay_runtime(ent_z, 0.0, "On_Zero")
	czh, _ := _p5_hud_count_containing("HOT_DELAY_ZERO_OK")
	testing.expectf(t, czh == 1, "2C-C: visual_script_delay_runtime(self, 0.0, \"On_Zero\") MUST fire immediately (cnt=%d)", czh)

	// Re-arming via `visual_script_delay_runtime` targeting `"On_Rearm"` twice (each triggers a 0.04s Delay_Timer -> "REARM_FIRED")
	// Trigger #1
	engine.visual_script_delay_runtime(ent_z, 0.0, "On_Rearm")
	engine.visual_script_runners_tick(0.02)
	engine.visual_script_runners_tick(0.02)
	engine.visual_script_runners_tick(0.02)
	cr1, _ := _p5_hud_count_containing("REARM_FIRED")
	testing.expectf(t, cr1 == 1, "2C-C: 1st arm of Delay_Timer must fire once (cnt=%d)", cr1)

	// Trigger #2 (re-arm AFTER completion!)
	engine.visual_script_delay_runtime(ent_z, 0.0, "On_Rearm")
	engine.visual_script_runners_tick(0.02)
	engine.visual_script_runners_tick(0.02)
	engine.visual_script_runners_tick(0.02)
	cr2, _ := _p5_hud_count_containing("REARM_FIRED")
	testing.expectf(t, cr2 == 2, "2C-C: 2nd re-arm of completed Delay_Timer must fire a 2nd time (cnt=%d)", cr2)

	// --- 2C-D: Two DIFFERENT Delay_Timer nodes chained sequentially (`Delay 1 (0.05s) -> Delay 2 (0.05s) -> Print`) ---
	g_ch: engine.Visual_Graph
	g_ch.name = strings.clone("delay_chain_live")
	defer engine.vg_destroy_graph(&g_ch)
	{
		ui  := engine.vg_add_node(&g_ch, .Event_Init, {0, 0})
		ud1 := engine.vg_add_node(&g_ch, .Delay_Timer, {220, 0})
		ud2 := engine.vg_add_node(&g_ch, .Delay_Timer, {440, 0})
		up  := engine.vg_add_node(&g_ch, .Print_String, {660, 0}, "CHAIN_LIVE_OK")
		engine.vg_find_node(&g_ch, ud1).inputs[1].default_f32 = 0.05
		engine.vg_find_node(&g_ch, ud2).inputs[1].default_f32 = 0.05
		append(&g_ch.wires, engine.VG_Wire{from_uid = ui,  from_pin = 0, to_uid = ud1, to_pin = 0})
		append(&g_ch.wires, engine.VG_Wire{from_uid = ud1, from_pin = 1, to_uid = ud2, to_pin = 0})
		append(&g_ch.wires, engine.VG_Wire{from_uid = ud2, from_pin = 1, to_uid = up,  to_pin = 0})
	}
	p_ch, _ := filepath.join({tmp_dir, "delay_chain_live.bodin"}, context.temp_allocator)
	testing.expect(t, save_graph_v3(&g_ch, p_ch), "2C-D: write delay_chain_live.bodin")

	engine.debug_print_hud_clear()
	ent_c, _ := attach_runner("ChainDelayEnt", p_ch)
	defer engine.transform_destroy(ent_c)

	// Ticks 1..3 (0.06s): Delay 1 completes on Tick 3 and arms Delay 2 (0.05s) -> Print MUST NOT have fired yet!
	engine.visual_script_runners_tick(0.02)
	engine.visual_script_runners_tick(0.02)
	engine.visual_script_runners_tick(0.02)
	cch_mid, _ := _p5_hud_count_containing("CHAIN_LIVE_OK")
	testing.expectf(t, cch_mid == 0, "2C-D: after Delay 1 finishes (0.06s), Delay 2 MUST still be waiting (cnt=%d)", cch_mid)

	// Ticks 4..6 (+0.06s): Delay 2 completes -> Print MUST fire ONCE!
	engine.visual_script_runners_tick(0.02)
	engine.visual_script_runners_tick(0.02)
	engine.visual_script_runners_tick(0.02)
	cch_end, _ := _p5_hud_count_containing("CHAIN_LIVE_OK")
	testing.expectf(t, cch_end == 1, "2C-D: after Delay 1 + Delay 2 complete, chained Print MUST fire ONCE (cnt=%d)", cch_end)

	// Extra frames -> ZERO double-fire!
	for _ in 0 ..< 5 {
		engine.visual_script_runners_tick(0.02)
	}
	cch_after, _ := _p5_hud_count_containing("CHAIN_LIVE_OK")
	testing.expectf(t, cch_after == 1, "2C-D: extra frames MUST NOT double-fire chained Delay (cnt=%d)", cch_after)
}

// =============================================================================
// SURFACE 3: Graph Clipboard (`Ctrl+C`/`Ctrl+V`/`Ctrl+D`) & Bare-`C` Guard
// =============================================================================
@(test)
test_p5_rt_graph_clipboard_deep_clone_singleton_and_custom_event_dup :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// --- 3A: Multi-node copy + internal wires + `bound_expr` deep clone + paste twice ---
	g: engine.Visual_Graph
	g.name = strings.clone("p5_clip")
	defer engine.vg_destroy_graph(&g)

	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("Color"), pin_type = .Vec4})
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("Score"), pin_type = .Int})

	u_init := engine.vg_add_node(&g, .Event_Init, {0, 0})
	u_set  := engine.vg_add_node(&g, .Set_Variable, {200, 50}, "Score")
	u_pr   := engine.vg_add_node(&g, .Print_String, {420, 50}, "ORIG_TEXT")
	engine.vg_pin_set_bound_expr(&engine.vg_find_node(&g, u_pr).inputs[5], "st.Color")

	// External wire (unselected u_init -> selected u_set) AND internal wire (selected u_set -> selected u_pr)
	append(&g.wires, engine.VG_Wire{from_uid = u_init, from_pin = 0, to_uid = u_set, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = u_set,  from_pin = 0, to_uid = u_pr,  to_pin = 0})

	cb: engine.VG_Graph_Clipboard
	defer engine.vg_destroy_clipboard(&cb)
	copied := engine.vg_copy_nodes_to_clipboard(&g, {u_set, u_pr}, &cb, context.allocator)
	testing.expectf(t, copied == 2, "3A: must copy 2 selected nodes (got %d)", copied)
	testing.expectf(t, len(cb.wires) == 1 && cb.wires[0].from_uid == u_set && cb.wires[0].to_uid == u_pr,
		"3A: clipboard must keep ONLY internal wires between selected nodes (got %d wires)", len(cb.wires))

	p1_uids := make([dynamic]int, 0, 4, context.temp_allocator)
	p2_uids := make([dynamic]int, 0, 4, context.temp_allocator)
	n_p1 := engine.vg_paste_clipboard_into_graph(&g, &cb, {40, 40}, "", &p1_uids)
	n_p2 := engine.vg_paste_clipboard_into_graph(&g, &cb, {80, 80}, "", &p2_uids)
	testing.expectf(t, n_p1 == 2 && n_p2 == 2 && len(p1_uids) == 2 && len(p2_uids) == 2,
		"3A: pasting twice must insert 2+2 nodes (p1=%d p2=%d)", n_p1, n_p2)

	// Verify unique UIDs across original + paste 1 + paste 2
	seen_u := make(map[int]bool, 8, context.temp_allocator)
	for n in g.nodes {
		testing.expectf(t, n.uid > 0 && !(n.uid in seen_u), "3A: duplicate or zero UID %d after paste!", n.uid)
		seen_u[n.uid] = true
	}

	// Verify positions shifted by exact offset & internal wires remapped cleanly (no external wire duplicated!)
	testing.expectf(t, len(g.wires) == 4, "3A: expected 2 original + 1 paste1 + 1 paste2 = 4 wires, got %d", len(g.wires))
	p1_set := engine.vg_find_node(&g, p1_uids[0])
	p1_pr  := engine.vg_find_node(&g, p1_uids[1])
	p2_pr  := engine.vg_find_node(&g, p2_uids[1])
	testing.expectf(t, p1_set != nil && p1_set.pos == ([2]f32{240, 90}), "3A: paste1 pos must shift by {40,40}, got %v", p1_set != nil ? p1_set.pos : [2]f32{})
	testing.expectf(t, p2_pr != nil && p2_pr.pos == ([2]f32{500, 130}), "3A: paste2 pos must shift by {80,80}, got %v", p2_pr != nil ? p2_pr.pos : [2]f32{})

	// Mutate original node strings AND destroy clipboard -> pasted clones MUST remain untouched (zero shared aliasing!)
	orig_pr := engine.vg_find_node(&g, u_pr)
	delete(orig_pr.title)
	orig_pr.title = strings.clone("MUTATED_TITLE")
	delete(orig_pr.inputs[1].default_str)
	orig_pr.inputs[1].default_str = strings.clone("MUTATED_TEXT")
	engine.vg_pin_set_bound_expr(&orig_pr.inputs[5], "st.MUTATED")
	engine.vg_destroy_clipboard(&cb)

	testing.expectf(t, p1_pr != nil && p1_pr.inputs[1].default_str == "ORIG_TEXT" && p1_pr.inputs[5].bound_expr == "st.Color",
		"3A: paste1 MUST be deeply independent of mutated original & destroyed clipboard (txt=%q bind=%q)",
		p1_pr != nil ? p1_pr.inputs[1].default_str : "", p1_pr != nil ? p1_pr.inputs[5].bound_expr : "")
	testing.expectf(t, p2_pr != nil && p2_pr.inputs[1].default_str == "ORIG_TEXT" && p2_pr.inputs[5].bound_expr == "st.Color",
		"3A: paste2 MUST be deeply independent of mutated original & destroyed clipboard")

	// --- 3B: Singleton lifecycle guard (`Event_Init + Print_String` pasted into SAME graph vs EMPTY graph) ---
	g_s: engine.Visual_Graph
	g_s.name = strings.clone("p5_singleton")
	defer engine.vg_destroy_graph(&g_s)
	si := engine.vg_add_node(&g_s, .Event_Init, {0, 0})
	st := engine.vg_add_node(&g_s, .Event_Tick, {0, 160})
	sp := engine.vg_add_node(&g_s, .Print_String, {240, 0}, "HELLO")
	append(&g_s.wires, engine.VG_Wire{from_uid = si, from_pin = 0, to_uid = sp, to_pin = 0})

	cb_s: engine.VG_Graph_Clipboard
	defer engine.vg_destroy_clipboard(&cb_s)
	_ = engine.vg_copy_nodes_to_clipboard(&g_s, {si, st, sp}, &cb_s, context.allocator)

	same_uids := make([dynamic]int, 0, 4, context.temp_allocator)
	n_same := engine.vg_paste_clipboard_into_graph(&g_s, &cb_s, {50, 50}, "", &same_uids)
	testing.expectf(t, n_same == 1 && len(same_uids) == 1,
		"3B: pasting Event_Init + Event_Tick + Print_String into SAME graph MUST skip singletons and paste ONLY Print_String (got %d)", n_same)
	init_cnt, tick_cnt := 0, 0
	for n in g_s.nodes {
		if n.kind == .Event_Init do init_cnt += 1
		if n.kind == .Event_Tick do tick_cnt += 1
	}
	testing.expectf(t, init_cnt == 1 && tick_cnt == 1, "3B: singleton lifecycle counts must stay 1/1 (init=%d tick=%d)", init_cnt, tick_cnt)
	// Verify ZERO dangling wires to UID 0 or non-existent UIDs!
	for w in g_s.wires {
		testing.expectf(t, w.from_uid > 0 && w.to_uid > 0 && engine.vg_find_node(&g_s, w.from_uid) != nil && engine.vg_find_node(&g_s, w.to_uid) != nil,
			"3B: dangling wire %v created when skipping singleton lifecycle node!", w)
	}
	testing.expectf(t, len(g_s.wires) == 1, "3B: wire from skipped Event_Init must NOT be added to pasted Print_String (wires=%d)", len(g_s.wires))

	// Paste SAME clipboard into an EMPTY target graph -> ALL 3 nodes + wire MUST paste!
	g_empty: engine.Visual_Graph
	g_empty.name = strings.clone("p5_empty_tgt")
	defer engine.vg_destroy_graph(&g_empty)
	n_emp := engine.vg_paste_clipboard_into_graph(&g_empty, &cb_s, {10, 10})
	testing.expectf(t, n_emp == 3 && len(g_empty.wires) == 1,
		"3B: pasting into empty graph must paste all 3 nodes + 1 wire (nodes=%d wires=%d)", n_emp, len(g_empty.wires))

	// --- 3C: Custom Event duplication (`vg_duplicate_nodes_in_graph`) ---
	g_ce: engine.Visual_Graph
	g_ce.name = strings.clone("p5_dup_custom")
	defer engine.vg_destroy_graph(&g_ce)

	u_cev := engine.vg_add_node(&g_ce, .Custom_Proc_Entry, {0, 0}, "On_Jump")
	u_cpr := engine.vg_add_node(&g_ce, .Print_String, {240, 0}, "JUMPED")
	if prc := engine.vg_find_node(&g_ce, u_cpr); prc != nil {
		prc.owner_proc = strings.clone("On_Jump")
	}
	u_ccl := engine.vg_add_node(&g_ce, .Call_Blueprint_Proc, {480, 0}, "On_Jump")
	if clc := engine.vg_find_node(&g_ce, u_ccl); clc != nil {
		clc.owner_proc = strings.clone("On_Jump")
	}
	append(&g_ce.wires, engine.VG_Wire{from_uid = u_cev, from_pin = 1, to_uid = u_cpr, to_pin = 0})
	append(&g_ce.wires, engine.VG_Wire{from_uid = u_cpr, from_pin = 0, to_uid = u_ccl, to_pin = 0})

	dup1 := make([dynamic]int, 0, 4, context.temp_allocator)
	n_d1 := engine.vg_duplicate_nodes_in_graph(&g_ce, {u_cev, u_cpr, u_ccl}, {40, 120}, "", &dup1)
	testing.expectf(t, n_d1 == 3 && len(dup1) == 3, "3C: duplicating 3 custom event nodes must create 3 clones (got %d)", n_d1)
	if len(dup1) == 3 {
		d_ev := engine.vg_find_node(&g_ce, dup1[0])
		d_pr := engine.vg_find_node(&g_ce, dup1[1])
		d_cl := engine.vg_find_node(&g_ce, dup1[2])
		testing.expectf(t, d_ev != nil && d_ev.hot_proc_target == "On_Jump_2" && d_ev.title == "On_Jump_2" && d_ev.owner_proc == "On_Jump_2",
			"3C: duplicated Custom_Proc_Entry must auto-rename to On_Jump_2 (target=%q title=%q owner=%q)",
			d_ev != nil ? d_ev.hot_proc_target : "", d_ev != nil ? d_ev.title : "", d_ev != nil ? d_ev.owner_proc : "")
		testing.expectf(t, d_pr != nil && d_pr.owner_proc == "On_Jump_2",
			"3C: duplicated Print_String must update owner_proc to On_Jump_2, got %q", d_pr != nil ? d_pr.owner_proc : "")
		testing.expectf(t, d_cl != nil && d_cl.hot_proc_target == "On_Jump_2" && d_cl.owner_proc == "On_Jump_2" && d_cl.title == "Call On_Jump_2()",
			"3C: duplicated Call_Blueprint_Proc must rewrite target/owner/title to On_Jump_2 (target=%q owner=%q title=%q)",
			d_cl != nil ? d_cl.hot_proc_target : "", d_cl != nil ? d_cl.owner_proc : "", d_cl != nil ? d_cl.title : "")
	}

	// Duplicate a 2nd time -> On_Jump_3!
	dup2 := make([dynamic]int, 0, 4, context.temp_allocator)
	_ = engine.vg_duplicate_nodes_in_graph(&g_ce, {u_cev, u_cpr, u_ccl}, {80, 240}, "", &dup2)
	testing.expectf(t, len(dup2) == 3 && engine.vg_find_node(&g_ce, dup2[0]).hot_proc_target == "On_Jump_3",
		"3C: 2nd duplication must auto-rename to On_Jump_3")

	// Cross-subgraph paste: copy Custom_Proc_Entry("On_Jump") + its body Print_String,
	// then paste while another subgraph tab (`active_subgraph = "On_Other"`) is active!
	// The pasted body wired to the newly auto-renamed `On_Jump_4` MUST stay owned by `On_Jump_4`, NOT hijacked into `On_Other`!
	cb_cross: engine.VG_Graph_Clipboard
	defer engine.vg_destroy_clipboard(&cb_cross)
	_ = engine.vg_copy_nodes_to_clipboard(&g_ce, {u_cev, u_cpr}, &cb_cross, context.allocator)
	cross_uids := make([dynamic]int, 0, 4, context.temp_allocator)
	n_cross := engine.vg_paste_clipboard_into_graph(&g_ce, &cb_cross, {20, 20}, "On_Other", &cross_uids)
	testing.expectf(t, n_cross == 2 && len(cross_uids) == 2, "3C-CROSS: cross-subgraph paste must insert 2 nodes (got %d)", n_cross)
	if len(cross_uids) == 2 {
		c_ev := engine.vg_find_node(&g_ce, cross_uids[0])
		c_pr := engine.vg_find_node(&g_ce, cross_uids[1])
		testing.expectf(t, c_ev != nil && c_pr != nil && c_ev.hot_proc_target == "On_Jump_4" && c_pr.owner_proc == "On_Jump_4",
			"3C-CROSS BUG: pasting Custom_Proc_Entry + body while active_subgraph='On_Other' hijacked body owner_proc to %q instead of %q!",
			c_pr != nil ? c_pr.owner_proc : "", c_ev != nil ? c_ev.hot_proc_target : "")
	}

	// Invalid UIDs & empty clipboard hygiene (zero crash, zero leak!)
	cb_nil: engine.VG_Graph_Clipboard
	defer engine.vg_destroy_clipboard(&cb_nil)
	testing.expect(t, engine.vg_copy_nodes_to_clipboard(&g_ce, {-5, 0, 999999}, &cb_nil, context.allocator) == 0,
		"3C-HYGIENE: copying nonexistent UIDs must return 0 cleanly")
	testing.expect(t, engine.vg_paste_clipboard_into_graph(&g_ce, &cb_nil, {10, 10}) == 0,
		"3C-HYGIENE: pasting empty clipboard must return 0 cleanly")

	// --- 3D: Behavioral truth-table test for `node_canvas` bare `C` Comment Box shortcut vs `Ctrl+C` ---
	testing.expect(t, nc.canvas_should_spawn_comment_shortcut(true, false, false, false, false, true),
		"3D: bare 'C' on focused/hovered canvas without text input must spawn Comment Box")
	testing.expect(t, !nc.canvas_should_spawn_comment_shortcut(true, false, true, false, false, true),
		"3D: Ctrl+C must NOT trigger Comment Box (reserved for Copy)")
	testing.expect(t, !nc.canvas_should_spawn_comment_shortcut(true, false, false, true, false, true),
		"3D: Alt+C must NOT trigger Comment Box")
	testing.expect(t, !nc.canvas_should_spawn_comment_shortcut(true, false, false, false, true, true),
		"3D: Shift+C must NOT trigger Comment Box")
	testing.expect(t, !nc.canvas_should_spawn_comment_shortcut(true, true, false, false, false, true),
		"3D: 'C' while WantTextInput is active must NOT trigger Comment Box")
	testing.expect(t, !nc.canvas_should_spawn_comment_shortcut(false, false, false, false, false, true),
		"3D: 'C' when canvas is neither hovered nor focused must NOT trigger Comment Box")
	testing.expect(t, !nc.canvas_should_spawn_comment_shortcut(true, false, false, false, false, false),
		"3D: without C key press, Comment Box must NOT trigger")
}

// =============================================================================
// SURFACE 4: Code Studio Smart Hover Cards (`resolve_hover_card_at_offset`)
// =============================================================================
@(test)
test_p5_rt_smart_hover_cards_exact_repro_and_edge_cases :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	engine.proc_catalog_init()
	engine.proc_catalog_wait_idle()

	src := `package p5_hover
import hot "haati:engine/hot_api"

State :: struct {
	Color: [3]u8,
}

@(event = "init")
on_init :: proc(st: ^State, self: hot.Hot_Entity) {
	_ = hot.bind_action(self, "Jump", "On_Custom_Event", .Pressed, 10, true)
	hot.print("hello", true, true, f32(3), st.Color)
	x := self
	_ = x
	hot.print(123, true, true, nil, st.Color)
	hot.print("named", color = st.Color)
}
`
	hover_at :: proc(s, needle: string, inner_off: int = 0) -> (cs.Hover_Card_Info, bool) {
		idx := strings.index(s, needle)
		if idx < 0 do return {}, false
		return cs.resolve_hover_card_at_offset(s, idx + inner_off, nil, context.temp_allocator)
	}

	// 4.1 Hovering `bind_action` -> `.Symbol_Or_Proc`, non-void `return_type == "u32"`, doc present
	c_ba, ok_ba := hover_at(src, "bind_action(", 3)
	testing.expectf(t, ok_ba && c_ba.kind == .Symbol_Or_Proc && c_ba.return_type == "u32" && c_ba.doc != "",
		"4.1: hover bind_action must be Symbol_Or_Proc with return_type=='u32' and doc (ok=%v kind=%v ret=%q doc=%q)",
		ok_ba, c_ba.kind, c_ba.return_type, c_ba.doc)

	// 4.2 Hovering `self` INSIDE `hot.bind_action(self, ...)` -> `.Call_Argument` for param `self: Hot_Entity`, NEVER `hot.self()` doc!
	c_self_arg, ok_sa := hover_at(src, "bind_action(self", len("bind_action(") + 1)
	testing.expectf(t, ok_sa && c_self_arg.kind == .Call_Argument,
		"4.2: hover `self` inside hot.bind_action(self, ...) must be Call_Argument (ok=%v kind=%v title=%q)", ok_sa, c_self_arg.kind, c_self_arg.title)
	testing.expectf(t, c_self_arg.param_name == "self" &&
		strings.contains(c_self_arg.expected_type, "Hot_Entity") &&
		strings.contains(c_self_arg.actual_type, "Hot_Entity") &&
		c_self_arg.type_matches,
		"4.2: hover `self` arg mismatch: param=%q exp=%q act=%q match=%v sum=%q",
		c_self_arg.param_name, c_self_arg.expected_type, c_self_arg.actual_type, c_self_arg.type_matches, c_self_arg.summary_text)
	testing.expectf(t, !strings.contains(c_self_arg.summary_text, "hot.self()") && !strings.contains(c_self_arg.doc, "hot.self()"),
		"4.2: hover `self` arg MUST NOT show hot.self() proc doc! sum=%q doc=%q", c_self_arg.summary_text, c_self_arg.doc)

	// 4.3 Hovering `"Jump"` -> `.Call_Argument`, `param_name == "action_name"`, `type_matches == true`
	c_jmp, ok_jmp := hover_at(src, `"Jump"`, 2)
	testing.expectf(t, ok_jmp && c_jmp.kind == .Call_Argument && c_jmp.param_name == "action_name" && c_jmp.actual_type == "string" && c_jmp.type_matches,
		"4.3: hover \"Jump\" must match action_name: string (ok=%v kind=%v param=%q exp=%q act=%q match=%v)",
		ok_jmp, c_jmp.kind, c_jmp.param_name, c_jmp.expected_type, c_jmp.actual_type, c_jmp.type_matches)

	// 4.4 Hovering `.Pressed` -> `.Call_Argument`, `param_name == "trigger"`, `type_matches == true`
	c_pr, ok_pr := hover_at(src, ".Pressed", 3)
	testing.expectf(t, ok_pr && c_pr.kind == .Call_Argument && c_pr.param_name == "trigger" && c_pr.type_matches,
		"4.4: hover .Pressed must match trigger enum (ok=%v kind=%v param=%q exp=%q act=%q match=%v)",
		ok_pr, c_pr.kind, c_pr.param_name, c_pr.expected_type, c_pr.actual_type, c_pr.type_matches)

	// 4.5 Hovering `st.Color` in `hot.print("hello", true, true, f32(3), st.Color)`
	c_col, ok_col := hover_at(src, "f32(3), st.Color)", len("f32(3), st.") + 2)
	testing.expectf(t, ok_col && c_col.kind == .Call_Argument &&
		c_col.param_name == "color" && c_col.expected_type == "[3]u8" &&
		c_col.actual_type == "[3]u8" && c_col.type_matches && c_col.return_type == "",
		"4.5: hover st.Color ([3]u8) in hot.print MUST match color: [3]u8 with empty void return_type! got ok=%v kind=%v param=%q exp=%q act=%q match=%v ret=%q",
		ok_col, c_col.kind, c_col.param_name, c_col.expected_type, c_col.actual_type, c_col.type_matches, c_col.return_type)

	// 4.6 Hovering `3` inside `f32(3)` in `hot.print("hello", true, true, f32(3), st.Color)`
	c_dur3, ok_dur3 := hover_at(src, "f32(3)", len("f32("))
	testing.expectf(t, ok_dur3 && c_dur3.kind == .Call_Argument &&
		c_dur3.param_name == "duration" && c_dur3.expected_type == "f32" &&
		c_dur3.actual_type == "f32" && c_dur3.type_matches && c_dur3.return_type == "",
		"4.6: hover '3' inside f32(3) MUST resolve outer call duration: f32 <- f32(3) (f32)! got ok=%v kind=%v param=%q exp=%q act=%q match=%v",
		ok_dur3, c_dur3.kind, c_dur3.param_name, c_dur3.expected_type, c_dur3.actual_type, c_dur3.type_matches)

	// 4.7 Hovering `print` in `hot.print(...)` -> `.Symbol_Or_Proc`, void `return_type == ""`
	c_pfn, ok_pfn := hover_at(src, `hot.print("hello"`, 5)
	testing.expectf(t, ok_pfn && c_pfn.kind == .Symbol_Or_Proc && c_pfn.return_type == "",
		"4.7: hover hot.print must be Symbol_Or_Proc with empty void return_type (ok=%v kind=%v ret=%q title=%q)",
		ok_pfn, c_pfn.kind, c_pfn.return_type, c_pfn.title)

	// 4.8 Mismatched types & `nil`: `123` -> `msg: string` MUST have `type_matches == false`; `nil` -> `duration: f32` MUST have `type_matches == false`
	c_bad1, ok_b1 := hover_at(src, "hot.print(123", len("hot.print(") + 1)
	testing.expectf(t, ok_b1 && c_bad1.kind == .Call_Argument && c_bad1.param_name == "msg" && !c_bad1.type_matches,
		"4.8a: passing 123 to msg: string MUST flag type_matches == false (ok=%v param=%q exp=%q act=%q match=%v)",
		ok_b1, c_bad1.param_name, c_bad1.expected_type, c_bad1.actual_type, c_bad1.type_matches)

	c_bad2, ok_b2 := hover_at(src, "true, nil,", len("true, ") + 1)
	testing.expectf(t, ok_b2 && c_bad2.kind == .Call_Argument && c_bad2.param_name == "duration" && !c_bad2.type_matches,
		"4.8b: passing nil to duration: f32 MUST flag type_matches == false (ok=%v param=%q exp=%q act=%q match=%v)",
		ok_b2, c_bad2.param_name, c_bad2.expected_type, c_bad2.actual_type, c_bad2.type_matches)

	// 4.9 Out-of-order named arg `color = st.Color` in `hot.print("named", color = st.Color)`
	c_named, ok_nm := hover_at(src, "color = st.Color)", len("color = st.") + 2)
	testing.expectf(t, ok_nm && c_named.kind == .Call_Argument &&
		c_named.param_name == "color" && c_named.expected_type == "[3]u8" &&
		c_named.actual_type == "[3]u8" && c_named.type_matches,
		"4.9: out-of-order named arg color = st.Color MUST match color: [3]u8! got ok=%v kind=%v param=%q exp=%q act=%q match=%v",
		ok_nm, c_named.kind, c_named.param_name, c_named.expected_type, c_named.actual_type, c_named.type_matches)

	// 4.10 Hovering `self` in assignment `x := self` -> `param self: hot.Hot_Entity`, NOT `hot.self()`
	c_ass, ok_ass := hover_at(src, "x := self", len("x := ") + 1)
	testing.expectf(t, ok_ass && c_ass.kind == .Symbol_Or_Proc && strings.contains(c_ass.title, "param self: hot.Hot_Entity") &&
		!strings.contains(c_ass.summary_text, "hot.self()"),
		"4.10: hover `self` in `x := self` MUST show `param self: hot.Hot_Entity`, got ok=%v title=%q sum=%q",
		ok_ass, c_ass.title, c_ass.summary_text)

	// 4.11 Hovering `self` directly inside the proc declaration `on_init :: proc(st: ^State, self: hot.Hot_Entity)`
	c_decl, ok_decl := hover_at(src, "st: ^State, self: hot.Hot_Entity", len("st: ^State, ") + 1)
	testing.expectf(t, ok_decl && c_decl.kind == .Symbol_Or_Proc && strings.contains(c_decl.title, "param self: hot.Hot_Entity") &&
		!strings.contains(c_decl.summary_text, "hot.self()"),
		"4.11 BUG: hover `self` in proc declaration `proc(st: ^State, self: hot.Hot_Entity)` MUST show `param self: hot.Hot_Entity`, got ok=%v title=%q sum=%q",
		ok_decl, c_decl.title, c_decl.summary_text)

	// 4.12 Nested call `hot.self()` inside `hot.bind_action(hot.self(), "Jump", "On_Jump")`, local vars & forward user proc call!
	src_adv := `package p5_hover_adv
import hot "haati:engine/hot_api"

State :: struct {
	Color: [3]u8,
}

@(event = "init")
on_init :: proc(st: ^State) {
	_ = hot.bind_action(hot.self(), "Jump", "On_Jump")
	my_dur: f32 = 2.5
	my_col := st.Color
	hot.print("locals", true, true, my_dur, my_col)
	On_Damage(st, 25.0, "CRIT")
}

@(event = "custom")
On_Damage :: proc(st: ^State, dmg: f32, tag: string) {
	_ = st
	_ = dmg
	hot.print(tag)
}
`
	// Hovering `self` in `hot.self()` -> Symbol_Or_Proc returning Hot_Entity (NOT Call_Argument!)
	c_hself, ok_hs := hover_at(src_adv, "hot.self()", len("hot.") + 1)
	testing.expectf(t, ok_hs && c_hself.kind == .Symbol_Or_Proc && strings.contains(c_hself.return_type, "Hot_Entity"),
		"4.12a: hover `self` in `hot.self()` must be Symbol_Or_Proc returning Hot_Entity (ok=%v kind=%v ret=%q)",
		ok_hs, c_hself.kind, c_hself.return_type)

	// Hovering `"Jump"` AFTER nested `hot.self(),` -> Call_Argument `action_name: string`
	c_ajmp, ok_aj := hover_at(src_adv, `hot.self(), "Jump"`, len(`hot.self(), `) + 2)
	testing.expectf(t, ok_aj && c_ajmp.kind == .Call_Argument && c_ajmp.param_name == "action_name" && c_ajmp.type_matches,
		"4.12b: hover \"Jump\" after nested hot.self() must still resolve param action_name (ok=%v param=%q exp=%q act=%q match=%v)",
		ok_aj, c_ajmp.param_name, c_ajmp.expected_type, c_ajmp.actual_type, c_ajmp.type_matches)

	// Hovering local vars `my_dur` and `my_col` inside `hot.print(...)`
	c_ldur, ok_ld := hover_at(src_adv, "my_dur, my_col", 2)
	testing.expectf(t, ok_ld && c_ldur.kind == .Call_Argument && c_ldur.param_name == "duration" && c_ldur.actual_type == "f32" && c_ldur.type_matches,
		"4.12c: hover local `my_dur: f32` must infer f32 (ok=%v param=%q act=%q match=%v)", ok_ld, c_ldur.param_name, c_ldur.actual_type, c_ldur.type_matches)

	c_lcol, ok_lc := hover_at(src_adv, "my_dur, my_col", len("my_dur, ") + 2)
	testing.expectf(t, ok_lc && c_lcol.kind == .Call_Argument && c_lcol.param_name == "color" && c_lcol.actual_type == "[3]u8" && c_lcol.type_matches,
		"4.12d: hover local `my_col := st.Color` must infer [3]u8 (ok=%v param=%q act=%q match=%v)", ok_lc, c_lcol.param_name, c_lcol.actual_type, c_lcol.type_matches)

	// Hovering `"CRIT"` in forward user-defined proc call `On_Damage(st, 25.0, "CRIT")`
	c_fwd, ok_fw := hover_at(src_adv, `On_Damage(st, 25.0, "CRIT")`, len(`On_Damage(st, 25.0, `) + 2)
	testing.expectf(t, ok_fw && c_fwd.kind == .Call_Argument && c_fwd.param_name == "tag" && c_fwd.expected_type == "string" && c_fwd.actual_type == "string" && c_fwd.type_matches,
		"4.12e: hover \"CRIT\" in forward user proc On_Damage MUST resolve tag: string <- \"CRIT\" (ok=%v kind=%v param=%q exp=%q act=%q match=%v)",
		ok_fw, c_fwd.kind, c_fwd.param_name, c_fwd.expected_type, c_fwd.actual_type, c_fwd.type_matches)
}

// =============================================================================
// SURFACE 5: Code Studio Bulletproof Autocomplete (`scan_buffer_top_decls_fast`
//            + `query_autocomplete_suggestions` + `ac_dismissed_pos` guard)
// =============================================================================
@(test)
test_p5_rt_bulletproof_autocomplete_broken_buffer_and_exact_proc :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	engine.proc_catalog_init()
	engine.proc_catalog_wait_idle()
	defer cs.set_blueprint_autocomplete_context(nil, nil, nil)

	// 5A. Exact user screenshot repro (`media_1796573596338_94c5363e.png`):
	//     Incomplete `hot.print` right above `On_jump` inside `on_init`, with `On_jumpPressed` declared below!
	src_repro := `package p5_ac_repro
import hot "haati:engine/hot_api"

State :: struct {
	Color: [4]f32,
}

@(event = "init")
on_init :: proc(st: ^State) {
	hot.print
	On_jump
}

@(event = "custom")
On_jumpPressed :: proc(st: ^State) {
	hot.print("hello")
}
`
	// 5A-1: Cursor at end of `On_jump` -> MUST suggest `On_jumpPressed` (`insert_text == "On_jumpPressed("`)!
	c_onj := strings.index(src_repro, "On_jump\n") + len("On_jump")
	its_onj, _ := cs.query_autocomplete_suggestions(src_repro, c_onj, nil, false, false, context.temp_allocator)
	it_jp, has_jp := _p5_find_ac_item(its_onj, "On_jumpPressed")
	testing.expectf(t, has_jp && it_jp.insert_text == "On_jumpPressed(",
		"5A-1: typing On_jump below incomplete hot.print MUST suggest On_jumpPressed (got %d items, has=%v ins=%q)",
		len(its_onj), has_jp, it_jp.insert_text)

	// 5A-2: Cursor at end of `hot.print` -> MUST suggest `print` (`insert_text == "print("`) AND `print_3d`!
	c_hp := strings.index(src_repro, "hot.print\n") + len("hot.print")
	its_hp, _ := cs.query_autocomplete_suggestions(src_repro, c_hp, nil, false, false, context.temp_allocator)
	it_pr, has_pr   := _p5_find_ac_item(its_hp, "print")
	_, has_pr3d     := _p5_find_ac_item(its_hp, "print_3d")
	testing.expectf(t, has_pr && it_pr.insert_text == "print(" && has_pr3d,
		"5A-2: cursor at end of hot.print MUST suggest print (insert='print(') and print_3d (has_pr=%v ins=%q has_3d=%v)",
		has_pr, it_pr.insert_text, has_pr3d)

	// 5A-3: Exact-match proc name (`On_jumpPressed`) -> MUST STILL suggest `On_jumpPressed` (`insert_text == "On_jumpPressed("`)!
	src_exact, _ := strings.replace(src_repro, "\tOn_jump\n", "\tOn_jumpPressed\n", 1, context.temp_allocator)
	c_ex := strings.index(src_exact, "\tOn_jumpPressed\n") + len("\tOn_jumpPressed")
	its_ex, _ := cs.query_autocomplete_suggestions(src_exact, c_ex, nil, false, false, context.temp_allocator)
	it_ex, has_ex := _p5_find_ac_item(its_ex, "On_jumpPressed")
	testing.expectf(t, has_ex && it_ex.insert_text == "On_jumpPressed(",
		"5A-3: exact-match proc On_jumpPressed MUST STILL open autocomplete with insert_text=='On_jumpPressed(' (has=%v ins=%q)",
		has_ex, it_ex.insert_text)

	// 5B. `set_blueprint_autocomplete_context` registering custom proc `"On_From_BP"` in Clean `.odin` mode (`is_scoped = false`)
	cs.set_blueprint_autocomplete_context(nil, {"On_From_BP"}, nil)
	src_bp := `package p5_bp_ctx
@(event = "init")
on_init :: proc() {
	On_From
}
`
	c_bp := strings.index(src_bp, "On_From") + len("On_From")
	its_bp, _ := cs.query_autocomplete_suggestions(src_bp, c_bp, nil, false, false, context.temp_allocator)
	it_bp, has_bp := _p5_find_ac_item(its_bp, "On_From_BP")
	testing.expectf(t, has_bp && it_bp.insert_text == "On_From_BP(",
		"5B: Clean .odin mode MUST surface Blueprint custom proc On_From_BP from context (has=%v ins=%q count=%d)",
		has_bp, it_bp.insert_text, len(its_bp))

	// 5C. Unclosed `{` & garbage syntax errors above `On_After_Trash :: proc(st: ^State)` AND `State :: struct { Color: [4]f32 }`
	src_trash := `package p5_trash

State :: struct {
	Color: [4]f32,
	Speed: f32,
}

@(event = "init")
on_init :: proc(st: ^State) {
	if (((broken_garbage @@@ {
		hot.
		st.
		On_After
}

@(event = "custom")
On_After_Trash :: proc(st: ^State) {
	hot.print("survived")
}

@(event = "custom") On_Inline_After_Trash :: proc(st: ^State) {
	hot.print("inline_survived")
}
`
	fast_syms := cs.scan_buffer_top_decls_fast(src_trash, context.temp_allocator)
	saw_state, saw_color, saw_after, saw_inline := false, false, false, false
	for s in fast_syms {
		if s.name == "State" && s.kind == .Type_Sym do saw_state = true
		if s.name == "Color" && s.receiver == "State" && s.kind == .Field do saw_color = true
		if s.name == "On_After_Trash" && s.kind == .Procedure do saw_after = true
		if s.name == "On_Inline_After_Trash" && s.kind == .Procedure do saw_inline = true
	}
	testing.expectf(t, saw_state && saw_color && saw_after,
		"5C: scan_buffer_top_decls_fast MUST recover State, State.Color, and On_After_Trash past unclosed '{' garbage! (state=%v color=%v after=%v)",
		saw_state, saw_color, saw_after)
	testing.expectf(t, saw_inline,
		"5C BUG: scan_buffer_top_decls_fast skipped valid single-line Odin attribute proc `@(event = \"custom\") On_Inline_After_Trash :: proc(st: ^State)`!")

	// Query autocomplete inside the broken proc body!
	c_af := strings.index(src_trash, "On_After\n") + len("On_After")
	its_af, _ := cs.query_autocomplete_suggestions(src_trash, c_af, nil, false, false, context.temp_allocator)
	_, has_af := _p5_find_ac_item(its_af, "On_After_Trash")
	testing.expectf(t, has_af, "5C: query_autocomplete_suggestions inside broken '{' MUST still suggest On_After_Trash (got %d items)", len(its_af))

	c_st := strings.index(src_trash, "st.\n") + len("st.")
	its_st, _ := cs.query_autocomplete_suggestions(src_trash, c_st, nil, false, false, context.temp_allocator)
	_, has_st_col := _p5_find_ac_item(its_st, "Color")
	testing.expectf(t, has_st_col, "5C: query_autocomplete_suggestions on `st.` inside broken '{' MUST still suggest State.Color (got %d items)", len(its_st))

	// 5D. `hot.de` suggests `delay`, AND `State` declared AFTER broken `{` is STILL recovered!
	src_bot_state := `package p5_bot_state
import hot "haati:engine/hot_api"

@(event = "init")
on_init :: proc(st: ^State) {
	if (broken {
		hot.de
		st.
}

State :: struct {
	WaitTime, Speed: f32,
}
`
	c_hde := strings.index(src_bot_state, "hot.de\n") + len("hot.de")
	its_hde, _ := cs.query_autocomplete_suggestions(src_bot_state, c_hde, nil, false, false, context.temp_allocator)
	it_del, has_del := _p5_find_ac_item(its_hde, "delay")
	testing.expectf(t, has_del && it_del.insert_text == "delay(",
		"5D: typing hot.de inside broken block MUST suggest delay (insert='delay('), got has=%v ins=%q", has_del, it_del.insert_text)

	c_bs := strings.index(src_bot_state, "st.\n") + len("st.")
	its_bs, _ := cs.query_autocomplete_suggestions(src_bot_state, c_bs, nil, false, false, context.temp_allocator)
	_, has_wt  := _p5_find_ac_item(its_bs, "WaitTime")
	_, has_spd := _p5_find_ac_item(its_bs, "Speed")
	testing.expectf(t, has_wt && has_spd,
		"5D: grouped fields `WaitTime, Speed: f32` in State declared BELOW unclosed '{' MUST both appear on `st.` (WaitTime=%v Speed=%v)", has_wt, has_spd)

	// 5E. Behavioral gate: `ac_force_open` (`Ctrl+Space`) MUST override `ac_dismissed_pos` (`Esc`)!
	testing.expect(t, !cs.should_open_autocomplete_popup(42, 42, false),
		"5E: dismissed cursor offset without Ctrl+Space must stay suppressed")
	testing.expect(t, cs.should_open_autocomplete_popup(42, 42, true),
		"5E: Ctrl+Space (force_open) MUST override dismissed cursor offset (Esc)")
	testing.expect(t, cs.should_open_autocomplete_popup(43, 42, false),
		"5E: moving cursor off dismissed offset must re-enable autocomplete")
	testing.expect(t, cs.should_open_autocomplete_popup(0, -1, false),
		"5E: default dismissed sentinel (-1) must allow autocomplete at offset 0")
}

// =============================================================================
// SURFACE 2D: Cross-Feature Stress — Custom Event Using `self` + Delay Bound to `st.WaitTime`
// =============================================================================
@(test)
test_p5_rt_v2_custom_event_using_self_and_bound_delay_duration :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Blueprint calling a Custom Event whose body uses `self` (e.g. `Set_Transform_Pos`)
	g_self: engine.Visual_Graph
	g_self.name = strings.clone("p5_ev_self")
	defer engine.vg_destroy_graph(&g_self)

	append(&g_self.variables, engine.VG_Var_Decl{name = strings.clone("TargetPos"), pin_type = .Vec3, default_vec3 = {1, 2, 3}})
	u_ev := engine.vg_add_node(&g_self, .Custom_Proc_Entry, {0, 200}, "On_Teleport")
	if evn := engine.vg_find_node(&g_self, u_ev); evn != nil {
		append(&evn.outputs, engine.VG_Pin_Def{name = strings.clone("dest"), pin_type = .Vec3})
	}
	u_tp := engine.vg_add_node(&g_self, .Set_Transform_Pos, {260, 200})
	u_in := engine.vg_add_node(&g_self, .Event_Init, {0, 0})
	u_cl := engine.vg_add_node(&g_self, .Call_Blueprint_Proc, {260, 0}, "On_Teleport")
	if cln := engine.vg_find_node(&g_self, u_cl); cln != nil && len(cln.inputs) > 1 {
		engine.vg_pin_set_bound_expr(&cln.inputs[1], "st.TargetPos")
	}
	append(&g_self.wires, engine.VG_Wire{from_uid = u_in, from_pin = 0, to_uid = u_cl, to_pin = 0})
	append(&g_self.wires, engine.VG_Wire{from_uid = u_ev, from_pin = 1, to_uid = u_tp, to_pin = 0})
	append(&g_self.wires, engine.VG_Wire{from_uid = u_ev, from_pin = 2, to_uid = u_tp, to_pin = 1})

	odin_self := vs.transpile_graph_to_clean_v2_odin(&g_self, "", context.temp_allocator, "p5_ev_self")
	ok_s, log_s := _p5_real_odin_check("p5_ev_self", odin_self, context.temp_allocator)
	testing.expectf(t, ok_s,
		"2D-SELF BUG: Clean V2 transpile of Event_Init -> Call_Blueprint_Proc(On_Teleport) where On_Teleport uses `self` MUST compile cleanly with real odin check:\n%s\n\nTranspiled:\n%s",
		log_s, odin_self)

	// 2. Delay_Timer whose duration is inline-bound to `st.WaitTime` -> V2 transpile + real odin check + re-lift!
	g_bd: engine.Visual_Graph
	g_bd.name = strings.clone("p5_bound_delay")
	defer engine.vg_destroy_graph(&g_bd)
	append(&g_bd.variables, engine.VG_Var_Decl{name = strings.clone("WaitTime"), pin_type = .Float, default_f32 = 0.08})
	ui := engine.vg_add_node(&g_bd, .Event_Init, {0, 0})
	ud := engine.vg_add_node(&g_bd, .Delay_Timer, {220, 0})
	up := engine.vg_add_node(&g_bd, .Print_String, {440, 0}, "BOUND_DELAY_OK")
	engine.vg_pin_set_bound_expr(&engine.vg_find_node(&g_bd, ud).inputs[1], "st.WaitTime")
	append(&g_bd.wires, engine.VG_Wire{from_uid = ui, from_pin = 0, to_uid = ud, to_pin = 0})
	append(&g_bd.wires, engine.VG_Wire{from_uid = ud, from_pin = 1, to_uid = up, to_pin = 0})

	odin_bd := vs.transpile_graph_to_clean_v2_odin(&g_bd, "", context.temp_allocator, "p5_bound_delay")
	testing.expectf(t, strings.contains(odin_bd, "st.WaitTime"),
		"2D-DELAY: V2 Delay with bound_expr='st.WaitTime' must emit st.WaitTime:\n%s", odin_bd)
	ok_bd, log_bd := _p5_real_odin_check("p5_bound_delay", odin_bd, context.temp_allocator)
	testing.expectf(t, ok_bd, "2D-DELAY: V2 bound Delay .odin MUST pass real odin check:\n%s\n\nSource:\n%s", log_bd, odin_bd)

	g_bd2: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g_bd2)
	d_bd2, ok_bd2 := engine.vg_lift_odin_source_to_graph(&g_bd2, odin_bd, "p5_bound_delay", context.temp_allocator)
	testing.expectf(t, ok_bd2 && len(d_bd2) == 0, "2D-DELAY: re-lifting bound Delay must succeed")
	del_bd2 := _p5_find_first_node_of_kind(&g_bd2, .Delay_Timer)
	testing.expectf(t, del_bd2 != nil && len(del_bd2.inputs) > 1 && del_bd2.inputs[1].bound_expr == "st.WaitTime",
		"2D-DELAY: re-lifted Delay_Timer MUST preserve bound_expr=='st.WaitTime', got %q",
		del_bd2 != nil && len(del_bd2.inputs) > 1 ? del_bd2.inputs[1].bound_expr : "<missing>")
}
