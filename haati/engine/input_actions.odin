package engine

// =============================================================================
// ZERO-JSON PURE-ODIN INPUT ACTION REGISTRY & SCRIPT REWRITER (`input_actions.odin`)
// =============================================================================
// Single L2 source of truth for Haati's u8-indexed Input Action system:
//   - Pinned `Action_ID :: distinct u8`: `1..253` discrete actions (removing an action
//     frees its slot without shifting other IDs); `254` = Move (WASD + Left Stick),
//     `255` = Look (Mouse + Right Stick).
//   - Compact 4-byte `Input_Chord`: supports Keyboard scancodes, Mouse buttons/wheel,
//     direct SDL3 Gamepad buttons, analog Gamepad axes/triggers (with hysteresis),
//     and optional `Ctrl`/`Shift`/`Alt` modifier chords.
//   - Zero-JSON Authoring Source: `<Project>/input_actions/input_actions.odin`
//     (importable via `import act "project:input_actions"`). Parsed directly via
//     `core:odin/parser` into RAM (`< 0.3 ms`) and rewritten cleanly on UI edits.
//   - Zero-JSON Binary Player Overrides (`HTINP001`, FNV-1a64 verified) for shipped
//     standalone runtime key remapping without any compiler or JSON dependency.
//   - Tokenizer-accurate project-wide `.odin` + `.bodin` reference scanner & rewriter
//     for safe Rename (keeps pinned `u8` ID intact!) and Delete (lists exact `file:line`
//     references before confirming).

import "base:runtime"
import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:math/linalg"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"
import input "input"

Action_ID :: distinct u8

ACTION_ID_NONE         :: Action_ID(0)
ACTION_ID_MAX_DISCRETE :: Action_ID(HOT_ACTION_MAX_DISCRETE) // 253
ACTION_ID_MOVE         :: Action_ID(HOT_ACTION_MOVE)         // 254 (WASD / Arrows + Left Stick)
ACTION_ID_LOOK         :: Action_ID(HOT_ACTION_LOOK)         // 255 (Mouse Delta + Right Stick)

INPUT_CHORD_SLOTS       :: 3 // 0 = Primary PC, 1 = Secondary PC, 2 = Gamepad
INPUT_TRIGGER_THRESHOLD :: f32(0.35)
INPUT_TRIGGER_RELEASE   :: f32(0.20)
INPUT_MOUSE_COUNT_TO_RAD :: f32(0.002)

Input_Source_Kind :: enum u8 {
	None             = 0,
	Key              = 1, // code = u16(input.Key / sdl.Scancode)
	Mouse_Button     = 2, // code = u16(input.Mouse_Button)
	Gamepad_Button   = 3, // code = u16(input.Gamepad_Button / sdl.GamepadButton)
	Gamepad_Axis_Pos = 4, // code = u16(input.Gamepad_Axis), active when axis >= threshold (e.g. LT/RT)
	Gamepad_Axis_Neg = 5, // code = u16(input.Gamepad_Axis), active when axis <= -threshold
}

Input_Mod :: enum u8 {
	Ctrl  = 0,
	Shift = 1,
	Alt   = 2,
}

Input_Mods :: bit_set[Input_Mod; u8]

// Exact 4-byte hardware input chord (zero heap, supports keys, mouse, gamepad, analog triggers & modifiers).
Input_Chord :: struct {
	code: u16,
	kind: Input_Source_Kind,
	mods: Input_Mods,
}
#assert(size_of(Input_Chord) == 4)

Input_Action_Def :: struct {
	id:                Action_ID,
	occupied:          bool,
	name:              string,
	chords:            [INPUT_CHORD_SLOTS]Input_Chord,
	prev_down:         bool,
	last_pressed_time: f64,
}

Input_Action_Ref_Hit :: struct {
	file_path: string,
	line:      int,
	col:       int,
	preview:   string,
	is_bodin:  bool,
}

Input_Actions_Editor_Sync_Hook :: #type proc(old_name, new_name, odin_path: string)

// Canonical default pinned IDs (`1..11`). Removing an action frees its slot without shifting other IDs.
INPUT_DEFAULT_MOVE_FORWARD :: Action_ID(1)
INPUT_DEFAULT_MOVE_BACK    :: Action_ID(2)
INPUT_DEFAULT_MOVE_LEFT    :: Action_ID(3)
INPUT_DEFAULT_MOVE_RIGHT   :: Action_ID(4)
INPUT_DEFAULT_JUMP         :: Action_ID(5)
INPUT_DEFAULT_DUCK         :: Action_ID(6)
INPUT_DEFAULT_WHEEL_UP     :: Action_ID(7)
INPUT_DEFAULT_WHEEL_DOWN   :: Action_ID(8)
INPUT_DEFAULT_TOGGLE_MENU  :: Action_ID(9)
INPUT_DEFAULT_DASH         :: Action_ID(10)
INPUT_DEFAULT_WALK         :: Action_ID(11)

@(private = "file")
_Input_Action_Registry :: struct {
	initialized:      bool,
	defs:             [HOT_INPUT_MAX_ACTIONS]Input_Action_Def,
	name_lower_to_id: map[string]Action_ID,
	storage_override: string, // Optional test path override (never dirties repo files!)
	loaded_from_path: string,
	revision:         u64,
	synced_hot_epoch: u8,
	synced_revision:  u64,
	boot_tick:        time.Tick,
	editor_sync_hook: Input_Actions_Editor_Sync_Hook,
}

@(private = "package")
_act_reg: _Input_Action_Registry

// ─────────────────────────────────────────────────────────────
// CHORD CONSTRUCTORS & HUMAN-READABLE FORMATTING
// ─────────────────────────────────────────────────────────────

input_chord_make_key :: #force_inline proc "contextless" (key: input.Key, mods: Input_Mods = {}) -> Input_Chord {
	if key == .UNKNOWN do return {}
	return Input_Chord{code = u16(key), kind = .Key, mods = mods}
}

input_chord_make_mouse :: #force_inline proc "contextless" (btn: input.Mouse_Button, mods: Input_Mods = {}) -> Input_Chord {
	return Input_Chord{code = u16(btn), kind = .Mouse_Button, mods = mods}
}

input_chord_make_gamepad_btn :: #force_inline proc "contextless" (btn: input.Gamepad_Button) -> Input_Chord {
	if btn == .INVALID do return {}
	return Input_Chord{code = u16(btn), kind = .Gamepad_Button}
}

input_chord_make_gamepad_axis :: #force_inline proc "contextless" (axis: input.Gamepad_Axis, positive: bool = true) -> Input_Chord {
	if axis == .INVALID do return {}
	return Input_Chord{code = u16(axis), kind = positive ? .Gamepad_Axis_Pos : .Gamepad_Axis_Neg}
}

input_format_key_name :: proc(key: input.Key) -> string {
	if key == .UNKNOWN do return "-"
	#partial switch key {
	case .ESCAPE:    return "Escape"
	case .RETURN:    return "Enter"
	case .SPACE:     return "Space"
	case .TAB:       return "Tab"
	case .BACKSPACE: return "Backspace"
	case .DELETE:    return "Delete"
	case .INSERT:    return "Insert"
	case .HOME:      return "Home"
	case .END:       return "End"
	case .PAGEUP:    return "Page Up"
	case .PAGEDOWN:  return "Page Down"
	case .LSHIFT:    return "Left Shift"
	case .RSHIFT:    return "Right Shift"
	case .LCTRL:     return "Left Ctrl"
	case .RCTRL:     return "Right Ctrl"
	case .LALT:      return "Left Alt"
	case .RALT:      return "Right Alt"
	case .LGUI:      return "Left Super"
	case .RGUI:      return "Right Super"
	case .UP:        return "Up Arrow"
	case .DOWN:      return "Down Arrow"
	case .LEFT:      return "Left Arrow"
	case .RIGHT:     return "Right Arrow"
	case .CAPSLOCK:  return "Caps Lock"
	case ._1:        return "1"
	case ._2:        return "2"
	case ._3:        return "3"
	case ._4:        return "4"
	case ._5:        return "5"
	case ._6:        return "6"
	case ._7:        return "7"
	case ._8:        return "8"
	case ._9:        return "9"
	case ._0:        return "0"
	case:
		return fmt.tprintf("%v", key)
	}
}

input_format_mouse_name :: proc(btn: input.Mouse_Button) -> string {
	switch btn {
	case .Left:       return "Mouse Left (M1)"
	case .Right:      return "Mouse Right (M2)"
	case .Middle:     return "Mouse Middle (M3)"
	case .X1:         return "Mouse Back (M4)"
	case .X2:         return "Mouse Forward (M5)"
	case .Wheel_Up:   return "Mouse Wheel Up"
	case .Wheel_Down: return "Mouse Wheel Down"
	}
	return fmt.tprintf("Mouse %v", btn)
}

input_format_gamepad_btn_name :: proc(btn: input.Gamepad_Button) -> string {
	#partial switch btn {
	case .SOUTH:          return "A / Cross"
	case .EAST:           return "B / Circle"
	case .WEST:           return "X / Square"
	case .NORTH:          return "Y / Triangle"
	case .LEFT_SHOULDER:  return "LB / L1"
	case .RIGHT_SHOULDER: return "RB / R1"
	case .BACK:           return "Back / View"
	case .START:          return "Start / Menu"
	case .GUIDE:          return "Guide / Home"
	case .LEFT_STICK:     return "L-Thumb / L3"
	case .RIGHT_STICK:    return "R-Thumb / R3"
	case .DPAD_UP:        return "D-Pad Up"
	case .DPAD_DOWN:      return "D-Pad Down"
	case .DPAD_LEFT:      return "D-Pad Left"
	case .DPAD_RIGHT:     return "D-Pad Right"
	case .LEFT_PADDLE1:   return "Left Paddle 1"
	case .RIGHT_PADDLE1:  return "Right Paddle 1"
	case .LEFT_PADDLE2:   return "Left Paddle 2"
	case .RIGHT_PADDLE2:  return "Right Paddle 2"
	case .TOUCHPAD:       return "Touchpad"
	case .MISC1:          return "Share / Misc"
	case:                 return "-"
	}
}

