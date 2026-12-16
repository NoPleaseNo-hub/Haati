package adversarial_tests

// =============================================================================
// Phase 6A Red-Team QA Torture Suite
// 16-Byte bit_field Hot-Input Engine & Reusable Make_Array Pipeline
// =============================================================================
// Ruthless, high-signal adversarial audit targeting EVERY Phase 6A surface:
//   1. Struct Packing, Bitfield Layout & Priority Clamping Invariants
//   2. Modular Skill / Channeling Override / Dedicated Move & Look / Passthrough
//   3. Anti-Stuck-Key / Stolen-Release Latch (Priority, Stun/Mask, Mute, Park-to-Nil)
//   4. Edge Semantics Torture (Same-Frame Press+Release, .Pressed Guard, .Held Cancel & Shadow)
//   5. Polymorphic Private Local Enums & Multi-Entity Mask Isolation via hot_cartridge_api()
//   6. ABA Recycled Handles, Post-Reset Epoch Guard & Null/Dead Entity Guards
//   7. Lazy Branch-Trimming Thrash, Dead-Entity Pruning & 253+ Action Cap Overflow
//   8. Re-entrancy Torture (Dispatch, Standalone Flush, Flush-in-Dispatch & Park-to-Nil Swap)
//   9. Make_Array("hot.Hot_Input_Desc") + Bind_Input_Batch Full Round-Trip + odin check + Tier-1 VM
//  10. Reusable Generic Make_Array (f32, [3]f32, string, POD struct) + Mutation + V1/V2 Transpile
//  11. .bodin V2/V3 Serialization + Graph Clipboard + Tier-1 VM Bytecode Cache Invalidation
//  12. .odin -> Graph Lifting of hot.bind_inputs / bind_input / bind_move / bind_look / swap_input / []f32
//
// Zero weakened assertions: genuine production bugs stay red with exact repros.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"

import vs "haati:editor/visual_script"
import engine "haati:engine"
import hot "haati:engine/hot_api"
import common "haati:tests/common"

// =============================================================================
// Zero-Allocation Fixed Event Recorder for Hot_Proc Input Callbacks
// =============================================================================

@(private = "file")
_P6A_Call_Rec :: struct {
	tag:     u16,
	entity:  hot.Hot_Entity,
	val_f32: f32,
	vec2:    [2]f32,
	pressed: bool,
}

@(private = "file")
_P6A_LOG_CAP :: 256

@(private = "file")
_p6a_log: [_P6A_LOG_CAP]_P6A_Call_Rec
@(private = "file")
_p6a_log_len: int

@(private = "file")
_p6a_log_reset :: proc() {
	_p6a_log_len = 0
}

@(private = "file")
_p6a_log_push :: proc "c" (tag: u16, self: hot.Hot_Entity, frame: ^hot.Hot_Call_Frame) {
	if _p6a_log_len >= _P6A_LOG_CAP do return
	vf: f32 = 0
	v2: [2]f32 = {}
	pr: bool = false
	if frame != nil {
		if frame.input_count > 0 do vf = frame.inputs[0].val_f32
		if frame.input_count > 1 do v2 = frame.inputs[1].val_vec2
		if frame.input_count > 2 do pr = frame.inputs[2].val_bool
	}
	_p6a_log[_p6a_log_len] = _P6A_Call_Rec{
		tag     = tag,
		entity  = self,
		val_f32 = vf,
		vec2    = v2,
		pressed = pr,
	}
	_p6a_log_len += 1
}

@(private = "file")
_p6a_count_tag :: proc(tag: u16) -> int {
	n := 0
	for i in 0 ..< _p6a_log_len {
		if _p6a_log[i].tag == tag do n += 1
	}
	return n
}

@(private = "file")
_p6a_count_tag_pressed :: proc(tag: u16, pressed: bool) -> int {
	n := 0
	for i in 0 ..< _p6a_log_len {
		if _p6a_log[i].tag == tag && _p6a_log[i].pressed == pressed do n += 1
	}
	return n
}

@(private = "file")
_p6a_last_tag :: proc(tag: u16) -> (rec: _P6A_Call_Rec, ok: bool) {
	for i := _p6a_log_len - 1; i >= 0; i -= 1 {
		if _p6a_log[i].tag == tag do return _p6a_log[i], true
	}
	return {}, false
}

// Callback tags
@(private = "file") _TAG_A :: u16(1)
@(private = "file") _TAG_B :: u16(2)
@(private = "file") _TAG_C :: u16(3)
@(private = "file") _TAG_D :: u16(4)
@(private = "file") _TAG_E :: u16(5)
@(private = "file") _TAG_F :: u16(6)
@(private = "file") _TAG_REENT_MUT  :: u16(20)
@(private = "file") _TAG_REENT_SIB  :: u16(21)
@(private = "file") _TAG_REENT_PARK :: u16(22)
@(private = "file") _TAG_REENT_FLSH :: u16(23)

@(private = "file")
_p6a_cb_a :: proc "c" (_api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, _dt: f32, frame: ^hot.Hot_Call_Frame) {
	_p6a_log_push(_TAG_A, self, frame)
}
@(private = "file")
_p6a_cb_b :: proc "c" (_api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, _dt: f32, frame: ^hot.Hot_Call_Frame) {
	_p6a_log_push(_TAG_B, self, frame)
}
@(private = "file")
_p6a_cb_c :: proc "c" (_api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, _dt: f32, frame: ^hot.Hot_Call_Frame) {
	_p6a_log_push(_TAG_C, self, frame)
}
@(private = "file")
_p6a_cb_d :: proc "c" (_api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, _dt: f32, frame: ^hot.Hot_Call_Frame) {
	_p6a_log_push(_TAG_D, self, frame)
}
@(private = "file")
_p6a_cb_e :: proc "c" (_api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, _dt: f32, frame: ^hot.Hot_Call_Frame) {
	_p6a_log_push(_TAG_E, self, frame)
}
@(private = "file")
_p6a_cb_f :: proc "c" (_api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, _dt: f32, frame: ^hot.Hot_Call_Frame) {
	_p6a_log_push(_TAG_F, self, frame)
}

// Re-entrancy torture shared state (reset per test, zero heap)
@(private = "file")
_P6A_Reent_State :: struct {
	ent:              engine.Transform_Handle,
	h_to_swap:        hot.Hot_Input_Handle,
	h_to_unbind:      hot.Hot_Input_Handle,
	h_to_mute:        hot.Hot_Input_Handle,
	extra_bind_count: int,
	fired_once:       bool,
}

@(private = "file")
_p6a_reent: _P6A_Reent_State

@(private = "file")
_p6a_cb_reent_mutator :: proc "c" (_api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, _dt: f32, frame: ^hot.Hot_Call_Frame) {
	context = runtime.default_context()
	_p6a_log_push(_TAG_REENT_MUT, self, frame)
	if _p6a_reent.fired_once do return
	_p6a_reent.fired_once = true

	if _p6a_reent.h_to_swap != 0 {
		_ = engine.hot_input_swap(_p6a_reent.h_to_swap, "p6a_cb_f")
	}
	if _p6a_reent.h_to_unbind != 0 {
		_ = engine.hot_input_unbind(_p6a_reent.h_to_unbind)
	}
	if _p6a_reent.ent != {} {
		engine.hot_input_set_mask(_p6a_reent.ent, 0x0000_000F)
		for _ in 0 ..< _p6a_reent.extra_bind_count {
			_ = engine.hot_input_bind(_p6a_reent.ent, "Jump", "p6a_cb_e", .Pressed, 1, 0, true)
		}
	}
}

@(private = "file")
_p6a_cb_reent_sibling :: proc "c" (_api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, _dt: f32, frame: ^hot.Hot_Call_Frame) {
	_p6a_log_push(_TAG_REENT_SIB, self, frame)
}

@(private = "file")
_p6a_cb_reent_park_cancel :: proc "c" (_api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, _dt: f32, frame: ^hot.Hot_Call_Frame) {
	context = runtime.default_context()
	_p6a_log_push(_TAG_REENT_PARK, self, frame)
	pressed := frame != nil && frame.input_count > 2 ? frame.inputs[2].val_bool : false
	if !pressed && _p6a_reent.h_to_unbind != 0 {
		// Unbind an earlier slot in the SAME bucket during park-to-nil cancel!
		// Deterministic shift of b.slots with zero heap UAF.
		h := _p6a_reent.h_to_unbind
		_p6a_reent.h_to_unbind = 0
		_ = engine.hot_input_unbind(h)
	}
}

@(private = "file")
_p6a_cb_reent_flush_cancel :: proc "c" (_api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, _dt: f32, frame: ^hot.Hot_Call_Frame) {
	context = runtime.default_context()
	_p6a_log_push(_TAG_REENT_FLSH, self, frame)
	pressed := frame != nil && frame.input_count > 2 ? frame.inputs[2].val_bool : false
	if !pressed {
		if _p6a_reent.h_to_mute != 0 {
			h := _p6a_reent.h_to_mute
			_p6a_reent.h_to_mute = 0
			_ = engine.hot_input_set_active(h, false)
		}
		if _p6a_reent.h_to_unbind != 0 {
			h := _p6a_reent.h_to_unbind
			_p6a_reent.h_to_unbind = 0
			_ = engine.hot_input_unbind(h)
		}
		if _p6a_reent.extra_bind_count > 0 && _p6a_reent.ent != {} {
			cnt := _p6a_reent.extra_bind_count
			_p6a_reent.extra_bind_count = 0
			for _ in 0 ..< cnt {
				_ = engine.hot_input_bind(_p6a_reent.ent, "Duck", "p6a_cb_f", .Pressed, 1, 0, true)
			}
		}
	}
}

@(private = "file")
_p6a_register_test_procs :: proc() {
	engine.hot_proc_register_static("p6a_cb_a", _p6a_cb_a, "p6a_redteam.odin")
	engine.hot_proc_register_static("p6a_cb_b", _p6a_cb_b, "p6a_redteam.odin")
	engine.hot_proc_register_static("p6a_cb_c", _p6a_cb_c, "p6a_redteam.odin")
	engine.hot_proc_register_static("p6a_cb_d", _p6a_cb_d, "p6a_redteam.odin")
	engine.hot_proc_register_static("p6a_cb_e", _p6a_cb_e, "p6a_redteam.odin")
	engine.hot_proc_register_static("p6a_cb_f", _p6a_cb_f, "p6a_redteam.odin")
	engine.hot_proc_register_static("p6a_cb_reent_mutator", _p6a_cb_reent_mutator, "p6a_redteam.odin")
	engine.hot_proc_register_static("p6a_cb_reent_sibling", _p6a_cb_reent_sibling, "p6a_redteam.odin")
	engine.hot_proc_register_static("p6a_cb_reent_park_cancel", _p6a_cb_reent_park_cancel, "p6a_redteam.odin")
	engine.hot_proc_register_static("p6a_cb_reent_flush_cancel", _p6a_cb_reent_flush_cancel, "p6a_redteam.odin")
}

// Guard so tests never leave a stray ProjectSettings/input_actions.json in the repo.
@(private = "file")
_P6A_PS_Guard :: struct {
	had_dir:  bool,
	had_file: bool,
	old_data: []u8,
}

@(private = "file")
_p6a_ps_guard_begin :: proc() -> _P6A_PS_Guard {
	g := _P6A_PS_Guard{
		had_dir  = os.is_dir("ProjectSettings"),
		had_file = os.exists("ProjectSettings/input_actions.json"),
	}
	if g.had_file {
		raw, err := os.read_entire_file("ProjectSettings/input_actions.json", context.temp_allocator)
		if err == nil do g.old_data = raw
	}
	return g
}

@(private = "file")
_p6a_ps_guard_end :: proc(g: ^_P6A_PS_Guard) {
	if g.had_file {
		if len(g.old_data) > 0 {
			_ = os.write_entire_file("ProjectSettings/input_actions.json", g.old_data)
		}
	} else {
		if os.exists("ProjectSettings/input_actions.json") {
			_ = os.remove("ProjectSettings/input_actions.json")
		}
		if !g.had_dir && os.is_dir("ProjectSettings") {
			_ = os.remove_all("ProjectSettings")
		}
	}
}

@(private = "file")
_p6a_real_odin_check :: proc(tag, src: string, allocator := context.temp_allocator) -> (ok: bool, log_txt: string) {
	ok_chk, _, log_out := common.run_odin_check_source(tag, src, "", 60000, allocator)
	return ok_chk, log_out
}

@(private = "file")
_p6a_hud_count_containing :: proc(needle: string) -> int {
	entries: [64]engine.Debug_Print_Entry
	n := engine.debug_print_hud_snapshot(entries[:])
	cnt := 0
	for i in 0 ..< n {
		if strings.contains(engine.debug_print_entry_text(&entries[i]), needle) {
			cnt += 1
		}
	}
	return cnt
}

@(private = "file")
_p6a_vec2_near :: proc(a, b: [2]f32, eps: f32 = 1e-4) -> bool {
	return math.abs(a.x - b.x) <= eps && math.abs(a.y - b.y) <= eps
}

