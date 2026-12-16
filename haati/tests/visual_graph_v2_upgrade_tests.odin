package tests

import "core:math"
import "core:strings"
import "core:testing"
import nc "haati:editor/node_canvas"
import vs "haati:editor/visual_script"
import "haati:editor/widgets"
import "haati:engine"
import hot "haati:engine/hot_api"
import im "haati:external/odin-imgui"

@(test)
test_p0_p1_universal_call_proc_no_hardcoded_input_replace_and_uniform_drum_width :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. P0: Lifting `hot.bind_input`, `hot.bind_move`, `hot.bind_action`, AND any arbitrary `math.clamp`
	//    MUST produce clean `.Call_Proc` nodes — ZERO hardcoded `.Bind_Input_Action`/`.Bind_Input_Vector`
	//    replacements AND ZERO `Odin_Stmt_N` hot-soup collapse!
	src := `package clean_lift_v2
import hot "haati:engine/hot_api"
import "core:math"

@(event = "init")
on_init :: proc() {
	_ = hot.bind_input(hot.self(), "Jump", "on_jump", .Pressed)
	_ = hot.bind_move(hot.self(), "on_move")
	_ = math.clamp(f32(1.5), f32(0.0), f32(1.0))
}

@(event = "custom")
on_jump :: proc() {
	hot.print("Jumped!", true, true, 2.0, [3]u8{255, 64, 128})
}

@(event = "custom")
on_move :: proc() {}
`
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	diags, ok_l := engine.vg_lift_odin_source_to_graph(&g, src, "clean_lift_v2", context.temp_allocator)
	testing.expectf(t, ok_l && len(diags) == 0, "clean_lift_v2 must lift with 0 diags (ok=%v diags=%d)", ok_l, len(diags))

	saw_legacy_input := false
	saw_hot_soup     := false
	saw_bind_input   := false
	saw_bind_move    := false
	saw_math_clamp   := false
	for n in g.nodes {
		if n.kind == .Bind_Input_Action || n.kind == .Bind_Input_Vector || n.kind == .Bind_Debug_Key {
			saw_legacy_input = true
		}
		if n.kind == .Odin_Function_Node && strings.has_prefix(n.title, "Odin_Stmt_") {
			saw_hot_soup = true
		}
		if n.kind == .Call_Proc && n.hot_proc_target == "bind_input" do saw_bind_input = true
		if n.kind == .Call_Proc && n.hot_proc_target == "bind_move"  do saw_bind_move  = true
		if n.kind == .Call_Proc && n.hot_proc_target == "clamp"      do saw_math_clamp = true
	}
	testing.expect(t, !saw_legacy_input, "P0: hardcoded legacy Bind_Input_* nodes MUST NEVER replace hot.* Call_Proc nodes")
	testing.expect(t, !saw_hot_soup,     "P0: catalog/imported proc calls MUST NEVER collapse into Odin_Stmt_N hot soup")
	testing.expectf(t, saw_bind_input && saw_bind_move && saw_math_clamp,
		"P0: bind_input(%v), bind_move(%v), and math.clamp(%v) must all lift as clean .Call_Proc nodes", saw_bind_input, saw_bind_move, saw_math_clamp)

	// 2. P1: Drum-Roll picker rows NEVER shrink width-wise (`w_scale == 1.0` across the entire cylinder!)
	cfg := widgets.FOCUS_DRUM_DEFAULT_CFG
	testing.expectf(t, abs(cfg.min_w_scale - 1.0) < 1e-5, "P1: FOCUS_DRUM_DEFAULT_CFG.min_w_scale must be 1.0")
	for offset in ([?]f32{-200, -100, 0, 100, 200}) {
		v := widgets.focus_list_calc_drum_row({0, 0}, {360, 400}, 200 + offset, 200, 26, cfg, true)
		testing.expectf(t, abs(v.w_scale - 1.0) < 1e-5, "P1: row at offset %.0f must have w_scale == 1.0, got %.4f", offset, v.w_scale)
	}
}