input_format_gamepad_axis_name :: proc(axis: input.Gamepad_Axis, positive: bool) -> string {
	#partial switch axis {
	case .LEFT_TRIGGER:  return "LT / L2"
	case .RIGHT_TRIGGER: return "RT / R2"
	case .LEFTX:         return positive ? "L-Stick Right" : "L-Stick Left"
	case .LEFTY:         return positive ? "L-Stick Down"  : "L-Stick Up"
	case .RIGHTX:        return positive ? "R-Stick Right" : "R-Stick Left"
	case .RIGHTY:        return positive ? "R-Stick Down"  : "R-Stick Up"
	case:                return "-"
	}
}

input_chord_format :: proc(c: Input_Chord, allocator := context.temp_allocator) -> string {
	if c.kind == .None do return strings.clone("-", allocator)
	base := "-"
	switch c.kind {
	case .None:             return strings.clone("-", allocator)
	case .Key:              base = input_format_key_name(input.Key(c.code))
	case .Mouse_Button:     base = input_format_mouse_name(input.Mouse_Button(c.code))
	case .Gamepad_Button:   base = input_format_gamepad_btn_name(input.Gamepad_Button(c.code))
	case .Gamepad_Axis_Pos: base = input_format_gamepad_axis_name(input.Gamepad_Axis(c.code), true)
	case .Gamepad_Axis_Neg: base = input_format_gamepad_axis_name(input.Gamepad_Axis(c.code), false)
	}
	if c.mods == {} || c.kind == .Gamepad_Button || c.kind == .Gamepad_Axis_Pos || c.kind == .Gamepad_Axis_Neg {
		return strings.clone(base, allocator)
	}
	sb := strings.builder_make(0, len(base) + 20, allocator)
	if .Ctrl  in c.mods do strings.write_string(&sb, "Ctrl+")
	if .Shift in c.mods do strings.write_string(&sb, "Shift+")
	if .Alt   in c.mods do strings.write_string(&sb, "Alt+")
	strings.write_string(&sb, base)
	return strings.to_string(sb)
}

// ─────────────────────────────────────────────────────────────
// INTERNAL HELPERS & IDENTIFIER SANITIZATION
// ─────────────────────────────────────────────────────────────

@(private = "file")
_sanitize_action_enum_ident :: proc(raw: string, allocator := context.temp_allocator) -> string {
	trimmed := strings.trim_space(raw)
	if trimmed == "" do return ""
	sb := strings.builder_make(0, len(trimmed) + 4, allocator)
	for i := 0; i < len(trimmed); i += 1 {
		ch := trimmed[i]
		is_alpha := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '_'
		is_digit := ch >= '0' && ch <= '9'
		if strings.builder_len(sb) == 0 {
			if is_alpha {
				strings.write_byte(&sb, ch)
			} else if is_digit {
				strings.write_byte(&sb, '_')
				strings.write_byte(&sb, ch)
			}
		} else if is_alpha || is_digit {
			strings.write_byte(&sb, ch)
		} else if ch == ' ' || ch == '-' || ch == '/' {
			strings.write_byte(&sb, '_')
		}
	}
	res := strings.to_string(sb)
	if res == "" || res == "_" || strings.equal_fold(res, "None") do return ""
	return res
}

@(private = "file")
_act_reg_alloc :: #force_inline proc() -> runtime.Allocator {
	return runtime.default_allocator()
}

@(private = "file")
_act_reg_clear_defs :: proc(defs: ^[HOT_INPUT_MAX_ACTIONS]Input_Action_Def, name_map: ^map[string]Action_ID) {
	alloc := _act_reg_alloc()
	for i in 0 ..< HOT_INPUT_MAX_ACTIONS {
		if defs[i].name != "" {
			delete(defs[i].name, alloc)
			defs[i].name = ""
		}
		defs[i] = {}
	}
	if name_map != nil {
		for k in name_map^ {
			delete(k, alloc)
		}
		clear(name_map)
	}
}

@(private = "file")
_act_reg_put_def :: proc(defs: ^[HOT_INPUT_MAX_ACTIONS]Input_Action_Def, name_map: ^map[string]Action_ID, def: Input_Action_Def) {
	id_i := int(def.id)
	if id_i < 1 || id_i > int(ACTION_ID_MAX_DISCRETE) || def.name == "" do return
	alloc := _act_reg_alloc()

	if defs[id_i].occupied && defs[id_i].name != "" {
		old_low := strings.to_lower(defs[id_i].name, context.temp_allocator)
		if old_k, _, ok_k := _map_find_key(name_map, old_low); ok_k {
			delete_key(name_map, old_k)
			delete(old_k, alloc)
		}
		delete(defs[id_i].name, alloc)
	}
	cloned := strings.clone(def.name, alloc)
	defs[id_i] = Input_Action_Def{
		id        = def.id,
		occupied  = true,
		name      = cloned,
		chords    = def.chords,
		prev_down = def.prev_down,
	}
	low := strings.to_lower(cloned, alloc)
	if old_k, _, ok_k := _map_find_key(name_map, low); ok_k {
		delete_key(name_map, old_k)
		delete(old_k, alloc)
	}
	name_map^[low] = def.id
}

@(private = "file")
_map_find_key :: proc(m: ^map[string]Action_ID, target: string) -> (key: string, val: Action_ID, ok: bool) {
	if m == nil do return "", 0, false
	for k, v in m^ {
		if k == target do return k, v, true
	}
	return "", 0, false
}

@(private = "file")
_act_reg_seed_defaults :: proc(defs: ^[HOT_INPUT_MAX_ACTIONS]Input_Action_Def, name_map: ^map[string]Action_ID) {
	_act_reg_clear_defs(defs, name_map)
	defaults := [?]Input_Action_Def{
		{
			id = INPUT_DEFAULT_MOVE_FORWARD, name = "Move_Forward",
			chords = {input_chord_make_key(.W), input_chord_make_key(.UP), input_chord_make_gamepad_btn(.DPAD_UP)},
		},
		{
			id = INPUT_DEFAULT_MOVE_BACK, name = "Move_Back",
			chords = {input_chord_make_key(.S), input_chord_make_key(.DOWN), input_chord_make_gamepad_btn(.DPAD_DOWN)},
		},
		{
			id = INPUT_DEFAULT_MOVE_LEFT, name = "Move_Left",
			chords = {input_chord_make_key(.A), input_chord_make_key(.LEFT), input_chord_make_gamepad_btn(.DPAD_LEFT)},
		},
		{
			id = INPUT_DEFAULT_MOVE_RIGHT, name = "Move_Right",
			chords = {input_chord_make_key(.D), input_chord_make_key(.RIGHT), input_chord_make_gamepad_btn(.DPAD_RIGHT)},
		},
		{
			id = INPUT_DEFAULT_JUMP, name = "Jump",
			chords = {input_chord_make_key(.SPACE), {}, input_chord_make_gamepad_btn(.SOUTH)},
		},
		{
			id = INPUT_DEFAULT_DUCK, name = "Duck",
			chords = {input_chord_make_key(.C), input_chord_make_key(.LCTRL), input_chord_make_gamepad_btn(.EAST)},
		},
		{
			id = INPUT_DEFAULT_WHEEL_UP, name = "Wheel_Up",
			chords = {input_chord_make_mouse(.Wheel_Up), {}, {}},
		},
		{
			id = INPUT_DEFAULT_WHEEL_DOWN, name = "Wheel_Down",
			chords = {input_chord_make_mouse(.Wheel_Down), {}, {}},
		},
		{
			id = INPUT_DEFAULT_TOGGLE_MENU, name = "ToggleMenu",
			chords = {input_chord_make_key(.ESCAPE), input_chord_make_key(.TAB), input_chord_make_gamepad_btn(.START)},
		},
		{
			id = INPUT_DEFAULT_DASH, name = "Dash_Action",
			chords = {input_chord_make_key(.LSHIFT), {}, input_chord_make_gamepad_btn(.LEFT_SHOULDER)},
		},
		{
			id = INPUT_DEFAULT_WALK, name = "Walk_Action",
			chords = {input_chord_make_key(.LALT), {}, {}},
		},
	}
	for d in defaults {
		_act_reg_put_def(defs, name_map, d)
	}
}

// ─────────────────────────────────────────────────────────────
// PURE `.odin` SERIALIZER & AST PARSER (ZERO JSON!)
// ─────────────────────────────────────────────────────────────

@(private = "file")
_chord_kind_ident :: proc(k: Input_Source_Kind) -> string {
	switch k {
	case .None:             return "None"
	case .Key:              return "Key"
	case .Mouse_Button:     return "Mouse_Button"
	case .Gamepad_Button:   return "Gamepad_Button"
	case .Gamepad_Axis_Pos: return "Gamepad_Axis_Pos"
	case .Gamepad_Axis_Neg: return "Gamepad_Axis_Neg"
	}
	return "None"
}

@(private = "file")
_parse_chord_kind_ident :: proc(s: string) -> Input_Source_Kind {
	switch s {
	case "Key":              return .Key
	case "Mouse_Button":     return .Mouse_Button
	case "Gamepad_Button":   return .Gamepad_Button
	case "Gamepad_Axis_Pos": return .Gamepad_Axis_Pos
	case "Gamepad_Axis_Neg": return .Gamepad_Axis_Neg
	}
	return .None
}

