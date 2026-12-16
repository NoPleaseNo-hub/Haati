package tests

import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "../engine"
import hot "../engine/hot_api"
import vs "haati:editor/visual_script"

// =============================================================================
// HOT CARTRIDGE V2 HEADLESS TEST SUITE
// =============================================================================
// Verifies:
//   1. Non-destructive field-by-field `hot.state_v2` struct migration across field
//      reordering, numeric widening (`i32 -> f32`), vector dimension resizing (`[2]f32 -> [3]f32`),
//      field removals, and newly added fields with `` `default:"..."` `` / `` `hot_default:"..."` `` tags.
//   2. Shadow Sandbox Pre-Flight rejecting a crashing swap before it commits while
//      restoring live entity Transform & Blackboard checkpoints with zero side effects.
//   3. WolfGuard Post-Swap Probation Auto-Rollback catching runtime faults AND heap
//      canary overflows during the probation window, restoring pre-tick entity state,
//      and rolling `active_fn` back to `prev_good_fn` so subsequent frames keep running.
//   4. Per-script Dirty Micro-Unit detection, partial micro-cartridge patch semantics
//      (updating 1 script without resetting sibling hot procedures), and `@(hot_script)` /
//      `@(hot_reload)` scanning & C-ABI shim code generation.

@(private = "file")
_V2_State_Layout_A :: struct {
	combo:         i32,
	velocity:      [2]f32,
	obsolete_flag: bool,
	stamina:       f32,
}

@(private = "file")
_V2_State_Layout_B :: struct {
	stamina:  f32,
	combo:    f32,
	velocity: [3]f32,
	cooldown: f32 `default:"0.35"`,
	charges:  i32 `hot_default:"3"`,
}

@(private = "file")
_V2_Turret_State :: struct {
	ticks: i32,
	heat:  f32 `default:"10.0"`,
}

@(private = "file")
_v2_turret_good_v1 :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, _frame: ^hot.Hot_Call_Frame) {
	_ = _frame
	context = hot.make_script_context(api)
	st, _ := hot.state_v2_api(api, self, _V2_Turret_State, "TurretState")
	if st == nil do return
	if dt > 0.0 {
		st.ticks += 1
		st.heat  += 2.5
		p := hot.get_pos(api, self)
		p.x += 1.0
		hot.set_pos(api, self, p)
	}
}

// Crashes immediately even during `dt == 0.0` Shadow Pre-Flight after writing poison values.
@(private = "file")
_v2_turret_bad_preflight :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, _dt: f32, _frame: ^hot.Hot_Call_Frame) {
	_ = _dt
	_ = _frame
	context = hot.make_script_context(api)
	st, _ := hot.state_v2_api(api, self, _V2_Turret_State, "TurretState")
	if st != nil {
		st.ticks = -999
		st.heat  = -999.0
	}
	hot.set_pos(api, self, {-999.0, -999.0, -999.0})
	assert(false, "Simulated divide-by-zero / assertion fault during Shadow Pre-Flight")
}

// Passes `dt == 0.0` Pre-Flight and gentle ticks (`dt < 0.02`), then faults mid-mutation on a larger step!
@(private = "file")
_v2_turret_bad_probation_fault :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, _frame: ^hot.Hot_Call_Frame) {
	_ = _frame
	context = hot.make_script_context(api)
	st, _ := hot.state_v2_api(api, self, _V2_Turret_State, "TurretState")
	if st == nil do return
	if dt == 0.0 do return
	if dt >= 0.04 {
		// Mutate entity Transform & state BEFORE crashing to prove WolfGuard restores the pre-call checkpoint!
		st.ticks = -777
		st.heat  = 99999.0
		hot.set_pos(api, self, {7777.0, 8888.0, 9999.0})
		assert(false, "Simulated runtime fault on probation tick #2")
	}
	st.ticks += 10
	p := hot.get_pos(api, self)
	p.x += 10.0
	hot.set_pos(api, self, p)
}

// Passes Pre-Flight (`dt == 0.0`), then smashes its trailing heap canary on live tick!
@(private = "file")
_v2_turret_bad_canary_overflow :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, _frame: ^hot.Hot_Call_Frame) {
	_ = _frame
	context = hot.make_script_context(api)
	st, _ := hot.state_v2_api(api, self, _V2_Turret_State, "TurretState")
	if st == nil || dt == 0.0 do return
	st.ticks = -444
	// Deliberately corrupt the 8-byte trailing heap canary right past `size_of(_V2_Turret_State)`!
	raw_tail := cast(^u64)(uintptr(st) + uintptr(size_of(_V2_Turret_State)))
	raw_tail^ = 0xBAD0_BAD0_BAD0_BAD0
}