// =============================================================================
// TEST 1: Struct Packing, Bitfield Layout & Priority Clamping Invariants
// =============================================================================
@(test)
test_p6a_rt_01_struct_packing_bitfield_and_priority_clamp :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	psg := _p6a_ps_guard_begin()
	defer _p6a_ps_guard_end(&psg)

	// 1. Exact ABI / cache-line packing sizes
	testing.expectf(t, size_of(engine.Input_Header) == 2,
		"T1: size_of(Input_Header) MUST be 2 bytes, got %d", size_of(engine.Input_Header))
	testing.expectf(t, size_of(engine.Hot_Input_Slot) == 16,
		"T1: size_of(Hot_Input_Slot) MUST be 16 bytes, got %d", size_of(engine.Hot_Input_Slot))
	testing.expectf(t, size_of([4]engine.Hot_Input_Slot) == 64,
		"T1: 4 Hot_Input_Slots MUST fit in a single 64-byte cache line, got %d", size_of([4]engine.Hot_Input_Slot))
	testing.expectf(t, size_of(hot.Hot_Input_Handle) == 4,
		"T1: size_of(Hot_Input_Handle) MUST be 4 bytes, got %d", size_of(hot.Hot_Input_Handle))
	testing.expectf(t, size_of(hot.Hot_Input_Desc) == 24,
		"T1: size_of(Hot_Input_Desc) MUST be 24 bytes, got %d", size_of(hot.Hot_Input_Desc))

	// 2. Reserved channel constants & trigger edge ordinals
	testing.expectf(t, engine.HOT_ACTION_NONE == 0, "T1: HOT_ACTION_NONE must be 0")
	testing.expectf(t, engine.HOT_ACTION_MAX_DISCRETE == 253, "T1: HOT_ACTION_MAX_DISCRETE must be 253")
	testing.expectf(t, engine.HOT_ACTION_MOVE == 254, "T1: HOT_ACTION_MOVE must be 254")
	testing.expectf(t, engine.HOT_ACTION_LOOK == 255, "T1: HOT_ACTION_LOOK must be 255")
	testing.expectf(t, engine.HOT_INPUT_MAX_PRIORITY == 63, "T1: HOT_INPUT_MAX_PRIORITY must be 63")

	testing.expectf(t, u8(hot.Hot_Trigger_Edge.Pressed)  == 0, "T1: .Pressed must be 0")
	testing.expectf(t, u8(hot.Hot_Trigger_Edge.Released) == 1, "T1: .Released must be 1")
	testing.expectf(t, u8(hot.Hot_Trigger_Edge.Both)     == 2, "T1: .Both must be 2")
	testing.expectf(t, u8(hot.Hot_Trigger_Edge.Held)     == 3, "T1: .Held must be 3")

	// 3. Bitfield round-trip across all fields with zero bit bleed
	for prio in ([?]u8{0, 1, 15, 31, 63}) {
		for edge in ([?]hot.Hot_Trigger_Edge{.Pressed, .Released, .Both, .Held}) {
			for pt in ([?]bool{false, true}) {
				for act in ([?]bool{false, true}) {
					for wp in ([?]bool{false, true}) {
						hdr := engine.Input_Header{
							priority    = prio,
							edge        = u8(edge),
							passthrough = pt,
							active      = act,
							was_pressed = wp,
						}
						testing.expectf(t,
							hdr.priority == prio && hdr.edge == u8(edge) &&
							hdr.passthrough == pt && hdr.active == act && hdr.was_pressed == wp,
							"T1: Input_Header bitfield corrupted for prio=%d edge=%v pt=%v act=%v wp=%v",
							prio, edge, pt, act, wp)
					}
				}
			}
		}
	}

	// 4. Runtime priority clamping: -5 -> 0, 0 -> 0, 63 -> 63, 64 -> 63 (NOT 0!), 255 -> 63
	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)
	defer engine.visual_script_reset_runtime_state()

	_p6a_register_test_procs()
	ent := engine.transform_new("PrioClampEnt", {})
	defer engine.transform_destroy(ent)

	// Test 64 -> 63 vs 62 (if 64 wrapped to 0 in 6 bits, prio 62 would wrongly win!)
	_p6a_log_reset()
	h62 := engine.hot_input_bind(ent, "Jump", "p6a_cb_a", .Pressed, 62, 0, false)
	h64 := engine.hot_input_bind(ent, "Jump", "p6a_cb_b", .Pressed, 64, 0, false)
	testing.expect(t, h62 != 0 && h64 != 0, "T1: binds must succeed")
	_ = engine.hot_input_dispatch_action("Jump", true, false, false)
	testing.expectf(t, _p6a_count_tag(_TAG_B) == 1 && _p6a_count_tag(_TAG_A) == 0,
		"T1: priority 64 MUST clamp to 63 and beat priority 62 (NOT wrap to 0)! A=%d B=%d",
		_p6a_count_tag(_TAG_A), _p6a_count_tag(_TAG_B))

	// Test 255 -> 63 vs 62
	_ = engine.hot_input_unbind(h64)
	_p6a_log_reset()
	h255 := engine.hot_input_bind(ent, "Jump", "p6a_cb_c", .Pressed, 255, 0, false)
	testing.expect(t, h255 != 0, "T1: priority 255 bind must succeed")
	_ = engine.hot_input_dispatch_action("Jump", true, false, false)
	testing.expectf(t, _p6a_count_tag(_TAG_C) == 1 && _p6a_count_tag(_TAG_A) == 0,
		"T1: priority 255 MUST clamp to 63 and beat priority 62! A=%d C=%d",
		_p6a_count_tag(_TAG_A), _p6a_count_tag(_TAG_C))

	// Test 63 vs 255 tie (both clamp to 63 -> insertion sort is stable, earlier binding wins; passthrough proves both equal 63)
	_ = engine.hot_input_unbind(h62)
	_ = engine.hot_input_unbind(h255)
	_p6a_log_reset()
	_ = engine.hot_input_bind(ent, "Jump", "p6a_cb_a", .Pressed, 63,  0, true)
	_ = engine.hot_input_bind(ent, "Jump", "p6a_cb_b", .Pressed, 255, 0, false)
	_ = engine.hot_input_dispatch_action("Jump", true, false, false)
	testing.expectf(t, _p6a_log_len == 2 && _p6a_log[0].tag == _TAG_A && _p6a_log[1].tag == _TAG_B,
		"T1: prio 63 (pt) and clamped prio 255->63 must preserve stable tie order [A, B], got len=%d", _p6a_log_len)

	// Test negative priority (-5 -> 0) loses to priority 1
	engine.hot_input_reset_all()
	_p6a_log_reset()
	_ = engine.hot_input_bind(ent, "Jump", "p6a_cb_a", .Pressed, -5, 0, false)
	_ = engine.hot_input_bind(ent, "Jump", "p6a_cb_b", .Pressed, 1,  0, false)
	_ = engine.hot_input_dispatch_action("Jump", true, false, false)
	testing.expectf(t, _p6a_count_tag(_TAG_B) == 1 && _p6a_count_tag(_TAG_A) == 0,
		"T1: priority -5 MUST clamp to 0 and lose to priority 1! A=%d B=%d",
		_p6a_count_tag(_TAG_A), _p6a_count_tag(_TAG_B))

	// Test priority 0 loses to priority 1 and works when solo
	engine.hot_input_reset_all()
	_p6a_log_reset()
	_ = engine.hot_input_bind(ent, "Jump", "p6a_cb_a", .Pressed, 0, 0, false)
	_ = engine.hot_input_dispatch_action("Jump", true, false, false)
	testing.expectf(t, _p6a_count_tag(_TAG_A) == 1, "T1: solo priority 0 binding must fire")
}

// =============================================================================
// TEST 2: Modular Skill / Channeling Override / Dedicated Move & Look / Passthrough
// =============================================================================
@(test)
test_p6a_rt_02_modular_skill_channeling_move_look_and_passthrough :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	psg := _p6a_ps_guard_begin()
	defer _p6a_ps_guard_end(&psg)

	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)
	defer engine.visual_script_reset_runtime_state()

	_p6a_register_test_procs()
	char_ent  := engine.transform_new("Character", {})
	relic_ent := engine.transform_new("PassiveRelic", {})
	skill_ent := engine.transform_new("ChannelSkill", {})
	pause_ent := engine.transform_new("PauseMenu", {})
	defer engine.transform_destroy(char_ent)
	defer engine.transform_destroy(relic_ent)
	defer engine.transform_destroy(skill_ent)
	defer engine.transform_destroy(pause_ent)

	testing.expect(t, !engine.hot_input_has_look_listeners(), "T2: initially no look listeners")

	// Character binds Move (prio 1), Look (prio 1), Jump (prio 1)
	h_char_move := engine.hot_input_bind_vector(char_ent, false, "p6a_cb_a", 1, 0, false)
	h_char_look := engine.hot_input_bind_vector(char_ent, true,  "p6a_cb_b", 1, 0, false)
	_           = engine.hot_input_bind(char_ent, "Jump", "p6a_cb_c", .Pressed, 1, 0, false)
	// Passive Relic binds Jump (prio 3, passthrough = true)
	_           = engine.hot_input_bind(relic_ent, "Jump", "p6a_cb_d", .Pressed, 3, 0, true)
	testing.expect(t, h_char_move != 0 && h_char_look != 0, "T2: character move/look binds succeed")

	// 1. Mid-movement: Character gets {1, 0}
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_vector(false, {1, 0})
	testing.expectf(t, _p6a_log_len == 1 && _p6a_log[0].tag == _TAG_A && _p6a_log[0].pressed && _p6a_vec2_near(_p6a_log[0].vec2, {1, 0}),
		"T2: Character must receive Move {1,0} pressed=true, got len=%d", _p6a_log_len)

	// 2. Channeling Skill binds Move (prio 5, exclusive) mid-movement!
	h_skill_move := engine.hot_input_bind_vector(skill_ent, false, "p6a_cb_e", 5, 0, false)
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_vector(false, {1, 0})
	// Character MUST receive EXACTLY ONE {0,0} cancel and stop receiving Move; Skill receives {1,0}
	testing.expectf(t, _p6a_count_tag(_TAG_A) == 1,
		"T2: Character must receive EXACTLY ONE cancel call on Skill override, got %d", _p6a_count_tag(_TAG_A))
	if rec_a, ok_a := _p6a_last_tag(_TAG_A); ok_a {
		testing.expectf(t, !rec_a.pressed && _p6a_vec2_near(rec_a.vec2, {0, 0}),
			"T2: Character cancel must be {0,0} pressed=false, got vec=%v pressed=%v", rec_a.vec2, rec_a.pressed)
	}
	testing.expectf(t, _p6a_count_tag(_TAG_E) == 1,
		"T2: Skill must receive Move {1,0} once, got %d", _p6a_count_tag(_TAG_E))
	if rec_e, ok_e := _p6a_last_tag(_TAG_E); ok_e {
		testing.expectf(t, rec_e.pressed && _p6a_vec2_near(rec_e.vec2, {1, 0}),
			"T2: Skill Move payload must be {1,0} pressed=true, got vec=%v pressed=%v", rec_e.vec2, rec_e.pressed)
	}

	// Next Move frame: ONLY Skill gets Move, Character gets ZERO!
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_vector(false, {0.5, 0.5})
	testing.expectf(t, _p6a_count_tag(_TAG_A) == 0 && _p6a_count_tag(_TAG_E) == 1,
		"T2: while Skill active, Character must get 0 Move calls and Skill gets 1 (A=%d E=%d)",
		_p6a_count_tag(_TAG_A), _p6a_count_tag(_TAG_E))

	// 3. Mute Skill via set_input_active(h_skill_move, false) -> Skill gets {0,0} cancel, Character resumes {0, 1}!
	testing.expect(t, engine.hot_input_set_active(h_skill_move, false), "T2: set_input_active(false) must succeed")
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_vector(false, {0, 1})
	testing.expectf(t, _p6a_count_tag(_TAG_E) == 1, "T2: muted Skill must receive ONE {0,0} cancel, got %d", _p6a_count_tag(_TAG_E))
	if rec_e, ok_e := _p6a_last_tag(_TAG_E); ok_e {
		testing.expectf(t, !rec_e.pressed && _p6a_vec2_near(rec_e.vec2, {0, 0}),
			"T2: muted Skill cancel must be {0,0} pressed=false, got vec=%v pressed=%v", rec_e.vec2, rec_e.pressed)
	}
	testing.expectf(t, _p6a_count_tag(_TAG_A) == 1, "T2: Character must resume receiving Move {0,1}, got %d", _p6a_count_tag(_TAG_A))
	if rec_a, ok_a := _p6a_last_tag(_TAG_A); ok_a {
		testing.expectf(t, rec_a.pressed && _p6a_vec2_near(rec_a.vec2, {0, 1}),
			"T2: resumed Character Move must be {0,1} pressed=true, got vec=%v pressed=%v", rec_a.vec2, rec_a.pressed)
	}

	// Re-activate Skill, dispatch, then UNBIND Skill -> Character resumes {0, 1}
	testing.expect(t, engine.hot_input_set_active(h_skill_move, true), "T2: re-activate Skill")
	_ = engine.hot_input_dispatch_vector(false, {1, 0})
	testing.expect(t, engine.hot_input_unbind(h_skill_move), "T2: unbind Skill")
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_vector(false, {0, 1})
	testing.expectf(t, _p6a_count_tag(_TAG_E) == 0 && _p6a_count_tag(_TAG_A) == 1,
		"T2: after Skill unbind, Character immediately receives {0,1} (A=%d E=%d)",
		_p6a_count_tag(_TAG_A), _p6a_count_tag(_TAG_E))

	// 4. Jump passthrough chain: Passive Relic (prio 3, pt) THEN Character (prio 1)
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Jump", true, false, false)
	testing.expectf(t, _p6a_log_len == 2 && _p6a_log[0].tag == _TAG_D && _p6a_log[1].tag == _TAG_C,
		"T2: Jump must fire Relic (prio 3 pt) THEN Character (prio 1), got len=%d order=[%d,%d]",
		_p6a_log_len, _p6a_log_len > 0 ? _p6a_log[0].tag : 0, _p6a_log_len > 1 ? _p6a_log[1].tag : 0)

	// Pause Menu (prio 15, exclusive) blocks BOTH Relic AND Character!
	h_pause_jump := engine.hot_input_bind(pause_ent, "Jump", "p6a_cb_f", .Pressed, 15, 0, false)
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Jump", true, false, false)
	testing.expectf(t, _p6a_log_len == 1 && _p6a_log[0].tag == _TAG_F,
		"T2: Pause Menu (prio 15 exclusive) MUST block both Relic and Character (len=%d)", _p6a_log_len)
	_ = engine.hot_input_unbind(h_pause_jump)

	// 5. hot_input_has_look_listeners() accuracy across active / mute / mask / entity-disable / unbind
	testing.expect(t, engine.hot_input_has_look_listeners(), "T2: active Look listener -> true")
	testing.expect(t, engine.hot_input_set_active(h_char_look, false), "T2: mute Look")
	testing.expect(t, !engine.hot_input_has_look_listeners(), "T2: muted Look listener -> false")
	testing.expect(t, engine.hot_input_set_active(h_char_look, true), "T2: unmute Look")
	testing.expect(t, engine.hot_input_has_look_listeners(), "T2: unmuted Look listener -> true")
	engine.hot_input_set_entity_enabled(char_ent, false)
	testing.expect(t, !engine.hot_input_has_look_listeners(), "T2: disabled entity Look listener -> false")
	engine.hot_input_set_entity_enabled(char_ent, true)
	testing.expect(t, engine.hot_input_has_look_listeners(), "T2: re-enabled entity Look listener -> true")
	_ = engine.hot_input_unbind(h_char_look)
	testing.expect(t, !engine.hot_input_has_look_listeners(), "T2: unbound Look listener -> false")

	// Masked Look listener: false until entity mask matches!
	h_masked_look := engine.hot_input_bind_vector(char_ent, true, "p6a_cb_b", 1, u32(1) << 2, false)
	testing.expect(t, h_masked_look != 0, "T2: masked look bind")
	testing.expect(t, !engine.hot_input_has_look_listeners(), "T2: masked-out Look listener -> false")
	engine.hot_input_set_flag_bit(char_ent, u32(1) << 2)
	testing.expect(t, engine.hot_input_has_look_listeners(), "T2: mask-matched Look listener -> true")
	engine.hot_input_clear_flag_bit(char_ent, u32(1) << 2)
	testing.expect(t, !engine.hot_input_has_look_listeners(), "T2: mask-cleared Look listener -> false")
}

