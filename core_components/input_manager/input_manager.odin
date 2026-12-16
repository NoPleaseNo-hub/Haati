package input_manager

// =============================================================================
// HAATI INPUT MANAGER V2 FACADE (`input_manager.odin`)
// =============================================================================
// Thin L4 facade & per-frame dispatcher over L2 `haati:engine`'s unified:
//   - Zero-JSON pure-Odin pinned-`u8` Action Registry (`input_actions.odin`)
//   - 16-Byte `bit_field u16` Hot-Input Table (`hot_input_table.odin`)
//
// Zero duplicate listener lists, zero JSON files, zero per-frame string hashing,
// O(active_bound_actions) bitset-filtered polling (`tzcnt`), real SDL3 Gamepad
// buttons + analog triggers + Left/Right analog sticks, and ONE unified 0..63
// priority ladder shared across native Odin code, hot scripts, and Blueprints.

import "base:intrinsics"
import core "haati:engine/core"
import engine "haati:engine"
import input "haati:engine/input"

// Re-export L2 pinned u8 ID & 4-byte chord types for direct ergonomic use.
Action_ID         :: engine.Action_ID
Input_Source_Kind :: engine.Input_Source_Kind
Input_Mod         :: engine.Input_Mod
Input_Mods        :: engine.Input_Mods
Input_Chord       :: engine.Input_Chord
Input_Action_Def  :: engine.Input_Action_Def

// Default pinned u8 action IDs (matching `input_actions.odin` 1:1).
Action :: enum u8 {
	None         = 0,
	Move_Forward = u8(engine.INPUT_DEFAULT_MOVE_FORWARD),
	Move_Back    = u8(engine.INPUT_DEFAULT_MOVE_BACK),
	Move_Left    = u8(engine.INPUT_DEFAULT_MOVE_LEFT),
	Move_Right   = u8(engine.INPUT_DEFAULT_MOVE_RIGHT),
	Jump         = u8(engine.INPUT_DEFAULT_JUMP),
	Duck         = u8(engine.INPUT_DEFAULT_DUCK),
	Wheel_Up     = u8(engine.INPUT_DEFAULT_WHEEL_UP),
	Wheel_Down   = u8(engine.INPUT_DEFAULT_WHEEL_DOWN),
	ToggleMenu   = u8(engine.INPUT_DEFAULT_TOGGLE_MENU),
	Dash_Action  = u8(engine.INPUT_DEFAULT_DASH),
	Walk_Action  = u8(engine.INPUT_DEFAULT_WALK),
}

// Native callback signatures (dispatched inside the same unified 16-byte `Hot_Input_Table`!).
Action_Callback :: engine.Hot_Input_Native_Action_Cb
Vector_Callback :: engine.Hot_Input_Native_Vector_Cb

Input_Settings :: struct {
	mouse_sensitivity:   f32,
	mouse_yaw_mult:      f32,
	mouse_pitch_mult:    f32,
	gamepad_sensitivity: f32,
	deadzone:            f32,
	trigger_threshold:   f32,
	invert_y:            bool,
}

@(project_settings={name="Input Manager"})
settings := Input_Settings{
	mouse_sensitivity   = 1.0,
	mouse_yaw_mult      = 1.0,
	mouse_pitch_mult    = 1.0,
	gamepad_sensitivity = 1.0,
	deadzone            = 0.15,
	trigger_threshold   = engine.INPUT_TRIGGER_THRESHOLD,
	invert_y            = false,
}

@(private = "file") _game_mouse_captured:             bool = false
@(private = "file") _mouse_unlocked_by_escape:        bool = false
@(private = "file") _ui_overlay_blocks_mouse_capture: bool = false
@(private = "file") _last_dt:                         f32  = 1.0 / 60.0

set_ui_overlay_mouse_unlock :: proc(unlocked: bool) {
	_ui_overlay_blocks_mouse_capture = unlocked
	if unlocked {
		_mouse_unlocked_by_escape = true
		if _game_mouse_captured {
			_game_mouse_captured = false
			input.set_mouse_relative(false)
		}
	} else {
		_mouse_unlocked_by_escape = false
	}
}

is_ui_overlay_unlocked :: proc() -> bool {
	return _ui_overlay_blocks_mouse_capture
}