@(test)
test_p2_p3_custom_proc_dup_rename_bitfield_this_typename_and_rgb_u8 :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. P2: `bit_field` & named primary component struct lift (`This.Hero_State`, zero ambiguous `"self"`!)
	src := `package hero_bp
import hot "haati:engine/hot_api"

Hero_Flags :: bit_field u32 {
	grounded: bool | 1,
	dashing:  bool | 1,
	charges:  u8   | 4,
}

Hero_State :: struct {
	Tint: [3]u8,
	HP:   f32,
}

@(event = "init")
on_init :: proc(st: ^Hero_State) {
	_ = hot.bind_input(hot.self(), "Dash", "On_Dash", .Pressed)
	hot.print("Spawned", true, true, 2.5, st.Tint)
}

@(event = "custom")
On_Dash :: proc() {
	hot.print("DASH!", true, true, 1.5, [3]u8{255, 128, 0})
}
`
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	diags, ok_l := engine.vg_lift_odin_source_to_graph(&g, src, "hero_bp", context.temp_allocator)
	testing.expectf(t, ok_l && len(diags) == 0, "hero_bp must lift cleanly (ok=%v diags=%d)", ok_l, len(diags))
	testing.expectf(t, engine.vg_primary_state_name(&g) == "Hero_State",
		"P2: primary state name must resolve to 'Hero_State', got %q", engine.vg_primary_state_name(&g))
	testing.expectf(t, len(g.bit_fields) == 1 && g.bit_fields[0].name == "Hero_Flags" && engine.vg_bit_field_byte_size(g.bit_fields[0]) == 4,
		"P2: Hero_Flags bit_field u32 must lift cleanly (count=%d)", len(g.bit_fields))

	// 2. P2: Standalone `Ctrl+D` on `Custom_Proc_Entry("On_Dash")` duplicates BOTH entry AND its owned body node!
	dash_entry := engine.vg_find_custom_proc_node(&g, "On_Dash")
	testing.expect(t, dash_entry != nil, "On_Dash entry must exist")
	if dash_entry == nil do return
	dash_uid := dash_entry.uid
	dup_uids := make([dynamic]int, 0, 4, context.temp_allocator)
	n_dup := engine.vg_duplicate_nodes_in_graph(&g, {dash_uid}, {48, 48}, "", &dup_uids)
	testing.expectf(t, n_dup >= 2, "P2: duplicating standalone Custom_Proc_Entry must clone entry + body (got %d)", n_dup)
	testing.expect(t, engine.vg_find_custom_proc_node(&g, "On_Dash_2") != nil, "P2: duplicated custom event must auto-rename to On_Dash_2")

	// 3. P2: `F2` rename of `On_Dash` -> `On_Super_Dash` propagates into `.Call_Proc("bind_input")` `target_proc` pin!
	testing.expect(t, engine.vg_rename_custom_proc(&g, dash_uid, "On_Super_Dash"), "P2: vg_rename_custom_proc must succeed")
	found_updated_pin := false
	for n in g.nodes {
		if n.kind == .Call_Proc && n.hot_proc_target == "bind_input" {
			for ip in n.inputs {
				if ip.default_str == "On_Super_Dash" do found_updated_pin = true
			}
		}
	}
	testing.expect(t, found_updated_pin, "P2: renaming custom event must propagate into Call_Proc('bind_input') target_proc string pin")

	// 4. P3 & P6: `[3]u8` field semantic + RGB HUD print (exact [3]u8 bytes, zero alpha!)
	testing.expect(t, widgets.infer_field_semantic("tint_color", .Color_RGB_U8) == .Color_RGB,
		"P3: Color_RGB_U8 must map to .Color_RGB semantic")
	engine.debug_print_hud_clear()
	defer engine.debug_print_hud_clear()
	engine.print_screen("RGB_TRUTH_OK", 3.0, {255, 64, 128}, 0, false)
	snaps: [8]engine.Debug_Print_Entry
	sc := engine.debug_print_hud_snapshot(snaps[:])
	testing.expectf(t, sc == 1 && snaps[0].color == ([3]u8{255, 64, 128}) && engine.debug_print_entry_text(&snaps[0]) == "RGB_TRUTH_OK",
		"P6: print_screen must store exact [3]u8 RGB {255,64,128} cleanly (count=%d col=%v)", sc, sc > 0 ? snaps[0].color : [3]u8{})

	// Transpile back preserves `bit_field`, `[3]u8`, and `On_Super_Dash`
	emitted := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "hero_bp")
	testing.expectf(t, strings.contains(emitted, "Hero_Flags :: bit_field u32") &&
		strings.contains(emitted, "Tint: [3]u8") &&
		strings.contains(emitted, "On_Super_Dash") &&
		strings.contains(emitted, "[3]u8{255, 128, 0}"),
		"P2/P6: transpiled V2 Odin must preserve bit_field, [3]u8 RGB, and renamed callback:\n%s", emitted)
}