// =============================================================================
// TEST 3: Anti-Stuck-Key / Stolen-Release Latch (Vectors A, B, C, D)
// =============================================================================
@(test)
test_p6a_rt_03_anti_stuck_key_stolen_release_vectors_a_b_c_d :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	psg := _p6a_ps_guard_begin()
	defer _p6a_ps_guard_end(&psg)

	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)
	defer engine.visual_script_reset_runtime_state()

	_p6a_register_test_procs()
	hero  := engine.transform_new("Hero", {})
	pause := engine.transform_new("Pause", {})
	defer engine.transform_destroy(hero)
	defer engine.transform_destroy(pause)

	// --- VECTOR A: Priority steal mid-hold ---
	engine.hot_input_reset_all()
	_p6a_log_reset()
	_ = engine.hot_input_bind(hero, "Dash_Action", "p6a_cb_a", .Both, 1, 0, false)
	_ = engine.hot_input_dispatch_action("Dash_Action", true, false, true)
	testing.expectf(t, _p6a_count_tag_pressed(_TAG_A, true) == 1, "3A: Sprint press delivered")

	// Pause Menu steals Dash_Action at prio 15 exclusive
	_ = engine.hot_input_bind(pause, "Dash_Action", "p6a_cb_b", .Pressed, 15, 0, false)
	_p6a_log_reset()
	cancels_a := engine.hot_input_flush_stolen_latches()
	testing.expectf(t, cancels_a == 1 && _p6a_count_tag_pressed(_TAG_A, false) == 1,
		"3A: priority steal MUST deliver EXACTLY ONE pressed=false cancel (cancels=%d fires=%d)",
		cancels_a, _p6a_count_tag_pressed(_TAG_A, false))
	// Idempotent flush -> 0
	testing.expectf(t, engine.hot_input_flush_stolen_latches() == 0, "3A: second flush must deliver 0 cancels")
	// Physical release later MUST NOT double-fire!
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Dash_Action", false, true, false)
	testing.expectf(t, _p6a_count_tag(_TAG_A) == 0,
		"3A: physical release after stolen cancel MUST NEVER double-fire! got %d", _p6a_count_tag(_TAG_A))

	// --- VECTOR B: Stun / Mask clear mid-hold ---
	engine.hot_input_reset_all()
	_p6a_log_reset()
	CAN_MOVE :: u32(1) << 0
	_ = engine.hot_input_bind(hero, "Dash_Action", "p6a_cb_a", .Both, 1, CAN_MOVE, false)
	engine.hot_input_set_flag_bit(hero, CAN_MOVE)
	_ = engine.hot_input_dispatch_action("Dash_Action", true, false, true)
	testing.expectf(t, _p6a_count_tag_pressed(_TAG_A, true) == 1, "3B: press delivered while Can_Move set")

	// Stun clears CAN_MOVE
	engine.hot_input_clear_flag_bit(hero, CAN_MOVE)
	_p6a_log_reset()
	cancels_b := engine.hot_input_flush_stolen_latches()
	testing.expectf(t, cancels_b == 1 && _p6a_count_tag_pressed(_TAG_A, false) == 1,
		"3B: Stun/clear_flag MUST deliver EXACTLY ONE pressed=false cancel (cancels=%d fires=%d)",
		cancels_b, _p6a_count_tag_pressed(_TAG_A, false))
	// Physical release while stunned -> 0 double-fire!
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Dash_Action", false, true, false)
	testing.expectf(t, _p6a_count_tag(_TAG_A) == 0, "3B: release while stunned must NOT double-fire")
	// Re-enabling Can_Move stays clean!
	engine.hot_input_set_flag_bit(hero, CAN_MOVE)
	testing.expectf(t, engine.hot_input_flush_stolen_latches() == 0 && _p6a_count_tag(_TAG_A) == 0,
		"3B: re-enabling Can_Move must stay clean with 0 spurious fires")

	// --- VECTOR C1: 1-bit mute (set_input_active(h, false)) mid-hold ---
	engine.hot_input_reset_all()
	_p6a_log_reset()
	h_c1 := engine.hot_input_bind(hero, "Dash_Action", "p6a_cb_a", .Both, 1, 0, false)
	_ = engine.hot_input_dispatch_action("Dash_Action", true, false, true)
	testing.expect(t, engine.hot_input_set_active(h_c1, false), "3C1: mute handle")
	_p6a_log_reset()
	cancels_c1 := engine.hot_input_flush_stolen_latches()
	testing.expectf(t, cancels_c1 == 1 && _p6a_count_tag_pressed(_TAG_A, false) == 1,
		"3C1: 1-bit mute MUST deliver EXACTLY ONE cancel (cancels=%d fires=%d)", cancels_c1, _p6a_count_tag_pressed(_TAG_A, false))
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Dash_Action", false, true, false)
	testing.expectf(t, _p6a_count_tag(_TAG_A) == 0, "3C1: physical release after mute must NOT double-fire")

	// --- VECTOR C2: Entity disable (set_input_enabled(self, false)) mid-hold ---
	engine.hot_input_reset_all()
	_p6a_log_reset()
	_ = engine.hot_input_bind(hero, "Dash_Action", "p6a_cb_a", .Both, 1, 0, false)
	_ = engine.hot_input_dispatch_action("Dash_Action", true, false, true)
	engine.hot_input_set_entity_enabled(hero, false)
	_p6a_log_reset()
	cancels_c2 := engine.hot_input_flush_stolen_latches()
	testing.expectf(t, cancels_c2 == 1 && _p6a_count_tag_pressed(_TAG_A, false) == 1,
		"3C2: entity disable MUST deliver EXACTLY ONE cancel (cancels=%d fires=%d)", cancels_c2, _p6a_count_tag_pressed(_TAG_A, false))
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Dash_Action", false, true, false)
	testing.expectf(t, _p6a_count_tag(_TAG_A) == 0, "3C2: physical release after entity disable must NOT double-fire")

	// --- VECTOR D: Park-to-Nil swap_input(h, "") mid-hold + Re-equip SAME handle ---
	engine.hot_input_reset_all()
	_p6a_log_reset()
	MASK_D :: u32(0x5)
	h_park := engine.hot_input_bind(hero, "Dash_Action", "p6a_cb_a", .Both, 7, MASK_D, true)
	engine.hot_input_set_mask(hero, MASK_D)
	_ = engine.hot_input_dispatch_action("Dash_Action", true, false, true)
	testing.expectf(t, _p6a_count_tag_pressed(_TAG_A, true) == 1, "3D: old skill pressed=true")

	// Park at nil while latched -> delivers EXACTLY ONE cancel to OLD proc BEFORE parking!
	_p6a_log_reset()
	testing.expect(t, engine.hot_input_swap(h_park, ""), "3D: swap_input(h, \"\") must succeed")
	testing.expectf(t, _p6a_count_tag_pressed(_TAG_A, false) == 1,
		"3D: parking latched slot MUST deliver ONE cancel to old proc immediately, got %d", _p6a_count_tag_pressed(_TAG_A, false))
	// Subsequent release & press while parked -> ZERO calls!
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Dash_Action", false, true, false)
	_ = engine.hot_input_dispatch_action("Dash_Action", true, false, false)
	testing.expectf(t, _p6a_log_len == 0, "3D: parked slot must fire 0 times on release/press, got %d", _p6a_log_len)

	// Re-equip SAME handle with new proc -> MUST preserve priority=7, edge=.Both, mask=0x5, passthrough=true!
	testing.expect(t, engine.hot_input_swap(h_park, "p6a_cb_b"), "3D: re-equip SAME handle must succeed")
	// Verify mask preserved: clearing mask blocks new proc
	engine.hot_input_set_mask(hero, 0)
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Dash_Action", true, false, false)
	testing.expectf(t, _p6a_count_tag(_TAG_B) == 0, "3D: re-equipped handle must preserve state_mask=0x5")

	// Restore mask and add a prio 6 exclusive sibling -> prio 7 passthrough MUST fire first, THEN prio 6!
	engine.hot_input_set_mask(hero, MASK_D)
	_ = engine.hot_input_bind(hero, "Dash_Action", "p6a_cb_c", .Pressed, 6, 0, false)
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Dash_Action", true, false, false)
	testing.expectf(t, _p6a_log_len == 2 && _p6a_log[0].tag == _TAG_B && _p6a_log[1].tag == _TAG_C,
		"3D: re-equipped handle must preserve prio=7 and passthrough=true (order [B, C]), got len=%d", _p6a_log_len)
	// Verify .Both edge preserved on release!
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Dash_Action", false, true, false)
	testing.expectf(t, _p6a_count_tag_pressed(_TAG_B, false) == 1,
		"3D: re-equipped handle must preserve .Both edge on release, got %d", _p6a_count_tag_pressed(_TAG_B, false))
}

// =============================================================================
// TEST 4: Edge Semantics Torture (Vector 3E: Same-Frame, .Pressed, .Held)
// =============================================================================
@(test)
test_p6a_rt_04_edge_semantics_same_frame_and_held_torture :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	psg := _p6a_ps_guard_begin()
	defer _p6a_ps_guard_end(&psg)

	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)
	defer engine.visual_script_reset_runtime_state()

	_p6a_register_test_procs()
	ent := engine.transform_new("EdgeEnt", {})
	defer engine.transform_destroy(ent)

	// 4A. .Pressed-only slot MUST NOT receive spurious pressed=false on steal/mute/stun/park!
	engine.hot_input_reset_all()
	h_pr := engine.hot_input_bind(ent, "Jump", "p6a_cb_a", .Pressed, 1, 0, false)
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Jump", true, false, true)
	testing.expectf(t, _p6a_count_tag_pressed(_TAG_A, true) == 1, "4A: .Pressed fires on press")
	_ = engine.hot_input_bind(ent, "Jump", "p6a_cb_b", .Pressed, 10, 0, false)
	_p6a_log_reset()
	_ = engine.hot_input_flush_stolen_latches()
	_ = engine.hot_input_dispatch_action("Jump", false, true, false)
	testing.expectf(t, _p6a_count_tag_pressed(_TAG_A, false) == 0,
		"4A: .Pressed-only slot MUST NOT receive spurious pressed=false on steal/release, got %d",
		_p6a_count_tag_pressed(_TAG_A, false))
	_ = h_pr

	// 4B. Same-frame pressed=true AND released=true (fast tap in 1 frame!)
	// - .Pressed -> 1 call (pressed=true)
	// - .Both    -> 2 calls (pressed=true then pressed=false)
	// - .Released -> MUST be EXACTLY 1 call with pressed=false (NEVER pressed=true, NEVER twice!)
	engine.hot_input_reset_all()
	_ = engine.hot_input_bind(ent, "Jump", "p6a_cb_a", .Pressed,  3, 0, true)
	_ = engine.hot_input_bind(ent, "Jump", "p6a_cb_b", .Both,     2, 0, true)
	_ = engine.hot_input_bind(ent, "Jump", "p6a_cb_c", .Released, 1, 0, true)
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Jump", true, true, false)
	testing.expectf(t, _p6a_count_tag_pressed(_TAG_A, true) == 1 && _p6a_count_tag_pressed(_TAG_A, false) == 0,
		"4B: same-frame .Pressed must fire once with pressed=true (t=%d f=%d)",
		_p6a_count_tag_pressed(_TAG_A, true), _p6a_count_tag_pressed(_TAG_A, false))
	testing.expectf(t, _p6a_count_tag_pressed(_TAG_B, true) == 1 && _p6a_count_tag_pressed(_TAG_B, false) == 1,
		"4B: same-frame .Both must fire pressed=true AND pressed=false once each (t=%d f=%d)",
		_p6a_count_tag_pressed(_TAG_B, true), _p6a_count_tag_pressed(_TAG_B, false))
	testing.expectf(t, _p6a_count_tag_pressed(_TAG_C, true) == 0 && _p6a_count_tag_pressed(_TAG_C, false) == 1,
		"4B BUG: same-frame pressed=true && released=true MUST fire .Released-only slot ONCE with pressed=false (NOT pressed=true or twice! got true=%d false=%d)",
		_p6a_count_tag_pressed(_TAG_C, true), _p6a_count_tag_pressed(_TAG_C, false))

	// 4C. .Held slot: fires every frame while held, cancels cleanly on steal AND release!
	engine.hot_input_reset_all()
	_ = engine.hot_input_bind(ent, "Duck", "p6a_cb_a", .Held, 1, 0, false)
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Duck", true,  false, true)
	_ = engine.hot_input_dispatch_action("Duck", false, false, true)
	_ = engine.hot_input_dispatch_action("Duck", false, false, true)
	testing.expectf(t, _p6a_count_tag_pressed(_TAG_A, true) == 3,
		"4C: .Held slot must fire on all 3 held frames, got %d", _p6a_count_tag_pressed(_TAG_A, true))

	// Steal .Held mid-hold with higher-priority exclusive binding -> MUST deliver ONE pressed=false cancel!
	h_hi := engine.hot_input_bind(ent, "Duck", "p6a_cb_b", .Pressed, 10, 0, false)
	_p6a_log_reset()
	cancels_h := engine.hot_input_flush_stolen_latches()
	testing.expectf(t, cancels_h == 1 && _p6a_count_tag_pressed(_TAG_A, false) == 1,
		"4C BUG: stolen .Held slot MUST receive ONE pressed=false cancel on steal (cancels=%d fires=%d)",
		cancels_h, _p6a_count_tag_pressed(_TAG_A, false))
	_ = engine.hot_input_unbind(h_hi)

	// Re-hold .Held, then normal physical release -> MUST deliver ONE pressed=false cancel cleanly!
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Duck", true, false, true)
	_ = engine.hot_input_dispatch_action("Duck", false, true, false)
	testing.expectf(t, _p6a_count_tag_pressed(_TAG_A, true) == 1 && _p6a_count_tag_pressed(_TAG_A, false) == 1,
		"4C BUG: .Held slot MUST deliver pressed=false cancel on physical release (true=%d false=%d)",
		_p6a_count_tag_pressed(_TAG_A, true), _p6a_count_tag_pressed(_TAG_A, false))

	// 4D-1. Exclusive .Held (prio 10) shadows lower .Pressed (prio 1)
	engine.hot_input_reset_all()
	_ = engine.hot_input_bind(ent, "Jump", "p6a_cb_a", .Held,    10, 0, false)
	_ = engine.hot_input_bind(ent, "Jump", "p6a_cb_b", .Pressed,  1, 0, false)
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Jump", true, false, true)
	testing.expectf(t, _p6a_count_tag(_TAG_A) == 1 && _p6a_count_tag(_TAG_B) == 0,
		"4D-1: exclusive .Held (prio 10) MUST shadow lower .Pressed (prio 1) (A=%d B=%d)",
		_p6a_count_tag(_TAG_A), _p6a_count_tag(_TAG_B))

	// 4D-2. Exclusive .Pressed (prio 10) shadows lower .Held (prio 1) on held frames too!
	engine.hot_input_reset_all()
	_ = engine.hot_input_bind(ent, "Jump", "p6a_cb_a", .Pressed, 10, 0, false)
	_ = engine.hot_input_bind(ent, "Jump", "p6a_cb_b", .Held,     1, 0, false)
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Jump", true,  false, true)
	_ = engine.hot_input_dispatch_action("Jump", false, false, true)
	testing.expectf(t, _p6a_count_tag(_TAG_A) == 1 && _p6a_count_tag(_TAG_B) == 0,
		"4D-2 BUG: exclusive .Pressed (prio 10) MUST own the action on held frames too and block lower .Held (prio 1)! got A=%d B=%d",
		_p6a_count_tag(_TAG_A), _p6a_count_tag(_TAG_B))
}