// Serializes the active action table into clean, standalone, zero-import Odin source
// (`import act "project:input_actions"`).
input_actions_serialize_odin :: proc(defs: []Input_Action_Def, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, 2048, allocator)
	strings.write_string(&sb, "package input_actions\n\n")
	strings.write_string(&sb, "// Auto-managed by Haati Input Manager (Zero-JSON pure Odin source of truth).\n")
	strings.write_string(&sb, "// Import in game scripts: `import act \"project:input_actions\"`\n")
	strings.write_string(&sb, "//   hot.bind_input(self, act.Action.Jump, \"On_Jump\", priority = 1)\n")
	strings.write_string(&sb, "// Pinned u8 IDs (1..253): removing an action frees its slot without shifting other IDs.\n")
	strings.write_string(&sb, "// Reserved 2D analog vector channels: 254 = Move (WASD + Left Stick), 255 = Look (Mouse + Right Stick).\n\n")

	strings.write_string(&sb, "Action :: enum u8 {\n")
	strings.write_string(&sb, "\tNone = 0,\n")
	for d in defs {
		if !d.occupied || d.id == ACTION_ID_NONE || d.id > ACTION_ID_MAX_DISCRETE || d.name == "" do continue
		fmt.sbprintf(&sb, "\t%s = %d,\n", d.name, u8(d.id))
	}
	strings.write_string(&sb, "}\n\n")

	strings.write_string(&sb, "Chord_Kind :: enum u8 {\n")
	strings.write_string(&sb, "\tNone             = 0,\n")
	strings.write_string(&sb, "\tKey              = 1,\n")
	strings.write_string(&sb, "\tMouse_Button     = 2,\n")
	strings.write_string(&sb, "\tGamepad_Button   = 3,\n")
	strings.write_string(&sb, "\tGamepad_Axis_Pos = 4,\n")
	strings.write_string(&sb, "\tGamepad_Axis_Neg = 5,\n")
	strings.write_string(&sb, "}\n\n")

	strings.write_string(&sb, "Chord_Def :: struct {\n")
	strings.write_string(&sb, "\tcode: u16,\n")
	strings.write_string(&sb, "\tkind: Chord_Kind,\n")
	strings.write_string(&sb, "\tmods: u8, // bit 0 = Ctrl, bit 1 = Shift, bit 2 = Alt\n")
	strings.write_string(&sb, "}\n\n")

	strings.write_string(&sb, "Binding_Def :: struct {\n")
	strings.write_string(&sb, "\taction:    Action,\n")
	strings.write_string(&sb, "\tprimary:   Chord_Def,\n")
	strings.write_string(&sb, "\tsecondary: Chord_Def,\n")
	strings.write_string(&sb, "\tgamepad:   Chord_Def,\n")
	strings.write_string(&sb, "}\n\n")

	strings.write_string(&sb, "@(rodata)\nDEFAULT_BINDINGS := [?]Binding_Def{\n")
	for d in defs {
		if !d.occupied || d.id == ACTION_ID_NONE || d.id > ACTION_ID_MAX_DISCRETE || d.name == "" do continue
		c0, c1, c2 := d.chords[0], d.chords[1], d.chords[2]
		p0 := input_chord_format(c0, context.temp_allocator)
		p1 := input_chord_format(c1, context.temp_allocator)
		p2 := input_chord_format(c2, context.temp_allocator)
		fmt.sbprintf(
			&sb,
			"\t{{ action = .%s, primary = {{%d, .%s, %d}}, secondary = {{%d, .%s, %d}}, gamepad = {{%d, .%s, %d}} }}, // %s | %s | %s\n",
			d.name,
			c0.code, _chord_kind_ident(c0.kind), transmute(u8)c0.mods,
			c1.code, _chord_kind_ident(c1.kind), transmute(u8)c1.mods,
			c2.code, _chord_kind_ident(c2.kind), transmute(u8)c2.mods,
			p0, p1, p2,
		)
	}
	strings.write_string(&sb, "}\n")
	return strings.to_string(sb)
}

@(private = "file")
_ast_parse_int_lit :: proc(e: ^ast.Expr) -> (val: int, ok: bool) {
	if e == nil do return 0, false
	#partial switch n in e.derived_expr {
	case ^ast.Basic_Lit:
		if n.tok.kind == .Integer {
			return strconv.parse_int(n.tok.text)
		}
	case ^ast.Unary_Expr:
		if n.op.kind == .Sub {
			v, ok_v := _ast_parse_int_lit(n.expr)
			return -v, ok_v
		}
	}
	return 0, false
}

@(private = "file")
_ast_parse_ident_or_implicit :: proc(e: ^ast.Expr) -> string {
	if e == nil do return ""
	#partial switch n in e.derived_expr {
	case ^ast.Ident:
		return n.name
	case ^ast.Implicit_Selector_Expr:
		if n.field != nil do return n.field.name
	case ^ast.Selector_Expr:
		if n.field != nil do return n.field.name
	}
	return ""
}

@(private = "file")
_ast_parse_chord_lit :: proc(e: ^ast.Expr) -> Input_Chord {
	if e == nil do return {}
	cl, ok_cl := e.derived_expr.(^ast.Comp_Lit)
	if !ok_cl || cl == nil do return {}
	out: Input_Chord
	for el, ei in cl.elems {
		val_e := el
		field_nm := ""
		if fv, is_fv := el.derived_expr.(^ast.Field_Value); is_fv {
			field_nm = _ast_parse_ident_or_implicit(fv.field)
			val_e = fv.value
		}
		if field_nm == "code" || (field_nm == "" && ei == 0) {
			if v, ok_v := _ast_parse_int_lit(val_e); ok_v && v >= 0 && v <= 65535 {
				out.code = u16(v)
			}
		} else if field_nm == "kind" || (field_nm == "" && ei == 1) {
			if k_nm := _ast_parse_ident_or_implicit(val_e); k_nm != "" {
				out.kind = _parse_chord_kind_ident(k_nm)
			} else if v, ok_v := _ast_parse_int_lit(val_e); ok_v && v >= 0 && v <= int(Input_Source_Kind.Gamepad_Axis_Neg) {
				out.kind = Input_Source_Kind(v)
			}
		} else if field_nm == "mods" || (field_nm == "" && ei == 2) {
			if v, ok_v := _ast_parse_int_lit(val_e); ok_v && v >= 0 && v <= 7 {
				out.mods = transmute(Input_Mods)u8(v)
			}
		}
	}
	return out
}

// Parses a pure Odin `input_actions.odin` source into `out_defs` via `core:odin/parser`.
// Returns `(count, true)` when an `Action :: enum u8` declaration with >= 1 action is parsed.
input_actions_parse_odin :: proc(
	src:       string,
	out_defs:  ^[HOT_INPUT_MAX_ACTIONS]Input_Action_Def,
	name_map:  ^map[string]Action_ID = nil,
) -> (count: int, ok: bool) {
	if strings.trim_space(src) == "" || out_defs == nil do return 0, false

	safe_src, depth_ok := odin_prepare_src_for_safe_parse(src, "input_actions.odin", context.temp_allocator)
	if !depth_ok do return 0, false
	p := parser.default_parser()
	p.err  = proc(pos: tokenizer.Pos, msg: string, args: ..any) {}
	p.warn = proc(pos: tokenizer.Pos, msg: string, args: ..any) {}

	// Parse in temp_allocator so AST nodes never leak
	prev_a := context.allocator
	context.allocator = context.temp_allocator
	f := ast.File{src = safe_src, fullpath = "input_actions.odin"}
	parsed_ok := parser.parse_file(&p, &f)
	context.allocator = prev_a
	if !parsed_ok && len(f.decls) == 0 do return 0, false

	parsed_names := make(map[string]Action_ID, 32, context.temp_allocator)
	tmp_defs: [HOT_INPUT_MAX_ACTIONS]Input_Action_Def
	found_enum := false

	// Pass 1: Read `Action :: enum u8 { Jump = 5, ... }`
	for d in f.decls {
		vd, is_vd := d.derived_stmt.(^ast.Value_Decl)
		if !is_vd || vd == nil || vd.is_mutable do continue
		for nm_e, vi in vd.names {
			if vi >= len(vd.values) do break
			d_name := _ast_parse_ident_or_implicit(nm_e)
			if d_name != "Action" && d_name != "Input_Action" do continue
			et, is_et := vd.values[vi].derived_expr.(^ast.Enum_Type)
			if !is_et || et == nil do continue
			found_enum = true
			next_val := 0
			for fld in et.fields {
				en_nm := ""
				en_val := next_val
				if fv, is_fv := fld.derived_expr.(^ast.Field_Value); is_fv {
					en_nm = _ast_parse_ident_or_implicit(fv.field)
					if v, ok_v := _ast_parse_int_lit(fv.value); ok_v {
						en_val = v
					}
				} else {
					en_nm = _ast_parse_ident_or_implicit(fld)
				}
				next_val = en_val + 1
				if en_nm == "" || strings.equal_fold(en_nm, "None") do continue
				if en_val >= 1 && en_val <= int(ACTION_ID_MAX_DISCRETE) {
					aid := Action_ID(en_val)
					tmp_defs[en_val] = Input_Action_Def{
						id       = aid,
						occupied = true,
						name     = en_nm,
					}
					parsed_names[en_nm] = aid
				}
			}
		}
	}
	if !found_enum do return 0, false

	// Pass 2: Read `@(rodata) DEFAULT_BINDINGS := [?]Binding_Def{ ... }` (also accepts `::`)
	for d in f.decls {
		vd, is_vd := d.derived_stmt.(^ast.Value_Decl)
		if !is_vd || vd == nil do continue
		for nm_e, vi in vd.names {
			if vi >= len(vd.values) do break
			if _ast_parse_ident_or_implicit(nm_e) != "DEFAULT_BINDINGS" do continue
			arr_cl, is_cl := vd.values[vi].derived_expr.(^ast.Comp_Lit)
			if !is_cl || arr_cl == nil do continue
			for row_e in arr_cl.elems {
				row_cl, is_row := row_e.derived_expr.(^ast.Comp_Lit)
				if !is_row || row_cl == nil do continue
				aid := ACTION_ID_NONE
				chords: [INPUT_CHORD_SLOTS]Input_Chord
				for fld, fi in row_cl.elems {
					val_e := fld
					fnm := ""
					if fv, is_fv := fld.derived_expr.(^ast.Field_Value); is_fv {
						fnm = _ast_parse_ident_or_implicit(fv.field)
						val_e = fv.value
					}
					if fnm == "action" || (fnm == "" && fi == 0) {
						anm := _ast_parse_ident_or_implicit(val_e)
						if a_id, ok_a := parsed_names[anm]; ok_a {
							aid = a_id
						} else if iv, ok_iv := _ast_parse_int_lit(val_e); ok_iv && iv >= 1 && iv <= int(ACTION_ID_MAX_DISCRETE) {
							aid = Action_ID(iv)
						}
					} else if fnm == "primary" || (fnm == "" && fi == 1) {
						chords[0] = _ast_parse_chord_lit(val_e)
					} else if fnm == "secondary" || (fnm == "" && fi == 2) {
						chords[1] = _ast_parse_chord_lit(val_e)
					} else if fnm == "gamepad" || (fnm == "" && fi == 3) {
						chords[2] = _ast_parse_chord_lit(val_e)
					}
				}
				if aid >= 1 && aid <= ACTION_ID_MAX_DISCRETE && tmp_defs[aid].occupied {
					tmp_defs[aid].chords = chords
				}
			}
		}
	}

	_act_reg_clear_defs(out_defs, name_map)
	for i in 1 ..= int(ACTION_ID_MAX_DISCRETE) {
		if tmp_defs[i].occupied && tmp_defs[i].name != "" {
			if name_map != nil {
				_act_reg_put_def(out_defs, name_map, tmp_defs[i])
			} else {
				out_defs[i] = Input_Action_Def{
					id       = tmp_defs[i].id,
					occupied = true,
					name     = strings.clone(tmp_defs[i].name, _act_reg_alloc()),
					chords   = tmp_defs[i].chords,
				}
			}
			count += 1
		}
	}
	return count, count > 0
}

