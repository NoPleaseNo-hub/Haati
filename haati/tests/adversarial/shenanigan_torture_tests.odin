package adversarial_tests

import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"

import fe "haati:editor/file_explorer"
import vs "haati:editor/visual_script"
import engine "haati:engine"
import crash_journal "haati:engine/crash_journal"
import hot "haati:engine/hot_api"
import common "haati:tests/common"

@(private = "file")
_adv_stack_sink: u8

@(private = "file", optimization_mode = "none")
_adv_blow_stack :: proc "c" (depth_arg: rawptr) {
	buf: [4096]byte = ---
	d := uintptr(depth_arg)
	buf[0] = byte(d & 0xFF)
	intrinsics.volatile_store(&_adv_stack_sink, buf[0])
	_adv_blow_stack(rawptr(d + 1))
}

@(private = "file")
_adv_zero_divisor: i32 = 0

@(private = "file", optimization_mode = "none")
_adv_div_by_zero :: proc "c" (_arg: rawptr) {
	z := intrinsics.volatile_load(&_adv_zero_divisor)
	res := i32(42) / z
	intrinsics.volatile_store(&_adv_stack_sink, u8(res))
}

@(private = "file", optimization_mode = "none")
_adv_nil_deref :: proc "c" (_arg: rawptr) {
	p: ^u8 = nil
	v := intrinsics.volatile_load(p)
	intrinsics.volatile_store(&_adv_stack_sink, v)
}

@(private = "file")
_adv_panic_proc :: proc "c" (_arg: rawptr) {
	context = {}
	context.assertion_failure_proc = crash_journal.sandbox_assertion_failure_proc
	assert(false, "synthetic user panic")
}

@(private = "file")
_adv_benign_unreach_gen1 :: proc "c" (_api: ^hot.Engine_Hot_API, _self: hot.Hot_Entity, _dt: f32, _frame: ^hot.Hot_Call_Frame) {
}