// =============================================================================
// TEST 5: Polymorphic Private Local Enums & Multi-Entity Mask Isolation via hot_cartridge_api()
// =============================================================================
@(test)
test_p6a_rt_05_polymorphic_local_enums_and_hot_cartridge_api :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	psg := _p6a_ps_guard_begin()
	defer _p6a_ps_guard_end(&psg)

	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)
	defer engine.visual_script_reset_runtime_state()

	_p6a_register_test_procs()
	ent_a := engine.transform_new("PlayerMoveEnt", {})
	ent_b := engine.transform_new("TurretEnt", {})
	defer engine.transform_destroy(ent_a)
	defer engine.transform_destroy(ent_b)

	// Two completely unrelated private local enums with colliding underlying ordinals (0, 1, 2)!
	Move_Mode :: enum u8 { Ground, Air, Ledge }
	Move_Mask :: bit_set[Move_Mode; u32]

	Turret_Mode :: enum u8 { Idle, Overheated, Reloading }
	Turret_Mask :: bit_set[Turret_Mode; u32]

	Boundary_Enum :: enum u8 { Zero = 0, Bit31 = 31, Bit32 = 32, Bit255 = 255 }

	// Boundary bit_of / mask_of checks (no UB on >= 32!)
	testing.expectf(t, hot.bit_of(Boundary_Enum.Zero)   == u32(1),          "T5: bit_of(0) must be 1")
	testing.expectf(t, hot.bit_of(Boundary_Enum.Bit31)  == u32(0x8000_0000), "T5: bit_of(31) must be 1<<31")
	testing.expectf(t, hot.bit_of(Boundary_Enum.Bit32)  == u32(0),          "T5: bit_of(32) must safely return 0")
	testing.expectf(t, hot.bit_of(Boundary_Enum.Bit255) == u32(0),          "T5: bit_of(255) must safely return 0")
	testing.expectf(t, hot.mask_of(Move_Mask{.Ground, .Ledge}) == (u32(1) | (u32(1) << 2)),
		"T5: mask_of(bit_set) mismatch")
	testing.expectf(t, hot.mask_of(Turret_Mode.Reloading) == (u32(1) << 2), "T5: mask_of(enum) mismatch")
	testing.expectf(t, hot.mask_of(u32(0xCAFE_BABE)) == u32(0xCAFE_BABE), "T5: mask_of(u32) mismatch")

	// Capture host Engine_Hot_API while context.user_ptr == &tc.uc, then switch to script context!
	api := engine.hot_cartridge_api()
	he_a := engine.transform_to_hot_entity(ent_a)
	he_b := engine.transform_to_hot_entity(ent_b)

	{
		prev_ctx := context.user_ptr
		context.user_ptr = api
		defer context.user_ptr = prev_ctx

		// Entity A binds Jump on Ground (tag A), Air (tag B), and {Ground, Ledge} (tag C, pt)
		ha_g := hot.bind_input(he_a, "Jump", "p6a_cb_a", Move_Mode.Ground, .Pressed, 1, true)
		ha_a := hot.bind_input(he_a, "Jump", "p6a_cb_b", Move_Mode.Air,    .Pressed, 1, true)
		ha_v := hot.bind_input(he_a, "Jump", "p6a_cb_c", Move_Mask{.Ground, .Ledge}, .Pressed, 2, true)
		// Entity B binds SAME "Jump" action on Turret_Mode.Idle (tag D) and Turret_Mode.Reloading (tag E)
		hb_i := hot.bind_input(he_b, "Jump", "p6a_cb_d", Turret_Mode.Idle,      .Pressed, 5, true)
		hb_r := hot.bind_input(he_b, "Jump", "p6a_cb_e", Turret_Mode.Reloading, .Pressed, 5, true)
		testing.expect(t, ha_g != 0 && ha_a != 0 && ha_v != 0 && hb_i != 0 && hb_r != 0,
			"T5: all hot.bind_input calls via hot_cartridge_api() must succeed")

		// Set Entity A = Ground, Entity B = Overheated (bit 1) -> ZERO cross-contamination!
		hot.set_mask(he_a, Move_Mode.Ground)
		hot.set_mask(he_b, Turret_Mask{.Overheated})
		testing.expectf(t, hot.get_mask(he_a) == hot.bit_of(Move_Mode.Ground), "T5: get_mask(A) must match Ground")
		testing.expectf(t, hot.get_mask(he_b) == hot.bit_of(Turret_Mode.Overheated), "T5: get_mask(B) must match Overheated")
	}

	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Jump", true, false, false)
	testing.expectf(t,
		_p6a_count_tag(_TAG_A) == 1 && _p6a_count_tag(_TAG_C) == 1 &&
		_p6a_count_tag(_TAG_B) == 0 && _p6a_count_tag(_TAG_D) == 0 && _p6a_count_tag(_TAG_E) == 0,
		"T5: Entity A (Ground) fires A+C only; Entity B (Overheated) fires 0! A=%d B=%d C=%d D=%d E=%d",
		_p6a_count_tag(_TAG_A), _p6a_count_tag(_TAG_B), _p6a_count_tag(_TAG_C),
		_p6a_count_tag(_TAG_D), _p6a_count_tag(_TAG_E))

	// Flip Entity A to Air via set_flag/clear_flag, Entity B to Reloading via set_flag
	{
		prev_ctx := context.user_ptr
		context.user_ptr = api
		defer context.user_ptr = prev_ctx

		hot.clear_flag(he_a, Move_Mode.Ground)
		hot.set_flag(he_a, Move_Mode.Air)
		hot.set_flag(he_b, Turret_Mode.Reloading)
	}

	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Jump", true, false, false)
	testing.expectf(t,
		_p6a_count_tag(_TAG_B) == 1 && _p6a_count_tag(_TAG_E) == 1 &&
		_p6a_count_tag(_TAG_A) == 0 && _p6a_count_tag(_TAG_C) == 0 && _p6a_count_tag(_TAG_D) == 0,
		"T5: Entity A (Air) fires B and Entity B (Reloading) fires E with zero bleed! A=%d B=%d C=%d D=%d E=%d",
		_p6a_count_tag(_TAG_A), _p6a_count_tag(_TAG_B), _p6a_count_tag(_TAG_C),
		_p6a_count_tag(_TAG_D), _p6a_count_tag(_TAG_E))

	// Independent entity mute: disable Entity B ONLY -> Entity A still fires!
	{
		prev_ctx := context.user_ptr
		context.user_ptr = api
		defer context.user_ptr = prev_ctx
		hot.set_input_enabled(he_b, false)
	}
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Jump", true, false, false)
	testing.expectf(t, _p6a_count_tag(_TAG_B) == 1 && _p6a_count_tag(_TAG_E) == 0,
		"T5: hot.set_input_enabled(B, false) must mute ONLY B while A keeps firing (B=%d E=%d)",
		_p6a_count_tag(_TAG_B), _p6a_count_tag(_TAG_E))
}

// =============================================================================
// TEST 6: ABA Recycled Handles, Post-Reset Epoch Guard & Null/Dead Entity Guards
// =============================================================================
@(test)
test_p6a_rt_06_aba_recycled_handles_reset_epoch_and_null_guards :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	psg := _p6a_ps_guard_begin()
	defer _p6a_ps_guard_end(&psg)

	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)
	defer engine.visual_script_reset_runtime_state()

	_p6a_register_test_procs()
	ent := engine.transform_new("AbaEnt", {})
	defer engine.transform_destroy(ent)

	// 1. ABA same-bucket handle recycling
	engine.hot_input_reset_all()
	h1 := engine.hot_input_bind(ent, "Jump", "p6a_cb_a", .Pressed, 1, 0, false)
	testing.expect(t, h1 != 0, "T6: h1 bind")
	testing.expect(t, engine.hot_input_unbind(h1), "T6: h1 unbind")
	h2 := engine.hot_input_bind(ent, "Jump", "p6a_cb_b", .Pressed, 1, 0, false)
	testing.expectf(t, h2 != 0 && h1 != h2, "T6: recycled slot MUST mint distinct handle tag (h1=%08x h2=%08x)", u32(h1), u32(h2))

	testing.expect(t, !engine.hot_input_swap(h1, "p6a_cb_c"), "T6: stale ABA h1 swap MUST return false")
	testing.expect(t, !engine.hot_input_set_active(h1, false), "T6: stale ABA h1 set_active MUST return false")
	testing.expect(t, !engine.hot_input_unbind(h1), "T6: stale ABA h1 unbind MUST return false")

	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Jump", true, false, false)
	testing.expectf(t, _p6a_count_tag(_TAG_B) == 1 && _p6a_count_tag(_TAG_C) == 0,
		"T6: h2 must remain completely untouched after stale h1 mutations (B=%d C=%d)",
		_p6a_count_tag(_TAG_B), _p6a_count_tag(_TAG_C))

	// 2. Post-reset epoch guard (action_id=1 AND tag=1 collide, ONLY epoch differs!)
	h_old := engine.hot_input_bind(ent, "Duck", "p6a_cb_a", .Pressed, 1, 0, false)
	engine.hot_input_reset_all()
	h_new := engine.hot_input_bind(ent, "Duck", "p6a_cb_b", .Pressed, 1, 0, false)
	testing.expectf(t, h_old != 0 && h_new != 0 && h_old != h_new,
		"T6: post-reset handle must have bumped epoch (old=%08x new=%08x)", u32(h_old), u32(h_new))
	testing.expect(t, !engine.hot_input_swap(h_old, "p6a_cb_c"), "T6: pre-reset h_old swap MUST fail (stale epoch)")
	testing.expect(t, !engine.hot_input_set_active(h_old, false), "T6: pre-reset h_old set_active MUST fail (stale epoch)")
	testing.expect(t, !engine.hot_input_unbind(h_old), "T6: pre-reset h_old unbind MUST fail (stale epoch)")

	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Duck", true, false, false)
	testing.expectf(t, _p6a_count_tag(_TAG_B) == 1, "T6: h_new must remain intact after pre-reset h_old rejections")

	// 3. Zero handle & forged handles -> safe false, zero crash
	testing.expect(t, !engine.hot_input_swap(0, "p6a_cb_a"), "T6: zero handle swap -> false")
	testing.expect(t, !engine.hot_input_set_active(0, false), "T6: zero handle set_active -> false")
	testing.expect(t, !engine.hot_input_unbind(0), "T6: zero handle unbind -> false")
	forged_zero_aid := hot.Hot_Input_Handle(u32(1) << 8)
	forged_zero_tag := hot.Hot_Input_Handle(u32(1))
	testing.expect(t, !engine.hot_input_swap(forged_zero_aid, "p6a_cb_a"), "T6: forged aid=0 handle -> false")
	testing.expect(t, !engine.hot_input_unbind(forged_zero_tag), "T6: forged tag=0 handle -> false")

	// 4. Null entity `{}` and destroyed/dead entity MUST return 0 cleanly AND NEVER shadow live entities!
	engine.hot_input_reset_all()
	dead_ent := engine.transform_new("DeadEnt", {})
	engine.transform_destroy(dead_ent)

	h_live := engine.hot_input_bind(ent, "Jump", "p6a_cb_a", .Pressed, 1, 0, false)
	h_null := engine.hot_input_bind({},  "Jump", "p6a_cb_b", .Pressed, 63, 0, false)
	h_dead := engine.hot_input_bind(dead_ent, "Jump", "p6a_cb_c", .Pressed, 63, 0, false)
	testing.expect(t, h_live != 0, "T6: valid live entity bind must succeed")
	testing.expectf(t, h_null == 0,
		"T6 BUG: hot_input_bind with null entity Transform_Handle{{}} MUST return 0 (got 0x%08x — creates an un-prunable ghost slot that shadows real entities!)",
		u32(h_null))
	testing.expectf(t, h_dead == 0,
		"T6 BUG: hot_input_bind with destroyed/invalid entity MUST return 0 (got 0x%08x)", u32(h_dead))

	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Jump", true, false, false)
	testing.expectf(t, _p6a_count_tag(_TAG_A) == 1,
		"T6 BUG: null/dead entity ghost binding at prio 63 permanently shadowed real live entity (A=%d)!",
		_p6a_count_tag(_TAG_A))
}