@(phase={key=ExitingPlayMode})
_input_manager_on_exit_play :: proc() {
	_game_mouse_captured = false
	_mouse_unlocked_by_escape = false
	_ui_overlay_blocks_mouse_capture = false
	input.set_mouse_relative(false)
}

@(private = "file")
_ui_blocks_mouse :: #force_inline proc() -> bool {
	return !(_game_mouse_captured || input.is_mouse_relative()) && engine.ui_is_pointer_over_ui()
}

@(private = "file")
_effective_trigger_thresh :: #force_inline proc() -> f32 {
	return settings.trigger_threshold > 0.05 ? settings.trigger_threshold : engine.INPUT_TRIGGER_THRESHOLD
}

// ─────────────────────────────────────────────────────────────
// REGISTRY QUERIES & MUTATORS (FORWARDED TO L2 PURE-ODIN CORE)
// ─────────────────────────────────────────────────────────────

find_action_by_name :: proc(name: string) -> (Action_ID, bool) {
	return engine.input_action_find_by_name(name)
}

get_action_count :: proc() -> int {
	return engine.input_action_count()
}

get_action_def :: proc(aid: Action_ID) -> (Input_Action_Def, bool) {
	return engine.input_action_get(aid)
}

list_active_actions :: proc(allocator := context.temp_allocator) -> []Input_Action_Def {
	return engine.input_action_list_active(allocator)
}

add_custom_action :: proc(name: string, primary: Input_Chord = {}, secondary: Input_Chord = {}, gamepad: Input_Chord = {}) -> Action_ID {
	aid, _ := engine.input_action_register_or_find(name, primary, secondary, gamepad, persist = true)
	return aid
}

rename_action :: proc(aid: Action_ID, new_name: string) -> (old_name: string, ok: bool) {
	return engine.input_action_rename(aid, new_name, persist = true)
}

delete_action :: proc(aid: Action_ID) -> bool {
	return engine.input_action_delete(aid, persist = true)
}

rebind_chord :: proc(aid: Action_ID, slot: int, chord: Input_Chord) -> bool {
	return engine.input_action_set_chord(aid, slot, chord, persist = true)
}

rebind_primary :: proc(aid: Action_ID, key: input.Key, mods: Input_Mods = {}) {
	_ = engine.input_action_set_chord(aid, 0, engine.input_chord_make_key(key, mods), persist = true)
}

rebind_secondary :: proc(aid: Action_ID, key: input.Key, mods: Input_Mods = {}) {
	_ = engine.input_action_set_chord(aid, 1, engine.input_chord_make_key(key, mods), persist = true)
}

rebind_mouse :: proc(aid: Action_ID, btn: input.Mouse_Button, slot: int = 0, mods: Input_Mods = {}) {
	_ = engine.input_action_set_chord(aid, slot == 1 ? 1 : 0, engine.input_chord_make_mouse(btn, mods), persist = true)
}

rebind_wheel :: proc(aid: Action_ID, wheel_up: bool, slot: int = 0, mods: Input_Mods = {}) {
	btn: input.Mouse_Button = .Wheel_Up if wheel_up else .Wheel_Down
	rebind_mouse(aid, btn, slot, mods)
}

rebind_gamepad_button :: proc(aid: Action_ID, btn: input.Gamepad_Button) {
	_ = engine.input_action_set_chord(aid, 2, engine.input_chord_make_gamepad_btn(btn), persist = true)
}

rebind_gamepad_axis :: proc(aid: Action_ID, axis: input.Gamepad_Axis, positive: bool = true) {
	_ = engine.input_action_set_chord(aid, 2, engine.input_chord_make_gamepad_axis(axis, positive), persist = true)
}

clear_binding_slot :: proc(aid: Action_ID, slot: int) {
	_ = engine.input_action_set_chord(aid, slot, {}, persist = true)
}

format_slot_display :: proc(def: Input_Action_Def, slot: int, allocator := context.temp_allocator) -> string {
	if slot < 0 || slot >= engine.INPUT_CHORD_SLOTS do return "-"
	return engine.input_chord_format(def.chords[slot], allocator)
}

// ─────────────────────────────────────────────────────────────
// UNIFIED PRIORITY ROUTING API (ONE 16-BYTE TABLE WITH SCRIPTS!)
// ─────────────────────────────────────────────────────────────