// =============================================================================
// 10. Real Native `.bodin` V2 Infinite Loops (`for {}` & Unreachable Break) Caught by WolfGuard
// =============================================================================
@(test)
test_adv_wolf_guard_catches_native_for_ever_and_rolls_back :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	when ODIN_OS != .Windows {
		return
	}

	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc, "")
	context.user_ptr = &tc.uc
	defer common.teardown(tc)

	engine.hot_cartridge_clear_faults()
	engine.hot_cartridge_set_preflight_enabled(true)
	engine.hot_cartridge_set_sandbox_timeouts(90, 90)
	defer {
		engine.hot_cartridge_set_sandbox_timeouts(250, 1200)
		engine.hot_cartridge_set_preflight_enabled(true)
		engine.hot_cartridge_clear_faults()
		engine.hot_cartridge_unload_all()
	}

	repo_root := engine.resolve_repo_root(context.temp_allocator)
	odin_bin  := engine.resolve_odin_binary(context.temp_allocator)
	if repo_root == "" || odin_bin == "" do return

	tmp_root, _ := filepath.join({repo_root, "builds", "_test_adv_loop_hot"}, context.temp_allocator)
	common.remove_tree(tmp_root)
	_ = os.make_directory_all(tmp_root)
	defer {
		engine.hot_cartridge_unload_all()
		common.remove_tree(tmp_root)
	}

	haati_dir, _ := filepath.join({repo_root, "haati"}, context.temp_allocator)
	haati_flag   := fmt.tprintf("-collection:haati=%s", haati_dir)

	compile_graph_dll :: proc(
		t: ^testing.T,
		odin_bin, repo_root, haati_flag, tmp_root, tag, dll_name: string,
		g: ^engine.Visual_Graph,
		gen: int,
	) -> (main_proc, dll_path: string, ok: bool) {
		abi_dir, _  := filepath.join({tmp_root, fmt.tprintf("abi_%s", tag)}, context.temp_allocator)
		wrap_dir, _ := filepath.join({tmp_root, fmt.tprintf("wrap_%s", tag)}, context.temp_allocator)
		_ = os.make_directory_all(abi_dir)
		_ = os.make_directory_all(wrap_dir)

		abi_src, proc_nm := vs.transpile_graph_to_hidden_abi(g, context.temp_allocator)
		abi_p, _ := filepath.join({abi_dir, "script_abi.odin"}, context.temp_allocator)
		testing.expect(t, os.write_entire_file(abi_p, transmute([]u8)abi_src) == nil, "write abi src")

		hp, _, _, _ := engine.hot_cartridge_scan_v2_source(abi_src, "script_abi.odin", "abi_u", context.temp_allocator)
		syms := make([dynamic]engine.Hot_Cartridge_Sym, 0, len(hp), context.temp_allocator)
		for s in hp do append(&syms, engine.Hot_Cartridge_Sym{name = s, pkg_alias = "abi_u"})

		wrap_src := engine.hot_cartridge_build_wrapper_source(
			fmt.tprintf("hot_adv_%s", tag),
			[]engine.Hot_Cartridge_Import{{alias = "abi_u", import_path = fmt.tprintf("../abi_%s", tag)}},
			syms[:],
			nil,
			0,
			gen,
			true,
			context.temp_allocator,
		)
		wrap_p, _ := filepath.join({wrap_dir, "cartridge_generated.odin"}, context.temp_allocator)
		testing.expect(t, os.write_entire_file(wrap_p, transmute([]u8)wrap_src) == nil, "write wrapper src")

		dll_p, _ := filepath.join({tmp_root, dll_name}, context.temp_allocator)
		log_p, _ := filepath.join({tmp_root, fmt.tprintf("bld_%s.log", tag)}, context.temp_allocator)
		p, started := engine.bg_process_start_to_file(
			repo_root,
			{odin_bin, "build", wrap_dir, "-build-mode:dll", fmt.tprintf("-out:%s", dll_p), haati_flag, "-ignore-unknown-attributes"},
			nil,
			log_p,
		)
		if !started do return "", "", false
		exited, code := engine.bg_process_wait(&p, 60000)
		if !exited || code != 0 {
			raw_log, _ := os.read_entire_file(log_p, context.temp_allocator)
			testing.expectf(t, false, "compile %s failed (exited=%v code=%d):\n%s", tag, exited, code, string(raw_log))
			return "", "", false
		}
		return proc_nm, dll_p, true
	}

	// Part A: Bare `for {}` custom Odin node caught in WolfGuard Pre-Flight (~90ms)
	g_loop: engine.Visual_Graph
	g_loop.name = strings.clone("adv_bare_for")
	defer engine.vg_destroy_graph(&g_loop)
	engine.vg_ensure_default_spaces(&g_loop)
	n_tick := engine.vg_add_node(&g_loop, .Event_Tick, {0, 0})
	n_code := engine.vg_add_node(&g_loop, .Odin_Function_Node, {260, 0}, "Bare_Infinite_Loop")
	if fn := engine.vg_find_node(&g_loop, n_code); fn != nil {
		if fn.odin_body != "" do delete(fn.odin_body)
		fn.odin_body = strings.clone("counter := 0\nfor {\n\tcounter += 1\n}\n")
	}
	append(&g_loop.wires, engine.VG_Wire{from_uid = n_tick, from_pin = 0, to_uid = n_code, to_pin = 0})

	root := engine.Transform_Handle(tc.scene.root.handle)
	ent_a := engine.transform_new("LoopTrapEntity", root)
	_, rr_a := engine.transform_add_comp(ent_a, .VisualScriptRunner)
	testing.expect(t, rr_a != nil, "runner attached")

	proc_a, dll_a, comp_a := compile_graph_dll(t, odin_bin, repo_root, haati_flag, tmp_root, "loop", "hot_cartridge_9101.dll", &g_loop, 1)
	if !comp_a do return
	if rr_a != nil {
		runner := cast(^engine.VisualScriptRunner)rr_a
		runner.enabled = true
		if runner.graph_path != "" do delete(runner.graph_path)
		if runner.compiled_proc_name != "" do delete(runner.compiled_proc_name)
		runner.graph_path = ""
		runner.compiled_proc_name = strings.clone(proc_a)
	}

	t0 := time.tick_now()
	_, load_a := engine.hot_cartridge_load_dll(dll_a)
	elapsed_ms := time.duration_milliseconds(time.tick_since(t0))
	testing.expect(t, !load_a, "WolfGuard Pre-Flight MUST reject bare `for {}` DLL before swapping")
	testing.expectf(t, elapsed_ms < 2000.0, "WolfGuard should reject infinite loop promptly (<2s), took %.1f ms", elapsed_ms)
	flt_a := engine.hot_cartridge_last_sandbox_fault()
	testing.expect(t, flt_a.has_fault && flt_a.code == crash_journal.SANDBOX_CODE_INFINITE_LOOP, "fault code must be SANDBOX_CODE_INFINITE_LOOP")
	head_a := crash_journal.sandbox_fault_headline(&crash_journal.Sandbox_Fault_Info{occurred = true, code = flt_a.code})
	testing.expect(t, strings.contains(head_a, "Good job, you played yourself!"), "fault headline must show played-yourself message")

	// Part B: Unreachable-break loop (`for x < 10 { if x > 999 { break } }`) caught live during WolfGuard Probation + Transform restored!
	ent_b := engine.transform_new("UnreachEntity", root)
	api := engine.hot_cartridge_api()
	hot_b := engine.transform_to_hot_entity(ent_b)
	hot.set_pos(api, hot_b, {11, 22, 33})

	g_unreach: engine.Visual_Graph
	g_unreach.name = strings.clone("adv_unreach_loop")
	defer engine.vg_destroy_graph(&g_unreach)
	engine.vg_ensure_default_spaces(&g_unreach)
	u_tick := engine.vg_add_node(&g_unreach, .Event_Tick, {0, 0})
	u_code := engine.vg_add_node(&g_unreach, .Odin_Function_Node, {260, 0}, "Unreachable_Break")
	if fn := engine.vg_find_node(&g_unreach, u_code); fn != nil {
		if fn.odin_body != "" do delete(fn.odin_body)
		fn.odin_body = strings.clone("hot.set_pos(api, self, {999, 999, 999})\nx := 0\nfor x < 10 {\n\tif x > 999 {\n\t\tbreak\n\t}\n}\n")
	}
	append(&g_unreach.wires, engine.VG_Wire{from_uid = u_tick, from_pin = 0, to_uid = u_code, to_pin = 0})

	proc_b, dll_b, comp_b := compile_graph_dll(t, odin_bin, repo_root, haati_flag, tmp_root, "unreach", "hot_cartridge_9102.dll", &g_unreach, 2)
	if !comp_b do return

	// Register benign Gen 1 so Gen 2 enters WolfGuard Probation and rolls back on hang trip!
	engine.hot_proc_register_static(proc_b, _adv_benign_unreach_gen1, "adv_test")
	engine.hot_cartridge_set_preflight_enabled(false)
	_, load_b := engine.hot_cartridge_load_dll(dll_b)
	engine.hot_cartridge_set_preflight_enabled(true)
	testing.expect(t, load_b, "Gen 2 load with preflight off sets up probation")

	t1 := time.tick_now()
	ok_live := engine.hot_proc_invoke(proc_b, ent_b, 0.016, nil)
	live_ms := time.duration_milliseconds(time.tick_since(t1))
	testing.expect(t, !ok_live, "live unreachable-break infinite loop must be aborted by WolfGuard and return false")
	testing.expectf(t, live_ms < 2000.0, "live WolfGuard abort should be fast (<2s), took %.1f ms", live_ms)
	pos_after := hot.get_pos(api, hot_b)
	testing.expectf(t, math.abs(pos_after.x - 11.0) < 0.01 && math.abs(pos_after.y - 22.0) < 0.01,
		"WolfGuard probation rollback must restore pre-hang Transform {11,22,33}, got %v", pos_after)

	// Re-invoking must run rolled-back benign Gen 1 safely without hanging!
	testing.expect(t, engine.hot_proc_invoke(proc_b, ent_b, 0.016, nil), "rolled-back Gen 1 proc must execute cleanly")
}