// =============================================================================
// TEST 7: Lazy Branch-Trimming Thrash, Dead-Entity Pruning & 253+ Action Cap
// =============================================================================
@(test)
test_p6a_rt_07_lazy_trim_thrash_dead_prune_and_253_action_cap :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	psg := _p6a_ps_guard_begin()
	defer _p6a_ps_guard_end(&psg)

	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)
	defer engine.visual_script_reset_runtime_state()

	_p6a_register_test_procs()

	// 1. Lazy branch-trimming thrash: 500 mask mutations -> 0 trims; 1 fire -> 1 trim; 10 clean fires -> still 1!
	engine.hot_input_reset_all()
	ent := engine.transform_new("ThrashEnt", {})
	defer engine.transform_destroy(ent)

	h0 := engine.hot_input_bind(ent, "Jump", "p6a_cb_a", .Pressed, 1, u32(1) << 0, false)
	_  = engine.hot_input_bind(ent, "Jump", "p6a_cb_b", .Pressed, 2, u32(1) << 1, false)
	_  = engine.hot_input_bind(ent, "Jump", "p6a_cb_c", .Pressed, 3, u32(1) << 2, false)
	for i in 0 ..< 500 {
		engine.hot_input_set_mask(ent, u32(1) << u32(i % 3))
		_ = engine.hot_input_set_active(h0, (i & 1) == 0)
	}
	tel_pre := engine.hot_input_telemetry()
	testing.expectf(t, tel_pre.trim_passes == 0,
		"T7: 500 mask/mute mutations with no dispatch MUST trigger 0 trim passes (lazy!), got %d", tel_pre.trim_passes)

	engine.hot_input_set_mask(ent, u32(1) << 2)
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Jump", true, false, false)
	tel_one := engine.hot_input_telemetry()
	testing.expectf(t, tel_one.trim_passes == 1 && _p6a_count_tag(_TAG_C) == 1,
		"T7: first dispatch must trigger exactly 1 trim pass and fire tag C (trims=%d C=%d)",
		tel_one.trim_passes, _p6a_count_tag(_TAG_C))

	for _ in 0 ..< 10 {
		_ = engine.hot_input_dispatch_action("Jump", true, false, false)
	}
	tel_steady := engine.hot_input_telemetry()
	testing.expectf(t, tel_steady.trim_passes == 1,
		"T7: 10 clean dispatches must NOT re-trim (expected 1, got %d)", tel_steady.trim_passes)

	// 2. Dead-entity auto-pruning across discrete AND Move channels
	engine.hot_input_reset_all()
	ents: [5]engine.Transform_Handle
	for i in 0 ..< 5 {
		ents[i] = engine.transform_new(fmt.tprintf("PruneEnt_%d", i), {})
		_ = engine.hot_input_bind(ents[i], "Jump", "p6a_cb_a", .Pressed, 1, 0, true)
		_ = engine.hot_input_bind_vector(ents[i], false, "p6a_cb_b", 1, 0, true)
	}
	// Destroy first 3 entities while bound!
	for i in 0 ..< 3 {
		engine.transform_destroy(ents[i])
	}
	defer {
		engine.transform_destroy(ents[3])
		engine.transform_destroy(ents[4])
	}

	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Jump", true, false, false)
	_ = engine.hot_input_dispatch_vector(false, {1, 0})
	tel_prune := engine.hot_input_telemetry()
	testing.expectf(t, tel_prune.dead_slots_pruned == 6,
		"T7: destroying 3 entities x 2 channels MUST prune 6 dead slots, got %d", tel_prune.dead_slots_pruned)
	testing.expectf(t, tel_prune.total_slots == 4,
		"T7: 2 surviving entities x 2 channels must leave 4 total slots, got %d", tel_prune.total_slots)
	testing.expectf(t, _p6a_count_tag(_TAG_A) == 2 && _p6a_count_tag(_TAG_B) == 2,
		"T7: surviving 2 entities must both fire cleanly (A=%d B=%d)", _p6a_count_tag(_TAG_A), _p6a_count_tag(_TAG_B))

	// 3. 253+ Discrete Action Cap Overflow (must NOT OOB or corrupt Move=254 / Look=255!)
	engine.hot_input_reset_all()
	for i in 1 ..= 260 {
		nm := fmt.tprintf("CapAct_%03d", i)
		id := engine.hot_input_intern_action(nm)
		if i <= 253 {
			testing.expectf(t, id == u8(i), "T7: action #%d must intern to id %d, got %d", i, i, id)
		} else {
			testing.expectf(t, id == 0, "T7: overflow action #%d MUST return 0 safely, got %d", i, id)
		}
	}
	testing.expectf(t, engine.hot_input_intern_action("CapAct_001") == 1, "T7: existing lookup works at full cap")
	testing.expectf(t, engine.hot_input_intern_action("CapAct_253") == 253, "T7: id 253 lookup works at full cap")
	testing.expectf(t, engine.hot_input_bind(ent, "CapAct_259", "p6a_cb_a") == 0,
		"T7: hot_input_bind for 254th+ distinct action MUST return 0 cleanly")
	tel_cap := engine.hot_input_telemetry()
	testing.expectf(t, tel_cap.interned_actions == 253,
		"T7: interned_actions must cap at 253, got %d", tel_cap.interned_actions)

	// Move (254) and Look (255) remain completely operational even when discrete cap is full!
	h_mv := engine.hot_input_bind_vector(ent, false, "p6a_cb_d", 1, 0, false)
	h_lk := engine.hot_input_bind_vector(ent, true,  "p6a_cb_e", 1, 0, false)
	testing.expect(t, h_mv != 0 && h_lk != 0 && engine.hot_input_has_look_listeners(),
		"T7: Move(254) & Look(255) must work when 253 discrete actions are full")
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_vector(false, {0, 1})
	_ = engine.hot_input_dispatch_vector(true,  {0.2, -0.1})
	testing.expectf(t, _p6a_count_tag(_TAG_D) == 1 && _p6a_count_tag(_TAG_E) == 1,
		"T7: Move & Look dispatch must fire cleanly at 253-action cap (D=%d E=%d)",
		_p6a_count_tag(_TAG_D), _p6a_count_tag(_TAG_E))
}

// =============================================================================
// TEST 8: Re-entrancy Torture (Dispatch, Flush, Flush-in-Dispatch & Park Swap)
// =============================================================================
@(test)
test_p6a_rt_08_reentrancy_torture_dispatch_flush_and_swap :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	psg := _p6a_ps_guard_begin()
	defer _p6a_ps_guard_end(&psg)

	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)
	defer engine.visual_script_reset_runtime_state()

	_p6a_register_test_procs()
	ent := engine.transform_new("ReentEnt", {})
	defer engine.transform_destroy(ent)

	// --- 8A: Re-entrancy inside hot_input_dispatch_action (swap + set_mask + unbind + 40x bind realloc!) ---
	engine.hot_input_reset_all()
	_p6a_log_reset()
	_p6a_reent = {}
	_p6a_reent.ent = ent
	_p6a_reent.extra_bind_count = 40

	_                  = engine.hot_input_bind(ent, "Jump", "p6a_cb_reent_mutator", .Pressed, 10, 0, true)
	_                  = engine.hot_input_bind(ent, "Jump", "p6a_cb_reent_sibling", .Pressed,  5, 0, true)
	_p6a_reent.h_to_swap   = engine.hot_input_bind(ent, "Jump", "p6a_cb_a", .Pressed, 3, 0, true)
	_p6a_reent.h_to_unbind = engine.hot_input_bind(ent, "Jump", "p6a_cb_b", .Pressed, 2, 0, true)

	_ = engine.hot_input_dispatch_action("Jump", true, false, false)
	testing.expectf(t, _p6a_count_tag(_TAG_REENT_MUT) == 1 && _p6a_count_tag(_TAG_REENT_SIB) == 1,
		"8A: re-entrant swap+mask+unbind+40x bind MUST not crash or drop sibling (mut=%d sib=%d)",
		_p6a_count_tag(_TAG_REENT_MUT), _p6a_count_tag(_TAG_REENT_SIB))
	testing.expectf(t, engine.hot_input_get_mask(ent) == 0x0000_000F,
		"8A: re-entrant set_mask must persist (got 0x%x)", engine.hot_input_get_mask(ent))
	// Subsequent dispatch reflects all 40 new bindings + swapped proc + unbound proc!
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Jump", true, false, false)
	testing.expectf(t, _p6a_count_tag(_TAG_F) == 1 && _p6a_count_tag(_TAG_A) == 0 &&
		_p6a_count_tag(_TAG_B) == 0 && _p6a_count_tag(_TAG_E) == 40,
		"8A: post-reentrancy bucket state must reflect swap(A->F), unbind(B), and 40x bind(E) (A=%d B=%d E=%d F=%d)",
		_p6a_count_tag(_TAG_A), _p6a_count_tag(_TAG_B), _p6a_count_tag(_TAG_E), _p6a_count_tag(_TAG_F))

	// --- 8B: Re-entrancy inside standalone hot_input_flush_stolen_latches (unbind + 32x bind realloc!) ---
	engine.hot_input_reset_all()
	_p6a_log_reset()
	_p6a_reent = {}
	_p6a_reent.ent = ent
	_p6a_reent.extra_bind_count = 32
	h_f1 := engine.hot_input_bind(ent, "Duck", "p6a_cb_reent_flush_cancel", .Both, 1, 0, false)
	_ = engine.hot_input_dispatch_action("Duck", true, false, true)
	_p6a_reent.h_to_unbind = h_f1
	// Steal with higher priority, then flush standalone
	_ = engine.hot_input_bind(ent, "Duck", "p6a_cb_a", .Pressed, 10, 0, false)
	_p6a_log_reset()
	c8b := engine.hot_input_flush_stolen_latches()
	testing.expectf(t, c8b == 1 && _p6a_count_tag_pressed(_TAG_REENT_FLSH, false) == 1,
		"8B: standalone flush cancel with re-entrant unbind + 32x bind must succeed cleanly (c=%d f=%d)",
		c8b, _p6a_count_tag_pressed(_TAG_REENT_FLSH, false))

	// --- 8C: Re-entrancy inside hot_input_swap(h, "") park-to-nil cancel callback! ---
	// Deterministic proof of pointer-invalidation bug at hot_input_table.odin:518-535:
	// b.slots = [h_earlier (idx 0), h_park (idx 1), h_innocent (idx 2)].
	// When h_park parks, its cancel callback unbinds h_earlier -> shifts b.slots left by 1 ->
	// `s.proc_slot = 0` overwrites h_innocent (now at idx 1) and leaves h_park UNPARKED at idx 0!
	engine.hot_input_reset_all()
	_p6a_log_reset()
	_p6a_reent = {}
	h_earlier  := engine.hot_input_bind(ent, "Walk_Action", "p6a_cb_a", .Both, 1, 0, true)
	h_park     := engine.hot_input_bind(ent, "Walk_Action", "p6a_cb_reent_park_cancel", .Both, 1, 0, true)
	h_innocent := engine.hot_input_bind(ent, "Walk_Action", "p6a_cb_c", .Pressed, 1, 0, true)
	testing.expect(t, h_earlier != 0 && h_park != 0 && h_innocent != 0, "8C: setup binds")
	_ = engine.hot_input_dispatch_action("Walk_Action", true, false, true)
	_p6a_reent.h_to_unbind = h_earlier

	_p6a_log_reset()
	testing.expect(t, engine.hot_input_swap(h_park, ""), "8C: park-to-nil must return true")
	testing.expectf(t, _p6a_count_tag_pressed(_TAG_REENT_PARK, false) == 1, "8C: cancel delivered once")

	// Now press Walk_Action: h_park MUST be parked (0 fires) AND h_innocent MUST STILL BE ALIVE (1 fire)!
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("Walk_Action", true, false, false)
	testing.expectf(t, _p6a_count_tag(_TAG_REENT_PARK) == 0,
		"8C BUG: hot_input_swap(h_park, \"\") left h_park UNPARKED after re-entrant unbind shifted b.slots (dangling &s at hot_input_table.odin:518-535)! fires=%d",
		_p6a_count_tag(_TAG_REENT_PARK))
	testing.expectf(t, _p6a_count_tag(_TAG_C) == 1,
		"8C BUG: hot_input_swap(h_park, \"\") CORRUPTED innocent sibling h_innocent and parked it instead! fires=%d",
		_p6a_count_tag(_TAG_C))

	// --- 8D: Re-entrancy inside flush called at the top of hot_input_dispatch_action ---
	// At hot_input_table.odin:813-828, if the cancel callback inside _hot_in_flush_stolen_latches_for_bucket
	// mutates the SAME bucket (e.g. mutes the higher-prio slot h_hi), dispatch does NOT re-trim and still
	// dispatches the muted h_hi (and if callback calls unbind, active_count > len(b.slots) OOB-panics!).
	engine.hot_input_reset_all()
	_p6a_log_reset()
	_p6a_reent = {}
	_    = engine.hot_input_bind(ent, "ToggleMenu", "p6a_cb_reent_flush_cancel", .Both, 1, 0, false)
	h_hi := engine.hot_input_bind(ent, "ToggleMenu", "p6a_cb_d", .Pressed, 10, 0, false)
	testing.expect(t, engine.hot_input_set_active(h_hi, false), "8D: initially mute h_hi")
	_ = engine.hot_input_dispatch_action("ToggleMenu", true, false, true) // latches low slot

	// Re-enable h_hi -> bucket is now BOTH dirty AND latched.
	// When dispatch_action flushes the stolen latch, the cancel callback mutes h_hi again!
	testing.expect(t, engine.hot_input_set_active(h_hi, true), "8D: re-enable h_hi to trigger stolen-latch flush inside dispatch")
	_p6a_reent.h_to_mute = h_hi
	_p6a_log_reset()
	_ = engine.hot_input_dispatch_action("ToggleMenu", true, false, false)
	testing.expectf(t, _p6a_count_tag_pressed(_TAG_REENT_FLSH, false) == 1, "8D: cancel fired inside dispatch")
	testing.expectf(t, _p6a_count_tag(_TAG_D) == 0,
		"8D BUG: cancel callback muted h_hi during pre-dispatch flush, but hot_input_dispatch_action did NOT re-trim dirty_actions[aid] before snapshotting b.slots[:active_count]! muted h_hi fired %d times",
		_p6a_count_tag(_TAG_D))
}