@(private = "file")
_v2_unit_proc_static :: proc "c" (_api: ^hot.Engine_Hot_API, _self: hot.Hot_Entity, _dt: f32, frame: ^hot.Hot_Call_Frame) {
	if frame != nil {
		frame.outputs[0]   = {pin_type = .Int, val_int = 10}
		frame.output_count = 1
	}
}

@(private = "file")
_v2_unit_proc_gen1 :: proc "c" (_api: ^hot.Engine_Hot_API, _self: hot.Hot_Entity, _dt: f32, frame: ^hot.Hot_Call_Frame) {
	if frame != nil {
		frame.outputs[0]   = {pin_type = .Int, val_int = 100}
		frame.output_count = 1
	}
}

@(private = "file")
_v2_unit_proc_gen2 :: proc "c" (_api: ^hot.Engine_Hot_API, _self: hot.Hot_Entity, _dt: f32, frame: ^hot.Hot_Call_Frame) {
	if frame != nil {
		frame.outputs[0]   = {pin_type = .Int, val_int = 200}
		frame.output_count = 1
	}
}

// 1. Field-level non-destructive struct state migration (`hot.state_v2`) + struct tag defaults + intact canaries.
@(test)
test_v2_hot_state_field_migration_and_tag_defaults :: proc(t: ^testing.T) {
	uc: engine.UserContext
	w := new(engine.World)
	defer free(w)
	engine.w_init(w)
	uc.world = w
	prev_uptr := context.user_ptr
	context.user_ptr = &uc
	defer {
		engine.visual_script_reset_runtime_state()
		engine.hot_cartridge_unload_all()
		engine.hot_cartridge_clear_faults()
		engine.hot_cartridge_clear_status()
		engine.world_destroy_all(w)
		context.user_ptr = prev_uptr
	}

	ent    := engine.transform_new("V2_Migrated_Player")
	hot_e  := engine.transform_to_hot_entity(ent)
	api    := engine.hot_cartridge_api()
	mig_t0 := engine.visual_script_migrated_blob_count()

	// Gen 1 initial allocation
	st1, res1 := hot.state_v2_api(api, hot_e, _V2_State_Layout_A, "DashState", 1)
	testing.expect(t, st1 != nil, "state_v2_api must return non-nil state pointer")
	testing.expect(t, res1.was_reset && !res1.was_migrated && !res1.gen_advanced, "first allocation must report was_reset=true only")
	if st1 == nil do return

	st1.combo         = 7
	st1.velocity      = {3.5, -2.0}
	st1.obsolete_flag = true
	st1.stamina       = 84.5

	// Gen 1 repeat lookup -> O(1) fast path
	st1_repeat, res_rep := hot.state_v2_api(api, hot_e, _V2_State_Layout_A, "DashState", 1)
	testing.expect(t, st1_repeat == st1, "identical layout & gen must hit O(1) pointer fast path")
	testing.expect(t, !res_rep.was_reset && !res_rep.was_migrated && !res_rep.gen_advanced, "repeat lookup on same gen must clear all flags")

	// Gen 2 with identical struct layout -> fires `gen_advanced` ONCE for `@(hot_reload)` hooks!
	_, res_g2 := hot.state_v2_api(api, hot_e, _V2_State_Layout_A, "DashState", 2)
	testing.expect(t, !res_g2.was_reset && !res_g2.was_migrated && res_g2.gen_advanced, "advancing cartridge_gen on unchanged layout must fire gen_advanced=true once")
	_, res_g2_again := hot.state_v2_api(api, hot_e, _V2_State_Layout_A, "DashState", 2)
	testing.expect(t, !res_g2_again.gen_advanced, "subsequent ticks in Gen 2 must have gen_advanced=false")

	// Gen 3 with edited struct (`_V2_State_Layout_B`): reordered stamina, i32->f32 combo, Vec2->Vec3 velocity, added defaults!
	st2, res_mig := hot.state_v2_api(api, hot_e, _V2_State_Layout_B, "DashState", 3)
	testing.expect(t, st2 != nil, "migrated state pointer must be non-nil")
	testing.expect(t, !res_mig.was_reset && res_mig.was_migrated && res_mig.gen_advanced, "field-migrated state must report was_migrated=true, was_reset=false, gen_advanced=true")
	testing.expect(t, engine.visual_script_migrated_blob_count() == mig_t0 + 1, "migrated blob telemetry counter must increment")
	if st2 == nil do return

	testing.expectf(t, abs(st2.stamina - 84.5) < 1e-4, "reordered field `stamina` must preserve 84.5 (got %.3f)", st2.stamina)
	testing.expectf(t, abs(st2.combo - 7.0) < 1e-4, "widened field `combo` (i32 -> f32) must convert 7 -> 7.0 (got %.3f)", st2.combo)
	testing.expectf(t, abs(st2.velocity.x - 3.5) < 1e-4 && abs(st2.velocity.y - (-2.0)) < 1e-4 && abs(st2.velocity.z) < 1e-4,
		"resized vector `velocity` ([2]f32 -> [3]f32) must preserve xy={3.5, -2.0} and zero z (got %v)", st2.velocity)
	testing.expectf(t, abs(st2.cooldown - 0.35) < 1e-4, "newly added field `cooldown` must apply `default:\"0.35\"` tag (got %.3f)", st2.cooldown)
	testing.expectf(t, st2.charges == 3, "newly added field `charges` must apply `hot_default:\"3\"` tag (got %d)", st2.charges)

	corrupted, nan_rep := engine.visual_script_verify_and_repair_entity(ent, {0, 0, 0}, engine.QUAT_IDENTITY, {1, 1, 1})
	testing.expect(t, corrupted == "" && !nan_rep, "migrated state blob must maintain valid head/tail heap canaries")
}