@(test)
test_p4_expandable_returning_proc_tunnels_pure_exec_and_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Build a graph with BOTH a Pure returning Procedure Tunnel (`Calc_Bonus(x: f32) -> (out: f32)`)
	// AND an Exec-flow returning Procedure Tunnel (`Apply_Bonus(x: f32) -> (final_val: f32)`),
	// verify live VM evaluation AND Clean V2 `.odin` round-trip lifting!
	g: engine.Visual_Graph
	g.name = strings.clone("tunnel_bp")
	defer engine.vg_destroy_graph(&g)
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("Out_Pure"), pin_type = .Float})
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("Out_Exec"), pin_type = .Float})

	// 1. Pure Tunnel: `Calc_Bonus(x: f32) -> (out: f32)` returning `x + 10.0`
	e_pure, r_pure := engine.vg_create_returning_proc_tunnel(&g, "Calc_Bonus", "out", .Float, true, {80, 100})
	testing.expect(t, engine.vg_custom_proc_add_param(&g, e_pure, "x", .Float), "P4: add param x to Pure tunnel")
	m_pure := engine.vg_add_node(&g, .Math_Float, {260, 100})
	if mn := engine.vg_find_node(&g, m_pure); mn != nil {
		mn.owner_proc = strings.clone("Calc_Bonus")
		mn.math_op    = .Add
		mn.inputs[1].default_f32 = 10.0
	}
	append(&g.wires, engine.VG_Wire{from_uid = e_pure, from_pin = 2, to_uid = m_pure, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = m_pure, from_pin = 0, to_uid = r_pure, to_pin = 0})

	// 2. Exec Tunnel: `Apply_Bonus(x: f32) -> (final_val: f32)` returning `x * 2.0`
	e_exec, r_exec := engine.vg_create_returning_proc_tunnel(&g, "Apply_Bonus", "final_val", .Float, false, {80, 260})
	testing.expect(t, engine.vg_custom_proc_add_param(&g, e_exec, "x", .Float), "P4: add param x to Exec tunnel")
	m_exec := engine.vg_add_node(&g, .Math_Float, {260, 260})
	if mn := engine.vg_find_node(&g, m_exec); mn != nil {
		mn.owner_proc = strings.clone("Apply_Bonus")
		mn.math_op    = .Mul
		mn.inputs[1].default_f32 = 2.0
	}
	append(&g.wires, engine.VG_Wire{from_uid = e_exec, from_pin = 2, to_uid = m_exec, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = m_exec, from_pin = 0, to_uid = r_exec, to_pin = 1}) // pin 0 is Exec on non-pure Proc_Return

	// 3. Wire Event_Init -> Set(Out_Pure = Calc_Bonus(7.0)) -> Call Apply_Bonus(9.0) -> Set(Out_Exec = final_val)
	u_init := engine.vg_add_node(&g, .Event_Init, {0, 0})
	u_cp   := engine.vg_add_node(&g, .Call_Blueprint_Proc, {180, -80}, "Calc_Bonus")
	if cn := engine.vg_find_node(&g, u_cp); cn != nil {
		testing.expectf(t, cn.is_pure && len(cn.inputs) == 1 && len(cn.outputs) == 1,
			"P4: Pure Call_Blueprint_Proc must have 0 Exec pins, 1 input, 1 return output (pure=%v in=%d out=%d)",
			cn.is_pure, len(cn.inputs), len(cn.outputs))
		cn.inputs[0].default_f32 = 7.0
	}
	u_sp := engine.vg_add_node(&g, .Set_Variable, {340, 0}, "Out_Pure")
	u_ce := engine.vg_add_node(&g, .Call_Blueprint_Proc, {540, 0}, "Apply_Bonus")
	if cn := engine.vg_find_node(&g, u_ce); cn != nil {
		testing.expectf(t, !cn.is_pure && len(cn.inputs) == 2 && len(cn.outputs) == 2,
			"P4: Exec Call_Blueprint_Proc must have Exec + 1 input, Exec + 1 return output (pure=%v in=%d out=%d)",
			cn.is_pure, len(cn.inputs), len(cn.outputs))
		cn.inputs[1].default_f32 = 9.0
	}
	u_se := engine.vg_add_node(&g, .Set_Variable, {760, 0}, "Out_Exec")

	append(&g.wires, engine.VG_Wire{from_uid = u_init, from_pin = 0, to_uid = u_sp, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = u_cp,   from_pin = 0, to_uid = u_sp, to_pin = 1})
	append(&g.wires, engine.VG_Wire{from_uid = u_sp,   from_pin = 0, to_uid = u_ce, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = u_ce,   from_pin = 0, to_uid = u_se, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = u_ce,   from_pin = 1, to_uid = u_se, to_pin = 1})

	// 4. Execute live in Tier-1 -> Out_Pure == 17.0, Out_Exec == 18.0!
	bb: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb)
	engine.vg_sync_blackboard(&g, &bb)
	engine.vg_eval_event_live(&g, &bb, {}, 1.0 / 60.0, .Event_Init)
	testing.expectf(t, math.abs(bb.slots[0].val_f32 - 17.0) < 1e-4,
		"P4: Pure returning tunnel Calc_Bonus(7) expected 17.0, got %v", bb.slots[0].val_f32)
	testing.expectf(t, math.abs(bb.slots[1].val_f32 - 18.0) < 1e-4,
		"P4: Exec returning tunnel Apply_Bonus(9) expected 18.0, got %v", bb.slots[1].val_f32)

	// 5. Transpile to Clean V2 `.odin` & lift back -> both tunnels preserve `Custom_Proc_Entry` + `Proc_Return` + `is_pure`!
	v2_src := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "tunnel_bp")
	testing.expectf(t, strings.contains(v2_src, "@(bp_tunnel, pure)") &&
		strings.contains(v2_src, "Calc_Bonus :: proc") &&
		strings.contains(v2_src, "-> (out: f32)") &&
		strings.contains(v2_src, "@(bp_tunnel)") &&
		strings.contains(v2_src, "Apply_Bonus :: proc") &&
		strings.contains(v2_src, "-> (final_val: f32)"),
		"P4: Clean V2 transpile must emit @(bp_tunnel) returning proc signatures:\n%s", v2_src)

	g2: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g2)
	d2, ok2 := engine.vg_lift_odin_source_to_graph(&g2, v2_src, "tunnel_bp", context.temp_allocator)
	testing.expectf(t, ok2 && len(d2) == 0, "P4: round-trip lifting @(bp_tunnel) returning procs must succeed (ok=%v diags=%d)\n%s", ok2, len(d2), v2_src)

	cb_en := engine.vg_find_custom_proc_node(&g2, "Calc_Bonus")
	cb_rn := engine.vg_find_proc_return_node(&g2, "Calc_Bonus")
	ab_en := engine.vg_find_custom_proc_node(&g2, "Apply_Bonus")
	ab_rn := engine.vg_find_proc_return_node(&g2, "Apply_Bonus")
	testing.expectf(t, cb_en != nil && cb_en.is_pure && cb_rn != nil, "P4: Calc_Bonus must round-trip as Pure Procedure Tunnel")
	testing.expectf(t, ab_en != nil && !ab_en.is_pure && ab_rn != nil, "P4: Apply_Bonus must round-trip as Exec Procedure Tunnel")
	_ = hot.Hot_Pin_Type.Float
}