// =============================================================================
// TEST 9: Make_Array("hot.Hot_Input_Desc") + Bind_Input_Batch Full Round-Trip
//         + Real `odin check -vet-unused` + Live Tier-1 VM Execution
// =============================================================================
@(test)
test_p6a_rt_09_bind_input_batch_make_array_v2_odin_check_lift_and_live_vm :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	psg := _p6a_ps_guard_begin()
	defer _p6a_ps_guard_end(&psg)

	eng_r := engine.engine_root(context.temp_allocator)
	tmp_dir, _ := filepath.join({eng_r, "builds", "_redteam_p6a_batch_vm"}, context.temp_allocator)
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

	g: engine.Visual_Graph
	g.name = strings.clone("p6a_batch_rt")
	defer engine.vg_destroy_graph(&g)

	u_init  := engine.vg_add_node(&g, .Event_Init, {0, 0})
	u_arr   := engine.vg_add_node(&g, .Make_Array, {180, 120}, "hot.Hot_Input_Desc")
	u_batch := engine.vg_add_node(&g, .Bind_Input_Batch, {420, 0})

	an := engine.vg_find_node(&g, u_arr)
	testing.expect(t, an != nil, "T9: Make_Array node must exist")
	if an == nil do return

	Row_Spec :: struct {
		act: string,
		tp:  string,
		ed:  hot.Hot_Trigger_Edge,
		pri: u8,
		msk: u32,
		pt:  bool,
	}
	rows := [?]Row_Spec{
		{"Jump",        "On_Jump",   .Pressed,  1, 0, false},
		{"Jump",        "On_Relic",  .Pressed,  3, 0, true},
		{"Dash_Action", "On_Sprint", .Both,     2, 1, false},
		{"Duck",        "On_Charge", .Held,     4, 0, false},
		{"Walk_Action", "On_Rel",    .Released, 0, 0, false},
		{"Move",        "On_Move",   .Held,     1, 0, false},
		{"Look",        "On_Look",   .Held,     1, 0, false},
	}

	engine.vg_configure_make_array(&g, an, "hot.Hot_Input_Desc", len(rows))
	for r, ri in rows {
		if an.inputs[ri].default_str != "" do delete(an.inputs[ri].default_str)
		an.inputs[ri].default_str = engine.vg_format_input_desc_row(r.act, r.tp, r.ed, r.pri, r.msk, r.pt, context.allocator)
	}
	append(&g.wires, engine.VG_Wire{from_uid = u_init, from_pin = 0, to_uid = u_batch, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = u_arr,  from_pin = 0, to_uid = u_batch, to_pin = 1})

	// Add Custom_Proc_Entry nodes with unique HUD prints for each target_proc
	for r, ri in rows {
		u_ev := engine.vg_add_node(&g, .Custom_Proc_Entry, {0, f32(280 + ri * 120)}, r.tp)
		u_pr := engine.vg_add_node(&g, .Print_String, {240, f32(280 + ri * 120)}, fmt.tprintf("HIT_%s", r.tp))
		if pn := engine.vg_find_node(&g, u_pr); pn != nil {
			pn.owner_proc = strings.clone(r.tp)
		}
		append(&g.wires, engine.VG_Wire{from_uid = u_ev, from_pin = 1, to_uid = u_pr, to_pin = 0})
	}

	// 1. Transpile V2 Clean .odin + real bundled `odin check -vet-unused`
	odin_v2 := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "p6a_batch_rt")
	testing.expectf(t, strings.contains(odin_v2, "hot.bind_inputs(self, []hot.Hot_Input_Desc{"),
		"T9: V2 transpile must emit hot.bind_inputs(self, []hot.Hot_Input_Desc{...}):\n%s", odin_v2)
	testing.expectf(t, strings.contains(odin_v2, "edge = .Held") && strings.contains(odin_v2, "edge = .Both") &&
		strings.contains(odin_v2, "edge = .Released") && strings.contains(odin_v2, "passthrough = true") &&
		strings.contains(odin_v2, "state_mask = 1"),
		"T9: V2 transpile must emit .Held, .Both, .Released, passthrough=true, state_mask=1:\n%s", odin_v2)

	ok_chk, chk_log := _p6a_real_odin_check("batch_v2", odin_v2, context.temp_allocator)
	testing.expectf(t, ok_chk, "T9: Clean V2 Bind_Input_Batch script MUST pass real odin check -vet-unused:\n%s\n\nSource:\n%s",
		chk_log, odin_v2)

	// 2. Lift .odin -> Visual_Graph via vg_lift_odin_source_to_graph (1:1 Make_Array + Bind_Input_Batch!)
	g2: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g2)
	diags, ok_lift := engine.vg_lift_odin_source_to_graph(&g2, odin_v2, "p6a_batch_rt", context.temp_allocator)
	testing.expectf(t, ok_lift && len(diags) == 0, "T9: lifting V2 batch script must succeed (ok=%v diags=%d)", ok_lift, len(diags))

	arr2:   ^engine.VG_Node = nil
	batch2: ^engine.VG_Node = nil
	for &n in g2.nodes {
		if n.kind == .Make_Array && arr2 == nil do arr2 = &n
		if n.kind == .Bind_Input_Batch && batch2 == nil do batch2 = &n
	}
	testing.expect(t, arr2 != nil && batch2 != nil, "T9: lifted graph must contain Make_Array and Bind_Input_Batch")
	if arr2 != nil && batch2 != nil {
		testing.expectf(t, arr2.target_var_or_type == "hot.Hot_Input_Desc",
			"T9: lifted Make_Array type must be 'hot.Hot_Input_Desc', got %q", arr2.target_var_or_type)
		testing.expectf(t, len(arr2.inputs) == len(rows),
			"T9: lifted Make_Array must have %d rows, got %d", len(rows), len(arr2.inputs))
		wired_ok := false
		for w in g2.wires {
			if w.from_uid == arr2.uid && w.from_pin == 0 && w.to_uid == batch2.uid && w.to_pin == 1 {
				wired_ok = true
			}
		}
		testing.expect(t, wired_ok, "T9: lifted Make_Array:0 must be wired into Bind_Input_Batch:1")

		for r, ri in rows {
			if ri >= len(arr2.inputs) do break
			act, tp, ed, pri, msk, pt := engine.vg_parse_input_desc_row(arr2.inputs[ri].default_str)
			testing.expectf(t, act == r.act && tp == r.tp && ed == r.ed && msk == r.msk && pt == r.pt,
				"T9: row[%d] mismatch after lift: want (%q,%q,%v,msk=%d,pt=%v) got (%q,%q,%v,msk=%d,pt=%v)",
				ri, r.act, r.tp, r.ed, r.msk, r.pt, act, tp, ed, msk, pt)
			testing.expectf(t, pri == r.pri,
				"T9 BUG: row[%d] (%q) priority CORRUPTED on transpile->lift round-trip! want %d, got %d (transpiler omits priority=0 while lifter defaults missing priority to 1!)",
				ri, r.act, r.pri, pri)
		}
	}

	// 3. Live Tier-1 VM Execution via VisualScriptRunner (`Event_Init -> Bind_Input_Batch -> hot_input_table`)
	b3_bytes := engine.vg_serialize_bodin_v3(&g, {}, 1.0, 0, context.temp_allocator)
	bodin_path, _ := filepath.join({tmp_dir, "p6a_batch_rt.bodin"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(bodin_path, b3_bytes) == nil, "T9: write .bodin")

	ent := engine.transform_new("BatchRunnerEnt", {})
	defer engine.transform_destroy(ent)
	_, raw_r := engine.transform_add_comp(ent, .VisualScriptRunner)
	runner := cast(^engine.VisualScriptRunner)raw_r
	if runner.graph_path != "" do delete(runner.graph_path)
	if runner.compiled_proc_name != "" do delete(runner.compiled_proc_name)
	runner.graph_path         = strings.clone(bodin_path)
	runner.compiled_proc_name = strings.clone("")
	runner.live_preview       = false
	runner.init_fired         = false

	engine.debug_print_hud_clear()
	engine.visual_script_runners_tick(1.0 / 60.0)
	testing.expectf(t, engine.hot_input_active_discrete_binding_count() == 5,
		"T9: Tier-1 Event_Init Bind_Input_Batch must bind 5 discrete rows, got %d",
		engine.hot_input_active_discrete_binding_count())
	testing.expect(t, engine.hot_input_has_look_listeners(),
		"T9: Tier-1 Event_Init Bind_Input_Batch must bind Look vector channel")

	// Fire Jump -> BOTH On_Relic (pt prio 3) and On_Jump (prio 1) execute!
	_ = engine.hot_input_dispatch_action("Jump", true, false, false)
	testing.expectf(t, _p6a_hud_count_containing("HIT_On_Relic") == 1 && _p6a_hud_count_containing("HIT_On_Jump") == 1,
		"T9: firing Jump must invoke Blueprint On_Relic and On_Jump (relic=%d jump=%d)",
		_p6a_hud_count_containing("HIT_On_Relic"), _p6a_hud_count_containing("HIT_On_Jump"))

	// Fire Charge (.Held) -> On_Charge executes!
	_ = engine.hot_input_dispatch_action("Duck", false, false, true)
	testing.expectf(t, _p6a_hud_count_containing("HIT_On_Charge") == 1,
		"T9: firing held Duck must invoke Blueprint On_Charge, got %d", _p6a_hud_count_containing("HIT_On_Charge"))

	// Fire Dash_Action (mask = 1): blocked before flag, executes after set_flag_bit(ent, 1)!
	_ = engine.hot_input_dispatch_action("Dash_Action", true, false, false)
	testing.expectf(t, _p6a_hud_count_containing("HIT_On_Sprint") == 0,
		"T9: masked Dash_Action must NOT execute before mask bit 0 is set")
	engine.hot_input_set_flag_bit(ent, 1)
	_ = engine.hot_input_dispatch_action("Dash_Action", true, false, false)
	testing.expectf(t, _p6a_hud_count_containing("HIT_On_Sprint") == 1,
		"T9: masked Dash_Action MUST execute once mask bit 0 is set")

	// Fire Move & Look vector channels -> On_Move & On_Look execute!
	_ = engine.hot_input_dispatch_vector(false, {1, 0})
	_ = engine.hot_input_dispatch_vector(true,  {0.1, 0.2})
	testing.expectf(t, _p6a_hud_count_containing("HIT_On_Move") == 1 && _p6a_hud_count_containing("HIT_On_Look") == 1,
		"T9: Move & Look vector dispatch must invoke Blueprint On_Move & On_Look (move=%d look=%d)",
		_p6a_hud_count_containing("HIT_On_Move"), _p6a_hud_count_containing("HIT_On_Look"))
}