// =============================================================================
// 11. WolfGuard Stack Overflow Recovery (Twice in a Row!) + Divide-by-Zero + Nil Deref + Panic
// =============================================================================
@(test)
test_adv_wolf_guard_stack_overflow_twice_and_cpu_traps :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	when ODIN_OS == .Windows {
		for pass in 1 ..= 2 {
			flt, ok := crash_journal.sandbox_exec(_adv_blow_stack, nil)
			testing.expectf(t, !ok, "stack overflow #%d must be caught cleanly by VEH + SetThreadStackGuarantee", pass)
			testing.expectf(t, flt.code == 0xC00000FD, "stack overflow #%d expected 0xC00000FD, got 0x%x", pass, flt.code)
			head := crash_journal.sandbox_fault_headline(&flt)
			testing.expect(t, strings.contains(head, "Stack overflow"), "stack overflow headline mismatch")
		}
	}

	{
		flt, ok := crash_journal.sandbox_exec(_adv_div_by_zero, nil)
		testing.expect(t, !ok, "integer divide-by-zero must be caught cleanly")
		testing.expect(t, strings.contains(crash_journal.sandbox_fault_headline(&flt), "Good job, you played yourself!"), "div-zero headline mismatch")
	}

	when ODIN_OS == .Windows {
		flt, ok := crash_journal.sandbox_exec(_adv_nil_deref, nil)
		testing.expect(t, !ok, "nil pointer dereference read must be caught cleanly")
		testing.expect(t, strings.contains(crash_journal.sandbox_fault_headline(&flt), "nil / invalid pointer"), "nil deref headline mismatch")
	}

	{
		flt, ok := crash_journal.sandbox_exec(_adv_panic_proc, nil)
		testing.expect(t, !ok, "Odin assert/panic inside sandbox must unwind cleanly")
		testing.expect(t, strings.contains(crash_journal.sandbox_fault_reason(&flt), "synthetic user panic"), "panic reason mismatch")
	}
}