claim_action_id :: proc(aid: Action_ID, priority: int, callback: Action_Callback, owner: rawptr = nil, passthrough: bool = true) {
	if aid == engine.ACTION_ID_NONE do return
	engine.input_actions_ensure_synced_to_hot_table()
	_ = engine.hot_input_bind_native_action(u8(aid), priority, callback, owner, passthrough)
}

claim_action :: proc(action: Action, priority: int, callback: Action_Callback, owner: rawptr = nil, passthrough: bool = true) {
	claim_action_id(Action_ID(action), priority, callback, owner, passthrough)
}

claim_action_by_name :: proc(name: string, priority: int, callback: Action_Callback, owner: rawptr = nil, default_key: input.Key = .F8) -> Action_ID {
	aid, _ := engine.input_action_register_or_find(name, engine.input_chord_make_key(default_key), persist = true)
	if aid != engine.ACTION_ID_NONE {
		claim_action_id(aid, priority, callback, owner)
	}
	return aid
}

release_action_id :: proc(aid: Action_ID, owner: rawptr) {
	engine.hot_input_unbind_native_channel(u8(aid), owner)
}

release_action :: proc(action: Action, owner: rawptr) {
	release_action_id(Action_ID(action), owner)
}

release_action_by_name :: proc(name: string, owner: rawptr) {
	if aid, ok := engine.input_action_find_by_name(name); ok {
		release_action_id(aid, owner)
	}
}

claim_movement :: proc(priority: int, callback: Vector_Callback, owner: rawptr = nil, passthrough: bool = true) {
	_ = engine.hot_input_bind_native_vector(false, priority, callback, owner, passthrough)
}

release_movement :: proc(owner: rawptr) {
	engine.hot_input_unbind_native_channel(engine.HOT_ACTION_MOVE, owner)
}

claim_look :: proc(priority: int, callback: Vector_Callback, owner: rawptr = nil, passthrough: bool = true) {
	_ = engine.hot_input_bind_native_vector(true, priority, callback, owner, passthrough)
}

release_look :: proc(owner: rawptr) {
	engine.hot_input_unbind_native_channel(engine.HOT_ACTION_LOOK, owner)
	if !engine.hot_input_has_look_listeners() && _game_mouse_captured {
		_game_mouse_captured      = false
		_mouse_unlocked_by_escape = false
		input.set_mouse_relative(false)
	}
}

release_all_for_owner :: proc(owner: rawptr) {
	engine.hot_input_unbind_native_all(owner)
	if !engine.hot_input_has_look_listeners() && _game_mouse_captured {
		_game_mouse_captured      = false
		_mouse_unlocked_by_escape = false
		input.set_mouse_relative(false)
	}
}

// ─────────────────────────────────────────────────────────────
// STATE QUERIES (KEYBOARD + MOUSE + GAMEPAD + ANALOG STICKS)
// ─────────────────────────────────────────────────────────────

is_action_down_id :: proc(aid: Action_ID) -> bool {
	return engine.input_action_is_down(aid, _ui_blocks_mouse(), _effective_trigger_thresh())
}

is_action_down :: proc(action: Action) -> bool {
	return is_action_down_id(Action_ID(action))
}

is_action_pressed_id :: proc(aid: Action_ID) -> bool {
	return engine.input_action_is_pressed(aid, _ui_blocks_mouse(), _effective_trigger_thresh())
}

is_action_pressed :: proc(action: Action) -> bool {
	return is_action_pressed_id(Action_ID(action))
}

is_action_released_id :: proc(aid: Action_ID) -> bool {
	return engine.input_action_is_released(aid, _effective_trigger_thresh())
}

is_action_released :: proc(action: Action) -> bool {
	return is_action_released_id(Action_ID(action))
}

get_movement_vector :: proc() -> [2]f32 {
	return engine.input_action_movement_vector(settings.deadzone)
}

get_look_vector :: proc(dt: f32 = 0.0, include_mouse: bool = true) -> [2]f32 {
	use_dt := dt > 0.0 ? dt : _last_dt
	return engine.input_action_look_vector(
		use_dt,
		settings.mouse_sensitivity,
		settings.mouse_yaw_mult,
		settings.mouse_pitch_mult,
		settings.gamepad_sensitivity,
		settings.deadzone,
		settings.invert_y,
		include_mouse,
	)
}