// =============================================================================
// TEST 10: Reusable Generic Make_Array (f32, [3]f32, string, POD struct)
//          Mutation + Wire Remapping + V1/V2 Transpile + Real odin check
// =============================================================================
@(test)
test_p6a_rt_10_reusable_make_array_mutations_transpile_and_odin_check :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Mutation & wire preservation (`vg_configure_make_array`, `add_element`, `remove_element` down to 0)
	gm: engine.Visual_Graph
	gm.name = strings.clone("p6a_ma_mut")
	defer engine.vg_destroy_graph(&gm)

	u_l0 := engine.vg_add_node(&gm, .Make_Literal, {0, 0})
	u_l1 := engine.vg_add_node(&gm, .Make_Literal, {0, 60})
	u_l2 := engine.vg_add_node(&gm, .Make_Literal, {0, 120})
	engine.vg_find_node(&gm, u_l0).inputs[0].default_f32 = 10.0
	engine.vg_find_node(&gm, u_l1).inputs[0].default_f32 = 20.0
	engine.vg_find_node(&gm, u_l2).inputs[0].default_f32 = 30.0

	u_ma := engine.vg_add_node(&gm, .Make_Array, {240, 0}, "f32")
	man  := engine.vg_find_node(&gm, u_ma)
	engine.vg_configure_make_array(&gm, man, "f32", 3)
	append(&gm.wires, engine.VG_Wire{from_uid = u_l0, from_pin = 0, to_uid = u_ma, to_pin = 0})
	append(&gm.wires, engine.VG_Wire{from_uid = u_l1, from_pin = 0, to_uid = u_ma, to_pin = 1})
	append(&gm.wires, engine.VG_Wire{from_uid = u_l2, from_pin = 0, to_uid = u_ma, to_pin = 2})

	// Remove middle element [1] -> wire from u_l1 deleted, wire from u_l2 shifted to pin 1!
	engine.vg_make_array_remove_element(&gm, man, 1)
	testing.expectf(t, len(man.inputs) == 2 && man.inputs[0].name == "[0]" && man.inputs[1].name == "[1]",
		"T10: remove middle must re-index inputs to [0], [1], got len=%d", len(man.inputs))
	testing.expectf(t, len(gm.wires) == 2, "T10: wire to removed pin [1] must be pruned, got %d wires", len(gm.wires))
	has_l0_p0, has_l2_p1 := false, false
	for w in gm.wires {
		if w.from_uid == u_l0 && w.to_uid == u_ma && w.to_pin == 0 do has_l0_p0 = true
		if w.from_uid == u_l2 && w.to_uid == u_ma && w.to_pin == 1 do has_l2_p1 = true
	}
	testing.expect(t, has_l0_p0 && has_l2_p1, "T10: removing element [1] must remap wire [2] -> [1]")

	// Add element -> [2]
	engine.vg_make_array_add_element(&gm, man)
	testing.expectf(t, len(man.inputs) == 3 && man.inputs[2].name == "[2]", "T10: add element appends [2]")

	// Remove down to 0 elements + out-of-bounds safety
	engine.vg_make_array_remove_element(&gm, man, 2)
	engine.vg_make_array_remove_element(&gm, man, 0)
	engine.vg_make_array_remove_element(&gm, man, 0)
	engine.vg_make_array_remove_element(&gm, man, 0)  // OOB on empty
	engine.vg_make_array_remove_element(&gm, man, -1) // negative OOB
	testing.expectf(t, len(man.inputs) == 0 && len(man.outputs) == 1 && len(gm.wires) == 0,
		"T10: removing down to 0 must leave 0 inputs, 1 Array output, 0 wires (in=%d out=%d w=%d)",
		len(man.inputs), len(man.outputs), len(gm.wires))

	// 2. V2 AND V1 Transpile + real `odin check -vet-unused` for f32 (wired+default+empty), [3]f32, string (quotes/pipes/backslashes), POD struct!
	g: engine.Visual_Graph
	g.name = strings.clone("p6a_generic_arr")
	defer engine.vg_destroy_graph(&g)

	// Declare POD struct `Waypoint :: struct { pos: [3]f32, wait: f32 }`
	wp_fields := make([dynamic]engine.VG_Struct_Field)
	append(&wp_fields, engine.VG_Struct_Field{name = strings.clone("pos"),  pin_type = .Vec3})
	append(&wp_fields, engine.VG_Struct_Field{name = strings.clone("wait"), pin_type = .Float})
	append(&g.structs, engine.VG_Struct_Decl{name = strings.clone("Waypoint"), fields = wp_fields})

	// State sink variables (Slice containers) so Make_Array outputs are genuinely type-checked by `odin check`!
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("Floats"),    pin_type = .Float,      container_kind = .Slice, is_array = true})
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("EmptyF"),    pin_type = .Float,      container_kind = .Slice, is_array = true})
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("Points"),    pin_type = .Vec3,       container_kind = .Slice, is_array = true})
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("Labels"),    pin_type = .String,     container_kind = .Slice, is_array = true, custom_type_name = strings.clone("string")})
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("Waypoints"), pin_type = .Struct_Val, container_kind = .Slice, is_array = true, custom_type_name = strings.clone("Waypoint")})

	u_init := engine.vg_add_node(&g, .Event_Init, {0, 0})

	// f32 array: [wired 9.5, literal 2.25]
	u_lit  := engine.vg_add_node(&g, .Make_Literal, {0, 140})
	engine.vg_find_node(&g, u_lit).inputs[0].default_f32 = 9.5
	u_af   := engine.vg_add_node(&g, .Make_Array, {180, 140}, "f32")
	engine.vg_find_node(&g, u_af).inputs[1].default_f32 = 2.25
	u_sf   := engine.vg_add_node(&g, .Set_Variable, {380, 0}, "Floats")
	append(&g.wires, engine.VG_Wire{from_uid = u_lit,  from_pin = 0, to_uid = u_af, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = u_af,   from_pin = 0, to_uid = u_sf, to_pin = 1})
	append(&g.wires, engine.VG_Wire{from_uid = u_init, from_pin = 0, to_uid = u_sf, to_pin = 0})

	// Empty f32 array: []f32{}
	u_ae   := engine.vg_add_node(&g, .Make_Array, {180, 220}, "f32")
	engine.vg_configure_make_array(&g, engine.vg_find_node(&g, u_ae), "f32", 0)
	u_se   := engine.vg_add_node(&g, .Set_Variable, {580, 0}, "EmptyF")
	append(&g.wires, engine.VG_Wire{from_uid = u_ae, from_pin = 0, to_uid = u_se, to_pin = 1})
	append(&g.wires, engine.VG_Wire{from_uid = u_sf, from_pin = 0, to_uid = u_se, to_pin = 0})

	// [3]f32 array
	u_av   := engine.vg_add_node(&g, .Make_Array, {180, 300}, "[3]f32")
	av_n   := engine.vg_find_node(&g, u_av)
	av_n.inputs[0].default_vec3 = {1, 2, 3}
	av_n.inputs[1].default_vec3 = {4, 5, 6}
	u_sv   := engine.vg_add_node(&g, .Set_Variable, {780, 0}, "Points")
	append(&g.wires, engine.VG_Wire{from_uid = u_av, from_pin = 0, to_uid = u_sv, to_pin = 1})
	append(&g.wires, engine.VG_Wire{from_uid = u_se, from_pin = 0, to_uid = u_sv, to_pin = 0})

	// string array with quotes, pipes & backslashes!
	u_as   := engine.vg_add_node(&g, .Make_Array, {180, 380}, "string")
	as_n   := engine.vg_find_node(&g, u_as)
	as_n.inputs[0].default_str = strings.clone(`alpha "quoted" | pipe`)
	as_n.inputs[1].default_str = strings.clone(`C:\dir\sub\file.odin`)
	u_ss   := engine.vg_add_node(&g, .Set_Variable, {980, 0}, "Labels")
	append(&g.wires, engine.VG_Wire{from_uid = u_as, from_pin = 0, to_uid = u_ss, to_pin = 1})
	append(&g.wires, engine.VG_Wire{from_uid = u_sv, from_pin = 0, to_uid = u_ss, to_pin = 0})

	// POD struct array (`[]Waypoint`) with 1 wired Make_Struct + 1 unwired default `Waypoint{}`
	u_ms   := engine.vg_add_node(&g, .Make_Struct, {0, 480}, "Waypoint")
	if msn := engine.vg_find_node(&g, u_ms); msn != nil && len(msn.inputs) >= 2 {
		msn.inputs[0].default_vec3 = {7, 8, 9}
		msn.inputs[1].default_f32  = 1.5
	}
	u_ap   := engine.vg_add_node(&g, .Make_Array, {180, 480}, "Waypoint")
	u_sp   := engine.vg_add_node(&g, .Set_Variable, {1180, 0}, "Waypoints")
	append(&g.wires, engine.VG_Wire{from_uid = u_ms, from_pin = 0, to_uid = u_ap, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = u_ap, from_pin = 0, to_uid = u_sp, to_pin = 1})
	append(&g.wires, engine.VG_Wire{from_uid = u_ss, from_pin = 0, to_uid = u_sp, to_pin = 0})

	// Check V2 Clean .odin
	v2_src := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "p6a_generic_arr")
	testing.expectf(t, strings.contains(v2_src, "[]f32{}") && strings.contains(v2_src, "[]f32{9.5, 2.25}"),
		"T10-V2: must emit empty []f32{} and wired/default []f32{9.5, 2.25}:\n%s", v2_src)
	testing.expectf(t, strings.contains(v2_src, "[]Waypoint{"),
		"T10-V2: must emit []Waypoint{...}:\n%s", v2_src)
	ok_v2, log_v2 := _p6a_real_odin_check("generic_ma_v2", v2_src, context.temp_allocator)
	testing.expectf(t, ok_v2, "T10-V2: Generic Make_Array V2 .odin MUST pass real odin check -vet-unused:\n%s\n\nSource:\n%s", log_v2, v2_src)

	// 3. Bind_Input_Batch `Bound` output pin (pin 1, .Int) wired to State variable in V2!
	gb: engine.Visual_Graph
	gb.name = strings.clone("p6a_batch_out")
	defer engine.vg_destroy_graph(&gb)
	append(&gb.variables, engine.VG_Var_Decl{name = strings.clone("BoundCount"), pin_type = .Int})
	bi := engine.vg_add_node(&gb, .Event_Init, {0, 0})
	ba := engine.vg_add_node(&gb, .Make_Array, {180, 120}, "hot.Hot_Input_Desc")
	bb := engine.vg_add_node(&gb, .Bind_Input_Batch, {360, 0})
	bs := engine.vg_add_node(&gb, .Set_Variable, {580, 0}, "BoundCount")
	append(&gb.wires, engine.VG_Wire{from_uid = bi, from_pin = 0, to_uid = bb, to_pin = 0})
	append(&gb.wires, engine.VG_Wire{from_uid = ba, from_pin = 0, to_uid = bb, to_pin = 1})
	append(&gb.wires, engine.VG_Wire{from_uid = bb, from_pin = 0, to_uid = bs, to_pin = 0})
	append(&gb.wires, engine.VG_Wire{from_uid = bb, from_pin = 1, to_uid = bs, to_pin = 1}) // Bound -> st.BoundCount!

	v2_bout := vs.transpile_graph_to_clean_v2_odin(&gb, "", context.temp_allocator, "p6a_batch_out")
	ok_bo, log_bo := _p6a_real_odin_check("batch_bound_out", v2_bout, context.temp_allocator)
	testing.expectf(t, ok_bo,
		"T10-BOUND-OUT BUG: wiring Bind_Input_Batch 'Bound' output pin (pin 1) to st.BoundCount MUST emit a bound local var and pass odin check!\n%s\n\nSource:\n%s",
		log_bo, v2_bout)

	// 4. Dragged wire precedence on Make_Array("hot.Hot_Input_Desc")!
	//    When a Get_Variable("CustomDesc") is wired into Make_Array("hot.Hot_Input_Desc") pin [0],
	//    the wire MUST override the inline default_str in BOTH V2 and V1 transpilers!
	gw: engine.Visual_Graph
	gw.name = strings.clone("p6a_desc_wire")
	defer engine.vg_destroy_graph(&gw)
	append(&gw.variables, engine.VG_Var_Decl{name = strings.clone("CustomDesc"), pin_type = .Struct_Val, custom_type_name = strings.clone("hot.Hot_Input_Desc")})
	wi_init  := engine.vg_add_node(&gw, .Event_Init, {0, 0})
	wi_get   := engine.vg_add_node(&gw, .Get_Variable, {0, 120}, "CustomDesc")
	wi_arr   := engine.vg_add_node(&gw, .Make_Array, {200, 120}, "hot.Hot_Input_Desc")
	engine.vg_configure_make_array(&gw, engine.vg_find_node(&gw, wi_arr), "hot.Hot_Input_Desc", 1)
	wi_batch := engine.vg_add_node(&gw, .Bind_Input_Batch, {420, 0})
	append(&gw.wires, engine.VG_Wire{from_uid = wi_init, from_pin = 0, to_uid = wi_batch, to_pin = 0})
	append(&gw.wires, engine.VG_Wire{from_uid = wi_get,  from_pin = 0, to_uid = wi_arr,   to_pin = 0})
	append(&gw.wires, engine.VG_Wire{from_uid = wi_arr,  from_pin = 0, to_uid = wi_batch, to_pin = 1})

	v2_dw := vs.transpile_graph_to_clean_v2_odin(&gw, "", context.temp_allocator, "p6a_desc_wire")
	testing.expectf(t, strings.contains(v2_dw, "st.CustomDesc"),
		"T10-WIRE BUG: dragged wire into Make_Array(\"hot.Hot_Input_Desc\")[0] MUST override inline default_str in V2 transpile (got stale inline literal instead of st.CustomDesc!):\n%s",
		v2_dw)
}