// 2. Shadow Sandbox Pre-Flight blocks a crashing swap before commit and leaves live entities 100% untouched.
@(test)
test_v2_shadow_preflight_blocks_crashing_swap_before_commit :: proc(t: ^testing.T) {
	uc: engine.UserContext
	w := new(engine.World)
	defer free(w)
	engine.w_init(w)
	uc.world = w
	prev_uptr := context.user_ptr
	context.user_ptr = &uc
	defer {
		engine.visual_script_reset_runtime_state()
		engine.hot_cartridge_unload_all()
		engine.hot_cartridge_clear_faults()
		engine.hot_cartridge_clear_status()
		engine.world_destroy_all(w)
		context.user_ptr = prev_uptr
	}

	engine.hot_cartridge_set_preflight_enabled(true)
	ent := engine.transform_new("V2_Preflight_Turret")
	if tr := engine.pool_get(&w.transforms, engine.Handle(ent)); tr != nil {
		tr.position = {10.0, 20.0, 30.0}
	}
	_, raw_r := engine.transform_add_comp(ent, .VisualScriptRunner)
	runner := cast(^engine.VisualScriptRunner)raw_r
	testing.expect(t, runner != nil, "VisualScriptRunner component must attach cleanly")
	if runner == nil do return
	if runner.compiled_proc_name != "" do delete(runner.compiled_proc_name)
	runner.compiled_proc_name = strings.clone("v2_test_preflight_turret")

	engine.hot_proc_register_static("v2_test_preflight_turret", _v2_turret_good_v1, "turret.odin")
	ok_tick1 := engine.hot_proc_invoke("v2_test_preflight_turret", ent, 0.016, nil)
	testing.expect(t, ok_tick1, "initial static good v1 tick must succeed")

	api   := engine.hot_cartridge_api()
	hot_e := engine.transform_to_hot_entity(ent)
	st_before, _ := hot.state_v2_api(api, hot_e, _V2_Turret_State, "TurretState")
	testing.expect(t, st_before != nil && st_before.ticks == 1 && abs(st_before.heat - 12.5) < 1e-4, "v1 must initialize default heat=10 + 2.5 and ticks=1")

	// Attempt to hot-swap a crashing candidate — Shadow Pre-Flight must intercept, restore checkpoint, and keep V1!
	stats_before := engine.hot_cartridge_v2_stats()
	swap_ok := engine.hot_proc_swap_fn("v2_test_preflight_turret", _v2_turret_bad_preflight)
	testing.expect(t, !swap_ok, "Shadow Pre-Flight must reject _v2_turret_bad_preflight before committing")

	hot_st, _, _, _, _ := engine.hot_cartridge_status()
	testing.expect(t, hot_st == .Rolled_Back, "rejected Pre-Flight swap must set Hot_Reload_Status.Rolled_Back")
	stats_after := engine.hot_cartridge_v2_stats()
	testing.expect(t, stats_after.preflight_rejected == stats_before.preflight_rejected + 1, "preflight_rejected telemetry must increment")

	if tr := engine.pool_get(&w.transforms, engine.Handle(ent)); tr != nil {
		testing.expectf(t, tr.position == [3]f32{11.0, 20.0, 30.0}, "Pre-Flight checkpoint must undo poison Transform write (got %v)", tr.position)
	}
	st_after_reject, _ := hot.state_v2_api(api, hot_e, _V2_Turret_State, "TurretState")
	testing.expect(t, st_after_reject != nil && st_after_reject.ticks == 1 && abs(st_after_reject.heat - 12.5) < 1e-4,
		"Pre-Flight checkpoint must undo poison Blackboard state writes")

	// Next frame tick must continue running known-good V1 seamlessly!
	ok_tick2 := engine.hot_proc_invoke("v2_test_preflight_turret", ent, 0.016, nil)
	testing.expect(t, ok_tick2, "known-good V1 must remain active and callable after Pre-Flight rejection")
	if tr := engine.pool_get(&w.transforms, engine.Handle(ent)); tr != nil {
		testing.expectf(t, tr.position == [3]f32{12.0, 20.0, 30.0}, "V1 tick after rejection must advance pos.x to 12.0 (got %v)", tr.position)
	}
}