// ─────────────────────────────────────────────────────────────
// ZERO-JSON BINARY PLAYER OVERRIDES (`HTINP001`)
// ─────────────────────────────────────────────────────────────

INPUT_BIN_MAGIC   :: "HTINP001"
INPUT_BIN_VERSION :: u32(1)

// Encodes active action chords into a compact FNV-1a64-checksummed `HTINP001` binary blob
// (~13 bytes/action) for zero-JSON runtime key remapping in shipped standalone games.
input_actions_encode_binary :: proc(defs: []Input_Action_Def, allocator := context.temp_allocator) -> []u8 {
	cnt := 0
	for d in defs {
		if d.occupied && d.id >= 1 && d.id <= ACTION_ID_MAX_DISCRETE do cnt += 1
	}
	// Header: 8B magic + 4B version + 2B count + 2B reserved = 16B
	// Record: 1B id + 3 * 4B chords = 13B
	// Footer: 8B FNV-1a64
	total := 16 + cnt * 13 + 8
	buf := make([]u8, total, allocator)
	copy(buf[0:8], INPUT_BIN_MAGIC)
	endian.put_u32(buf[8:12], .Little, INPUT_BIN_VERSION)
	endian.put_u16(buf[12:14], .Little, u16(cnt))
	endian.put_u16(buf[14:16], .Little, 0)

	off := 16
	for d in defs {
		if !d.occupied || d.id == 0 || d.id > ACTION_ID_MAX_DISCRETE do continue
		buf[off] = u8(d.id)
		off += 1
		for s in 0 ..< INPUT_CHORD_SLOTS {
			c := d.chords[s]
			endian.put_u16(buf[off:off + 2], .Little, c.code)
			buf[off + 2] = u8(c.kind)
			buf[off + 3] = transmute(u8)c.mods
			off += 4
		}
	}
	cksum := hash.fnv64a(buf[:off])
	endian.put_u64(buf[off:off + 8], .Little, cksum)
	return buf
}

// Decodes and applies a `HTINP001` binary override blob onto existing `Action_ID` definitions.
input_actions_decode_binary :: proc(data: []u8, defs: ^[HOT_INPUT_MAX_ACTIONS]Input_Action_Def) -> (applied: int, ok: bool) {
	if defs == nil || len(data) < 24 do return 0, false
	if string(data[0:8]) != INPUT_BIN_MAGIC do return 0, false
	ver, ok_v := endian.get_u32(data[8:12], .Little)
	cnt, ok_c := endian.get_u16(data[12:14], .Little)
	if !ok_v || !ok_c || ver != INPUT_BIN_VERSION do return 0, false
	expected_len := 16 + int(cnt) * 13 + 8
	if len(data) != expected_len do return 0, false
	want_cksum, ok_ck := endian.get_u64(data[expected_len - 8:expected_len], .Little)
	if !ok_ck || hash.fnv64a(data[:expected_len - 8]) != want_cksum do return 0, false

	off := 16
	for _ in 0 ..< int(cnt) {
		aid := Action_ID(data[off])
		off += 1
		chords: [INPUT_CHORD_SLOTS]Input_Chord
		for s in 0 ..< INPUT_CHORD_SLOTS {
			code, _ := endian.get_u16(data[off:off + 2], .Little)
			k_raw := data[off + 2]
			m_raw := data[off + 3]
			if k_raw <= u8(Input_Source_Kind.Gamepad_Axis_Neg) {
				chords[s] = Input_Chord{
					code = code,
					kind = Input_Source_Kind(k_raw),
					mods = transmute(Input_Mods)(m_raw & 0x07),
				}
			}
			off += 4
		}
		if aid >= 1 && aid <= ACTION_ID_MAX_DISCRETE && defs[aid].occupied {
			defs[aid].chords = chords
			applied += 1
		}
	}
	return applied, true
}

// ─────────────────────────────────────────────────────────────
// ONE-TIME LEGACY JSON READ-ONLY MIGRATION
// ─────────────────────────────────────────────────────────────

@(private = "file")
_Legacy_Action_Mapping :: struct {
	primary_key:     input.Key,
	primary_mouse:   bool,
	primary_mbtn:    input.Mouse_Button,
	secondary_key:   input.Key,
	secondary_mouse: bool,
	secondary_mbtn:  input.Mouse_Button,
	gamepad_btn:     u8,
	use_mouse_btn:   bool,
	mouse_btn:       input.Mouse_Button,
}

@(private = "file")
_Legacy_Action_Item :: struct {
	name:      string,
	mapping:   _Legacy_Action_Mapping,
	is_custom: bool,
}

@(private = "file")
_legacy_gamepad_to_chord :: proc(legacy_btn: u8) -> Input_Chord {
	switch legacy_btn {
	case 1:  return input_chord_make_gamepad_btn(.SOUTH)
	case 2:  return input_chord_make_gamepad_btn(.EAST)
	case 3:  return input_chord_make_gamepad_btn(.WEST)
	case 4:  return input_chord_make_gamepad_btn(.NORTH)
	case 5:  return input_chord_make_gamepad_btn(.LEFT_SHOULDER)
	case 6:  return input_chord_make_gamepad_btn(.RIGHT_SHOULDER)
	case 7:  return input_chord_make_gamepad_axis(.LEFT_TRIGGER, true)
	case 8:  return input_chord_make_gamepad_axis(.RIGHT_TRIGGER, true)
	case 9:  return input_chord_make_gamepad_btn(.BACK)
	case 10: return input_chord_make_gamepad_btn(.START)
	case 11: return input_chord_make_gamepad_btn(.LEFT_STICK)
	case 12: return input_chord_make_gamepad_btn(.RIGHT_STICK)
	case 13: return input_chord_make_gamepad_btn(.DPAD_UP)
	case 14: return input_chord_make_gamepad_btn(.DPAD_DOWN)
	case 15: return input_chord_make_gamepad_btn(.DPAD_LEFT)
	case 16: return input_chord_make_gamepad_btn(.DPAD_RIGHT)
	}
	return {}
}

@(private = "file")
_try_migrate_legacy_json :: proc(defs: ^[HOT_INPUT_MAX_ACTIONS]Input_Action_Def, name_map: ^map[string]Action_ID) -> bool {
	json_path := "ProjectSettings/input_actions.json"
	if pr := active_project_root(); pr != "" {
		cand, _ := filepath.join({pr, "ProjectSettings", "input_actions.json"}, context.temp_allocator)
		if os.exists(cand) do json_path = cand
	}
	data, err := vfs_read_entire_file(json_path, context.temp_allocator)
	if err != nil || len(data) == 0 do return false
	loaded: [dynamic]_Legacy_Action_Item
	if json.unmarshal(data, &loaded, allocator = context.temp_allocator) != nil || len(loaded) == 0 {
		return false
	}

	_act_reg_clear_defs(defs, name_map)
	next_id := 1
	for item in loaded {
		nm := _sanitize_action_enum_ident(item.name, context.temp_allocator)
		if nm == "" do continue
		// Skip the 4 dead unbound legacy Look_* keyboard stubs if completely unbound
		if (nm == "Look_Left" || nm == "Look_Right" || nm == "Look_Up" || nm == "Look_Down") &&
		   item.mapping.primary_key == .UNKNOWN && !item.mapping.primary_mouse &&
		   item.mapping.secondary_key == .UNKNOWN && !item.mapping.secondary_mouse &&
		   item.mapping.gamepad_btn == 0 {
			continue
		}
		if next_id > int(ACTION_ID_MAX_DISCRETE) do break
		c0: Input_Chord
		if item.mapping.primary_mouse || item.mapping.use_mouse_btn {
			c0 = input_chord_make_mouse(item.mapping.primary_mouse ? item.mapping.primary_mbtn : item.mapping.mouse_btn)
		} else {
			c0 = input_chord_make_key(item.mapping.primary_key)
		}
		c1: Input_Chord
		if item.mapping.secondary_mouse {
			c1 = input_chord_make_mouse(item.mapping.secondary_mbtn)
		} else {
			c1 = input_chord_make_key(item.mapping.secondary_key)
		}
		c2 := _legacy_gamepad_to_chord(item.mapping.gamepad_btn)
		_act_reg_put_def(defs, name_map, Input_Action_Def{
			id       = Action_ID(next_id),
			occupied = true,
			name     = nm,
			chords   = {c0, c1, c2},
		})
		next_id += 1
	}
	return next_id > 1
}