// =============================================================================
// TEST 11: .bodin V2/V3 Serialization, Clipboard & Tier-1 VM Cache Invalidation
// =============================================================================
@(test)
test_p6a_rt_11_bodin_v2_v3_serialization_vm_cache_and_clipboard :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Build graph containing Make_Array("hot.Hot_Input_Desc"), Make_Array("string"), Make_Array("[3]f32"), Make_Array("f32", 0) + Bind_Input_Batch
	g: engine.Visual_Graph
	g.name = strings.clone("p6a_ser_clip")
	defer engine.vg_destroy_graph(&g)

	u_init  := engine.vg_add_node(&g, .Event_Init, {0, 0})
	u_desc  := engine.vg_add_node(&g, .Make_Array, {180, 80}, "hot.Hot_Input_Desc")
	u_batch := engine.vg_add_node(&g, .Bind_Input_Batch, {400, 0})
	u_str   := engine.vg_add_node(&g, .Make_Array, {180, 220}, "string")
	u_vec   := engine.vg_add_node(&g, .Make_Array, {180, 340}, "[3]f32")
	u_emp   := engine.vg_add_node(&g, .Make_Array, {180, 460}, "f32")

	dn := engine.vg_find_node(&g, u_desc)
	engine.vg_configure_make_array(&g, dn, "hot.Hot_Input_Desc", 3)
	delete(dn.inputs[0].default_str); dn.inputs[0].default_str = engine.vg_format_input_desc_row("Jump", "On_Jump", .Held, 63, 7, true, context.allocator)
	delete(dn.inputs[1].default_str); dn.inputs[1].default_str = engine.vg_format_input_desc_row("Fire", "On_Fire", .Both, 0,  0, false, context.allocator)
	delete(dn.inputs[2].default_str); dn.inputs[2].default_str = engine.vg_format_input_desc_row("Move", "On_Move", .Released, 5, 16, true, context.allocator)

	sn := engine.vg_find_node(&g, u_str)
	sn.inputs[0].default_str = strings.clone(`quote "x" | pipe`)
	sn.inputs[1].default_str = strings.clone(`back\slash\nline`)

	vn := engine.vg_find_node(&g, u_vec)
	vn.inputs[0].default_vec3 = {1.5, -2.5, 3.25}
	vn.inputs[1].default_vec3 = {0, 9.0, -4.0}

	en := engine.vg_find_node(&g, u_emp)
	engine.vg_configure_make_array(&g, en, "f32", 0)

	append(&g.wires, engine.VG_Wire{from_uid = u_init, from_pin = 0, to_uid = u_batch, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = u_desc, from_pin = 0, to_uid = u_batch, to_pin = 1})

	verify_roundtrip :: proc(t: ^testing.T, label: string, gr: ^engine.Visual_Graph, u_desc, u_batch, u_str, u_vec, u_emp: int) {
		dn2 := engine.vg_find_node(gr, u_desc)
		bn2 := engine.vg_find_node(gr, u_batch)
		sn2 := engine.vg_find_node(gr, u_str)
		vn2 := engine.vg_find_node(gr, u_vec)
		en2 := engine.vg_find_node(gr, u_emp)
		testing.expectf(t, dn2 != nil && bn2 != nil && sn2 != nil && vn2 != nil && en2 != nil, "%s: all 5 nodes must survive", label)
		if dn2 == nil || bn2 == nil || sn2 == nil || vn2 == nil || en2 == nil do return

		testing.expectf(t, dn2.target_var_or_type == "hot.Hot_Input_Desc" && len(dn2.inputs) == 3 && len(dn2.outputs) == 1,
			"%s: Make_Array(Hot_Input_Desc) type/pins corrupted (t=%q in=%d out=%d)", label, dn2.target_var_or_type, len(dn2.inputs), len(dn2.outputs))
		testing.expectf(t, dn2.outputs[0].container_kind == .Slice && dn2.outputs[0].is_array && dn2.outputs[0].custom_type_name == "hot.Hot_Input_Desc",
			"%s: Make_Array output slice metadata corrupted", label)
		a0, tp0, ed0, p0, m0, pt0 := engine.vg_parse_input_desc_row(dn2.inputs[0].default_str)
		testing.expectf(t, a0 == "Jump" && tp0 == "On_Jump" && ed0 == .Held && p0 == 63 && m0 == 7 && pt0 == true,
			"%s: row[0] corrupted: %q", label, dn2.inputs[0].default_str)
		a1, tp1, ed1, p1, m1, pt1 := engine.vg_parse_input_desc_row(dn2.inputs[1].default_str)
		testing.expectf(t, a1 == "Fire" && tp1 == "On_Fire" && ed1 == .Both && p1 == 0 && m1 == 0 && pt1 == false,
			"%s: row[1] corrupted: %q", label, dn2.inputs[1].default_str)
		testing.expectf(t, len(sn2.inputs) == 2 && sn2.inputs[0].default_str == `quote "x" | pipe` && sn2.inputs[1].default_str == `back\slash\nline`,
			"%s: string Make_Array special chars corrupted: [0]=%q [1]=%q", label, sn2.inputs[0].default_str, sn2.inputs[1].default_str)
		testing.expectf(t, len(vn2.inputs) == 2 && vn2.inputs[0].default_vec3 == ([3]f32{1.5, -2.5, 3.25}),
			"%s: vec3 Make_Array default corrupted: %v", label, vn2.inputs[0].default_vec3)
		testing.expectf(t, en2.target_var_or_type == "f32" && len(en2.inputs) == 0 && len(en2.outputs) == 1,
			"%s: empty f32 Make_Array corrupted (in=%d out=%d)", label, len(en2.inputs), len(en2.outputs))
	}

	// 1. .bodin V3 binary round-trip
	v3_bin := engine.vg_serialize_bodin_v3(&g, {12, 34}, 1.5, 1, context.temp_allocator)
	g_v3: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g_v3)
	_, _, _, ok_v3 := engine.vg_parse_bodin_v3(&g_v3, v3_bin)
	testing.expect(t, ok_v3, "T11: V3 parse must succeed")
	verify_roundtrip(t, "T11-V3", &g_v3, u_desc, u_batch, u_str, u_vec, u_emp)

	// 2. Graph Clipboard copy/paste/duplicate of Make_Array + Bind_Input_Batch (zero alias, zero leak!)
	cb: engine.VG_Graph_Clipboard
	defer engine.vg_destroy_clipboard(&cb)
	copied := engine.vg_copy_nodes_to_clipboard(&g, {u_desc, u_batch}, &cb, context.allocator)
	testing.expectf(t, copied == 2 && len(cb.wires) == 1,
		"T11-CLIP: copy must capture 2 nodes + 1 internal wire (copied=%d wires=%d)", copied, len(cb.wires))

	new_uids := make([dynamic]int, 0, 4, context.temp_allocator)
	pasted := engine.vg_paste_clipboard_into_graph(&g, &cb, {60, 60}, "", &new_uids)
	testing.expectf(t, pasted == 2 && len(new_uids) == 2, "T11-CLIP: paste must insert 2 nodes, got %d", pasted)
	if len(new_uids) == 2 {
		p_arr   := engine.vg_find_node(&g, new_uids[0])
		p_batch := engine.vg_find_node(&g, new_uids[1])
		testing.expect(t, p_arr != nil && p_batch != nil, "T11-CLIP: pasted nodes exist")
		if p_arr != nil && p_batch != nil {
			testing.expectf(t, p_arr.target_var_or_type == "hot.Hot_Input_Desc" && len(p_arr.inputs) == 3,
				"T11-CLIP: pasted Make_Array must preserve type and 3 rows")
			remapped_wire := false
			for w in g.wires {
				if w.from_uid == p_arr.uid && w.from_pin == 0 && w.to_uid == p_batch.uid && w.to_pin == 1 {
					remapped_wire = true
				}
			}
			testing.expect(t, remapped_wire, "T11-CLIP: internal wire Make_Array -> Bind_Input_Batch must remap to pasted UIDs")
			// Mutate original row 0 -> pasted copy MUST NOT change (no string aliasing!)
			orig_dn := engine.vg_find_node(&g, u_desc)
			delete(orig_dn.inputs[0].default_str)
			orig_dn.inputs[0].default_str = strings.clone("MUTATED|X|Pressed|1|0|false")
			testing.expectf(t, p_arr.inputs[0].default_str != orig_dn.inputs[0].default_str,
				"T11-CLIP: pasted Make_Array pins must be deep-cloned without aliasing original")
		}
	}

	// 3. Tier-1 VM Bytecode Cache Invalidation on Make_Array mutations!
	gvm: engine.Visual_Graph
	gvm.name = strings.clone("p6a_vm_cache")
	defer engine.vg_destroy_graph(&gvm)

	vi_init  := engine.vg_add_node(&gvm, .Event_Init, {0, 0})
	vi_arr   := engine.vg_add_node(&gvm, .Make_Array, {180, 80}, "hot.Hot_Input_Desc")
	vi_batch := engine.vg_add_node(&gvm, .Bind_Input_Batch, {400, 0})
	append(&gvm.wires, engine.VG_Wire{from_uid = vi_init, from_pin = 0, to_uid = vi_batch, to_pin = 0})
	append(&gvm.wires, engine.VG_Wire{from_uid = vi_arr,  from_pin = 0, to_uid = vi_batch, to_pin = 1})

	_, r0 := engine.vg_vm_ensure_compiled(&gvm)
	_, r1 := engine.vg_vm_ensure_compiled(&gvm)
	testing.expect(t, r0 && !r1, "T11-VM: initial compile=true, immediate re-check=false")

	// Mutate row default_str -> MUST recompile!
	vn_a := engine.vg_find_node(&gvm, vi_arr)
	delete(vn_a.inputs[0].default_str)
	vn_a.inputs[0].default_str = engine.vg_format_input_desc_row("Duck", "On_Duck", .Held, 9, 0, false, context.allocator)
	_, r2 := engine.vg_vm_ensure_compiled(&gvm)
	testing.expect(t, r2, "T11-VM: mutating Make_Array element default_str MUST invalidate VM cache")

	// Add element -> MUST recompile!
	engine.vg_make_array_add_element(&gvm, vn_a)
	_, r3 := engine.vg_vm_ensure_compiled(&gvm)
	testing.expect(t, r3, "T11-VM: vg_make_array_add_element MUST invalidate VM cache")

	// Remove element -> MUST recompile!
	engine.vg_make_array_remove_element(&gvm, vn_a, 0)
	_, r4 := engine.vg_vm_ensure_compiled(&gvm)
	testing.expect(t, r4, "T11-VM: vg_make_array_remove_element MUST invalidate VM cache")

	// Retype Make_Array between two user POD structs (`StructA` -> `StructB`, SAME count=2 -> both .Struct_Val!):
	// vg_compute_graph_vm_hash MUST hash n.target_var_or_type / custom_type_name!
	engine.vg_configure_make_array(&gvm, vn_a, "StructA", 2)
	_, _ = engine.vg_vm_ensure_compiled(&gvm)
	engine.vg_configure_make_array(&gvm, vn_a, "StructB", 2)
	_, r5 := engine.vg_vm_ensure_compiled(&gvm)
	testing.expect(t, r5,
		"T11-VM BUG: retyping Make_Array from StructA to StructB (same count=2) MUST invalidate VM bytecode cache (vg_compute_graph_vm_hash omits n.target_var_or_type and p.custom_type_name!)")
}

// =============================================================================
// TEST 12: .odin -> Graph Lifting of hot.bind_inputs / bind_input / bind_move /
//          bind_look / swap_input / []f32 & Local-Enum Mask Preservation!
// =============================================================================
@(test)
test_p6a_rt_12_odin_to_graph_lifting_hot_input_apis_and_generic_make_array :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 12A. Positional + named Hot_Input_Desc rows in hot.bind_inputs with .Held / .Released / .Both / priority=0
	src_pos := `package p6a_lift_pos
import hot "haati:engine/hot_api"

@(event = "init")
on_init :: proc(self: hot.Hot_Entity) {
	_ = hot.bind_inputs(self, []hot.Hot_Input_Desc{
		{"Jump", "On_Jump", 3, .Held, 12, true, 0},
		{action = "Fire", target_proc = "On_Fire", edge = .Both, priority = 5, state_mask = 8, passthrough = false},
	})
}

@(event = "custom")
On_Jump :: proc() {
	hot.print("j")
}

@(event = "custom")
On_Fire :: proc() {
	hot.print("f")
}
`
	ok_in1, log_in1 := _p6a_real_odin_check("lift_pos_in", src_pos, context.temp_allocator)
	testing.expectf(t, ok_in1, "12A: test input src_pos must itself be valid Odin:\n%s", log_in1)

	g1: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g1)
	d1, ok1 := engine.vg_lift_odin_source_to_graph(&g1, src_pos, "p6a_lift_pos", context.temp_allocator)
	testing.expectf(t, ok1 && len(d1) == 0, "12A: lift positional+named bind_inputs must succeed")

	ma1: ^engine.VG_Node = nil
	for &n in g1.nodes do if n.kind == .Make_Array { ma1 = &n; break }
	testing.expect(t, ma1 != nil && len(ma1.inputs) == 2, "12A: must lift 2 Make_Array rows")
	if ma1 != nil && len(ma1.inputs) == 2 {
		a0, t0, e0, p0, m0, pt0 := engine.vg_parse_input_desc_row(ma1.inputs[0].default_str)
		testing.expectf(t, a0 == "Jump" && t0 == "On_Jump" && e0 == .Held && p0 == 12 && m0 == 3 && pt0 == true,
			"12A: positional Hot_Input_Desc row mismatch: %q", ma1.inputs[0].default_str)
		a1, t1, e1, p1, m1, pt1 := engine.vg_parse_input_desc_row(ma1.inputs[1].default_str)
		testing.expectf(t, a1 == "Fire" && t1 == "On_Fire" && e1 == .Both && p1 == 5 && m1 == 8 && pt1 == false,
			"12A: named Hot_Input_Desc row mismatch: %q", ma1.inputs[1].default_str)
	}

	// 12B. Idiomatic Phase 6A local-enum mask expression inside hot.bind_inputs (`state_mask = hot.bit_of(Move_Mode.Ground)`)!
	//      Lifting -> Transpiling back MUST NOT silently drop `state_mask` to `0`!
	src_enum_mask := `package p6a_lift_enum_mask
import hot "haati:engine/hot_api"

Move_Mode :: enum u8 {
	Ground = 0,
	Air    = 1,
}

@(event = "init")
on_init :: proc(self: hot.Hot_Entity) {
	_ = hot.bind_inputs(self, []hot.Hot_Input_Desc{
		{action = "Jump", target_proc = "On_Jump", state_mask = hot.bit_of(Move_Mode.Air), priority = 2},
	})
}

@(event = "custom")
On_Jump :: proc() {
	hot.print("air_jump")
}
`
	ok_em_in, log_em_in := _p6a_real_odin_check("lift_enum_mask_in", src_enum_mask, context.temp_allocator)
	testing.expectf(t, ok_em_in, "12B: test input src_enum_mask must be valid Odin:\n%s", log_em_in)

	g_em: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g_em)
	_, ok_em := engine.vg_lift_odin_source_to_graph(&g_em, src_enum_mask, "p6a_lift_enum_mask", context.temp_allocator)
	testing.expect(t, ok_em, "12B: lift must succeed")
	odin_em_rt := vs.transpile_graph_to_clean_v2_odin(&g_em, "", context.temp_allocator, "p6a_lift_enum_mask")
	// Either the lifter evaluates `hot.bit_of(Move_Mode.Air)` -> `state_mask = 2` OR preserves the expression!
	// Dropping state_mask completely (turning it into 0 / Always-Active) is silent data corruption!
	preserved_mask := strings.contains(odin_em_rt, "state_mask = 2") || strings.contains(odin_em_rt, "hot.bit_of(Move_Mode.Air)")
	testing.expectf(t, preserved_mask,
		"12B BUG: lifting `hot.bind_inputs` with `state_mask = hot.bit_of(Move_Mode.Air)` SILENTLY DROPPED state_mask to 0 (always active)!\nTranspiled:\n%s",
		odin_em_rt)

	// 12C. Lifting + round-trip of `hot.bind_input`, `hot.bind_move`, `hot.bind_look`, `hot.swap_input`, and `[]f32{...}`!
	src_v15 := `package p6a_lift_v15
import hot "haati:engine/hot_api"

State :: struct {
	Handle: hot.Hot_Input_Handle,
	Weights: []f32,
}

@(event = "init")
on_init :: proc(st: ^State, self: hot.Hot_Entity) {
	st.Handle = hot.bind_input(self, "Dash_Action", "On_Dash", .Held, 5)
	_ = hot.bind_move(self, "On_Move", 2)
	_ = hot.bind_look(self, "On_Look", 2)
	_ = hot.swap_input(st.Handle, "On_Dash_V2")
	st.Weights = []f32{1.0, 2.5, 4.0}
}

@(event = "custom")
On_Dash :: proc(st: ^State) {
	hot.print("dash")
}

@(event = "custom")
On_Dash_V2 :: proc(st: ^State) {
	hot.print("dash2")
}

@(event = "custom")
On_Move :: proc(st: ^State) {
	hot.print("move")
}

@(event = "custom")
On_Look :: proc(st: ^State) {
	hot.print("look")
}
`
	ok_v15_in, log_v15_in := _p6a_real_odin_check("lift_v15_in", src_v15, context.temp_allocator)
	testing.expectf(t, ok_v15_in, "12C: test input src_v15 must be valid Odin:\n%s", log_v15_in)

	g_v15: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g_v15)
	d_v15, ok_v15 := engine.vg_lift_odin_source_to_graph(&g_v15, src_v15, "p6a_lift_v15", context.temp_allocator)
	testing.expectf(t, ok_v15 && len(d_v15) == 0, "12C: lift of V15 hot input calls + []f32 must succeed (ok=%v diags=%d)", ok_v15, len(d_v15))

	// Transpile back -> MUST NOT lose ANY call (`bind_input`, `bind_move`, `bind_look`, `swap_input`, `[]f32{1.0, 2.5, 4.0}`)
	// AND MUST STILL COMPILE cleanly under real `odin check -vet-unused`!
	odin_v15_rt := vs.transpile_graph_to_clean_v2_odin(&g_v15, "", context.temp_allocator, "p6a_lift_v15")
	testing.expectf(t,
		strings.contains(odin_v15_rt, "bind_input") &&
		strings.contains(odin_v15_rt, "bind_move") &&
		strings.contains(odin_v15_rt, "bind_look") &&
		strings.contains(odin_v15_rt, "swap_input"),
		"12C BUG: round-trip dropped one or more V15 hot input calls!\nTranspiled:\n%s", odin_v15_rt)
	ok_v15_rt, log_v15_rt := _p6a_real_odin_check("lift_v15_rt", odin_v15_rt, context.temp_allocator)
	testing.expectf(t, ok_v15_rt,
		"12C BUG: round-tripped V15 hot input + []f32 script FAILED real odin check -vet-unused (check st.Handle/st.Weights lifting!):\n%s\n\nTranspiled:\n%s",
		log_v15_rt, odin_v15_rt)
}