@(private = "file")
_test_seg_hits_rect :: proc(a, b, rmin, rmax: im.Vec2) -> bool {
	eps :: f32(0.5)
	x0, x1 := rmin.x + eps, rmax.x - eps
	y0, y1 := rmin.y + eps, rmax.y - eps
	if x0 >= x1 || y0 >= y1 do return false
	t0, t1 := f32(0.0), f32(1.0)
	dx := b.x - a.x
	if abs(dx) < 1e-6 {
		if a.x <= x0 || a.x >= x1 do return false
	} else {
		tx1, tx2 := (x0 - a.x) / dx, (x1 - a.x) / dx
		t0 = max(t0, min(tx1, tx2))
		t1 = min(t1, max(tx1, tx2))
	}
	dy := b.y - a.y
	if abs(dy) < 1e-6 {
		if a.y <= y0 || a.y >= y1 do return false
	} else {
		ty1, ty2 := (y0 - a.y) / dy, (y1 - a.y) / dy
		t0 = max(t0, min(ty1, ty2))
		t1 = min(t1, max(ty1, ty2))
	}
	return t1 > t0 + 1e-4
}

@(test)
test_engine_internals_filter_delegate_wiring_and_2d_obstacle_wire_routing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Engine Internals Blueprint filter & Input API explanatory tooltips
	e_hot_bind := engine.Proc_Catalog_Entry{
		import_alias = "hot",
		import_path  = "haati:engine/hot_api",
		source       = .Hot_API,
		name         = "bind_input",
		sig          = "proc(ent: Hot_Entity, action_name: string, target_proc: string) -> Hot_Input_Handle",
	}
	e_im_claim := engine.Proc_Catalog_Entry{
		import_alias = "input_manager",
		import_path  = "haati:packages/input_manager",
		source       = .Plugin,
		name         = "claim_action",
		sig          = "proc(action: Action, priority: i32, callback: proc(owner: rawptr), owner: rawptr, passthrough: bool)",
	}
	testing.expect(t, !engine.proc_catalog_is_engine_internal_bp(e_hot_bind),
		"hot.bind_input must remain visible in default gameplay Blueprint picker")
	testing.expect(t, engine.proc_catalog_is_engine_internal_bp(e_im_claim),
		"input_manager.claim_action must be hidden behind Engine Internals toggle by default")

	hot_note := engine.proc_catalog_input_api_tooltip_note(e_hot_bind)
	im_note  := engine.proc_catalog_input_api_tooltip_note(e_im_claim)
	testing.expectf(t, strings.contains(hot_note, "hot-reloadable") && strings.contains(im_note, "Engine Native Input Facade"),
		"tooltips must clearly explain hot.* vs input_manager.* (hot=%q im=%q)", hot_note, im_note)

	// 2. Direct cyan Delegate ◇ -> hot.bind_input.target_proc wiring & pure Odin transpilation
	del_out := engine.VG_Pin_Def{name = "Delegate", pin_type = .Delegate}
	tgt_in  := engine.VG_Pin_Def{name = "target_proc", pin_type = .String}
	act_in  := engine.VG_Pin_Def{name = "action_name", pin_type = .String}
	testing.expect(t, engine.vg_pin_accepts_delegate(tgt_in), "target_proc string pin must accept Delegate wire")
	testing.expect(t, !engine.vg_pin_accepts_delegate(act_in), "regular action_name string pin must NOT accept Delegate wire")
	can_ok, _ := engine.vg_can_connect_pins(del_out, tgt_in)
	testing.expect(t, can_ok, "Delegate ◇ output MUST connect directly to target_proc input")

	g: engine.Visual_Graph
	g.name = strings.clone("delegate_wire_bp")
	defer engine.vg_destroy_graph(&g)
	u_init := engine.vg_add_node(&g, .Event_Init, {0, 0})
	u_evt  := engine.vg_add_node(&g, .Custom_Proc_Entry, {0, -160}, "On_Hero_Jump")
	u_bind := engine.vg_add_node(&g, .Call_Proc, {320, 0}, "bind_input")
	if bn := engine.vg_find_node(&g, u_bind); bn != nil {
		delete(bn.title)
		delete(bn.call_import_alias)
		delete(bn.call_import_path)
		delete(bn.hot_proc_target)
		for &ip in bn.inputs {
			delete(ip.name)
			delete(ip.default_str)
			delete(ip.custom_type_name)
			delete(ip.enum_variants)
			delete(ip.bound_expr)
		}
		clear(&bn.inputs)
		bn.title             = strings.clone("hot.bind_input")
		bn.call_import_alias = strings.clone("hot")
		bn.call_import_path  = strings.clone("haati:engine/hot_api")
		bn.hot_proc_target   = strings.clone("bind_input")
		append(&bn.inputs,
			engine.VG_Pin_Def{name = strings.clone("Exec"),        pin_type = .Exec},
			engine.VG_Pin_Def{name = strings.clone("self"),        pin_type = .Entity},
			engine.VG_Pin_Def{name = strings.clone("action_name"), pin_type = .String, default_str = strings.clone("Jump")},
			engine.VG_Pin_Def{name = strings.clone("target_proc"), pin_type = .String, default_str = strings.clone("")},
		)
	}
	append(&g.wires,
		engine.VG_Wire{from_uid = u_init, from_pin = 0, to_uid = u_bind, to_pin = 0},
		engine.VG_Wire{from_uid = u_evt,  from_pin = 0, to_uid = u_bind, to_pin = 3}, // Delegate ◇ -> target_proc!
	)
	emitted := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "delegate_wire_bp")
	testing.expectf(t, strings.contains(emitted, `hot.bind_input`) && strings.contains(emitted, `"On_Hero_Jump"`),
		"transpiling Delegate ◇ -> hot.bind_input.target_proc must emit \"On_Hero_Jump\":\n%s", emitted)

	// 3. 2D Node Obstacle-Avoiding Wire Routing (Orthogonal 90°, Electronic 45°, Electronic 75°)
	// Case A: Forward wire blocked by middle node B (uid=2) between A (uid=1) and C (uid=3)
	obs_fwd := [3]nc.Canvas_Obstacle_Rect{
		{min = {0,   100}, max = {220, 220}, node_id = 1},
		{min = {300,  80}, max = {520, 260}, node_id = 2},
		{min = {600, 100}, max = {820, 220}, node_id = 3},
	}
	for style in ([3]nc.Canvas_Wire_Style{.Orthogonal_90, .Electronic_45, .Electronic_75}) {
		route := nc.canvas_route_wire_avoiding_obstacles({220, 150}, {600, 150}, style, 1.0, obs_fwd[:], 1, 3)
		testing.expectf(t, route.count >= 4, "forward obstacle route (%v) must have >= 4 points, got %d", style, route.count)
		for s in 0 ..< route.count - 1 {
			testing.expectf(t, !_test_seg_hits_rect(route.pts[s], route.pts[s + 1], obs_fwd[1].min, obs_fwd[1].max),
				"forward route (%v) seg %d (%v -> %v) MUST NOT cut through middle node B!", style, s, route.pts[s], route.pts[s + 1])
		}
	}

	// Case B: Backward / loop-back wire from right node (uid=1) to left node (uid=2) on same row
	obs_back := [2]nc.Canvas_Obstacle_Rect{
		{min = {500, 100}, max = {720, 220}, node_id = 1},
		{min = {100, 100}, max = {320, 220}, node_id = 2},
	}
	for style in ([3]nc.Canvas_Wire_Style{.Orthogonal_90, .Electronic_45, .Electronic_75}) {
		route := nc.canvas_route_wire_avoiding_obstacles({720, 160}, {100, 160}, style, 1.0, obs_back[:], 1, 2)
		testing.expectf(t, route.count >= 6, "backward loop-back route (%v) must detour around cards (pts=%d)", style, route.count)
		for s in 0 ..< route.count - 1 {
			if s > 0 {
				testing.expectf(t, !_test_seg_hits_rect(route.pts[s], route.pts[s + 1], obs_back[0].min, obs_back[0].max),
					"backward route (%v) seg %d MUST NOT slice through source card!", style, s)
			}
			if s < route.count - 2 {
				testing.expectf(t, !_test_seg_hits_rect(route.pts[s], route.pts[s + 1], obs_back[1].min, obs_back[1].max),
					"backward route (%v) seg %d MUST NOT slice through destination card!", style, s)
			}
		}
	}

	// Case C: Electronic 75° has strictly steeper diagonal chamfer than Electronic 45° (Unreal Electronic Nodes feel)
	r45 := nc.canvas_route_wire_avoiding_obstacles({0, 0}, {240, 80}, .Electronic_45, 1.0)
	r75 := nc.canvas_route_wire_avoiding_obstacles({0, 0}, {240, 80}, .Electronic_75, 1.0)
	testing.expectf(t, r45.count == 4 && r75.count == 4, "unobstructed forward 45°/75° routes must be clean 4-pt traces (45=%d 75=%d)", r45.count, r75.count)
	if r45.count == 4 && r75.count == 4 {
		dx45 := abs(r45.pts[2].x - r45.pts[1].x)
		dx75 := abs(r75.pts[2].x - r75.pts[1].x)
		testing.expectf(t, dx75 < dx45 * 0.40 && dx75 > 5.0,
			"Electronic_75 diagonal horizontal span (%.1f) must be much steeper than Electronic_45 (%.1f)", dx75, dx45)
	}
}