// ─────────────────────────────────────────────────────────────
// REGISTRY LIFECYCLE, PERSISTENCE & HOT-TABLE SYNC
// ─────────────────────────────────────────────────────────────

input_actions_set_editor_sync_hook :: proc(cb: Input_Actions_Editor_Sync_Hook) {
	_act_reg.editor_sync_hook = cb
}

// Overrides the `.odin` storage path (intended for isolated unit/red-team tests).
input_actions_set_storage_override :: proc(path: string) {
	alloc := _act_reg_alloc()
	if _act_reg.storage_override != "" {
		delete(_act_reg.storage_override, alloc)
		_act_reg.storage_override = ""
	}
	if path != "" {
		_act_reg.storage_override = strings.clone(path, alloc)
	}
}

input_actions_source_path :: proc(allocator := context.temp_allocator) -> string {
	if _act_reg.storage_override != "" {
		return strings.clone(_act_reg.storage_override, allocator)
	}
	if pr := active_project_root(); pr != "" {
		p, _ := filepath.join({pr, "input_actions", "input_actions.odin"}, allocator)
		return p
	}
	return strings.clone("ProjectSettings/input_actions.odin", allocator)
}

@(private = "file")
_act_reg_ensure_init :: proc() {
	if _act_reg.initialized do return
	_act_reg.initialized = true
	_act_reg.boot_tick = time.tick_now()
	_act_reg.name_lower_to_id = make(map[string]Action_ID, 32, _act_reg_alloc())
	input_actions_reload_for_active_project()
}

// Loads `<Project>/input_actions/input_actions.odin` (falling back to one-time legacy JSON migration
// or canonical defaults) and syncs pinned IDs into `Hot_Input_Table`.
input_actions_reload_for_active_project :: proc() {
	alloc := _act_reg_alloc()

	if !_act_reg.initialized {
		_act_reg.initialized = true
		_act_reg.boot_tick = time.tick_now()
		_act_reg.name_lower_to_id = make(map[string]Action_ID, 32, alloc)
	}

	src_path := input_actions_source_path(context.temp_allocator)
	loaded_ok := false
	// Use VFS-aware read so standalone `.pak` builds load packed `input_actions/input_actions.odin`!
	if raw, err := vfs_read_entire_file(src_path, context.temp_allocator); err == nil && len(raw) > 0 {
		if cnt, ok := input_actions_parse_odin(string(raw), &_act_reg.defs, &_act_reg.name_lower_to_id); ok && cnt > 0 {
			loaded_ok = true
		}
	}
	if !loaded_ok && _act_reg.storage_override == "" && src_path != "input_actions/input_actions.odin" {
		if raw, err := vfs_read_entire_file("input_actions/input_actions.odin", context.temp_allocator); err == nil && len(raw) > 0 {
			if cnt, ok := input_actions_parse_odin(string(raw), &_act_reg.defs, &_act_reg.name_lower_to_id); ok && cnt > 0 {
				loaded_ok = true
				src_path = "input_actions/input_actions.odin"
			}
		}
	}
	if !loaded_ok {
		if _act_reg.storage_override == "" && _try_migrate_legacy_json(&_act_reg.defs, &_act_reg.name_lower_to_id) {
			loaded_ok = true
		} else {
			_act_reg_seed_defaults(&_act_reg.defs, &_act_reg.name_lower_to_id)
		}
	}

	if _act_reg.storage_override == "" {
		_ = _input_actions_load_binary_overrides_into(&_act_reg.defs)
	}

	if _act_reg.loaded_from_path != "" do delete(_act_reg.loaded_from_path, alloc)
	_act_reg.loaded_from_path = strings.clone(src_path, alloc)
	_act_reg.revision += 1
	_act_reg.synced_revision = 0
}

input_actions_overrides_bin_path :: proc(allocator := context.temp_allocator) -> string {
	if _act_reg.storage_override != "" {
		dir := filepath.dir(_act_reg.storage_override)
		p, _ := filepath.join({dir, "input_overrides.bin"}, allocator)
		return p
	}
	dir := runtime_user_data_dir("Input", context.temp_allocator)
	p, _ := filepath.join({dir, "input_overrides.bin"}, allocator)
	return p
}

@(private = "file")
_input_actions_load_binary_overrides_into :: proc(defs: ^[HOT_INPUT_MAX_ACTIONS]Input_Action_Def) -> int {
	when ODIN_TEST {
		if _act_reg.storage_override == "" do return 0
	}
	p := input_actions_overrides_bin_path(context.temp_allocator)
	if !os.exists(p) do return 0
	raw, err := os.read_entire_file(p, context.temp_allocator)
	if err != nil || len(raw) == 0 do return 0
	applied, ok := input_actions_decode_binary(raw, defs)
	return ok ? applied : 0
}

// Saves runtime player keybind overrides to compact checksummed binary `HTINP001`
// inside the per-game AppData/UserSettings folder (works cleanly in shipped `.pak` games!).
input_actions_save_binary_overrides :: proc() -> bool {
	_act_reg_ensure_init()
	when ODIN_TEST {
		if _act_reg.storage_override == "" do return true
	}
	if _act_reg.storage_override == "" && is_project_hub_startup() do return false
	p := input_actions_overrides_bin_path(context.temp_allocator)
	if dir := filepath.dir(p); dir != "" && dir != "." {
		_ = os.make_directory_all(dir)
	}
	blob := input_actions_encode_binary(_act_reg.defs[:], context.temp_allocator)
	if len(blob) == 0 do return false
	return os_write_file_atomic(p, blob)
}

// Runtime player rebind API (supports keyboard, mouse, and gamepad chords + binary persistence).
input_action_rebind_runtime :: proc(action_name: string, chord: Input_Chord, slot: int = 0) -> bool {
	id, ok := input_action_find_by_name(action_name)
	if !ok || id == 0 do return false
	if !input_action_set_chord(id, slot, chord, persist = false) do return false
	_ = input_actions_save_binary_overrides()
	return true
}

// Writes the current action definitions to the project's pure `.odin` source file (zero JSON!).
input_actions_save_odin :: proc() -> bool {
	_act_reg_ensure_init()
	src_path := input_actions_source_path(context.temp_allocator)
	if _act_reg.storage_override == "" {
		if is_project_hub_startup() || !path_is_writable_in_active_project(src_path) {
			return false
		}
	}
	if dir := filepath.dir(src_path); dir != "" && dir != "." {
		_ = os.make_directory_all(dir)
	}
	odin_src := input_actions_serialize_odin(_act_reg.defs[:], context.temp_allocator)
	return os_write_file_atomic(src_path, transmute([]u8)odin_src)
}

// Syncs all occupied pinned action IDs from the L2 registry into `Hot_Input_Table` once per epoch/revision.
input_actions_ensure_synced_to_hot_table :: proc() {
	_act_reg_ensure_init()
	_hot_in_ensure_init()
	if _act_reg.synced_hot_epoch == _hot_in.reset_epoch && _act_reg.synced_revision == _act_reg.revision {
		return
	}
	for i in 1 ..= int(ACTION_ID_MAX_DISCRETE) {
		d := _act_reg.defs[i]
		if d.occupied && d.name != "" {
			hot_input_pin_action_id(u8(d.id), d.name)
		}
	}
	_act_reg.synced_hot_epoch = _hot_in.reset_epoch
	_act_reg.synced_revision  = _act_reg.revision
}

// ─────────────────────────────────────────────────────────────
// PUBLIC PINNED-u8 REGISTRY QUERIES & MUTATORS
// ─────────────────────────────────────────────────────────────

input_action_find_by_name :: proc(name: string) -> (Action_ID, bool) {
	if name == "" do return ACTION_ID_NONE, false
	_act_reg_ensure_init()
	low := strings.to_lower(strings.trim_space(name), context.temp_allocator)
	if id, ok := _act_reg.name_lower_to_id[low]; ok && _act_reg.defs[id].occupied {
		return id, true
	}
	return ACTION_ID_NONE, false
}

input_action_get :: proc(aid: Action_ID) -> (Input_Action_Def, bool) {
	_act_reg_ensure_init()
	id_i := int(aid)
	if id_i < 1 || id_i > int(ACTION_ID_MAX_DISCRETE) || !_act_reg.defs[id_i].occupied {
		return {}, false
	}
	return _act_reg.defs[id_i], true
}

input_action_count :: proc() -> int {
	_act_reg_ensure_init()
	n := 0
	for i in 1 ..= int(ACTION_ID_MAX_DISCRETE) {
		if _act_reg.defs[i].occupied do n += 1
	}
	return n
}

input_action_list_active :: proc(allocator := context.temp_allocator) -> []Input_Action_Def {
	_act_reg_ensure_init()
	out := make([dynamic]Input_Action_Def, 0, 24, allocator)
	for i in 1 ..= int(ACTION_ID_MAX_DISCRETE) {
		if _act_reg.defs[i].occupied {
			append(&out, _act_reg.defs[i])
		}
	}
	return out[:]
}