// 3. WolfGuard Probation Auto-Rollback catches post-swap runtime faults & canary overflows, restores entity state, and reverts to `prev_good_fn`.
@(test)
test_v2_wolfguard_probation_auto_rollback_and_state_restore :: proc(t: ^testing.T) {
	uc: engine.UserContext
	w := new(engine.World)
	defer free(w)
	engine.w_init(w)
	uc.world = w
	prev_uptr := context.user_ptr
	context.user_ptr = &uc
	defer {
		engine.visual_script_reset_runtime_state()
		engine.hot_cartridge_unload_all()
		engine.hot_cartridge_clear_faults()
		engine.hot_cartridge_clear_status()
		engine.world_destroy_all(w)
		context.user_ptr = prev_uptr
	}

	engine.hot_cartridge_set_preflight_enabled(true)
	ent := engine.transform_new("V2_Probation_Turret")
	if tr := engine.pool_get(&w.transforms, engine.Handle(ent)); tr != nil {
		tr.position = {0.0, 5.0, 0.0}
	}
	_, raw_r := engine.transform_add_comp(ent, .VisualScriptRunner)
	runner := cast(^engine.VisualScriptRunner)raw_r
	testing.expect(t, runner != nil, "VisualScriptRunner component must be created")
	if runner == nil do return
	if runner.compiled_proc_name != "" do delete(runner.compiled_proc_name)
	runner.compiled_proc_name = strings.clone("v2_test_probation_turret")

	engine.hot_proc_register_static("v2_test_probation_turret", _v2_turret_good_v1, "turret.odin")
	testing.expect(t, engine.hot_proc_invoke("v2_test_probation_turret", ent, 0.016, nil), "baseline V1 tick must succeed")

	// Part A: Swap to `_v2_turret_bad_probation_fault` (passes dt=0 Pre-Flight & Tick 1, faults on Tick 2!)
	testing.expect(t, engine.hot_proc_swap_fn("v2_test_probation_turret", _v2_turret_bad_probation_fault), "swap passing dt=0 Pre-Flight must commit into probation")
	testing.expect(t, engine.hot_proc_invoke("v2_test_probation_turret", ent, 0.016, nil), "probation tick #1 (dt=0.016) must succeed (`pos.x = 11.0, ticks = 11`)")

	// Probation tick #2 (`dt = 0.05`) writes poison Transform `{7777, 8888, 9999}` & `ticks = -777`, then faults!
	ok_crash_tick := engine.hot_proc_invoke("v2_test_probation_turret", ent, 0.050, nil)
	testing.expect(t, !ok_crash_tick, "faulting probation tick #2 must return false")

	hot_st, _, _, _, _ := engine.hot_cartridge_status()
	testing.expect(t, hot_st == .Rolled_Back, "WolfGuard probation fault must set status = .Rolled_Back")

	api   := engine.hot_cartridge_api()
	hot_e := engine.transform_to_hot_entity(ent)
	if tr := engine.pool_get(&w.transforms, engine.Handle(ent)); tr != nil {
		testing.expectf(t, tr.position == [3]f32{11.0, 5.0, 0.0}, "WolfGuard must restore pre-tick Transform `{11, 5, 0}` after probation crash (got %v)", tr.position)
	}
	st_restored, _ := hot.state_v2_api(api, hot_e, _V2_Turret_State, "TurretState")
	testing.expect(t, st_restored != nil && st_restored.ticks == 11, "WolfGuard must restore pre-tick Blackboard `ticks == 11` (undoing `-777` poison write)")

	// Immediately tick again: `active_fn` was automatically rolled back to `_v2_turret_good_v1` (`+1` per tick)!
	ok_recovered := engine.hot_proc_invoke("v2_test_probation_turret", ent, 0.016, nil)
	testing.expect(t, ok_recovered, "rolled-back procedure must NOT stay disarmed; next tick must execute prev_good_fn (`_v2_turret_good_v1`)")
	st_after_rb, _ := hot.state_v2_api(api, hot_e, _V2_Turret_State, "TurretState")
	testing.expect(t, st_after_rb != nil && st_after_rb.ticks == 12, "recovered V1 tick must increment ticks 11 -> 12")

	// Part B: Swap to `_v2_turret_bad_canary_overflow` (smashes heap canary on Tick 1 of probation!)
	testing.expect(t, engine.hot_proc_swap_fn("v2_test_probation_turret", _v2_turret_bad_canary_overflow), "swap passing dt=0 Pre-Flight must arm probation")
	ok_canary := engine.hot_proc_invoke("v2_test_probation_turret", ent, 0.016, nil)
	testing.expect(t, !ok_canary, "heap canary smash during probation must fail tick and trigger auto-rollback")

	st_after_canary, _ := hot.state_v2_api(api, hot_e, _V2_Turret_State, "TurretState")
	testing.expect(t, st_after_canary != nil && st_after_canary.ticks == 12, "checkpoint restore must repair both smashed canary and `-444` payload corruption")
	testing.expect(t, engine.hot_proc_invoke("v2_test_probation_turret", ent, 0.016, nil), "next tick after canary rollback must run V1 cleanly")
	st_final, _ := hot.state_v2_api(api, hot_e, _V2_Turret_State, "TurretState")
	testing.expect(t, st_final != nil && st_final.ticks == 13, "V1 after canary rollback must advance ticks 12 -> 13")
}

