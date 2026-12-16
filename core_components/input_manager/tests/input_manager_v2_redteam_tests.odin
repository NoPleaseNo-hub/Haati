package input_manager_tests

// =============================================================================
// INPUT MANAGER V2 RED-TEAM SUITE
// =============================================================================
// Adversarial tests for Haati Input Manager V2:
//   1. Zero-JSON pure `.odin` round-trip (`Action :: enum u8` + `DEFAULT_BINDINGS`)
//      verified with REAL bundled `odin.exe check -vet-unused` + consumer script!
//   2. Zero-JSON `HTINP001` binary player override codec + FNV-1a64 corruption traps.
//   3. Pinned `u8` ID stability across Delete (no shifting, slot reuse) & Rename
//      (ID preserved, live `Hot_Input_Handle` unbroken, delete clears bucket).
//   4. Unified 16-byte `Hot_Input_Slot` table shared across native Odin listeners
//      (`input_manager.claim_action_id`) and hot scripts (`hot.bind_input` u8/enum):
//      0..63 priority arbitration, consumption, passthrough, anti-stuck-key stolen-release.
//   5. Hardware chords (`Ctrl+E`), multi-slot release non-false-positive, real SDL3
//      Gamepad buttons, analog trigger hysteresis (`0.35` on / `0.20` off), Left/Right
//      analog stick vector blending, and `tzcnt` `O(active)` dispatcher.
//   6. Odin-tokenizer-accurate project reference scanner & rewriter (`.odin` + `.bodin` V3)
//      preserving comments, unrelated strings, `target_proc`, and `edge = .X` verbatim.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import sdl "vendor:sdl3"

import "haati:engine"
import common "haati:tests/common"
import hot "haati:engine/hot_api"
import input "haati:engine/input"
import input_mgr "haati:packages/input_manager"

@(private = "file")
_Inv2_Guard :: struct {
	tmp_dir: string,
}

@(private = "file")
_inv2_begin :: proc(tag: string) -> _Inv2_Guard {
	eng_r := engine.engine_root(context.temp_allocator)
	tmp_dir, _ := filepath.join({eng_r, "builds", fmt.tprintf("_redteam_inv2_%s", tag)}, context.allocator)
	_ = os.remove_all(tmp_dir)
	_ = os.make_directory_all(tmp_dir)
	src_path, _ := filepath.join({tmp_dir, "input_actions", "input_actions.odin"}, context.temp_allocator)
	engine.hot_input_reset_all()
	engine.input_actions_set_storage_override(src_path)
	engine.input_actions_reload_for_active_project()
	engine.input_actions_ensure_synced_to_hot_table()
	return _Inv2_Guard{tmp_dir = tmp_dir}
}

@(private = "file")
_inv2_end :: proc(g: ^_Inv2_Guard) {
	engine.hot_input_reset_all()
	engine.input_actions_set_storage_override("")
	engine.input_actions_reload_for_active_project()
	if g.tmp_dir != "" {
		_ = os.remove_all(g.tmp_dir)
		delete(g.tmp_dir)
		g.tmp_dir = ""
	}
}

// -----------------------------------------------------------------------------
// 1. PURE-ODIN SERIALIZE/PARSE ROUND-TRIP + REAL BUNDLED `odin check -vet-unused`
// -----------------------------------------------------------------------------