input_action_list_names :: proc(allocator := context.temp_allocator) -> []string {
	_act_reg_ensure_init()
	out := make([dynamic]string, 0, 24, allocator)
	for i in 1 ..= int(ACTION_ID_MAX_DISCRETE) {
		if _act_reg.defs[i].occupied && _act_reg.defs[i].name != "" {
			append(&out, strings.clone(_act_reg.defs[i].name, allocator))
		}
	}
	return out[:]
}

// Registers a new action in the first free `u8` slot (`1..253`), or returns the existing pinned ID.
input_action_register_or_find :: proc(
	name:      string,
	primary:   Input_Chord = {},
	secondary: Input_Chord = {},
	gamepad:   Input_Chord = {},
	persist:   bool = true,
) -> (aid: Action_ID, created: bool) {
	_act_reg_ensure_init()
	clean := _sanitize_action_enum_ident(name, context.temp_allocator)
	if clean == "" do return ACTION_ID_NONE, false
	if existing, ok := input_action_find_by_name(clean); ok {
		return existing, false
	}
	free_id := ACTION_ID_NONE
	for i in 1 ..= int(ACTION_ID_MAX_DISCRETE) {
		if !_act_reg.defs[i].occupied {
			free_id = Action_ID(i)
			break
		}
	}
	if free_id == ACTION_ID_NONE do return ACTION_ID_NONE, false

	_act_reg_put_def(&_act_reg.defs, &_act_reg.name_lower_to_id, Input_Action_Def{
		id       = free_id,
		occupied = true,
		name     = clean,
		chords   = {primary, secondary, gamepad},
	})
	_act_reg.revision += 1
	hot_input_pin_action_id(u8(free_id), clean)
	if persist {
		_ = input_actions_save_odin()
		if _act_reg.editor_sync_hook != nil {
			_act_reg.editor_sync_hook("", clean, input_actions_source_path(context.temp_allocator))
		}
	}
	return free_id, true
}

// Renames an action IN PLACE while keeping its pinned `Action_ID` unchanged (live bindings never break!).
input_action_rename :: proc(aid: Action_ID, new_name: string, persist: bool = true) -> (old_name: string, ok: bool) {
	_act_reg_ensure_init()
	id_i := int(aid)
	if id_i < 1 || id_i > int(ACTION_ID_MAX_DISCRETE) || !_act_reg.defs[id_i].occupied {
		return "", false
	}
	clean := _sanitize_action_enum_ident(new_name, context.temp_allocator)
	if clean == "" do return "", false
	cur_name := _act_reg.defs[id_i].name
	if cur_name == clean do return cur_name, false
	if other_id, exists := input_action_find_by_name(clean); exists && other_id != aid {
		return "", false
	}
	old_copy := strings.clone(cur_name, context.temp_allocator)
	_act_reg_put_def(&_act_reg.defs, &_act_reg.name_lower_to_id, Input_Action_Def{
		id        = aid,
		occupied  = true,
		name      = clean,
		chords    = _act_reg.defs[id_i].chords,
		prev_down = _act_reg.defs[id_i].prev_down,
	})
	_act_reg.revision += 1
	hot_input_rename_action_id(u8(aid), old_copy, clean)
	if persist {
		_ = input_actions_save_odin()
		if _act_reg.editor_sync_hook != nil {
			_act_reg.editor_sync_hook(old_copy, clean, input_actions_source_path(context.temp_allocator))
		}
	}
	return old_copy, true
}

// Frees `aid`'s slot WITHOUT shifting any other action's `u8` ID, and unbinds its hot bucket cleanly.
input_action_delete :: proc(aid: Action_ID, persist: bool = true) -> bool {
	_act_reg_ensure_init()
	id_i := int(aid)
	if id_i < 1 || id_i > int(ACTION_ID_MAX_DISCRETE) || !_act_reg.defs[id_i].occupied {
		return false
	}
	alloc := _act_reg_alloc()

	old_copy := strings.clone(_act_reg.defs[id_i].name, context.temp_allocator)
	old_low  := strings.to_lower(old_copy, context.temp_allocator)
	if old_k, _, ok_k := _map_find_key(&_act_reg.name_lower_to_id, old_low); ok_k {
		delete_key(&_act_reg.name_lower_to_id, old_k)
		delete(old_k, alloc)
	}
	delete(_act_reg.defs[id_i].name, alloc)
	_act_reg.defs[id_i] = {}
	_act_reg.revision += 1
	hot_input_clear_action_bucket(u8(aid), old_copy)
	if persist {
		_ = input_actions_save_odin()
		if _act_reg.editor_sync_hook != nil {
			_act_reg.editor_sync_hook(old_copy, "", input_actions_source_path(context.temp_allocator))
		}
	}
	return true
}

input_action_set_chord :: proc(aid: Action_ID, slot: int, chord: Input_Chord, persist: bool = true) -> bool {
	_act_reg_ensure_init()
	id_i := int(aid)
	if id_i < 1 || id_i > int(ACTION_ID_MAX_DISCRETE) || !_act_reg.defs[id_i].occupied do return false
	if slot < 0 || slot >= INPUT_CHORD_SLOTS do return false
	_act_reg.defs[id_i].chords[slot] = chord
	_act_reg.revision += 1
	if persist {
		_ = input_actions_save_odin()
	}
	return true
}

input_action_reset_defaults :: proc(persist: bool = true) {
	_act_reg_ensure_init()
	_act_reg_seed_defaults(&_act_reg.defs, &_act_reg.name_lower_to_id)
	_act_reg.revision += 1
	_act_reg.synced_revision = 0
	input_actions_ensure_synced_to_hot_table()
	if persist {
		_ = input_actions_save_odin()
		if _act_reg.storage_override != "" || !is_project_hub_startup() {
			if ov_p := input_actions_overrides_bin_path(context.temp_allocator); os.exists(ov_p) {
				_ = os.remove(ov_p)
			}
		}
	}
}

// ─────────────────────────────────────────────────────────────
// HARDWARE CHORD & ANALOG VECTOR EVALUATION (KB + MOUSE + GAMEPAD)
// ─────────────────────────────────────────────────────────────

@(private = "file")
_mods_currently_held :: proc(req: Input_Mods) -> bool {
	if req == {} do return true
	if .Ctrl  in req && !(input.key_down(.LCTRL)  || input.key_down(.RCTRL))  do return false
	if .Shift in req && !(input.key_down(.LSHIFT) || input.key_down(.RSHIFT)) do return false
	if .Alt   in req && !(input.key_down(.LALT)   || input.key_down(.RALT))   do return false
	return true
}

input_chord_eval :: proc(
	c:                 Input_Chord,
	ui_blocks_mouse:   bool,
	prev_down:         bool,
	trigger_threshold: f32 = INPUT_TRIGGER_THRESHOLD,
) -> (down, pressed, released: bool) {
	if c.kind == .None do return false, false, false
	mods_ok := _mods_currently_held(c.mods)
	switch c.kind {
	case .None:
		return false, false, false
	case .Key:
		k := input.Key(c.code)
		if k == .UNKNOWN do return false, false, false
		d := mods_ok && input.key_down(k)
		p := mods_ok && input.key_pressed(k)
		r := input.key_released(k) || (prev_down && !d)
		return d, p, r
	case .Mouse_Button:
		b := input.Mouse_Button(c.code)
		if b == .Wheel_Up || b == .Wheel_Down {
			if ui_blocks_mouse || !mods_ok do return false, false, false
			hit := input.mouse_pressed(b)
			return hit, hit, false
		}
		d := !ui_blocks_mouse && mods_ok && input.mouse_down(b)
		p := !ui_blocks_mouse && mods_ok && input.mouse_pressed(b)
		// Always allow mouse release even if pointer drifted onto UI (anti-stuck-button!)
		r := input.mouse_released(b) || (prev_down && !d)
		return d, p, r
	case .Gamepad_Button:
		gb := input.Gamepad_Button(c.code)
		for pad in 0 ..< input.MAX_GAMEPADS {
			if !input.gamepad_connected(pad) do continue
			if input.gamepad_down(gb, pad)     do down     = true
			if input.gamepad_pressed(gb, pad)  do pressed  = true
			if input.gamepad_released(gb, pad) do released = true
		}
		return down, pressed, released
	case .Gamepad_Axis_Pos, .Gamepad_Axis_Neg:
		ax := input.Gamepad_Axis(c.code)
		hi := clamp(trigger_threshold, 0.1, 0.9)
		lo := max(hi - 0.15, 0.05)
		thresh := prev_down ? lo : hi
		for pad in 0 ..< input.MAX_GAMEPADS {
			if !input.gamepad_connected(pad) do continue
			v := input.gamepad_axis(ax, 0.0, pad)
			if c.kind == .Gamepad_Axis_Pos && v >= thresh {
				down = true
				break
			}
			if c.kind == .Gamepad_Axis_Neg && v <= -thresh {
				down = true
				break
			}
		}
		pressed  = down && !prev_down
		released = !down && prev_down
		return down, pressed, released
	}
	return false, false, false
}