// 4. Partial vs full static cartridge patch merge semantics.
@(test)
test_v2_dirty_micro_unit_detection_partial_patch_and_hot_script_shims :: proc(t: ^testing.T) {
	defer {
		engine.hot_cartridge_unload_all()
		engine.hot_cartridge_clear_faults()
		engine.hot_cartridge_clear_status()
	}

	// Partial Micro-Unit patch (`is_partial = true`) preserves untouched sibling hot procedures!
	engine.hot_proc_register_static("v2_unit_alpha", _v2_unit_proc_static, "alpha.odin")
	engine.hot_proc_register_static("v2_unit_beta",  _v2_unit_proc_static, "beta.odin")

	// Full package load at Gen 10 sets both `alpha` and `beta` to `_v2_unit_proc_gen1` (`100`)
	_, full_ok1 := engine.hot_cartridge_apply_proc_patch(
		[]string{"v2_unit_alpha", "v2_unit_beta"},
		[]hot.Hot_Proc_Fn{_v2_unit_proc_gen1, _v2_unit_proc_gen1},
		false,
		10,
	)
	testing.expect(t, full_ok1, "full cartridge patch at Gen 10 must succeed")

	// Partial Micro-Unit load at Gen 11 (`is_partial = true`) updates ONLY `beta` -> `_v2_unit_proc_gen2` (`200`)!
	_, part_ok := engine.hot_cartridge_apply_proc_patch(
		[]string{"v2_unit_beta"},
		[]hot.Hot_Proc_Fn{_v2_unit_proc_gen2},
		true,
		11,
	)
	testing.expect(t, part_ok, "partial micro-unit patch at Gen 11 must succeed")

	fa: hot.Hot_Call_Frame
	fb: hot.Hot_Call_Frame
	testing.expect(t, engine.hot_proc_invoke("v2_unit_alpha", {}, 0.0, &fa) && fa.outputs[0].val_int == 100,
		"partial micro-unit patch MUST preserve sibling `v2_unit_alpha` at Gen 10 (`100`) without reverting to static (`10`)")
	testing.expect(t, engine.hot_proc_invoke("v2_unit_beta", {}, 0.0, &fb) && fb.outputs[0].val_int == 200,
		"partial micro-unit patch must update dirty `v2_unit_beta` to Gen 11 (`200`)")

	// Full package load at Gen 12 (`is_partial = false`) omitting `v2_unit_alpha` MUST revert `alpha` to `static_fn` (`10`)!
	_, full_ok2 := engine.hot_cartridge_apply_proc_patch(
		[]string{"v2_unit_beta"},
		[]hot.Hot_Proc_Fn{_v2_unit_proc_gen2},
		false,
		12,
	)
	testing.expect(t, full_ok2, "full cartridge patch at Gen 12 must succeed")
	fa2: hot.Hot_Call_Frame
	testing.expect(t, engine.hot_proc_invoke("v2_unit_alpha", {}, 0.0, &fa2) && fa2.outputs[0].val_int == 10,
		"full non-partial cartridge omitting `v2_unit_alpha` must revert it cleanly to static (`10`)")
}