// =============================================================================
// 12. `.bodin` V2 IDE End-to-End Torture: Non-Destructive Save, `core:mem` Arena, Digits in Script Names & `-vet-unused`
// =============================================================================
@(test)
test_adv_bodin_v2_ide_roundtrip_patch_arena_and_vet_clean :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	repo_root := engine.resolve_repo_root(context.temp_allocator)
	odin_bin  := engine.resolve_odin_binary(context.temp_allocator)
	if repo_root == "" || odin_bin == "" do return

	tmp_dir, _ := filepath.join({repo_root, "builds", "_test_v2_ide_suite"}, context.temp_allocator)
	common.remove_tree(tmp_dir)
	_ = os.make_directory_all(tmp_dir)
	defer common.remove_tree(tmp_dir)

	haati_dir, _ := filepath.join({repo_root, "haati"}, context.temp_allocator)
	haati_flag   := fmt.tprintf("-collection:haati=%s", haati_dir)

	run_odin_vet_check :: proc(t: ^testing.T, odin_bin, repo_root, haati_flag, pkg_dir, label: string) {
		log_p, _ := filepath.join({pkg_dir, "vet_check.log"}, context.temp_allocator)
		defer _ = os.remove(log_p)
		p, started := engine.bg_process_start_to_file(
			repo_root,
			{odin_bin, "check", pkg_dir, "-no-entry-point", "-ignore-unknown-attributes", "-vet-unused", haati_flag},
			nil,
			log_p,
		)
		testing.expectf(t, started, "start odin check for %s", label)
		if !started do return
		exited, code := engine.bg_process_wait(&p, 30000)
		if !exited || code != 0 {
			raw_log, _ := os.read_entire_file(log_p, context.temp_allocator)
			testing.expectf(t, false, "odin check -vet-unused failed on %s (code=%d):\n%s", label, code, string(raw_log))
		}
	}

	// A. File Explorer `create_odin_script` MUST preserve digits `0..9` (`turret_360.odin`, `player2.odin`)!
	comp_dir, _ := filepath.join({tmp_dir, "comp_pkg"}, context.temp_allocator)
	_ = os.make_directory_all(comp_dir)
	sc_path, sc_ok := fe.create_odin_script(comp_dir, "turret_360.odin")
	defer if sc_path != "" do delete(sc_path)
	testing.expect(t, sc_ok && os.exists(sc_path), "create_odin_script must create turret_360.odin")
	if raw_sc, err := os.read_entire_file(sc_path, context.temp_allocator); err == nil {
		sc_txt := string(raw_sc)
		testing.expect(t, strings.contains(sc_txt, "turret_360 :: struct"), "digits 0..8 must NOT be stripped from struct name")
		testing.expect(t, strings.contains(sc_txt, "reset_turret_360 :: proc"), "digits 0..8 must NOT be stripped from reset proc")
	}
	run_odin_vet_check(t, odin_bin, repo_root, haati_flag, comp_dir, "FileExplorer turret_360.odin")

	// B. Simulate creating a fresh `.bodin` V2 pair (`pawn_ctrl.odin` + `pawn_ctrl.bodin`) with empty `on_init`/`on_tick` on disk,
	//    then wiring nodes + custom `@(node)` (referencing `st`, `self`, `dt` AND having an unwired return pin!) and pressing Ctrl+S!
	bp_dir, _ := filepath.join({tmp_dir, "bp_v2"}, context.temp_allocator)
	_ = os.make_directory_all(bp_dir)
	bp_base, _ := filepath.join({bp_dir, "pawn_ctrl.bodin"}, context.temp_allocator)

	g1: engine.Visual_Graph
	g1.name = strings.clone("pawn_ctrl")
	defer engine.vg_destroy_graph(&g1)
	engine.vg_ensure_default_spaces(&g1)
	ev_init := engine.vg_add_node(&g1, .Event_Init, {60, 80})
	ev_tick := engine.vg_add_node(&g1, .Event_Tick, {60, 260})

	// Initial empty V2 save (mimics `create_new_blueprint_asset` writing `pawn_ctrl.odin` to disk)
	odin_p1, bodin_p1, ok_init_save := vs.save_bodin_v2_clean_pair(&g1, bp_base)
	testing.expect(t, ok_init_save && os.exists(odin_p1) && os.exists(bodin_p1), "initial V2 pair saved")

	// Now user adds State variable `move_speed`, wires `Set_Variable` on `on_init`, and wires a custom `@(node)` with return pin on `on_tick`!
	append(&g1.variables, engine.VG_Var_Decl{
		name              = strings.clone("move_speed"),
		pin_type          = .Float,
		default_f32       = 7.5,
		instance_editable = true,
	})
	set_spd := engine.vg_add_node(&g1, .Set_Variable, {280, 80}, "move_speed")
	if sn := engine.vg_find_node(&g1, set_spd); sn != nil && len(sn.inputs) > 1 {
		sn.inputs[1].default_f32 = 12.0
	}
	append(&g1.wires, engine.VG_Wire{from_uid = ev_init, from_pin = 0, to_uid = set_spd, to_pin = 0})

	custom_step := engine.vg_add_node(&g1, .Odin_Function_Node, {280, 260}, "Step_Body_Pawn")
	if fn := engine.vg_find_node(&g1, custom_step); fn != nil {
		if fn.odin_body != "" do delete(fn.odin_body)
		fn.odin_body = strings.clone("_ = amp; _ = freq; _ = phase; _ = pos\np := hot.get_pos(self)\np.z += st.move_speed * dt\nhot.set_pos(self, p)\nwave_y = p.z\nreturn\n")
	}
	append(&g1.wires, engine.VG_Wire{from_uid = ev_tick, from_pin = 0, to_uid = custom_step, to_pin = 0})

	// Second save onto EXISTING `pawn_ctrl.odin` (`Ctrl+S` non-destructive patch path!)
	odin_p2, _, ok_second_save := vs.save_bodin_v2_clean_pair(&g1, bp_base)
	testing.expect(t, ok_second_save, "second V2 save onto existing .odin must succeed")
	if raw_o2, err := os.read_entire_file(odin_p2, context.temp_allocator); err == nil {
		txt2 := string(raw_o2)
		testing.expect(t, strings.contains(txt2, "st.move_speed = 12"), "Ctrl+S on existing .odin MUST update on_init body")
		testing.expect(t, strings.contains(txt2, "_ = Step_Body_Pawn(st, self, dt,"), "unwired return pin must emit `_ = ...` for -vet-unused")
		testing.expect(t, strings.contains(txt2, ", nil, nil)"), "unwired ^Ref pins must pass `nil` instead of invalid `0` / value literals")
	}
	run_odin_vet_check(t, odin_bin, repo_root, haati_flag, bp_dir, "V2 non-destructive save with custom @(node)")

	// C. User opens `pawn_ctrl.odin` in Odin Micro-Studio and adds `core:mem` Arena + hand-written helper + multi-line Odin in `on_tick`,
	//    lifts into Blueprint Studio, tweaks `move_speed` default, and saves back — nothing gets shattered into broken `Odin_Stmt_N` procs!
	hand_edited := `package bp_v2

import "core:mem"
@(require) import "core:math"
@(require) import hot "haati:engine/hot_api"

// User helper preserved byte-for-byte across visual saves!
calc_arena_step :: proc(base_speed, dt: f32) -> f32 {
	scratch_backing: [256]byte
	arena: mem.Arena
	mem.arena_init(&arena, scratch_backing[:])
	alloc := mem.arena_allocator(&arena)
	tmp := make([]f32, 4, alloc)
	tmp[0] = base_speed * dt
	return tmp[0]
}

State :: struct {
	move_speed: f32 ` + "`default:\"12\"`" + `,
}

@(event = "init")
on_init :: proc(st: ^State) {
	st.move_speed = 12
}

@(event = "tick")
on_tick :: proc(st: ^State, self: hot.Hot_Entity, dt: f32) {
	delta_z := calc_arena_step(st.move_speed, dt)
	cur_pos := hot.get_pos(self)
	cur_pos.z += delta_z
	hot.set_pos(self, cur_pos)
}
`
	testing.expect(t, os.write_entire_file(odin_p2, transmute([]u8)hand_edited) == nil, "write hand-edited V2 odin")

	g_lifted: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g_lifted)
	diags, lifted_ok := engine.vg_lift_odin_source_to_graph(&g_lifted, hand_edited, "pawn_ctrl", context.temp_allocator)
	testing.expect(t, lifted_ok && len(diags) == 0, "lifting idiomatic V2 Odin with core:mem Arena must succeed with 0 errors")

	if len(g_lifted.variables) > 0 {
		g_lifted.variables[0].default_f32 = 20.0
	}
	odin_p3, _, ok_third_save := vs.save_bodin_v2_clean_pair(&g_lifted, bp_base)
	testing.expect(t, ok_third_save, "saving lifted V2 graph back onto hand-edited .odin must succeed")
	if raw_o3, err := os.read_entire_file(odin_p3, context.temp_allocator); err == nil {
		txt3 := string(raw_o3)
		testing.expect(t, strings.contains(txt3, "import \"core:mem\""), "core:mem import must survive non-destructive V2 save")
		testing.expect(t, strings.contains(txt3, "calc_arena_step :: proc"), "hand-written helper proc must survive byte-for-byte")
		testing.expect(t, !strings.contains(txt3, "Odin_Stmt_"), "inline multi-line Odin in on_tick must NEVER be shattered into Odin_Stmt_N procs")
		testing.expect(t, strings.contains(txt3, "cur_pos.z += delta_z"), "multi-line local variable scope inside on_tick must stay intact")
	}
	run_odin_vet_check(t, odin_bin, repo_root, haati_flag, bp_dir, "Round-tripped hand-edited V2 Odin with core:mem Arena")
}