// Polls all 3 binding slots of `aid`, updates `prev_down` (for clean analog trigger / chord edges),
// and returns `(pressed, released, down)` for this frame.
input_action_poll_and_step :: proc(aid: Action_ID, ui_blocks_mouse: bool, trigger_threshold: f32 = INPUT_TRIGGER_THRESHOLD) -> (pressed, released, down: bool) {
	_act_reg_ensure_init()
	id_i := int(aid)
	if id_i < 1 || id_i > int(ACTION_ID_MAX_DISCRETE) || !_act_reg.defs[id_i].occupied {
		return false, false, false
	}
	def := &_act_reg.defs[id_i]
	prev := def.prev_down
	any_down, any_press, any_rel := false, false, false
	for s in 0 ..< INPUT_CHORD_SLOTS {
		if def.chords[s].kind == .None do continue
		d, p, r := input_chord_eval(def.chords[s], ui_blocks_mouse, prev, trigger_threshold)
		if d do any_down  = true
		if p do any_press = true
		if r do any_rel   = true
	}
	// Edge synthesis when combining multiple slots (e.g. holding Space while releasing Gamepad A stays down)
	pressed  = any_press || (any_down && !prev)
	released = !any_down && (any_rel || prev)
	down     = any_down
	def.prev_down = down
	if pressed {
		def.last_pressed_time = time.duration_seconds(time.tick_since(_act_reg.boot_tick))
	}
	return pressed, released, down
}

input_action_is_down :: proc(aid: Action_ID, ui_blocks_mouse: bool = false, trigger_threshold: f32 = INPUT_TRIGGER_THRESHOLD) -> bool {
	_act_reg_ensure_init()
	id_i := int(aid)
	if id_i < 1 || id_i > int(ACTION_ID_MAX_DISCRETE) || !_act_reg.defs[id_i].occupied do return false
	def := _act_reg.defs[id_i]
	for s in 0 ..< INPUT_CHORD_SLOTS {
		if def.chords[s].kind == .None do continue
		d, _, _ := input_chord_eval(def.chords[s], ui_blocks_mouse, def.prev_down, trigger_threshold)
		if d do return true
	}
	return false
}

input_action_is_pressed :: proc(aid: Action_ID, ui_blocks_mouse: bool = false, trigger_threshold: f32 = INPUT_TRIGGER_THRESHOLD) -> bool {
	_act_reg_ensure_init()
	id_i := int(aid)
	if id_i < 1 || id_i > int(ACTION_ID_MAX_DISCRETE) || !_act_reg.defs[id_i].occupied do return false
	def := _act_reg.defs[id_i]
	for s in 0 ..< INPUT_CHORD_SLOTS {
		if def.chords[s].kind == .None do continue
		_, p, _ := input_chord_eval(def.chords[s], ui_blocks_mouse, def.prev_down, trigger_threshold)
		if p do return true
	}
	return false
}

input_action_is_released :: proc(aid: Action_ID, trigger_threshold: f32 = INPUT_TRIGGER_THRESHOLD) -> bool {
	_act_reg_ensure_init()
	id_i := int(aid)
	if id_i < 1 || id_i > int(ACTION_ID_MAX_DISCRETE) || !_act_reg.defs[id_i].occupied do return false
	def := _act_reg.defs[id_i]
	any_down, any_rel := false, false
	for s in 0 ..< INPUT_CHORD_SLOTS {
		if def.chords[s].kind == .None do continue
		d, _, r := input_chord_eval(def.chords[s], false, def.prev_down, trigger_threshold)
		if d do any_down = true
		if r do any_rel  = true
	}
	return !any_down && any_rel
}

// Evaluates dedicated Move (`254`) vector: blends digital `Move_Forward/Back/Left/Right`
// with SDL3 Left Analog Stick (Y-inverted so Stick-Up == +1.0 matching `W`).
input_action_movement_vector :: proc(deadzone: f32 = 0.15) -> [2]f32 {
	_act_reg_ensure_init()
	v := [2]f32{0, 0}
	if id, ok := input_action_find_by_name("Move_Right");   ok && input_action_is_down(id) do v.x += 1
	if id, ok := input_action_find_by_name("Move_Left");    ok && input_action_is_down(id) do v.x -= 1
	if id, ok := input_action_find_by_name("Move_Forward"); ok && input_action_is_down(id) do v.y += 1
	if id, ok := input_action_find_by_name("Move_Back");    ok && input_action_is_down(id) do v.y -= 1
	if l2 := v.x * v.x + v.y * v.y; l2 > 1.0 {
		v = linalg.normalize(v)
	}
	// Blend Left Analog Stick from any connected gamepad (preferring larger magnitude)
	for pad in 0 ..< input.MAX_GAMEPADS {
		if !input.gamepad_connected(pad) do continue
		st := input.gamepad_stick(true, deadzone, pad)
		stick_v := [2]f32{st.x, -st.y}
		if linalg.length2(stick_v) > linalg.length2(v) {
			v = stick_v
		}
	}
	return v
}

// Evaluates dedicated Look (`255`) vector: blends raw mouse delta (radian-scaled) + Right Analog Stick.
// Set `include_mouse = false` to sample gamepad right-stick look even when mouse capture is unlocked.
input_action_look_vector :: proc(
	dt:                  f32,
	mouse_sensitivity:   f32 = 1.0,
	mouse_yaw_mult:      f32 = 1.0,
	mouse_pitch_mult:    f32 = 1.0,
	gamepad_sensitivity: f32 = 1.0,
	deadzone:            f32 = 0.15,
	invert_y:            bool = false,
	include_mouse:       bool = true,
) -> [2]f32 {
	look: [2]f32
	if include_mouse {
		delta := input.mouse_delta()
		ym := mouse_yaw_mult   > 0.0 ? mouse_yaw_mult   : 1.0
		pm := mouse_pitch_mult > 0.0 ? mouse_pitch_mult : 1.0
		look = [2]f32{delta.x * ym, delta.y * pm} * (mouse_sensitivity * INPUT_MOUSE_COUNT_TO_RAD)
	}

	if dt > 0.0 {
		gp_scale := gamepad_sensitivity * 3.0 * dt
		for pad in 0 ..< input.MAX_GAMEPADS {
			if !input.gamepad_connected(pad) do continue
			st := input.gamepad_stick(false, deadzone, pad)
			if st.x != 0 || st.y != 0 {
				look.x += st.x * gp_scale
				look.y += st.y * gp_scale
				break
			}
		}
	}
	if invert_y do look.y = -look.y
	return look
}

// ─────────────────────────────────────────────────────────────
// TOKENIZER-ACCURATE PROJECT REFERENCE SCANNER & SCRIPT REWRITER
// ─────────────────────────────────────────────────────────────

@(private = "file")
_Input_Span_Edit :: struct {
	start: int,
	end:   int,
	line:  int,
	col:   int,
	repl:  string,
}

@(private = "file")
_is_input_call_ident :: proc(name: string) -> bool {
	switch name {
	case "bind_input", "bind_inputs", "bind_action", "unbind_action", "action_id",
	     "Hot_Input_Desc", "claim_action", "claim_action_by_name", "release_action",
	     "release_action_by_name", "is_action_down", "is_action_pressed", "is_action_released",
	     "hot_input_bind", "hot_input_intern_action", "hot_input_dispatch_action",
	     "input_action_find_by_name":
		return true
	}
	return false
}

@(private = "file")
_collect_odin_action_edits :: proc(src, old_name, new_name: string, allocator := context.temp_allocator) -> []_Input_Span_Edit {
	if src == "" || old_name == "" do return nil
	toks := make([dynamic]tokenizer.Token, 0, 256, context.temp_allocator)
	tz: tokenizer.Tokenizer
	tokenizer.init(&tz, src, "scan.odin", proc(pos: tokenizer.Pos, msg: string, args: ..any) {})
	for {
		tk := tokenizer.scan(&tz)
		if tk.kind == .EOF do break
		if tk.kind == .Comment do continue
		append(&toks, tk)
	}

	out := make([dynamic]_Input_Span_Edit, 0, 8, allocator)
	quoted_old := fmt.tprintf("%q", old_name)
	quoted_new := new_name != "" ? fmt.tprintf("%q", new_name) : ""

	// Track enclosing call/struct context (`hot.bind_input(...)`, `Hot_Input_Desc{...}`, etc.)
	ctx_stack := make([dynamic]bool, 0, 16, context.temp_allocator)
	in_input_ctx := 0

	for i := 0; i < len(toks); i += 1 {
		tk := toks[i]
		if tk.kind == .Open_Paren || tk.kind == .Open_Brace {
			is_in := false
			if i > 0 && toks[i - 1].kind == .Ident && _is_input_call_ident(toks[i - 1].text) {
				is_in = true
			}
			append(&ctx_stack, is_in)
			if is_in do in_input_ctx += 1
			continue
		}
		if tk.kind == .Close_Paren || tk.kind == .Close_Brace {
			if len(ctx_stack) > 0 {
				was_in := pop(&ctx_stack)
				if was_in && in_input_ctx > 0 do in_input_ctx -= 1
			}
			continue
		}

		// Case 1: Qualified enum selector `Action.OldName` or `Input_Action.OldName`
		if tk.kind == .Ident && tk.text == old_name && i >= 2 && toks[i - 1].kind == .Period {
			prev_id := toks[i - 2]
			if prev_id.kind == .Ident && (prev_id.text == "Action" || prev_id.text == "Input_Action") {
				append(&out, _Input_Span_Edit{
					start = tk.pos.offset,
					end   = tk.pos.offset + len(tk.text),
					line  = tk.pos.line,
					col   = tk.pos.column,
					repl  = new_name,
				})
				continue
			}
		}

		// Case 2: Implicit enum selector `.OldName` inside an input call/struct (`hot.bind_input(self, .Jump, ...)` / `claim_action(.Jump, ...)`)
		if in_input_ctx > 0 && tk.kind == .Ident && tk.text == old_name && i >= 1 && toks[i - 1].kind == .Period {
			is_implicit := (i == 1) || (toks[i - 2].kind != .Ident && toks[i - 2].kind != .Close_Paren && toks[i - 2].kind != .Close_Bracket)
			// Never rewrite named non-action enum arguments like `edge = .Pressed`
			if is_implicit && i >= 3 && toks[i - 2].kind == .Eq && toks[i - 3].kind == .Ident && toks[i - 3].text != "action" {
				is_implicit = false
			}
			if is_implicit {
				append(&out, _Input_Span_Edit{
					start = tk.pos.offset,
					end   = tk.pos.offset + len(tk.text),
					line  = tk.pos.line,
					col   = tk.pos.column,
					repl  = new_name,
				})
				continue
			}
		}

		// Case 3: Exact quoted string `"OldName"` inside an input call/struct (`hot.bind_input(self, "Jump", ...)` / `Hot_Input_Desc{action = "Jump"}`)
		if in_input_ctx > 0 && tk.kind == .String && tk.text == quoted_old {
			// Never rewrite named callback proc fields like `target_proc = "Jump"`
			if i >= 2 && toks[i - 1].kind == .Eq && toks[i - 2].kind == .Ident && toks[i - 2].text == "target_proc" {
				continue
			}
			append(&out, _Input_Span_Edit{
				start = tk.pos.offset,
				end   = tk.pos.offset + len(tk.text),
				line  = tk.pos.line,
				col   = tk.pos.column,
				repl  = quoted_new,
			})
		}
	}
	return out[:]
}