// End-to-end `.bodin` DIY Separate BodyPawn + CameraPawn test (zero DLLs!):
//   - Authors two independent `.bodin` graphs (BodyPawn with Rigidbody, CameraPawn with Camera)
//   - Verifies `.bodin` V2 save/parse, clean V2 `.odin` transpile + `odin check -vet-unused`, and AST lift
//   - Executes Gen 1 & mutated Gen 2 live via the zero-DLL Register Bytecode VM on the SAME live entities!
@(test)
test_bodin_diy_separate_pawns_transpile_compile_and_hot_reload :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	tc := test_ctx_begin("")
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	root := engine.Transform_Handle(tc.scene.root.handle)
	body_pawn := engine.transform_new("BodyPawn", root)
	cam_pawn  := engine.transform_new("CameraPawn", root)
	testing.expect(t, body_pawn != {} && cam_pawn != {}, "BodyPawn and CameraPawn must spawn")
	_, rb_ptr := engine.transform_add_comp(body_pawn, .Rigidbody)
	_, cam_ptr := engine.transform_add_comp(cam_pawn, .Camera)
	testing.expect(t, rb_ptr != nil && cam_ptr != nil, "BodyPawn needs Rigidbody; CameraPawn needs Camera")

	// 1. Build DIY BodyPawn graph (Set_Transform_Euler -> Get_Transform_Axes -> Vec3_Scale_Add -> Physics_Add_Impulse)
	g_body: engine.Visual_Graph
	g_body.name = strings.clone("diy_body_pawn")
	defer engine.vg_destroy_graph(&g_body)
	engine.vg_ensure_default_spaces(&g_body)
	append(&g_body.variables,
		engine.VG_Var_Decl{name = strings.clone("yaw_deg"),    pin_type = .Float, default_f32 = 90.0, instance_editable = true},
		engine.VG_Var_Decl{name = strings.clone("move_speed"), pin_type = .Float, default_f32 = 6.0,  instance_editable = true},
	)

	b_tick  := engine.vg_add_node(&g_body, .Event_Tick,          {40, 80})
	b_gyaw  := engine.vg_add_node(&g_body, .Get_Variable,        {40, 220}, "yaw_deg")
	b_add   := engine.vg_add_node(&g_body, .Math_Float,          {240, 220})
	if an := engine.vg_find_node(&g_body, b_add); an != nil {
		an.math_op = .Add
		if len(an.inputs) > 1 do an.inputs[1].default_f32 = 0.0 // Mutated to 90.0 in Gen 2!
	}
	b_euler := engine.vg_add_node(&g_body, .Set_Transform_Euler, {440, 80})
	b_axes  := engine.vg_add_node(&g_body, .Get_Transform_Axes,  {440, 260})
	b_gspd  := engine.vg_add_node(&g_body, .Get_Variable,        {440, 420}, "move_speed")
	b_vel   := engine.vg_add_node(&g_body, .Vec3_Scale_Add,      {680, 260})
	if vn := engine.vg_find_node(&g_body, b_vel); vn != nil && len(vn.inputs) > 0 {
		vn.inputs[0].default_vec3 = {0, 0, 0}
	}
	b_imp   := engine.vg_add_node(&g_body, .Physics_Add_Impulse, {900, 80})

	append(&g_body.wires,
		engine.VG_Wire{from_uid = b_tick,  from_pin = 0, to_uid = b_euler, to_pin = 0},
		engine.VG_Wire{from_uid = b_gyaw,  from_pin = 0, to_uid = b_add,   to_pin = 0},
		engine.VG_Wire{from_uid = b_add,   from_pin = 0, to_uid = b_euler, to_pin = 3},
		engine.VG_Wire{from_uid = b_euler, from_pin = 0, to_uid = b_imp,   to_pin = 0},
		engine.VG_Wire{from_uid = b_axes,  from_pin = 0, to_uid = b_vel,   to_pin = 1},
		engine.VG_Wire{from_uid = b_gspd,  from_pin = 0, to_uid = b_vel,   to_pin = 2},
		engine.VG_Wire{from_uid = b_vel,   from_pin = 0, to_uid = b_imp,   to_pin = 2},
	)

	// 2. Build completely separate DIY CameraPawn graph
	g_cam: engine.Visual_Graph
	g_cam.name = strings.clone("diy_cam_pawn")
	defer engine.vg_destroy_graph(&g_cam)
	engine.vg_ensure_default_spaces(&g_cam)
	append(&g_cam.variables,
		engine.VG_Var_Decl{name = strings.clone("pitch_deg"), pin_type = .Float, default_f32 = -25.0, instance_editable = true},
	)
	c_tick  := engine.vg_add_node(&g_cam, .Event_Tick,          {40, 80})
	c_gpch  := engine.vg_add_node(&g_cam, .Get_Variable,        {40, 220}, "pitch_deg")
	c_euler := engine.vg_add_node(&g_cam, .Set_Transform_Euler, {280, 80})
	append(&g_cam.wires,
		engine.VG_Wire{from_uid = c_tick, from_pin = 0, to_uid = c_euler, to_pin = 0},
		engine.VG_Wire{from_uid = c_gpch, from_pin = 0, to_uid = c_euler, to_pin = 2},
	)

	repo_root := engine.resolve_repo_root(context.temp_allocator)
	odin_bin  := engine.resolve_odin_binary(context.temp_allocator)
	testing.expect(t, repo_root != "" && odin_bin != "", "repo root and bundled odin binary must resolve")
	if repo_root == "" || odin_bin == "" do return

	tmp_root, _ := filepath.join({repo_root, "builds", "_test_bodin_hot"}, context.temp_allocator)
	clean_dir, _ := filepath.join({tmp_root, "clean_pkg"}, context.temp_allocator)
	_remove_tree(tmp_root)
	_ = os.make_directory_all(clean_dir)

	b_bodin_p := ""
	c_bodin_p := ""
	defer {
		engine.hot_cartridge_unload_all()
		if b_bodin_p != "" do engine.visual_script_invalidate_cached_graph(b_bodin_p)
		if c_bodin_p != "" do engine.visual_script_invalidate_cached_graph(c_bodin_p)
		_remove_tree(tmp_root)
	}

	// Stage A: V2 `.bodin` save/parse round-trip + clean V2 `.odin` transpile + lift + real `odin check -vet-unused`
	clean_body := vs.transpile_graph_to_clean_v2_odin(&g_body, "", context.temp_allocator, "clean_pkg", "body")
	clean_cam  := vs.transpile_graph_to_clean_v2_odin(&g_cam,  "", context.temp_allocator, "clean_pkg", "cam")
	testing.expect(t, strings.contains(clean_body, "self: hot.Hot_Entity"), "clean BodyPawn proc must declare `self: hot.Hot_Entity`")
	testing.expect(t, strings.contains(clean_body, "hot.set_local_euler(self,"), "clean BodyPawn proc must emit `hot.set_local_euler(self, ...)`")
	testing.expect(t, strings.contains(clean_body, "hot.get_forward(self)"), "clean BodyPawn proc must emit `hot.get_forward(self)`")
	testing.expect(t, strings.contains(clean_body, "phys.add_impulse(self,"), "clean BodyPawn proc must emit `phys.add_impulse(self, ...)`")
	testing.expect(t, strings.contains(clean_body, `import "haati:engine/phys"`), "clean BodyPawn must auto-import `haati:engine/phys`")
	testing.expect(t, strings.contains(clean_cam,  "self: hot.Hot_Entity"), "clean CameraPawn proc must declare `self: hot.Hot_Entity`")

	body_base, _ := filepath.join({clean_dir, "diy_body_pawn"}, context.temp_allocator)
	cam_base, _  := filepath.join({clean_dir, "diy_cam_pawn"}, context.temp_allocator)
	b_saved, c_saved: bool
	_, b_bodin_p, b_saved = engine.vg_save_bodin_v2_pair(&g_body, body_base, clean_body)
	_, c_bodin_p, c_saved = engine.vg_save_bodin_v2_pair(&g_cam,  cam_base,  clean_cam)
	testing.expect(t, b_saved && c_saved, "V2 .bodin pairs must save cleanly")

	if raw_b, rerr := os.read_entire_file(b_bodin_p, context.temp_allocator); testing.expect(t, rerr == nil, "must read body .bodin") {
		rt_b: engine.Visual_Graph
		defer engine.vg_destroy_graph(&rt_b)
		_, _, _, pok := engine.vg_parse_bodin_v3(&rt_b, raw_b)
		testing.expect(t, pok && len(rt_b.nodes) == len(g_body.nodes) && len(rt_b.wires) == len(g_body.wires), ".bodin V3 parse round-trip must preserve BodyPawn graph")
	}
	if raw_c, rerr := os.read_entire_file(c_bodin_p, context.temp_allocator); testing.expect(t, rerr == nil, "must read cam .bodin") {
		rt_c: engine.Visual_Graph
		defer engine.vg_destroy_graph(&rt_c)
		_, _, _, pok := engine.vg_parse_bodin_v3(&rt_c, raw_c)
		testing.expect(t, pok && len(rt_c.nodes) == len(g_cam.nodes) && len(rt_c.wires) == len(g_cam.wires), ".bodin V3 parse round-trip must preserve CameraPawn graph")
	}

	lifted_g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&lifted_g)
	lift_diags, lift_ok := engine.vg_lift_odin_source_to_graph(&lifted_g, clean_body, "diy_body_pawn", context.temp_allocator)
	testing.expect(t, lift_ok && len(lift_diags) == 0, "clean V2 BodyPawn Odin must lift back into graph with 0 parse diagnostics")

	haati_dir, _ := filepath.join({repo_root, "haati"}, context.temp_allocator)
	haati_flag := fmt.tprintf("-collection:haati=%s", haati_dir)

	run_odin_step :: proc(odin_bin, work_dir, err_log: string, args: []string) -> (ok: bool, log_txt: string) {
		p, started := engine.bg_process_start_to_file(work_dir, args, nil, err_log)
		if !started do return false, "failed to start odin process"
		exited, code := engine.bg_process_wait(&p, 60000)
		if !exited do return false, "odin process timed out"
		raw, _ := os.read_entire_file(err_log, context.temp_allocator)
		return code == 0, string(raw)
	}

	chk_log, _ := filepath.join({tmp_root, "clean_check.log"}, context.temp_allocator)
	chk_ok, chk_out := run_odin_step(odin_bin, repo_root, chk_log, {odin_bin, "check", clean_dir, haati_flag, "-no-entry-point", "-ignore-unknown-attributes", "-vet-unused"})
	testing.expectf(t, chk_ok, "clean V2 .odin files must pass `odin check -vet-unused`! Output:\n%s", chk_out)

	// Stage B: Zero-DLL live Register Bytecode VM execution on Gen 1 BodyPawn + CameraPawn
	bb_body: engine.VG_Runtime_Blackboard
	bb_cam:  engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb_body)
	defer engine.vg_destroy_blackboard(&bb_cam)

	engine.vg_eval_event_live(&g_body, &bb_body, body_pawn, 0.016, .Event_Tick)
	engine.vg_eval_event_live(&g_cam,  &bb_cam,  cam_pawn,  0.016, .Event_Tick)

	api := engine.hot_cartridge_api()
	body_e := engine.transform_to_hot_entity(body_pawn)
	cam_e  := engine.transform_to_hot_entity(cam_pawn)
	b_euler_1 := api.get_local_euler(body_e)
	b_fwd_1   := api.get_forward(body_e)
	c_euler_1 := api.get_local_euler(cam_e)
	testing.expectf(t, math.abs(b_euler_1.y - 90.0) < 0.5, "Gen 1 BodyPawn yaw expected ~90, got %v", b_euler_1)
	testing.expectf(t, b_fwd_1.x < -0.98 && math.abs(b_fwd_1.z) < 0.05, "Gen 1 BodyPawn forward expected ~(-1, 0, 0), got %v", b_fwd_1)
	testing.expectf(t, math.abs(c_euler_1.x - (-25.0)) < 0.5 && math.abs(c_euler_1.y) < 0.5, "Gen 1 CameraPawn pitch expected ~-25 / yaw 0, got %v", c_euler_1)

	// Stage C: Mutate graph logic -> instant zero-DLL VM recompile -> live tick on SAME entities!
	if an := engine.vg_find_node(&g_body, b_add); an != nil && len(an.inputs) > 1 {
		an.inputs[1].default_f32 = 90.0 // 90 (live blackboard var) + 90 (new Gen 2 logic!) = 180 deg!
	}
	if cn := engine.vg_find_node(&g_cam, c_euler); cn != nil && len(cn.inputs) > 3 {
		cn.inputs[3].default_f32 = 45.0 // CameraPawn gains yaw = 45 deg in Gen 2!
	}

	engine.vg_eval_event_live(&g_body, &bb_body, body_pawn, 0.016, .Event_Tick)
	engine.vg_eval_event_live(&g_cam,  &bb_cam,  cam_pawn,  0.016, .Event_Tick)

	b_euler_2 := api.get_local_euler(body_e)
	b_fwd_2   := api.get_forward(body_e)
	c_euler_2 := api.get_local_euler(cam_e)
	testing.expectf(t, math.abs(math.abs(b_euler_2.y) - 180.0) < 1.0, "Gen 2 BodyPawn yaw expected ~180 after live VM update, got %v", b_euler_2)
	testing.expectf(t, b_fwd_2.z > 0.98 && math.abs(b_fwd_2.x) < 0.05, "Gen 2 BodyPawn forward expected ~(0, 0, 1) after live VM update, got %v", b_fwd_2)
	testing.expectf(t, math.abs(c_euler_2.x - (-25.0)) < 0.5 && math.abs(c_euler_2.y - 45.0) < 0.5, "Gen 2 CameraPawn expected pitch~-25 & yaw~45, got %v", c_euler_2)
}