// =============================================================================
// 13. Unshackled User Power (Bulk Spawns + Heavy VM Loops) + WolfGuard Wall-Clock Hang & NaN/Dead-Entity Safety
// =============================================================================
@(test)
test_adv_unshackled_bulk_spawns_vm_heavy_loop_and_safety_invariants :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc, "")
	context.user_ptr = &tc.uc
	defer common.teardown(tc)

	engine.hot_cartridge_clear_faults()
	defer {
		engine.vg_vm_set_hang_timeout_ms(1200.0)
		engine.reset_time_scale()
		engine.hot_cartridge_clear_faults()
	}

	root := engine.Transform_Handle(tc.scene.root.handle)
	api  := engine.hot_cartridge_api()

	// A. User is NOT shackled from spawning 400+ entities (e.g. 20x20 procedural tile grid) in a single tick!
	spawned_ok := 0
	for i in 0 ..< 400 {
		h := hot.spawn_prefab(api, "", {f32(i % 20), 0, f32(i / 20)}, {0, 0, 0, 1})
		if hot.entity_valid(api, h) do spawned_ok += 1
	}
	testing.expect_value(t, spawned_ok, 400)

	// B. Heavy legitimate VM loop (>100,000 instructions: 300 x 300 nested range loop) finishes unshackled!
	g_heavy: engine.Visual_Graph
	g_heavy.name = strings.clone("adv_vm_heavy_ok")
	defer engine.vg_destroy_graph(&g_heavy)
	engine.vg_ensure_default_spaces(&g_heavy)
	ev_t  := engine.vg_add_node(&g_heavy, .Event_Tick, {0, 0})
	outer := engine.vg_add_node(&g_heavy, .For_Loop,   {200, 0})
	inner := engine.vg_add_node(&g_heavy, .For_Loop,   {420, 0})
	if lo := engine.vg_find_node(&g_heavy, outer); lo != nil && len(lo.inputs) > 2 {
		lo.inputs[1].default_int = 0
		lo.inputs[2].default_int = 300
	}
	if li := engine.vg_find_node(&g_heavy, inner); li != nil && len(li.inputs) > 2 {
		li.inputs[1].default_int = 0
		li.inputs[2].default_int = 300
	}
	append(&g_heavy.wires,
		engine.VG_Wire{from_uid = ev_t,  from_pin = 0, to_uid = outer, to_pin = 0},
		engine.VG_Wire{from_uid = outer, from_pin = 0, to_uid = inner, to_pin = 0},
	)

	ent_vm := engine.transform_new("VMHeavyEnt", root)
	_ = engine.visual_script_get_entity_var_ptr(ent_vm, 0)
	bb := engine.visual_script_get_entity_bb(ent_vm)
	testing.expect(t, bb != nil, "entity blackboard exists")
	if bb != nil {
		engine.vg_sync_blackboard(&g_heavy, bb)
		engine.vg_eval_graph_live(&g_heavy, bb, ent_vm, 0.016)
		testing.expect_value(t, bb.loop_fuse_tripped_uid, 0)
	}

	// C. Genuine infinite Exec cycle in VM trips WolfGuard wall-clock hang timeout cleanly!
	g_inf_vm: engine.Visual_Graph
	g_inf_vm.name = strings.clone("adv_vm_true_hang")
	defer engine.vg_destroy_graph(&g_inf_vm)
	engine.vg_ensure_default_spaces(&g_inf_vm)
	append(&g_inf_vm.variables, engine.VG_Var_Decl{name = strings.clone("spin"), pin_type = .Float})
	ev_i := engine.vg_add_node(&g_inf_vm, .Event_Tick,   {0, 0})
	st_1 := engine.vg_add_node(&g_inf_vm, .Set_Variable, {200, 0}, "spin")
	st_2 := engine.vg_add_node(&g_inf_vm, .Set_Variable, {400, 0}, "spin")
	append(&g_inf_vm.wires,
		engine.VG_Wire{from_uid = ev_i, from_pin = 0, to_uid = st_1, to_pin = 0},
		engine.VG_Wire{from_uid = st_1, from_pin = 0, to_uid = st_2, to_pin = 0},
		engine.VG_Wire{from_uid = st_2, from_pin = 0, to_uid = st_1, to_pin = 0},
	)
	if bb != nil {
		engine.vg_vm_set_hang_timeout_ms(40.0)
		engine.vg_sync_blackboard(&g_inf_vm, bb)
		t_hang := time.tick_now()
		engine.vg_eval_graph_live(&g_inf_vm, bb, ent_vm, 0.016)
		hang_ms := time.duration_milliseconds(time.tick_since(t_hang))
		testing.expect(t, bb.loop_fuse_tripped_uid != 0, "true infinite VM loop must trip WolfGuard wall-clock hang fuse")
		testing.expectf(t, hang_ms < 1000.0, "wall-clock VM hang fuse must abort promptly, took %.1f ms", hang_ms)
	}

	// D. `hot.destroy_entity(self)` mid-tick must NOT resurrect zombie `_VS_Entity_State`, and NaN/Inf is sanitized
	victim   := engine.transform_new("SelfDestructVictim", root)
	victim_e := engine.transform_to_hot_entity(victim)
	hot.destroy_entity(api, victim_e)
	testing.expect(t, !hot.entity_valid(api, victim_e), "destroyed entity must report entity_valid == false")
	testing.expect(t, hot.var_ptr(api, victim_e, 0) == nil, "dead entity var_ptr must return nil without resurrecting state")

	nan_v := f32(math.nan_f32())
	inf_v := f32(math.inf_f32(1))
	survivor := engine.transform_new("NaNSurvivor", root)
	surv_e   := engine.transform_to_hot_entity(survivor)
	hot.set_pos(api, surv_e, {5, 6, 7})
	hot.set_pos(api, surv_e, {nan_v, 0, inf_v})
	testing.expect(t, hot.get_pos(api, surv_e) == ([3]f32{5, 6, 7}), "non-finite set_pos write must be rejected")
	engine.transform_set_custom_time_scale(survivor, inf_v)
	testing.expect(t, engine.transform_get_custom_time_scale(survivor) == 1.0, "Inf custom time scale must sanitize to 1.0")
}