@(test)
test_input_v2_pure_odin_roundtrip_and_real_odin_check :: proc(t: ^testing.T) {
	g := _inv2_begin("odin_rt")
	defer _inv2_end(&g)

	// Build a rich non-contiguous set of pinned actions covering EVERY Input_Source_Kind + mods!
	defs: [engine.HOT_INPUT_MAX_ACTIONS]engine.Input_Action_Def
	defs[5] = {
		id       = 5,
		occupied = true,
		name     = "Jump",
		chords   = {
			engine.input_chord_make_key(.SPACE),
			engine.input_chord_make_mouse(.X1, {.Alt}),
			engine.input_chord_make_gamepad_btn(.SOUTH),
		},
	}
	defs[42] = {
		id       = 42,
		occupied = true,
		name     = "QuickSave",
		chords   = {
			engine.input_chord_make_key(.S, {.Ctrl, .Shift}),
			engine.input_chord_make_mouse(.Wheel_Up),
			engine.input_chord_make_gamepad_axis(.RIGHT_TRIGGER, true),
		},
	}
	defs[253] = {
		id       = 253,
		occupied = true,
		name     = "LastDiscreteSlot",
		chords   = {
			engine.input_chord_make_key(.F12),
			{},
			engine.input_chord_make_gamepad_axis(.LEFTY, false),
		},
	}

	odin_src := engine.input_actions_serialize_odin(defs[:], context.temp_allocator)
	testing.expect(t, strings.contains(odin_src, "package input_actions"), "serialized output must declare package input_actions")
	testing.expect(t, strings.contains(odin_src, "Action :: enum u8"), "serialized output must declare pinned Action :: enum u8")
	testing.expect(t, strings.contains(odin_src, "Jump = 5,"), "Jump must stay pinned at ID 5")
	testing.expect(t, strings.contains(odin_src, "QuickSave = 42,"), "QuickSave must stay pinned at ID 42")
	testing.expect(t, strings.contains(odin_src, "LastDiscreteSlot = 253,"), "Max discrete slot 253 must serialize")
	testing.expect(t, !strings.contains(odin_src, "\"actions\": ["), "pure Odin output must contain ZERO JSON")

	// Lossless AST parse round-trip
	parsed: [engine.HOT_INPUT_MAX_ACTIONS]engine.Input_Action_Def
	defer {
		for &d in parsed {
			if d.name != "" do delete(d.name, runtime.default_allocator())
		}
	}
	cnt, ok_p := engine.input_actions_parse_odin(odin_src, &parsed)
	testing.expect(t, ok_p && cnt == 3, fmt.tprintf("expected 3 parsed actions, got ok=%v cnt=%d", ok_p, cnt))

	for aid in ([?]int{5, 42, 253}) {
		testing.expect(t, parsed[aid].occupied, fmt.tprintf("slot %d must be occupied", aid))
		testing.expect_value(t, parsed[aid].id, defs[aid].id)
		testing.expect_value(t, parsed[aid].name, defs[aid].name)
		for s in 0 ..< engine.INPUT_CHORD_SLOTS {
			testing.expect_value(t, parsed[aid].chords[s], defs[aid].chords[s])
		}
	}

	// Real bundled `odin.exe check -vet-unused` on generated `input_actions.odin` + consumer script!
	act_dir, _ := filepath.join({g.tmp_dir, "input_actions"}, context.temp_allocator)
	game_dir, _ := filepath.join({g.tmp_dir, "game"}, context.temp_allocator)
	_ = os.make_directory_all(act_dir)
	_ = os.make_directory_all(game_dir)

	act_file, _ := filepath.join({act_dir, "input_actions.odin"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(act_file, transmute([]u8)odin_src) == nil, "write input_actions.odin")

	consumer_src := strings.concatenate({
		"package game\n",
		"import hot \"haati:engine/hot_api\"\n",
		"import act \"project:input_actions\"\n\n",
		"Player_Mode :: enum u8 { Grounded = 0, Air = 1 }\n",
		"Player_Modes :: bit_set[Player_Mode; u32]\n\n",
		"bind_test :: proc(self: hot.Hot_Entity) -> hot.Hot_Input_Handle {\n",
		"\t_ = act.DEFAULT_BINDINGS[0]\n",
		"\treturn hot.bind_input(self, act.Action.Jump, \"on_jump\", mask = Player_Modes{.Grounded}, priority = 5)\n",
		"}\n",
	}, context.temp_allocator)
	consumer_file, _ := filepath.join({game_dir, "consumer.odin"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(consumer_file, transmute([]u8)consumer_src) == nil, "write consumer.odin")

	ok_chk, code, log_txt := common.run_odin_check_pkg_dir(game_dir, g.tmp_dir)
	testing.expect(t, ok_chk, fmt.tprintf("generated input_actions.odin + consumer failed real odin check (code=%d):\n%s", code, log_txt))
}

// -----------------------------------------------------------------------------
// 2. ZERO-JSON BINARY OVERRIDE CODEC (`HTINP001`) + FNV-1a64 CORRUPTION GUARDS
// -----------------------------------------------------------------------------

@(test)
test_input_v2_binary_override_codec_and_corruption :: proc(t: ^testing.T) {
	defs: [engine.HOT_INPUT_MAX_ACTIONS]engine.Input_Action_Def
	defs[5] = {
		id       = 5,
		occupied = true,
		name     = "Jump",
		chords   = {
			engine.input_chord_make_key(.SPACE),
			engine.input_chord_make_key(.W, {.Shift}),
			engine.input_chord_make_gamepad_btn(.SOUTH),
		},
	}
	defs[19] = {
		id       = 19,
		occupied = true,
		name     = "Fire",
		chords   = {
			engine.input_chord_make_mouse(.Left),
			engine.input_chord_make_key(.F, {.Ctrl}),
			engine.input_chord_make_gamepad_axis(.RIGHT_TRIGGER, true),
		},
	}

	blob := engine.input_actions_encode_binary(defs[:], context.temp_allocator)
	testing.expect(t, len(blob) == 16 + 2 * 13 + 8, fmt.tprintf("expected exact 50-byte HTINP001 blob, got %d", len(blob)))
	testing.expect_value(t, string(blob[:8]), engine.INPUT_BIN_MAGIC)

	// Target defs with different chords â€” binary override overlays cleanly onto occupied IDs
	target: [engine.HOT_INPUT_MAX_ACTIONS]engine.Input_Action_Def
	target[5]  = {id = 5, occupied = true, name = "Jump"}
	target[19] = {id = 19, occupied = true, name = "Fire"}
	applied, ok_dec := engine.input_actions_decode_binary(blob, &target)
	testing.expect(t, ok_dec && applied == 2, fmt.tprintf("expected 2 decoded overrides, got ok=%v applied=%d", ok_dec, applied))
	testing.expect_value(t, target[5].chords, defs[5].chords)
	testing.expect_value(t, target[19].chords, defs[19].chords)

	// Adversarial corruption 1: wrong magic
	bad_magic := make([]u8, len(blob), context.temp_allocator)
	copy(bad_magic, blob)
	bad_magic[0] = 'X'
	_, ok_m := engine.input_actions_decode_binary(bad_magic, &target)
	testing.expect(t, !ok_m, "corrupt magic must be rejected")

	// Adversarial corruption 2: single bit flip in payload (FNV-1a64 must catch!)
	bad_crc := make([]u8, len(blob), context.temp_allocator)
	copy(bad_crc, blob)
	bad_crc[20] ~= 0x01
	_, ok_c := engine.input_actions_decode_binary(bad_crc, &target)
	testing.expect(t, !ok_c, "1-bit payload flip must fail FNV-1a64 verification")

	// Adversarial corruption 3: truncated blob
	_, ok_tr := engine.input_actions_decode_binary(blob[:len(blob) - 3], &target)
	testing.expect(t, !ok_tr, "truncated blob must be rejected")

	// Adversarial corruption 4: empty buffer
	_, ok_em := engine.input_actions_decode_binary(nil, &target)
	testing.expect(t, !ok_em, "nil blob must be rejected")
}

// -----------------------------------------------------------------------------
// 3. PINNED `u8` ID STABILITY ACROSS DELETE, SLOT REUSE, AND RENAME
// -----------------------------------------------------------------------------

@(private = "file") _inv2_rename_hits: int

@(private = "file")
_inv2_cb_rename_probe :: proc "c" (_api: ^hot.Engine_Hot_API, _self: hot.Hot_Entity, _dt: f32, _frame: ^hot.Hot_Call_Frame) {
	_inv2_rename_hits += 1
}

@(test)
test_input_v2_pinned_u8_id_stability_delete_and_rename :: proc(t: ^testing.T) {
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer common.teardown(tc)
	defer engine.visual_script_reset_runtime_state()

	g := _inv2_begin("pin_id")
	defer _inv2_end(&g)
	_inv2_rename_hits = 0

	// Defaults occupy #1..#11 (Jump=5, Duck=6, Walk_Action=11)
	id_jump, ok_j := engine.input_action_find_by_name("Jump")
	id_duck, ok_d := engine.input_action_find_by_name("Duck")
	testing.expect(t, ok_j && id_jump == 5, "default Jump must be pinned at #5")
	testing.expect(t, ok_d && id_duck == 6, "default Duck must be pinned at #6")

	id_parry, created_p := engine.input_action_register_or_find("Parry", engine.input_chord_make_key(.Q), persist = true)
	id_grapple, created_g := engine.input_action_register_or_find("Grapple", engine.input_chord_make_key(.G), persist = true)
	testing.expect(t, created_p && id_parry == 12, fmt.tprintf("Parry must allocate #12, got %d", id_parry))
	testing.expect(t, created_g && id_grapple == 13, fmt.tprintf("Grapple must allocate #13, got %d", id_grapple))

	// Delete #6 (Duck) â€” #7..#13 MUST NOT SHIFT!
	testing.expect(t, engine.input_action_delete(id_duck, persist = true), "delete Duck #6 must succeed")
	_, still_duck := engine.input_action_find_by_name("Duck")
	testing.expect(t, !still_duck, "deleted Duck must not be found")

	p_after, ok_pa := engine.input_action_find_by_name("Parry")
	g_after, ok_ga := engine.input_action_find_by_name("Grapple")
	testing.expect(t, ok_pa && p_after == 12, "Parry MUST stay pinned at #12 after deleting #6")
	testing.expect(t, ok_ga && g_after == 13, "Grapple MUST stay pinned at #13 after deleting #6")

	// Next new action MUST reuse freed slot #6 (no ID leakage!)
	id_interact, created_i := engine.input_action_register_or_find("Interact", engine.input_chord_make_key(.E), persist = true)
	testing.expect(t, created_i && id_interact == 6, fmt.tprintf("new action should reuse freed slot #6, got %d", id_interact))

	// Bind live script handle to #5 (Jump), then rename #5 -> Vault: handle MUST keep firing!
	engine.hot_proc_register_static("inv2_cb_rename_probe", _inv2_cb_rename_probe, "inv2_test.odin")
	ent := engine.transform_new("PinRenameEnt", {})
	defer engine.transform_destroy(ent)
	h := engine.hot_input_bind_id(ent, u8(id_jump), "inv2_cb_rename_probe", .Pressed, 5, 0, false)
	testing.expect(t, h != 0, "bind_id on #5 must succeed")

	old_nm, ok_ren := engine.input_action_rename(id_jump, "Vault", persist = true)
	testing.expect(t, ok_ren && old_nm == "Jump", "rename #5 Jump -> Vault must succeed")
	_, found_old := engine.input_action_find_by_name("Jump")
	id_vault, found_new := engine.input_action_find_by_name("Vault")
	testing.expect(t, !found_old, "old name Jump must not resolve")
	testing.expect(t, found_new && id_vault == 5, "renamed Vault must stay pinned at #5")

	// Dispatch by pinned ID #5 â€” live handle MUST fire!
	_ = engine.hot_input_dispatch_action_id(5, true, false, true)
	testing.expect_value(t, _inv2_rename_hits, 1)

	// Deleting #5 must clear bucket #5 so stale callbacks NEVER fire!
	testing.expect(t, engine.input_action_delete(id_vault, persist = true), "delete #5 Vault must succeed")
	_ = engine.hot_input_dispatch_action_id(5, true, false, true)
	testing.expect_value(t, _inv2_rename_hits, 1)
}

// -----------------------------------------------------------------------------
// 4. UNIFIED NATIVE + SCRIPT PRIORITY LADDER, CONSUMPTION & STOLEN-RELEASE
// -----------------------------------------------------------------------------

@(private = "file") _inv2_order_log: [16]u8
@(private = "file") _inv2_order_len: int
@(private = "file") _inv2_native_consume: bool
@(private = "file") _inv2_native_last_pressed: bool
@(private = "file") _inv2_native_calls: int
@(private = "file") _inv2_script_calls: int

@(private = "file")
_inv2_push_tag :: proc "contextless" (tag: u8) {
	if _inv2_order_len < len(_inv2_order_log) {
		_inv2_order_log[_inv2_order_len] = tag
		_inv2_order_len += 1
	}
}

@(private = "file")
_inv2_native_cb :: proc(action_id: u8, pressed: bool, owner: rawptr) -> bool {
	_ = action_id; _ = owner
	_inv2_native_calls += 1
	_inv2_native_last_pressed = pressed
	_inv2_push_tag(pressed ? 'N' : 'n')
	return _inv2_native_consume
}

@(private = "file")
_inv2_script_cb :: proc "c" (_api: ^hot.Engine_Hot_API, _self: hot.Hot_Entity, _dt: f32, frame: ^hot.Hot_Call_Frame) {
	_inv2_script_calls += 1
	is_press := frame != nil && frame.input_count > 2 && frame.inputs[2].val_bool
	_inv2_push_tag(is_press ? 'S' : 's')
}

@(private = "file")
_Inv2_Custom_Act :: enum u8 {
	Jump = 5,
	Dash = 10,
}

@(test)
test_input_v2_unified_native_and_script_priority_ladder :: proc(t: ^testing.T) {
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer common.teardown(tc)
	defer engine.visual_script_reset_runtime_state()

	g := _inv2_begin("unified_prio")
	defer _inv2_end(&g)

	_inv2_order_len = 0
	_inv2_native_calls = 0
	_inv2_script_calls = 0
	_inv2_native_consume = true

	engine.hot_proc_register_static("inv2_script_cb", _inv2_script_cb, "inv2_test.odin")
	ent := engine.transform_new("UnifiedEnt1", {})
	ent2 := engine.transform_new("UnifiedEnt2", {})
	defer engine.transform_destroy(ent)
	defer engine.transform_destroy(ent2)

	// Bind script via zero-string enum overload `hot.bind_input(self, _Inv2_Custom_Act.Jump, ...)`!
	api := engine.hot_cartridge_api()
	hot_ent := engine.transform_to_hot_entity(ent)
	h_script: hot.Hot_Input_Handle
	aid_resolved: u8
	{
		prev_ctx := context.user_ptr
		context.user_ptr = api
		defer context.user_ptr = prev_ctx
		aid_resolved = hot.action_id("Jump")
		h_script = hot.bind_input(hot_ent, _Inv2_Custom_Act.Jump, "inv2_script_cb", edge = .Both, priority = 10)
	}
	testing.expect_value(t, aid_resolved, u8(5))
	testing.expect(t, h_script != 0, "enum hot.bind_input must succeed")

	// Register higher-priority native menu (P40) returning consumed=true -> MUST block P10 script!
	menu_owner: int = 1
	input_mgr.claim_action_id(5, 40, _inv2_native_cb, &menu_owner, passthrough = true)
	defer input_mgr.release_all_for_owner(&menu_owner)

	info := engine.hot_input_bucket_inspect(5)
	testing.expect_value(t, info.active_slots, 2)
	testing.expect_value(t, info.top_priority, u8(40))
	testing.expect_value(t, info.top_target, "(native callback)")

	_ = engine.hot_input_dispatch_action_id(5, true, false, true)
	testing.expect_value(t, _inv2_native_calls, 1)
	testing.expect_value(t, _inv2_script_calls, 0)

	// Now native returns consumed=false -> BOTH fire in strict descending order: Native('N') then Script('S')!
	_inv2_order_len = 0
	_inv2_native_consume = false
	_ = engine.hot_input_dispatch_action_id(5, false, true, false) // release previous latch cleanly
	_inv2_order_len = 0
	_ = engine.hot_input_dispatch_action_id(5, true, false, true)
	testing.expect(t, _inv2_order_len == 2 && _inv2_order_log[0] == 'N' && _inv2_order_log[1] == 'S',
		fmt.tprintf("expected ['N', 'S'], got len=%d (%c,%c)", _inv2_order_len, _inv2_order_log[0], _inv2_order_log[1]))

	// Now a P50 exclusive script steals priority while P40 native is STILL holding Jump!
	// Anti-stuck-key stolen-release MUST cancel native (`pressed = false`) on flush!
	h_high := engine.hot_input_bind_id(ent2, 5, "inv2_script_cb", .Both, 50, 0, false)
	testing.expect(t, h_high != 0, "high-priority script bind must succeed")
	_inv2_native_last_pressed = true
	_ = engine.hot_input_flush_stolen_latches()
	testing.expect(t, !_inv2_native_last_pressed, "stolen-release latch MUST send pressed=false cancel to displaced native listener")
}

// -----------------------------------------------------------------------------
// 5. HARDWARE CHORDS, GAMEPAD BUTTONS, TRIGGER HYSTERESIS & ANALOG STICKS
// -----------------------------------------------------------------------------

@(private = "file") _inv2_tzcnt_hits: int

@(private = "file")
_inv2_cb_tzcnt :: proc(action_id: u8, pressed: bool, owner: rawptr) -> bool {
	_ = action_id; _ = owner
	if pressed do _inv2_tzcnt_hits += 1
	return true
}

@(private = "file")
_inv2_send_key :: proc(sc: sdl.Scancode, down: bool) {
	ev: sdl.Event
	ev.type = down ? .KEY_DOWN : .KEY_UP
	ev.key.scancode = sc
	ev.key.down = down
	ev.key.repeat = false
	input.apply_event(&ev)
}

@(private = "file")
_inv2_send_gp_btn :: proc(btn: sdl.GamepadButton, down: bool) {
	ev: sdl.Event
	ev.type = down ? .GAMEPAD_BUTTON_DOWN : .GAMEPAD_BUTTON_UP
	ev.gbutton.which = 0
	ev.gbutton.button = u8(btn)
	ev.gbutton.down = down
	input.apply_event(&ev)
}

@(private = "file")
_inv2_send_gp_axis :: proc(axis: sdl.GamepadAxis, norm: f32) {
	ev: sdl.Event
	ev.type = .GAMEPAD_AXIS_MOTION
	ev.gaxis.which = 0
	ev.gaxis.axis = u8(axis)
	ev.gaxis.value = i16(clamp(norm, -1.0, 1.0) * 32767.0)
	input.apply_event(&ev)
}

@(test)
test_input_v2_chords_gamepad_triggers_and_analog_vectors :: proc(t: ^testing.T) {
	g := _inv2_begin("hw_gp")
	defer _inv2_end(&g)
	_inv2_tzcnt_hits = 0

	// Ensure clean input focus & clean hardware teardown
	input.set_app_focused(true)
	input.set_game_scope(false)
	input.frame_reset()

	// Connect virtual gamepad slot 0 via real SDL3 GAMEPAD_ADDED event
	add_ev: sdl.Event
	add_ev.type = .GAMEPAD_ADDED
	add_ev.gdevice.which = 0
	input.apply_event(&add_ev)
	defer {
		_inv2_send_key(.LCTRL, false)
		_inv2_send_key(.E, false)
		_inv2_send_key(.SPACE, false)
		rem_ev: sdl.Event
		rem_ev.type = .GAMEPAD_REMOVED
		rem_ev.gdevice.which = 0
		input.apply_event(&rem_ev)
		input.frame_reset()
	}

	// A. Modifier chord (`Ctrl+E`) + anti-stuck release on modifier up
	chord_id, _ := engine.input_action_register_or_find(
		"InspectChord",
		engine.input_chord_make_key(.E, {.Ctrl}),
		persist = false,
	)
	_inv2_send_key(.E, true)
	p0, _, d0 := engine.input_action_poll_and_step(chord_id, false)
	testing.expect(t, !p0 && !d0, "E without Ctrl must NOT activate Ctrl+E chord")

	input.frame_reset()
	_inv2_send_key(.LCTRL, true)
	p1, _, d1 := engine.input_action_poll_and_step(chord_id, false)
	testing.expect(t, p1 && d1, "LCTRL + E held must activate Ctrl+E chord")

	// Release LCTRL while still holding E -> MUST fire clean released (anti-stuck!)
	input.frame_reset()
	_inv2_send_key(.LCTRL, false)
	p2, r2, d2 := engine.input_action_poll_and_step(chord_id, false)
	testing.expect(t, !p2 && r2 && !d2, "releasing modifier LCTRL must fire clean release")
	_inv2_send_key(.E, false)

	// B. Multi-slot release guard: holding Slot 0 (Space) while Slot 1 (F) is idle must NOT report released!
	multi_id, _ := engine.input_action_register_or_find(
		"MultiHold",
		engine.input_chord_make_key(.SPACE),
		engine.input_chord_make_key(.F),
		persist = false,
	)
	input.frame_reset()
	_inv2_send_key(.SPACE, true)
	_, _, md1 := engine.input_action_poll_and_step(multi_id, false)
	testing.expect(t, md1, "Space must hold MultiHold down")
	testing.expect(t, !engine.input_action_is_released(multi_id), "multi-slot action held on Slot 0 must NOT report released because Slot 1 is idle")
	_inv2_send_key(.SPACE, false)
	_, _, _ = engine.input_action_poll_and_step(multi_id, false)

	// C. Real SDL3 Gamepad button (`SOUTH` on Jump #5) + `tzcnt` dispatcher
	owner_tz: int = 9
	input_mgr.claim_action_id(5, 10, _inv2_cb_tzcnt, &owner_tz)
	defer input_mgr.release_all_for_owner(&owner_tz)

	input.frame_reset()
	_inv2_send_gp_btn(.SOUTH, true)
	input_mgr.input_manager_dispatch(1.0 / 60.0)
	testing.expect_value(t, _inv2_tzcnt_hits, 1)

	input.frame_reset()
	_inv2_send_gp_btn(.SOUTH, false)
	input_mgr.input_manager_dispatch(1.0 / 60.0)
	testing.expect_value(t, _inv2_tzcnt_hits, 1)

	// D. Analog Trigger (`RIGHT_TRIGGER`) hysteresis: hi=0.35, lo=0.20
	trig_id, _ := engine.input_action_register_or_find(
		"TriggerFire",
		{},
		{},
		engine.input_chord_make_gamepad_axis(.RIGHT_TRIGGER, true),
		persist = false,
	)
	_inv2_send_gp_axis(.RIGHT_TRIGGER, 0.30)
	tp0, tr0, td0 := engine.input_action_poll_and_step(trig_id, false, 0.35)
	testing.expect(t, !tp0 && !tr0 && !td0, "0.30 < 0.35 must stay off")

	_inv2_send_gp_axis(.RIGHT_TRIGGER, 0.40)
	tp1, tr1, td1 := engine.input_action_poll_and_step(trig_id, false, 0.35)
	testing.expect(t, tp1 && !tr1 && td1, "0.40 >= 0.35 must trigger press")

	_inv2_send_gp_axis(.RIGHT_TRIGGER, 0.25)
	tp2, tr2, td2 := engine.input_action_poll_and_step(trig_id, false, 0.35)
	testing.expect(t, !tp2 && !tr2 && td2, "0.25 inside hysteresis band [0.20..0.35] must STAY held with zero chatter")

	_inv2_send_gp_axis(.RIGHT_TRIGGER, 0.15)
	tp3, tr3, td3 := engine.input_action_poll_and_step(trig_id, false, 0.35)
	testing.expect(t, !tp3 && tr3 && !td3, "0.15 < 0.20 must fire clean trigger release")

	// E. Left Analog Stick -> Move (#254) with Y-invert (SDL Up=-Y -> Move +Y)
	_inv2_send_gp_axis(.LEFTX, 0.80)
	_inv2_send_gp_axis(.LEFTY, -0.80)
	mv := engine.input_action_movement_vector(0.15)
	testing.expect(t, mv.x > 0.5 && mv.y > 0.5, fmt.tprintf("Left stick up-right must yield +X,+Y, got %v", mv))

	// F. Right Analog Stick -> Look (#255) + invert_y toggle
	_inv2_send_gp_axis(.RIGHTX, 0.60)
	_inv2_send_gp_axis(.RIGHTY, -0.60)
	lk_norm := engine.input_action_look_vector(1.0 / 60.0, 1.0, 1.0, 1.0, 1.0, 0.15, false)
	lk_inv  := engine.input_action_look_vector(1.0 / 60.0, 1.0, 1.0, 1.0, 1.0, 0.15, true)
	testing.expect(t, lk_norm.x > 0.0 && lk_norm.y < 0.0, fmt.tprintf("Right stick look expected +X,-Y, got %v", lk_norm))
	testing.expect(t, math.abs(lk_inv.y + lk_norm.y) < 1e-4, "invert_y must negate look.y exactly")
}

// -----------------------------------------------------------------------------
// 6. TOKENIZER-ACCURATE REFERENCE SCANNER & REWRITER (`.odin` + `.bodin` V3)
// -----------------------------------------------------------------------------

@(test)
test_input_v2_tokenizer_safe_reference_scanner_and_rewriter :: proc(t: ^testing.T) {
	g := _inv2_begin("ref_rewrite")
	defer _inv2_end(&g)

	scripts_dir, _ := filepath.join({g.tmp_dir, "scripts"}, context.temp_allocator)
	_ = os.make_directory_all(scripts_dir)

	odin_path, _ := filepath.join({scripts_dir, "hero.odin"}, context.temp_allocator)
	orig_odin := strings.concatenate({
		"package hero\n",
		"// Comment must stay untouched: Action.Jump .Jump \"Jump\"\n",
		"/* Block comment Action.Jump \"Jump\" */\n",
		"Other_Enum :: enum { Jump }\n",
		"init :: proc(self: Hot_Entity) {\n",
		"\thot.bind_input(self, act.Action.Jump, \"on_jump\", edge = .Jump)\n",
		"\thot.bind_input(self, .Jump, \"on_jump\")\n",
		"\thot.bind_input(self, \"Jump\", \"on_jump\")\n",
		"\td := hot.Hot_Input_Desc{action = \"Jump\", target_proc = \"Jump\"}\n",
		"\thot.print(\"Jump\")\n",
		"\tmsg := \"Jump\"\n",
		"\t_ = Other_Enum.Jump\n",
		"\t_ = d; _ = msg\n",
		"}\n",
	}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(odin_path, transmute([]u8)orig_odin) == nil, "write hero.odin")

	// Also create a real `.bodin` V3 Blueprint referencing "Jump" in BOTH Bind_Input_Action and Make_Array(Hot_Input_Desc)!
	bp_graph: engine.Visual_Graph
	defer engine.vg_destroy_graph(&bp_graph)
	bp_graph.name = strings.clone("HeroBP")
	u_bind := engine.vg_add_node(&bp_graph, .Bind_Input_Action, {100, 100})
	if n_bind := engine.vg_find_node(&bp_graph, u_bind); n_bind != nil {
		if n_bind.action_name != "" do delete(n_bind.action_name)
		n_bind.action_name = strings.clone("Jump")
	}
	u_arr := engine.vg_add_node(&bp_graph, .Make_Array, {350, 100}, "hot.Hot_Input_Desc")
	if n_arr := engine.vg_find_node(&bp_graph, u_arr); n_arr != nil {
		engine.vg_configure_make_array(&bp_graph, n_arr, "hot.Hot_Input_Desc", 1)
		if len(n_arr.inputs) > 0 {
			if n_arr.inputs[0].default_str != "" do delete(n_arr.inputs[0].default_str)
			n_arr.inputs[0].default_str = engine.vg_format_input_desc_row(
				"Jump", "on_jump", .Pressed, 5, 0, false, context.allocator, mask_expr = "hot.mask_of(.Grounded)",
			)
		}
	}

	bodin_path, _ := filepath.join({scripts_dir, "hero.bodin"}, context.temp_allocator)
	bodin_bytes := engine.vg_serialize_bodin_v3(&bp_graph, allocator = context.temp_allocator)
	testing.expect(t, len(bodin_bytes) > 0, "serialize V3 .bodin fixture")
	testing.expect(t, os.write_entire_file(bodin_path, bodin_bytes) == nil, "write hero.bodin")

	// Scan references: expect 4 in hero.odin + 2 in hero.bodin = 6 exact hits (ZERO comment/print/Other_Enum/target_proc/edge false positives!)
	hits := engine.input_action_find_references("Jump", g.tmp_dir, context.temp_allocator)
	odin_hits, bodin_hits := 0, 0
	for h in hits {
		if h.is_bodin do bodin_hits += 1
		else          do odin_hits  += 1
	}
	testing.expect_value(t, odin_hits, 4)
	testing.expect_value(t, bodin_hits, 2)

	// Rewrite Jump -> Vault across project
	files_n, edits_n := engine.input_action_rewrite_references("Jump", "Vault", g.tmp_dir)
	testing.expect_value(t, files_n, 2)
	testing.expect_value(t, edits_n, 6)

	// Verify `.odin` rewrite accuracy & trap preservation
	new_odin_raw, err_r := os.read_entire_file(odin_path, context.temp_allocator)
	testing.expect(t, err_r == nil, "read rewritten hero.odin")
	new_odin := string(new_odin_raw)
	testing.expect(t, strings.contains(new_odin, "// Comment must stay untouched: Action.Jump .Jump \"Jump\""), "line comment MUST stay untouched")
	testing.expect(t, strings.contains(new_odin, "/* Block comment Action.Jump \"Jump\" */"), "block comment MUST stay untouched")
	testing.expect(t, strings.contains(new_odin, "hot.bind_input(self, act.Action.Vault, \"on_jump\", edge = .Jump)"), "Action.Jump rewritten while edge=.Jump preserved")
	testing.expect(t, strings.contains(new_odin, "hot.bind_input(self, .Vault, \"on_jump\")"), "implicit .Jump rewritten")
	testing.expect(t, strings.contains(new_odin, "hot.bind_input(self, \"Vault\", \"on_jump\")"), "input string arg rewritten")
	testing.expect(t, strings.contains(new_odin, "Hot_Input_Desc{action = \"Vault\", target_proc = \"Jump\"}"), "action field rewritten while target_proc preserved")
	testing.expect(t, strings.contains(new_odin, "hot.print(\"Jump\")"), "unrelated hot.print string MUST stay untouched")
	testing.expect(t, strings.contains(new_odin, "msg := \"Jump\""), "unrelated local string MUST stay untouched")
	testing.expect(t, strings.contains(new_odin, "_ = Other_Enum.Jump"), "unrelated enum selector MUST stay untouched")

	// Verify `.bodin` V3 rewrite accuracy & mask_expr preservation
	new_bp_raw, err_b := os.read_entire_file(bodin_path, context.temp_allocator)
	testing.expect(t, err_b == nil, "read rewritten hero.bodin")
	reloaded: engine.Visual_Graph
	defer engine.vg_destroy_graph(&reloaded)
	testing.expect(t, engine.vg_load_from_bytes(&reloaded, new_bp_raw), "reload rewritten .bodin V3")
	found_bind_vault, found_arr_vault := false, false
	for n in reloaded.nodes {
		if n.kind == .Bind_Input_Action && n.action_name == "Vault" {
			found_bind_vault = true
		}
		if n.kind == .Make_Array && len(n.inputs) > 0 {
			act_s, tp_s, _, pri_v, _, _ := engine.vg_parse_input_desc_row(n.inputs[0].default_str)
			mexpr := engine.vg_parse_input_desc_row_mask_expr(n.inputs[0].default_str)
			if act_s == "Vault" && tp_s == "on_jump" && pri_v == 5 && mexpr == "hot.mask_of(.Grounded)" {
				found_arr_vault = true
			}
		}
	}
	testing.expect(t, found_bind_vault, "Bind_Input_Action node must be rewritten to Vault")
	testing.expect(t, found_arr_vault, "Make_Array(Hot_Input_Desc) row must be rewritten to Vault while preserving mask_expr")
}