@(private = "file")
_line_snippet_at :: proc(src: string, line_1based: int, allocator := context.temp_allocator) -> string {
	cur := 1
	start := 0
	for i := 0; i <= len(src); i += 1 {
		if i == len(src) || src[i] == '\n' {
			if cur == line_1based {
				return strings.clone(strings.trim_space(src[start:i]), allocator)
			}
			cur += 1
			start = i + 1
		}
	}
	return ""
}

@(private = "file")
_collect_project_script_files :: proc(root_dir: string, skip_abs_norm: string, out_odin: ^[dynamic]string, out_bodin: ^[dynamic]string, allocator := context.temp_allocator, depth: int = 0) {
	if root_dir == "" || depth > 12 do return
	dh, oerr := os.open(root_dir)
	if oerr != nil do return
	defer os.close(dh)
	entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
	if rerr != nil do return
	for fi in entries {
		nm := fi.name
		if nm == "" || nm == "." || nm == ".." do continue
		if fi.type == .Symlink || os_is_symlink_or_junction(fi.fullpath) do continue
		if fi.type == .Directory {
			if nm == ".git" || nm == "builds" || nm == "library" || nm == "tools" || nm == "external" || nm == "vendor" || nm == "node_modules" {
				continue
			}
			_collect_project_script_files(fi.fullpath, skip_abs_norm, out_odin, out_bodin, allocator, depth + 1)
			continue
		}
		norm_p, _ := strings.replace_all(fi.fullpath, "\\", "/", context.temp_allocator)
		if skip_abs_norm != "" && strings.equal_fold(norm_p, skip_abs_norm) do continue
		if strings.has_suffix(norm_p, ".odin") {
			append(out_odin, strings.clone(fi.fullpath, allocator))
		} else if strings.has_suffix(norm_p, ".bodin") {
			append(out_bodin, strings.clone(fi.fullpath, allocator))
		}
	}
}

// Scans project `.odin` scripts and `.bodin` Blueprints for every reference to `action_name`.
input_action_find_references :: proc(action_name: string, root_dir: string = "", allocator := context.temp_allocator) -> []Input_Action_Ref_Hit {
	if action_name == "" do return nil
	scan_root := root_dir
	if scan_root == "" do scan_root = active_project_root()
	if scan_root == "" do return nil

	skip_src, _ := strings.replace_all(input_actions_source_path(context.temp_allocator), "\\", "/", context.temp_allocator)
	odin_files  := make([dynamic]string, 0, 32, context.temp_allocator)
	bodin_files := make([dynamic]string, 0, 16, context.temp_allocator)
	_collect_project_script_files(scan_root, skip_src, &odin_files, &bodin_files, context.temp_allocator)

	hits := make([dynamic]Input_Action_Ref_Hit, 0, 16, allocator)

	for fp in odin_files {
		raw, err := os.read_entire_file(fp, context.temp_allocator)
		if err != nil || len(raw) == 0 do continue
		src := string(raw)
		if !strings.contains(src, action_name) do continue
		edits := _collect_odin_action_edits(src, action_name, action_name, context.temp_allocator)
		for ed in edits {
			append(&hits, Input_Action_Ref_Hit{
				file_path = strings.clone(fp, allocator),
				line      = ed.line,
				col       = ed.col,
				preview   = _line_snippet_at(src, ed.line, allocator),
				is_bodin  = false,
			})
		}
	}

	for fp in bodin_files {
		raw, err := os.read_entire_file(fp, context.temp_allocator)
		if err != nil || len(raw) == 0 do continue
		g: Visual_Graph
		if !vg_load_from_bytes(&g, raw) do continue
		for n in g.nodes {
			if (n.kind == .Bind_Input_Action || n.kind == .Unbind_Input_Action) && strings.equal_fold(n.action_name, action_name) {
				append(&hits, Input_Action_Ref_Hit{
					file_path = strings.clone(fp, allocator),
					line      = n.uid,
					col       = 0,
					preview   = fmt.aprintf("Node #%d: %s", n.uid, n.title, allocator = allocator),
					is_bodin  = true,
				})
			} else if n.kind == .Make_Array && (n.target_var_or_type == "hot.Hot_Input_Desc" || n.target_var_or_type == "Hot_Input_Desc") {
				for inp, ri in n.inputs {
					act_s, _, _, _, _, _ := vg_parse_input_desc_row(inp.default_str)
					if strings.equal_fold(act_s, action_name) {
						append(&hits, Input_Action_Ref_Hit{
							file_path = strings.clone(fp, allocator),
							line      = n.uid,
							col       = ri,
							preview   = fmt.aprintf("Make_Array #%d[%d]: %s", n.uid, ri, act_s, allocator = allocator),
							is_bodin  = true,
						})
					}
				}
			}
		}
		vg_destroy_graph(&g)
	}
	return hits[:]
}

// Rewrites all references to `old_name` -> `new_name` across project `.odin` scripts and `.bodin` Blueprints.
input_action_rewrite_references :: proc(old_name, new_name: string, root_dir: string = "") -> (files_changed: int, edits_applied: int) {
	clean_new := _sanitize_action_enum_ident(new_name, context.temp_allocator)
	if old_name == "" || clean_new == "" || old_name == clean_new do return 0, 0
	scan_root := root_dir
	if scan_root == "" do scan_root = active_project_root()
	if scan_root == "" do return 0, 0

	skip_src, _ := strings.replace_all(input_actions_source_path(context.temp_allocator), "\\", "/", context.temp_allocator)
	odin_files  := make([dynamic]string, 0, 32, context.temp_allocator)
	bodin_files := make([dynamic]string, 0, 16, context.temp_allocator)
	_collect_project_script_files(scan_root, skip_src, &odin_files, &bodin_files, context.temp_allocator)

	for fp in odin_files {
		raw, err := os.read_entire_file(fp, context.temp_allocator)
		if err != nil || len(raw) == 0 do continue
		src := string(raw)
		if !strings.contains(src, old_name) do continue
		edits := _collect_odin_action_edits(src, old_name, clean_new, context.temp_allocator)
		if len(edits) == 0 do continue
		sb := strings.builder_make(0, len(src) + len(edits) * 8, context.temp_allocator)
		cursor := 0
		for ed in edits {
			if ed.start < cursor || ed.end > len(src) do continue
			strings.write_string(&sb, src[cursor:ed.start])
			strings.write_string(&sb, ed.repl)
			cursor = ed.end
			edits_applied += 1
		}
		strings.write_string(&sb, src[cursor:])
		rewritten := strings.to_string(sb)
		if !path_is_writable_in_active_project(fp) do continue
		if os_write_file_atomic(fp, transmute([]u8)rewritten) {
			files_changed += 1
		}
	}

	for fp in bodin_files {
		raw, err := os.read_entire_file(fp, context.temp_allocator)
		if err != nil || len(raw) == 0 do continue
		if !vg_is_bodin_v3_bytes(raw) do continue
		g: Visual_Graph
		if !vg_load_from_bytes(&g, raw) do continue
		defer vg_destroy_graph(&g)

		g_dirty := false
		for &n in g.nodes {
			if (n.kind == .Bind_Input_Action || n.kind == .Unbind_Input_Action) && strings.equal_fold(n.action_name, old_name) {
				if n.action_name != "" do delete(n.action_name)
				n.action_name = strings.clone(clean_new)
				if n.title != "" do delete(n.title)
				n.title = strings.clone(fmt.tprintf("%s Input Action (%s)", n.kind == .Bind_Input_Action ? "Bind" : "Unbind", clean_new))
				g_dirty = true
				edits_applied += 1
			} else if n.kind == .Make_Array && (n.target_var_or_type == "hot.Hot_Input_Desc" || n.target_var_or_type == "Hot_Input_Desc") {
				for &inp in n.inputs {
					act_s, tp_s, ed_v, pri_v, msk_v, pt_v := vg_parse_input_desc_row(inp.default_str)
					if strings.equal_fold(act_s, old_name) {
						msk_expr := vg_parse_input_desc_row_mask_expr(inp.default_str)
						new_row := vg_format_input_desc_row(clean_new, tp_s, ed_v, pri_v, msk_v, pt_v, context.allocator, mask_expr = msk_expr)
						if inp.default_str != "" do delete(inp.default_str)
						inp.default_str = new_row
						g_dirty = true
						edits_applied += 1
					}
				}
			}
		}

		if g_dirty {
			if !path_is_writable_in_active_project(fp) do continue
			if out_bytes := vg_serialize_bodin_v3(&g, allocator = context.temp_allocator); len(out_bytes) > 0 {
				if os_write_file_atomic(fp, out_bytes) {
					files_changed += 1
				}
			}
		}
	}
	return files_changed, edits_applied
}