get_axis :: proc(negative_action, positive_action: Action) -> f32 {
	val: f32 = 0.0
	if is_action_down(positive_action) do val += 1.0
	if is_action_down(negative_action) do val -= 1.0
	return val
}

// ─────────────────────────────────────────────────────────────
// PER-FRAME ZERO-STRING BITSET-FILTERED DISPATCHER (`O(active)`)
// ─────────────────────────────────────────────────────────────

@(update={order=-20})
input_manager_dispatch :: proc(dt: f32) {
	if dt > 0.0 do _last_dt = dt
	engine.input_actions_ensure_synced_to_hot_table()

	if !engine.hot_input_has_active_listeners() {
		script_locked, script_override := engine.cursor_lock_get_script_override()
		if _game_mouse_captured && !(script_override && script_locked) {
			_game_mouse_captured      = false
			_mouse_unlocked_by_escape = false
			input.set_mouse_relative(false)
		}
		return
	}

	// 0. Flush any anti-stuck-key / stolen-release latches (`~0.5 ns` when none latched)
	engine.hot_input_flush_stolen_latches()

	// 1. Poll & dispatch ONLY discrete `u8` action IDs that actually have bound listeners (`tzcnt`, zero string hashing!)
	ui_blocks := _ui_blocks_mouse()
	trig_th   := _effective_trigger_thresh()
	bound     := engine.hot_input_bound_buckets()
	for wi in 0 ..< 4 {
		word := bound[wi]
		for word != 0 {
			bit := u8(intrinsics.count_trailing_zeros(word))
			word &= word - 1 // clear lowest set bit
			aid := u8(wi * 64) + bit
			if aid == engine.HOT_ACTION_NONE || aid > engine.HOT_ACTION_MAX_DISCRETE do continue
			p, r, h := engine.input_action_poll_and_step(Action_ID(aid), ui_blocks, trig_th)
			if p || r || h {
				engine.hot_input_dispatch_action_id(aid, p, r, h)
			}
		}
	}

	// 2. Dispatch dedicated Movement vector (`254`: WASD / Arrows + Left Analog Stick)
	if !_ui_overlay_blocks_mouse_capture && engine.hot_input_has_move_listeners() {
		move := get_movement_vector()
		engine.hot_input_dispatch_vector(false, move)
	}

	// 3. Dispatch dedicated Look vector (`255`: Mouse Delta + Right Analog Stick) & manage Game View mouse capture
	if engine.hot_input_has_look_listeners() {
		app_active := core.application_is_focused() && input.focused()
		script_locked, script_override := engine.cursor_lock_get_script_override()
		if script_override && !script_locked {
			if _game_mouse_captured {
				_game_mouse_captured = false
				input.set_mouse_relative(false)
			}
		} else if _ui_overlay_blocks_mouse_capture {
			if _game_mouse_captured {
				_game_mouse_captured = false
				input.set_mouse_relative(false)
			}
		} else if app_active {
			if input.key_pressed(.ESCAPE) {
				_mouse_unlocked_by_escape = true
				if _game_mouse_captured {
					_game_mouse_captured = false
					input.set_mouse_relative(false)
				}
			} else if _mouse_unlocked_by_escape && input.mouse_pressed(.Left) && input.mouse_in_viewport() && !engine.ui_is_pointer_over_ui() {
				_mouse_unlocked_by_escape = false
			}

			if !_mouse_unlocked_by_escape && !_game_mouse_captured {
				_game_mouse_captured = true
				input.set_mouse_relative(true)
			}
		} else if _game_mouse_captured {
			_game_mouse_captured = false
			input.set_mouse_relative(false)
		}

		// Gate only mouse look on `_game_mouse_captured`; gamepad right-stick look stays active
		// whenever the game window is focused and no UI overlay blocks look input.
		if !_ui_overlay_blocks_mouse_capture && app_active {
			look := get_look_vector(dt, include_mouse = _game_mouse_captured)
			if _game_mouse_captured || look != {} {
				engine.hot_input_dispatch_vector(true, look)
			}
		}
	} else if _game_mouse_captured {
		script_locked, script_override := engine.cursor_lock_get_script_override()
		_game_mouse_captured      = false
		_mouse_unlocked_by_escape = false
		if !(script_override && script_locked) {
			input.set_mouse_relative(false)
		}
	}
}
