package input_manager_editor

// =============================================================================
// INPUT MANAGER V2 EDITOR WINDOW (`input_manager_editor.odin`)
// =============================================================================
// Zero-JSON pure-Odin Input Action & Axis Router UI with Odin-spirit transparency:
//   - Non-intrusive idle-delayed tooltips (`widgets.tooltip_delayed`) explain exact
//     limits (`1..253` u8 IDs, `254=Move`, `255=Look`, `0..63` priority, 16-byte
//     `Hot_Input_Slot` cache-line layout, `u32` private state masks, stolen-release
//     anti-stuck-key latch, and why each decision exists — zero black boxes!).
//   - Animated `widgets.focus_list_*` Key / Mouse / Gamepad / Trigger selector with
//     optional `Ctrl`/`Shift`/`Alt` modifier chords.
//   - Direct Input Listener capturing Keyboard (+ modifiers), Mouse, Wheel, AND real
//     SDL3 Gamepad buttons + analog `LT`/`RT` triggers.
//   - Reference-aware Rename (auto-rewrites `.odin` scripts & `.bodin` Blueprints
//     while keeping the pinned `u8` ID unchanged) and Delete (lists exact `file:line`
//     call sites before confirming).
//   - Live per-action routing inspector (active slot count, winning priority, EX/PASS)
//     and 16-byte hot-table memory/dispatch telemetry.

import "base:runtime"
import "core:fmt"
import "core:path/filepath"
import "core:strings"
import icons "haati:editor/icons"
import thm "haati:editor/theme"
import widgets "haati:editor/widgets"
import wnd "haati:editor/window"
import engine "haati:engine"
import input "haati:engine/input"
import im "haati:external/odin-imgui"
import input_mgr "haati:packages/input_manager"

Input_Choice_Kind :: enum {
	Keyboard,
	Mouse,
	Gamepad,
}

Input_Choice :: struct {
	name:         string,
	search_terms: string,
	kind:         Input_Choice_Kind,
	chord:        engine.Input_Chord,
}

@(private = "file")
CURATED_INPUTS := [?]Input_Choice{
	// Keyboard - Special / Navigation / Common
	{"Escape (ESC)", "escape esc cancel exit menu pause", .Keyboard, {u16(input.Key.ESCAPE), .Key, {}}},
	{"Spacebar", "space spacebar jump activate", .Keyboard, {u16(input.Key.SPACE), .Key, {}}},
	{"Enter / Return", "return enter confirm accept ok", .Keyboard, {u16(input.Key.RETURN), .Key, {}}},
	{"Tab", "tab switch next cycle", .Keyboard, {u16(input.Key.TAB), .Key, {}}},
	{"Backspace", "backspace delete erase", .Keyboard, {u16(input.Key.BACKSPACE), .Key, {}}},
	{"Delete", "delete del remove", .Keyboard, {u16(input.Key.DELETE), .Key, {}}},
	{"Insert", "insert ins", .Keyboard, {u16(input.Key.INSERT), .Key, {}}},
	{"Home", "home start", .Keyboard, {u16(input.Key.HOME), .Key, {}}},
	{"End", "end finish", .Keyboard, {u16(input.Key.END), .Key, {}}},
	{"Page Up", "pageup pgup up", .Keyboard, {u16(input.Key.PAGEUP), .Key, {}}},
	{"Page Down", "pagedown pgdn down", .Keyboard, {u16(input.Key.PAGEDOWN), .Key, {}}},
	{"Up Arrow", "up arrow forward north", .Keyboard, {u16(input.Key.UP), .Key, {}}},
	{"Down Arrow", "down arrow back backward south", .Keyboard, {u16(input.Key.DOWN), .Key, {}}},
	{"Left Arrow", "left arrow west", .Keyboard, {u16(input.Key.LEFT), .Key, {}}},
	{"Right Arrow", "right arrow east", .Keyboard, {u16(input.Key.RIGHT), .Key, {}}},

	// Keyboard - Modifiers
	{"Left Shift", "left shift lshift sprint run dash", .Keyboard, {u16(input.Key.LSHIFT), .Key, {}}},
	{"Right Shift", "right shift rshift sprint run", .Keyboard, {u16(input.Key.RSHIFT), .Key, {}}},
	{"Left Ctrl", "left ctrl control lctrl crouch duck", .Keyboard, {u16(input.Key.LCTRL), .Key, {}}},
	{"Right Ctrl", "right ctrl control rctrl", .Keyboard, {u16(input.Key.RCTRL), .Key, {}}},
	{"Left Alt", "left alt lalt walk alternate", .Keyboard, {u16(input.Key.LALT), .Key, {}}},
	{"Right Alt", "right alt ralt alternate", .Keyboard, {u16(input.Key.RALT), .Key, {}}},
	{"Left Super (Windows)", "left super windows win cmd gui lgui", .Keyboard, {u16(input.Key.LGUI), .Key, {}}},
	{"Right Super (Windows)", "right super windows win cmd gui rgui", .Keyboard, {u16(input.Key.RGUI), .Key, {}}},
	{"Caps Lock", "caps lock capslock", .Keyboard, {u16(input.Key.CAPSLOCK), .Key, {}}},

	// Keyboard - Letters A-Z
	{"A", "a left strafe", .Keyboard, {u16(input.Key.A), .Key, {}}},
	{"B", "b buy backpack", .Keyboard, {u16(input.Key.B), .Key, {}}},
	{"C", "c crouch duck character", .Keyboard, {u16(input.Key.C), .Key, {}}},
	{"D", "d right strafe", .Keyboard, {u16(input.Key.D), .Key, {}}},
	{"E", "e use interact action", .Keyboard, {u16(input.Key.E), .Key, {}}},
	{"F", "f flashlight interact use parry", .Keyboard, {u16(input.Key.F), .Key, {}}},
	{"G", "g grenade drop throw", .Keyboard, {u16(input.Key.G), .Key, {}}},
	{"H", "h heal horn help", .Keyboard, {u16(input.Key.H), .Key, {}}},
	{"I", "i inventory items info", .Keyboard, {u16(input.Key.I), .Key, {}}},
	{"J", "j journal quest log", .Keyboard, {u16(input.Key.J), .Key, {}}},
	{"K", "k kill skill", .Keyboard, {u16(input.Key.K), .Key, {}}},
	{"L", "l light lock log", .Keyboard, {u16(input.Key.L), .Key, {}}},
	{"M", "m map menu", .Keyboard, {u16(input.Key.M), .Key, {}}},
	{"N", "n nightvision next notes", .Keyboard, {u16(input.Key.N), .Key, {}}},
	{"O", "o options objectives open", .Keyboard, {u16(input.Key.O), .Key, {}}},
	{"P", "p pause photo party", .Keyboard, {u16(input.Key.P), .Key, {}}},
	{"Q", "q lean ability switch", .Keyboard, {u16(input.Key.Q), .Key, {}}},
	{"R", "r reload restart ready", .Keyboard, {u16(input.Key.R), .Key, {}}},
	{"S", "s back backward down reverse", .Keyboard, {u16(input.Key.S), .Key, {}}},
	{"T", "t talk chat text team", .Keyboard, {u16(input.Key.T), .Key, {}}},
	{"U", "u ui undo", .Keyboard, {u16(input.Key.U), .Key, {}}},
	{"V", "v melee voice vault view", .Keyboard, {u16(input.Key.V), .Key, {}}},
	{"W", "w forward move up", .Keyboard, {u16(input.Key.W), .Key, {}}},
	{"X", "x prone extra examine", .Keyboard, {u16(input.Key.X), .Key, {}}},
	{"Y", "y chat yes yell", .Keyboard, {u16(input.Key.Y), .Key, {}}},
	{"Z", "z zoom prone sleep", .Keyboard, {u16(input.Key.Z), .Key, {}}},

	// Keyboard - Numbers 0-9
	{"1", "1 one slot weapon skill", .Keyboard, {u16(input.Key._1), .Key, {}}},
	{"2", "2 two slot weapon skill", .Keyboard, {u16(input.Key._2), .Key, {}}},
	{"3", "3 three slot weapon skill", .Keyboard, {u16(input.Key._3), .Key, {}}},
	{"4", "4 four slot weapon skill", .Keyboard, {u16(input.Key._4), .Key, {}}},
	{"5", "5 five slot weapon skill", .Keyboard, {u16(input.Key._5), .Key, {}}},
	{"6", "6 six slot weapon skill", .Keyboard, {u16(input.Key._6), .Key, {}}},
	{"7", "7 seven slot weapon skill", .Keyboard, {u16(input.Key._7), .Key, {}}},
	{"8", "8 eight slot weapon skill", .Keyboard, {u16(input.Key._8), .Key, {}}},
	{"9", "9 nine slot weapon skill", .Keyboard, {u16(input.Key._9), .Key, {}}},
	{"0", "0 zero slot weapon skill", .Keyboard, {u16(input.Key._0), .Key, {}}},

	// Keyboard - Function Keys F1-F12
	{"F1", "f1 help", .Keyboard, {u16(input.Key.F1), .Key, {}}},
	{"F2", "f2 rename", .Keyboard, {u16(input.Key.F2), .Key, {}}},
	{"F3", "f3 search find", .Keyboard, {u16(input.Key.F3), .Key, {}}},
	{"F4", "f4", .Keyboard, {u16(input.Key.F4), .Key, {}}},
	{"F5", "f5 quicksave save refresh", .Keyboard, {u16(input.Key.F5), .Key, {}}},
	{"F6", "f6 save", .Keyboard, {u16(input.Key.F6), .Key, {}}},
	{"F7", "f7", .Keyboard, {u16(input.Key.F7), .Key, {}}},
	{"F8", "f8", .Keyboard, {u16(input.Key.F8), .Key, {}}},
	{"F9", "f9 quickload load", .Keyboard, {u16(input.Key.F9), .Key, {}}},
	{"F10", "f10 menu", .Keyboard, {u16(input.Key.F10), .Key, {}}},
	{"F11", "f11 fullscreen", .Keyboard, {u16(input.Key.F11), .Key, {}}},
	{"F12", "f12 screenshot dev", .Keyboard, {u16(input.Key.F12), .Key, {}}},

	// Keyboard - Symbols & Punctuation
	{"Grave / Tilde (`/~)", "grave tilde console dev debug ` ~", .Keyboard, {u16(input.Key.GRAVE), .Key, {}}},
	{"Minus (-)", "minus dash hyphen subtract -", .Keyboard, {u16(input.Key.MINUS), .Key, {}}},
	{"Equals (=)", "equals equal plus add =", .Keyboard, {u16(input.Key.EQUALS), .Key, {}}},
	{"Left Bracket ([)", "bracket left [ {", .Keyboard, {u16(input.Key.LEFTBRACKET), .Key, {}}},
	{"Right Bracket (])", "bracket right ] }", .Keyboard, {u16(input.Key.RIGHTBRACKET), .Key, {}}},
	{"Backslash (\\)", "backslash pipe \\ |", .Keyboard, {u16(input.Key.BACKSLASH), .Key, {}}},
	{"Semicolon (;)", "semicolon colon ; :", .Keyboard, {u16(input.Key.SEMICOLON), .Key, {}}},
	{"Apostrophe (')", "apostrophe quote ' \"", .Keyboard, {u16(input.Key.APOSTROPHE), .Key, {}}},
	{"Comma (,)", "comma less , <", .Keyboard, {u16(input.Key.COMMA), .Key, {}}},
	{"Period (.)", "period dot greater . >", .Keyboard, {u16(input.Key.PERIOD), .Key, {}}},
	{"Slash (/)", "slash divide question / ?", .Keyboard, {u16(input.Key.SLASH), .Key, {}}},
	{"Print Screen", "printscreen prtscr capture", .Keyboard, {u16(input.Key.PRINTSCREEN), .Key, {}}},
	{"Scroll Lock", "scrolllock scroll", .Keyboard, {u16(input.Key.SCROLLLOCK), .Key, {}}},
	{"Pause / Break", "pause break", .Keyboard, {u16(input.Key.PAUSE), .Key, {}}},

	// Keyboard - Numpad
	{"NumPad 0", "numpad pad 0 zero", .Keyboard, {u16(input.Key.KP_0), .Key, {}}},
	{"NumPad 1", "numpad pad 1 one", .Keyboard, {u16(input.Key.KP_1), .Key, {}}},
	{"NumPad 2", "numpad pad 2 two", .Keyboard, {u16(input.Key.KP_2), .Key, {}}},
	{"NumPad 3", "numpad pad 3 three", .Keyboard, {u16(input.Key.KP_3), .Key, {}}},
	{"NumPad 4", "numpad pad 4 four", .Keyboard, {u16(input.Key.KP_4), .Key, {}}},
	{"NumPad 5", "numpad pad 5 five", .Keyboard, {u16(input.Key.KP_5), .Key, {}}},
	{"NumPad 6", "numpad pad 6 six", .Keyboard, {u16(input.Key.KP_6), .Key, {}}},
	{"NumPad 7", "numpad pad 7 seven", .Keyboard, {u16(input.Key.KP_7), .Key, {}}},
	{"NumPad 8", "numpad pad 8 eight", .Keyboard, {u16(input.Key.KP_8), .Key, {}}},
	{"NumPad 9", "numpad pad 9 nine", .Keyboard, {u16(input.Key.KP_9), .Key, {}}},
	{"NumPad Divide (/)", "numpad divide slash /", .Keyboard, {u16(input.Key.KP_DIVIDE), .Key, {}}},
	{"NumPad Multiply (*)", "numpad multiply star *", .Keyboard, {u16(input.Key.KP_MULTIPLY), .Key, {}}},
	{"NumPad Minus (-)", "numpad minus subtract -", .Keyboard, {u16(input.Key.KP_MINUS), .Key, {}}},
	{"NumPad Plus (+)", "numpad plus add +", .Keyboard, {u16(input.Key.KP_PLUS), .Key, {}}},
	{"NumPad Enter", "numpad enter return", .Keyboard, {u16(input.Key.KP_ENTER), .Key, {}}},
	{"NumPad Period (.)", "numpad dot period decimal .", .Keyboard, {u16(input.Key.KP_PERIOD), .Key, {}}},

	// Mouse Buttons & Wheel
	{"Mouse Left Click (M1)", "mouse left lmb primary fire attack click button 1 m1", .Mouse, {u16(input.Mouse_Button.Left), .Mouse_Button, {}}},
	{"Mouse Right Click (M2)", "mouse right rmb secondary aim zoom click button 2 m2", .Mouse, {u16(input.Mouse_Button.Right), .Mouse_Button, {}}},
	{"Mouse Middle Click (M3)", "mouse middle mmb wheel click button 3 m3", .Mouse, {u16(input.Mouse_Button.Middle), .Mouse_Button, {}}},
	{"Mouse Back (M4)", "mouse back x1 button 4 thumb side m4", .Mouse, {u16(input.Mouse_Button.X1), .Mouse_Button, {}}},
	{"Mouse Forward (M5)", "mouse forward x2 button 5 thumb side m5", .Mouse, {u16(input.Mouse_Button.X2), .Mouse_Button, {}}},
	{"Mouse Wheel Up", "mouse wheel scroll up roll weapon zoom up", .Mouse, {u16(input.Mouse_Button.Wheel_Up), .Mouse_Button, {}}},
	{"Mouse Wheel Down", "mouse wheel scroll down roll weapon zoom jump down", .Mouse, {u16(input.Mouse_Button.Wheel_Down), .Mouse_Button, {}}},

	// Gamepad Buttons & Analog Triggers (direct 1:1 SDL3 GamepadButton / GamepadAxis!)
	{"Gamepad A / Cross (South)", "gamepad controller a cross south jump accept button", .Gamepad, {u16(input.Gamepad_Button.SOUTH), .Gamepad_Button, {}}},
	{"Gamepad B / Circle (East)", "gamepad controller b circle east crouch duck cancel back", .Gamepad, {u16(input.Gamepad_Button.EAST), .Gamepad_Button, {}}},
	{"Gamepad X / Square (West)", "gamepad controller x square west reload interact use", .Gamepad, {u16(input.Gamepad_Button.WEST), .Gamepad_Button, {}}},
	{"Gamepad Y / Triangle (North)", "gamepad controller y triangle north switch weapon", .Gamepad, {u16(input.Gamepad_Button.NORTH), .Gamepad_Button, {}}},
	{"Gamepad Left Bumper (LB / L1)", "gamepad controller lb l1 bumper shoulder left", .Gamepad, {u16(input.Gamepad_Button.LEFT_SHOULDER), .Gamepad_Button, {}}},
	{"Gamepad Right Bumper (RB / R1)", "gamepad controller rb r1 bumper shoulder right", .Gamepad, {u16(input.Gamepad_Button.RIGHT_SHOULDER), .Gamepad_Button, {}}},
	{"Gamepad Left Trigger (LT / L2)", "gamepad controller lt l2 trigger aim brake left axis", .Gamepad, {u16(input.Gamepad_Axis.LEFT_TRIGGER), .Gamepad_Axis_Pos, {}}},
	{"Gamepad Right Trigger (RT / R2)", "gamepad controller rt r2 trigger fire shoot gas right axis", .Gamepad, {u16(input.Gamepad_Axis.RIGHT_TRIGGER), .Gamepad_Axis_Pos, {}}},
	{"Gamepad Back / View / Select", "gamepad controller back view select scoreboard map", .Gamepad, {u16(input.Gamepad_Button.BACK), .Gamepad_Button, {}}},
	{"Gamepad Start / Menu", "gamepad controller start menu pause escape options", .Gamepad, {u16(input.Gamepad_Button.START), .Gamepad_Button, {}}},
	{"Gamepad Left Stick Click (L3)", "gamepad controller l3 thumb left stick click sprint run", .Gamepad, {u16(input.Gamepad_Button.LEFT_STICK), .Gamepad_Button, {}}},
	{"Gamepad Right Stick Click (R3)", "gamepad controller r3 thumb right stick click melee", .Gamepad, {u16(input.Gamepad_Button.RIGHT_STICK), .Gamepad_Button, {}}},
	{"Gamepad D-Pad Up", "gamepad controller dpad up arrow north", .Gamepad, {u16(input.Gamepad_Button.DPAD_UP), .Gamepad_Button, {}}},
	{"Gamepad D-Pad Down", "gamepad controller dpad down arrow south", .Gamepad, {u16(input.Gamepad_Button.DPAD_DOWN), .Gamepad_Button, {}}},
	{"Gamepad D-Pad Left", "gamepad controller dpad left arrow west", .Gamepad, {u16(input.Gamepad_Button.DPAD_LEFT), .Gamepad_Button, {}}},
	{"Gamepad D-Pad Right", "gamepad controller dpad right arrow east", .Gamepad, {u16(input.Gamepad_Button.DPAD_RIGHT), .Gamepad_Button, {}}},
	{"Gamepad Left Paddle (P3)", "gamepad controller paddle left", .Gamepad, {u16(input.Gamepad_Button.LEFT_PADDLE1), .Gamepad_Button, {}}},
	{"Gamepad Right Paddle (P1)", "gamepad controller paddle right", .Gamepad, {u16(input.Gamepad_Button.RIGHT_PADDLE1), .Gamepad_Button, {}}},
	{"Gamepad Touchpad", "gamepad controller touchpad ps4 ps5", .Gamepad, {u16(input.Gamepad_Button.TOUCHPAD), .Gamepad_Button, {}}},
}

// ─────────────────────────────────────────────────────────────
// NON-INTRUSIVE TRANSPARENT ODIN ARCHITECTURE TOOLTIPS
// ─────────────────────────────────────────────────────────────

@(private = "file")
_TIP_ARCH_OVERVIEW : cstring : `Haati Input Architecture (Zero-JSON, Zero-Black-Box):

1. Action IDs are pinned u8 values (1..253):
   - 0        = None / Invalid
   - 1..253   = Discrete project actions (253 max so every ID fits in 1 byte
                and indexes a flat [256] bucket array with zero string hashing!)
   - 254      = Move (dedicated 2D vector: WASD / Arrows + Left Stick)
   - 255      = Look (dedicated 2D vector: Mouse Delta + Right Stick)
   Deleting action #6 frees slot #6 without shifting #7..#253.

2. 16-Byte Cache-Packed Hot_Input_Slot (4 slots per 64B CPU cache line):
   - state_mask : u32 (4B)  — 32 script-private bit_set[$E; u32] flags (0 = Always)
   - entity_idx : u32 (4B)  — generational Transform_Handle index
   - entity_gen : u16 (2B)  — dead-entity guard (auto-pruned lazily)
   - proc_slot  : u16 (2B)  — cold dispatch target (0 = nil/parked)
   - hdr        : bit_field u16 (2B):
       * priority    (6 bits): 0..63 — higher wins
       * edge        (2 bits): Pressed / Released / Both / Held
       * passthrough (1 bit) : false (default) = exclusive; true = allow lower
       * active      (1 bit) : 1-bit live mute/unmute
       * was_pressed (1 bit) : anti-stuck-key stolen-release latch
   - handle_tag : u16 (2B)  — survives lazy branch-trim reorders

3. Zero-JSON Pure .odin Source of Truth:
   Saved as <Project>/input_actions/input_actions.odin (import via "project:input_actions").
   Renaming an action keeps its u8 ID pinned and rewrites project scripts & Blueprints!`

@(private = "file")
_TIP_PINNED_ID_COL : cstring : `Pinned u8 Action ID (1..253):
- Fits in a single byte so Hot_Input_Table indexes buckets[id] in O(1) with zero hashing.
- 253 discrete actions is far above any keyboard + mouse + gamepad combined.
- IDs 254 (Move) and 255 (Look) are dedicated analog 2D vector channels.
- Deleting an action frees its slot without renumbering other actions.
- Renaming an action keeps the exact same u8 ID so live handles stay valid.`

@(private = "file")
_TIP_ROUTING_COL : cstring : `Unified Priority Routing (0..63, 6 bits in Input_Header):
- Min priority = 0 (lowest background listener)
- Max priority = 63 (highest hard override)
- Recommended tiers:
    1  = Locomotion / base character movement
    5  = Active abilities / channeling / climbing
    15 = Menus / inventory / modal gameplay UI
    63 = Engine / pause / hard modal takeover
- Exclusive (EXCL, default): highest active slot consumes input; lower slots stop.
- Passthrough (PASS): observer fires AND lets lower priorities also receive input.
- Anti-Stuck-Key: if a higher priority, mute, or stun steals a held action,
  the shadowed slot receives ONE clean release/cancel signal automatically.`

@(private = "file")
_TIP_CHORD_SLOTS : cstring : `4-Byte Input_Chord (code: u16 + kind: u8 + mods: Ctrl/Shift/Alt):
- Keyboard uses SDL3 physical Scancodes (WASD stays in the same physical
  position on QWERTY, AZERTY, and QWERTZ keyboards automatically).
- Supports optional Ctrl / Shift / Alt modifier chords on PC slots.
- Gamepad supports direct SDL3 buttons + analog LT/RT triggers with
  hysteresis (press >= Trigger Threshold, release <= Threshold - 0.15).
- Left-Click (M1): Searchable selector + modifier checkboxes
- Right-Click (M2): Direct live listener (Key / Mouse / Wheel / Gamepad)`

@(private = "file")
_TIP_TELEMETRY : cstring : `Live 16-Byte Hot-Input Table Telemetry:
- Every active binding costs exactly 16 bytes (4 bindings per 64B cache line).
- Mutations (mask change, mute, swap) only set 1 dirty bit (~1 ns);
  lazy branch-trimming partitions & sorts ONLY when that action actually fires.
- Per-frame dispatch scans ONLY bound buckets via hardware tzcnt (0 ns for unbound actions).`

// ─────────────────────────────────────────────────────────────
// MODAL & EDITOR STATE
// ─────────────────────────────────────────────────────────────

@(private = "file") _trigger_open_selector:   bool = false
@(private = "file") _selector_open:           bool = false
@(private = "file") _selector_action_id:      engine.Action_ID = 0
@(private = "file") _selector_slot:           int = 0
@(private = "file") _selector_search_buf:     [64]u8
@(private = "file") _selector_filter_cat:     int = 0 // 0: All, 1: Keyboard, 2: Mouse, 3: Gamepad
@(private = "file") _selector_focus_search:   bool = false
@(private = "file") _selector_mods:           engine.Input_Mods

@(private = "file") _trigger_open_listener:   bool = false
@(private = "file") _listener_open:           bool = false
@(private = "file") _listener_action_id:      engine.Action_ID = 0
@(private = "file") _listener_slot:           int = 0
@(private = "file") _listener_ready:          bool = false

@(private = "file") _trigger_open_rename:     bool = false
@(private = "file") _rename_modal_open:       bool = false
@(private = "file") _rename_action_id:        engine.Action_ID = 0
@(private = "file") _rename_old_name:         string = ""
@(private = "file") _rename_buf:              [64]u8
@(private = "file") _rename_focus:            bool = false
@(private = "file") _rename_rewrite_scripts:  bool = true
@(private = "file") _rename_ref_hits:         [dynamic]engine.Input_Action_Ref_Hit

@(private = "file") _trigger_open_delete:     bool = false
@(private = "file") _delete_modal_open:       bool = false
@(private = "file") _delete_action_id:        engine.Action_ID = 0
@(private = "file") _delete_action_name:      string = ""
@(private = "file") _delete_ref_hits:         [dynamic]engine.Input_Action_Ref_Hit

@(private = "file") _trigger_open_manual:     bool = false
@(private = "file") _manual_modal_open:       bool = false
@(private = "file") _manual_modal_label:      string = ""
@(private = "file") _manual_target_ptr:       ^f32 = nil
@(private = "file") _manual_temp_val:         f32 = 0.0
@(private = "file") _manual_min:              f32 = 0.0
@(private = "file") _manual_max:              f32 = 5.0
@(private = "file") _manual_focus:            bool = false
@(private = "file") _quick_input_val:         f32 = 0.0

@(private = "file") _new_action_buf:          [64]u8
@(private = "file") _show_add_action:         bool = false
@(private = "file") _status_banner_buf:       [256]u8
@(private = "file") _status_banner_time:      f64 = 0.0

@(private = "file")
_set_status_banner :: proc(msg: string) {
	widgets.buf_set(_status_banner_buf[:], msg)
	_status_banner_time = im.GetTime()
}

@(private = "file")
_clear_ref_hits :: proc(hits: ^[dynamic]engine.Input_Action_Ref_Hit) {
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	for h in hits^ {
		if h.file_path != "" do delete(h.file_path)
		if h.preview   != "" do delete(h.preview)
	}
	clear(hits)
}

@(private = "file")
_scan_refs_into :: proc(action_name: string, dst: ^[dynamic]engine.Input_Action_Ref_Hit) {
	_clear_ref_hits(dst)
	if action_name == "" do return
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	found := engine.input_action_find_references(action_name, "", context.temp_allocator)
	for h in found {
		append(dst, engine.Input_Action_Ref_Hit{
			file_path = strings.clone(h.file_path),
			line      = h.line,
			col       = h.col,
			preview   = strings.clone(h.preview),
			is_bodin  = h.is_bodin,
		})
	}
}

@(private = "file")
_open_rename_modal :: proc(aid: engine.Action_ID) {
	def, ok := input_mgr.get_action_def(aid)
	if !ok do return
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	if _rename_old_name != "" do delete(_rename_old_name)
	_rename_old_name = strings.clone(def.name)
	_rename_action_id = aid
	widgets.buf_set(_rename_buf[:], def.name)
	_rename_rewrite_scripts = true
	_rename_focus = true
	_scan_refs_into(def.name, &_rename_ref_hits)
	_trigger_open_rename = true
}

@(private = "file")
_open_delete_modal :: proc(aid: engine.Action_ID) {
	def, ok := input_mgr.get_action_def(aid)
	if !ok do return
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	if _delete_action_name != "" do delete(_delete_action_name)
	_delete_action_name = strings.clone(def.name)
	_delete_action_id = aid
	_scan_refs_into(def.name, &_delete_ref_hits)
	_trigger_open_delete = true
}

@(private = "file")
_assign_choice_to_slot :: proc(aid: engine.Action_ID, slot: int, choice: Input_Choice, mods: engine.Input_Mods) {
	c := choice.chord
	if choice.kind == .Keyboard || choice.kind == .Mouse {
		// Never attach a modifier onto itself (e.g. Left Shift doesn't require Shift mod)
		if choice.kind == .Keyboard {
			k := input.Key(c.code)
			if k == .LCTRL || k == .RCTRL {
				c.mods = mods - {.Ctrl}
			} else if k == .LSHIFT || k == .RSHIFT {
				c.mods = mods - {.Shift}
			} else if k == .LALT || k == .RALT {
				c.mods = mods - {.Alt}
			} else {
				c.mods = mods
			}
		} else {
			c.mods = mods
		}
		target_slot := slot == 1 ? 1 : 0
		_ = input_mgr.rebind_chord(aid, target_slot, c)
	} else {
		c.mods = {}
		_ = input_mgr.rebind_chord(aid, 2, c)
	}
}

// ─────────────────────────────────────────────────────────────
// 1. SEARCHABLE INPUT SELECTOR MODAL (ANIMATED FOCUS LIST + MODS)
// ─────────────────────────────────────────────────────────────
@(private = "file")
_draw_selector_modal :: proc() {
	if !_selector_open do return

	st := im.GetStyle()
	im.PushFontFloat(nil, st.FontSizeBase * wnd.get_modal_scale())
	defer im.PopFont()

	widgets.center_next_window_on_active_monitor(.Appearing)
	im.SetNextWindowSize({600, 560}, .Appearing)

	if im.BeginPopupModal("Select Input Binding", &_selector_open, {}) {
		def, _ := input_mgr.get_action_def(_selector_action_id)
		slot_name := "Primary PC"
		if _selector_slot == 1 do slot_name = "Secondary PC"
		else if _selector_slot == 2 do slot_name = "Gamepad / Controller"

		im.TextColoredUnformatted({0.3, 0.75, 1.0, 1.0}, fmt.ctprintf("Action #%d: %s  |  Slot: %s", u8(def.id), def.name, slot_name))
		im.TextDisabled("Filter below, pick optional modifier chords (PC), or switch to Direct Input Listener.")
		im.Separator()

		// Quick Switch to Direct Input Listener
		im.PushStyleColorImVec4(.Button, {0.2, 0.35, 0.55, 1.0})
		im.PushStyleColorImVec4(.ButtonHovered, {0.28, 0.48, 0.75, 1.0})
		if im.Button(">> Switch to Direct Input Listener (Key / Mouse / Wheel / Gamepad)", {-1, 30}) {
			_selector_open = false
			im.CloseCurrentPopup()
			_trigger_open_listener = true
			_listener_action_id = _selector_action_id
			_listener_slot = _selector_slot
		}
		im.PopStyleColor(2)

		// Optional PC modifier chord toggles (Ctrl / Shift / Alt)
		if _selector_slot != 2 {
			im.Spacing()
			im.AlignTextToFramePadding()
			im.TextDisabled("Modifier Chord:")
			im.SameLine(0, 8)
			c_ctrl  := .Ctrl  in _selector_mods
			c_shift := .Shift in _selector_mods
			c_alt   := .Alt   in _selector_mods
			if im.Checkbox("Ctrl##sel_m_c", &c_ctrl) {
				if c_ctrl { _selector_mods += {.Ctrl} } else { _selector_mods -= {.Ctrl} }
			}
			im.SameLine(0, 8)
			if im.Checkbox("Shift##sel_m_s", &c_shift) {
				if c_shift { _selector_mods += {.Shift} } else { _selector_mods -= {.Shift} }
			}
			im.SameLine(0, 8)
			if im.Checkbox("Alt##sel_m_a", &c_alt) {
				if c_alt { _selector_mods += {.Alt} } else { _selector_mods -= {.Alt} }
			}
			widgets.tooltip_delayed("Optional 3-bit modifier chord packed inside the 4-byte Input_Chord.\nExample: check Ctrl + select E -> binds Ctrl+E.")
		}

		im.Spacing()
		im.Separator()
		im.Spacing()

		im.Text("Search:")
		im.SameLine()
		focus_now := _selector_focus_search
		_selector_focus_search = false
		sr := widgets.search_bar(_selector_search_buf[:], widgets.Search_Bar_Opts{
			id         = "##KeySearchInput",
			hint       = "e.g. Space, RT, Shift, Mouse Left...",
			mode       = .Toolbar,
			width      = 220,
			auto_focus = focus_now,
		})

		im.SameLine()
		im.TextDisabled("|")
		im.SameLine()
		if im.RadioButton("All", _selector_filter_cat == 0) do _selector_filter_cat = 0
		im.SameLine()
		if im.RadioButton("KB", _selector_filter_cat == 1) do _selector_filter_cat = 1
		im.SameLine()
		if im.RadioButton("Mouse", _selector_filter_cat == 2) do _selector_filter_cat = 2
		im.SameLine()
		if im.RadioButton("Gamepad", _selector_filter_cat == 3) do _selector_filter_cat = 3

		terms := widgets.search_terms(sr.query)

		im.BeginChild("##KeySearchResults", {-1, 260}, {.Borders})
		widgets.focus_list_begin()

		match_count := 0
		for choice, i in CURATED_INPUTS {
			if _selector_filter_cat == 1 && choice.kind != .Keyboard do continue
			if _selector_filter_cat == 2 && choice.kind != .Mouse do continue
			if _selector_filter_cat == 3 && choice.kind != .Gamepad do continue

			if len(terms) > 0 && !widgets.search_match(choice.name, terms) && !widgets.search_match(choice.search_terms, terms) {
				continue
			}

			match_count += 1
			tag_col := im.Vec4{0.35, 0.75, 1.0, 1.0}
			tag_str := "KB"
			if choice.kind == .Mouse {
				tag_col = {0.25, 0.90, 0.80, 1.0}
				tag_str = "Mouse"
			} else if choice.kind == .Gamepad {
				tag_col = {0.42, 0.92, 0.35, 1.0}
				tag_str = choice.chord.kind == .Gamepad_Axis_Pos ? "Trigger" : "Pad"
			}

			res := widgets.focus_list_row(widgets.Focus_List_Row_Opts{
				id              = fmt.ctprintf("##in_choice_%d", i),
				label           = choice.name,
				badge_text      = tag_str,
				badge_color     = tag_col,
				allow_hover_sel = true,
				compact         = true,
			})
			if res.clicked {
				_assign_choice_to_slot(_selector_action_id, _selector_slot, choice, _selector_mods)
				_selector_open = false
				im.CloseCurrentPopup()
				break
			}
		}
		widgets.focus_list_end()

		if match_count == 0 {
			im.Spacing()
			im.TextDisabled("No matching keys, mouse buttons, or gamepad controls found.")
		}

		im.EndChild()
		im.Separator()
		im.Spacing()

		if im.Button("Clear / Unbind Slot", {160, 28}) {
			input_mgr.clear_binding_slot(_selector_action_id, _selector_slot)
			_selector_open = false
			im.CloseCurrentPopup()
		}
		im.SameLine()
		if im.Button("Close / Cancel", {120, 28}) {
			_selector_open = false
			im.CloseCurrentPopup()
		}

		im.EndPopup()
	} else {
		_selector_open = false
	}
}

// ─────────────────────────────────────────────────────────────
// 2. LIVE DIRECT INPUT LISTENER (KB + MODS + MOUSE + WHEEL + GAMEPAD!)
// ─────────────────────────────────────────────────────────────
@(private = "file")
_draw_listener_modal :: proc() {
	if !_listener_open do return

	st := im.GetStyle()
	im.PushFontFloat(nil, st.FontSizeBase * wnd.get_modal_scale())
	defer im.PopFont()

	widgets.center_next_window_on_active_monitor(.Appearing)
	im.SetNextWindowSize({520, 270}, .Appearing)

	if im.BeginPopupModal("Listening for Input", &_listener_open, {.NoResize}) {
		def, _ := input_mgr.get_action_def(_listener_action_id)
		slot_name := "Primary PC"
		if _listener_slot == 1 do slot_name = "Secondary PC"
		else if _listener_slot == 2 do slot_name = "Gamepad / Controller"

		im.TextColored({1.0, 0.85, 0.2, 1.0}, icons.ICON_MD_RECORD + " LISTENING FOR INPUT...")
		im.TextUnformatted(fmt.ctprintf("Binding #%d [%s] -> %s", u8(def.id), def.name, slot_name))
		im.TextDisabled("Press ANY Key (hold Ctrl/Shift/Alt for a chord), Mouse button, Wheel,")
		im.TextDisabled("or any connected Gamepad button / LT / RT trigger.")
		im.Spacing()
		im.Separator()
		im.Spacing()

		im.PushStyleColorImVec4(.Button, {0.8, 0.2, 0.2, 1.0})
		im.PushStyleColorImVec4(.ButtonHovered, {0.95, 0.28, 0.28, 1.0})
		im.PushStyleColorImVec4(.ButtonActive, {0.6, 0.1, 0.1, 1.0})
		im.PushStyleColorImVec4(.Text, {1.0, 1.0, 1.0, 1.0})
		red_x_pressed := im.Button(fmt.ctprintf("%s  Cancel / Abort Listening", icons.ICON_MD_CLOSE), {-1, 42})
		red_x_hovered := im.IsItemHovered()
		im.PopStyleColor(4)

		if red_x_pressed {
			_listener_open = false
			im.CloseCurrentPopup()
			im.EndPopup()
			return
		}

		if !_listener_ready {
			io := im.GetIO()
			if !io.MouseDown[0] && !io.MouseDown[1] && !input.mouse_down(.Left) && !input.mouse_down(.Right) {
				_listener_ready = true
			}
		} else if !red_x_hovered {
			bound := false
			held_mods: engine.Input_Mods
			if input.key_down(.LCTRL)  || input.key_down(.RCTRL)  do held_mods += {.Ctrl}
			if input.key_down(.LSHIFT) || input.key_down(.RSHIFT) do held_mods += {.Shift}
			if input.key_down(.LALT)   || input.key_down(.RALT)   do held_mods += {.Alt}

			// 1. Gamepad Buttons & Analog Triggers (LT / RT)
			for pad in 0 ..< input.MAX_GAMEPADS {
				if !input.gamepad_connected(pad) do continue
				for choice in CURATED_INPUTS {
					if choice.kind != .Gamepad do continue
					if choice.chord.kind == .Gamepad_Button {
						if input.gamepad_pressed(input.Gamepad_Button(choice.chord.code), pad) {
							_assign_choice_to_slot(_listener_action_id, 2, choice, {})
							_listener_open = false
							im.CloseCurrentPopup()
							bound = true
							break
						}
					} else if choice.chord.kind == .Gamepad_Axis_Pos {
						if input.gamepad_axis(input.Gamepad_Axis(choice.chord.code), 0.0, pad) >= 0.55 {
							_assign_choice_to_slot(_listener_action_id, 2, choice, {})
							_listener_open = false
							im.CloseCurrentPopup()
							bound = true
							break
						}
					}
				}
				if bound do break
			}

			// 2. Mouse Wheel
			if !bound {
				io := im.GetIO()
				wheel_delta := io.MouseWheel != 0 ? io.MouseWheel : input.wheel()
				if wheel_delta > 0.1 {
					input_mgr.rebind_wheel(_listener_action_id, true, _listener_slot, held_mods)
					_listener_open = false
					im.CloseCurrentPopup()
					bound = true
				} else if wheel_delta < -0.1 {
					input_mgr.rebind_wheel(_listener_action_id, false, _listener_slot, held_mods)
					_listener_open = false
					im.CloseCurrentPopup()
					bound = true
				}
			}

			// 3. Mouse Buttons (M1..M5)
			if !bound {
				if im.IsMouseClicked(.Left) || input.mouse_pressed(.Left) {
					input_mgr.rebind_mouse(_listener_action_id, .Left, _listener_slot, held_mods)
					_listener_open = false; im.CloseCurrentPopup(); bound = true
				} else if im.IsMouseClicked(.Right) || input.mouse_pressed(.Right) {
					input_mgr.rebind_mouse(_listener_action_id, .Right, _listener_slot, held_mods)
					_listener_open = false; im.CloseCurrentPopup(); bound = true
				} else if im.IsMouseClicked(.Middle) || input.mouse_pressed(.Middle) {
					input_mgr.rebind_mouse(_listener_action_id, .Middle, _listener_slot, held_mods)
					_listener_open = false; im.CloseCurrentPopup(); bound = true
				} else if im.IsMouseClicked(im.MouseButton(3)) || input.mouse_pressed(.X1) {
					input_mgr.rebind_mouse(_listener_action_id, .X1, _listener_slot, held_mods)
					_listener_open = false; im.CloseCurrentPopup(); bound = true
				} else if im.IsMouseClicked(im.MouseButton(4)) || input.mouse_pressed(.X2) {
					input_mgr.rebind_mouse(_listener_action_id, .X2, _listener_slot, held_mods)
					_listener_open = false; im.CloseCurrentPopup(); bound = true
				}
			}

			// 4. Keyboard Keys (non-modifier keys pick up currently held Ctrl/Shift/Alt as a chord!)
			if !bound {
				for choice in CURATED_INPUTS {
					if choice.kind != .Keyboard do continue
					k := input.Key(choice.chord.code)
					if k == .UNKNOWN do continue
					if input.key_pressed(k) {
						_assign_choice_to_slot(_listener_action_id, _listener_slot, choice, held_mods)
						_listener_open = false
						im.CloseCurrentPopup()
						bound = true
						break
					}
				}
			}
		}

		im.EndPopup()
	} else {
		_listener_open = false
	}
}

// ─────────────────────────────────────────────────────────────
// 3. REFERENCE-AWARE RENAME & DELETE MODALS (AUTO SCRIPT REWRITE!)
// ─────────────────────────────────────────────────────────────
@(private = "file")
_draw_rename_modal :: proc() {
	if !_rename_modal_open do return

	st := im.GetStyle()
	im.PushFontFloat(nil, st.FontSizeBase * wnd.get_modal_scale())
	defer im.PopFont()

	widgets.center_next_window_on_active_monitor(.Appearing)
	im.SetNextWindowSize({520, 320}, .Appearing)

	if im.BeginPopupModal("Rename Input Action", &_rename_modal_open, {}) {
		widgets.text_coloredf({0.35, 0.80, 1.0, 1.0}, "%s  Rename Action #%d ('%s')", icons.ICON_MD_EDIT, u8(_rename_action_id), _rename_old_name)
		widgets.text_disabledf("Pinned u8 ID #%d stays unchanged — live Hot_Input_Handle bindings never break.", u8(_rename_action_id))
		im.Separator()

		im.Text("New Odin Enum Identifier:")
		im.SetNextItemWidth(-1)
		if _rename_focus {
			im.SetKeyboardFocusHere()
			_rename_focus = false
		}
		submitted := im.InputText("##RenActInput", cstring(raw_data(_rename_buf[:])), len(_rename_buf), {.EnterReturnsTrue, .AutoSelectAll})

		im.Spacing()
		im.Checkbox(fmt.ctprintf("Rewrite %d reference(s) in project .odin scripts & .bodin Blueprints##ren_rw", i32(len(_rename_ref_hits))), &_rename_rewrite_scripts)
		widgets.tooltip_delayed("Uses Odin's real tokenizer (comment-safe) to update Action.Old -> Action.New, .Old -> .New, \"Old\" -> \"New\", and Blueprint Bind_Input_Action / Make_Array(Hot_Input_Desc) nodes.")

		if len(_rename_ref_hits) > 0 {
			if im.BeginChild("##RenRefPreview", {-1, 110}, {.Borders}) {
				show_n := min(len(_rename_ref_hits), 12)
				for i in 0 ..< show_n {
					h := _rename_ref_hits[i]
					base := filepath.base(h.file_path)
					if h.is_bodin {
						widgets.text_disabledf("[BP] %s — %s", base, h.preview)
					} else {
						widgets.text_disabledf("%s:%d — %s", base, h.line, h.preview)
					}
				}
				if len(_rename_ref_hits) > show_n {
					widgets.text_disabledf("...and %d more reference(s)", len(_rename_ref_hits) - show_n)
				}
			}
			im.EndChild()
		}

		im.Spacing()
		im.Separator()
		if im.Button(fmt.ctprintf("%s  Apply Rename", icons.ICON_MD_CHECK), {140, 28}) || submitted {
			want := strings.trim_space(widgets.buf_str(_rename_buf[:]))
			if want != "" && want != _rename_old_name {
				if old_nm, ok := input_mgr.rename_action(_rename_action_id, want); ok {
					new_def, _ := input_mgr.get_action_def(_rename_action_id)
					if _rename_rewrite_scripts && len(_rename_ref_hits) > 0 {
						files_n, edits_n := engine.input_action_rewrite_references(old_nm, new_def.name)
						_set_status_banner(fmt.tprintf("Renamed #%d '%s' -> '%s' and rewrote %d ref(s) in %d file(s).", u8(_rename_action_id), old_nm, new_def.name, edits_n, files_n))
					} else {
						_set_status_banner(fmt.tprintf("Renamed #%d '%s' -> '%s' in input_actions.odin.", u8(_rename_action_id), old_nm, new_def.name))
					}
				}
			}
			_rename_modal_open = false
			im.CloseCurrentPopup()
		}
		im.SameLine(0, 8)
		if im.Button("Cancel##ren_c", {100, 28}) {
			_rename_modal_open = false
			im.CloseCurrentPopup()
		}
		im.EndPopup()
	} else {
		_rename_modal_open = false
	}
}

@(private = "file")
_draw_delete_modal :: proc() {
	if !_delete_modal_open do return

	st := im.GetStyle()
	im.PushFontFloat(nil, st.FontSizeBase * wnd.get_modal_scale())
	defer im.PopFont()

	widgets.center_next_window_on_active_monitor(.Appearing)
	im.SetNextWindowSize({520, len(_delete_ref_hits) > 0 ? 310 : 190}, .Appearing)

	if im.BeginPopupModal("Delete Input Action", &_delete_modal_open, {}) {
		p := thm.palette()
		widgets.text_coloredf(p.status_error, "%s  Delete Action #%d '%s'?", icons.ICON_MD_WARNING, u8(_delete_action_id), _delete_action_name)
		widgets.text_wrappedf("Slot #%d will be freed in input_actions.odin without shifting any other action's u8 ID.", u8(_delete_action_id))
		im.Spacing()

		if len(_delete_ref_hits) > 0 {
			widgets.text_coloredf(p.status_warning, "Warning: %d active reference(s) found in project scripts / Blueprints:", len(_delete_ref_hits))
			if im.BeginChild("##DelRefList", {-1, 115}, {.Borders}) {
				show_n := min(len(_delete_ref_hits), 12)
				for i in 0 ..< show_n {
					h := _delete_ref_hits[i]
					base := filepath.base(h.file_path)
					if h.is_bodin {
						widgets.text_coloredf(p.status_warning, "[BP] %s — %s", base, h.preview)
					} else {
						widgets.text_coloredf(p.status_warning, "%s:%d — %s", base, h.line, h.preview)
					}
				}
				if len(_delete_ref_hits) > show_n {
					widgets.text_disabledf("...and %d more reference(s)", len(_delete_ref_hits) - show_n)
				}
			}
			im.EndChild()
		} else {
			widgets.text_coloredf(p.status_success, "No project scripts or Blueprints currently reference '%s'. Safe to delete.", _delete_action_name)
		}

		im.Spacing()
		im.Separator()
		im.PushStyleColorImVec4(.Button, {0.78, 0.18, 0.18, 1.0})
		im.PushStyleColorImVec4(.ButtonHovered, {0.95, 0.25, 0.25, 1.0})
		im.PushStyleColorImVec4(.Text, {1, 1, 1, 1})
		if im.Button("Confirm Delete##del_ok", {140, 28}) {
			if input_mgr.delete_action(_delete_action_id) {
				_set_status_banner(fmt.tprintf("Deleted #%d '%s' (other u8 action IDs untouched).", u8(_delete_action_id), _delete_action_name))
			}
			_delete_modal_open = false
			im.CloseCurrentPopup()
		}
		im.PopStyleColor(3)
		im.SameLine(0, 8)
		if im.Button("Cancel##del_c", {100, 28}) {
			_delete_modal_open = false
			im.CloseCurrentPopup()
		}
		im.EndPopup()
	} else {
		_delete_modal_open = false
	}
}

// ─────────────────────────────────────────────────────────────
// 4. MANUAL NUMBER INPUT MODAL FOR SLIDERS
// ─────────────────────────────────────────────────────────────
@(private = "file")
_draw_manual_input_modal :: proc() {
	if !_manual_modal_open do return

	widgets.center_next_window_on_active_monitor(.Appearing)
	im.SetNextWindowSize({380, 200}, .Appearing)

	if im.BeginPopupModal("Manual Number Input", &_manual_modal_open, {.NoResize}) {
		im.TextColoredUnformatted({0.3, 0.75, 1.0, 1.0}, fmt.ctprintf("%s  Manual Number Input", icons.ICON_MD_EDIT))
		im.TextUnformatted(fmt.ctprintf("Setting: %s", _manual_modal_label))
		im.Separator()
		im.Spacing()

		im.Text("Enter exact numeric value:")
		im.SetNextItemWidth(-1)
		if _manual_focus {
			im.SetKeyboardFocusHere()
			_manual_focus = false
		}
		enter_pressed := im.InputFloat("##ManualFloatInput", &_manual_temp_val, 0.0, 0.0, "%.2f", {.EnterReturnsTrue})

		im.Spacing()
		im.Separator()
		im.Spacing()

		im.PushStyleColorImVec4(.Button, {0.2, 0.7, 0.3, 1.0})
		im.PushStyleColorImVec4(.ButtonHovered, {0.25, 0.85, 0.35, 1.0})
		im.PushStyleColorImVec4(.ButtonActive, {0.15, 0.55, 0.2, 1.0})
		im.PushStyleColorImVec4(.Text, {1.0, 1.0, 1.0, 1.0})
		if im.Button(fmt.ctprintf("%s  Apply", icons.ICON_MD_CHECK), {120, 32}) || enter_pressed {
			if _manual_target_ptr != nil {
				val := _manual_temp_val
				if _manual_max <= 1.0 {
					val = clamp(val, _manual_min, 0.95)
				} else {
					val = clamp(val, max(0.01, _manual_min), 50.0)
				}
				_manual_target_ptr^ = val
			}
			_manual_modal_open = false
			im.CloseCurrentPopup()
		}
		im.PopStyleColor(4)

		im.SameLine(0, 15)
		im.PushStyleColorImVec4(.Button, {0.75, 0.2, 0.2, 1.0})
		im.PushStyleColorImVec4(.ButtonHovered, {0.9, 0.3, 0.3, 1.0})
		im.PushStyleColorImVec4(.ButtonActive, {0.6, 0.15, 0.15, 1.0})
		im.PushStyleColorImVec4(.Text, {1.0, 1.0, 1.0, 1.0})
		if im.Button(fmt.ctprintf("%s  Cancel", icons.ICON_MD_CLOSE), {120, 32}) {
			_manual_modal_open = false
			im.CloseCurrentPopup()
		}
		im.PopStyleColor(4)

		im.EndPopup()
	} else {
		_manual_modal_open = false
	}
}

@(private = "file")
_draw_slider_with_dropdown :: proc(
	label: string,
	val_ptr: ^f32,
	min_val: f32,
	max_val: f32,
	default_val: f32,
	format: string,
	extra_tip: cstring = nil,
) {
	label_cstr := strings.clone_to_cstring(label, context.temp_allocator)
	format_cstr := strings.clone_to_cstring(format, context.temp_allocator)

	im.SliderFloat(label_cstr, val_ptr, min_val, max_val, format_cstr)
	if extra_tip != nil {
		widgets.tooltip_delayed(extra_tip)
	} else {
		widgets.tooltip_delayed("Drag to adjust.\nRight-Click (M2): exact numeric entry or reset to default.")
	}

	ctx_id := fmt.ctprintf("##SliderCtx_%s", label)
	if im.BeginPopupContextItem(ctx_id) {
		if im.IsWindowAppearing() {
			_quick_input_val = val_ptr^
		}
		im.TextColoredUnformatted({0.3, 0.75, 1.0, 1.0}, fmt.ctprintf("%s  %s", icons.ICON_MD_TUNE, label))
		im.Separator()
		if im.MenuItem(fmt.ctprintf("%s  Input Number Manually...", icons.ICON_MD_EDIT)) {
			_manual_modal_label = label
			_manual_target_ptr = val_ptr
			_manual_temp_val = val_ptr^
			_manual_min = min_val
			_manual_max = max_val
			_trigger_open_manual = true
			im.CloseCurrentPopup()
		}
		im.Separator()
		im.TextDisabled("Quick Manual Input:")
		im.SetNextItemWidth(100)
		if im.InputFloat("##quick_num_input", &_quick_input_val, 0.0, 0.0, "%.2f", {.EnterReturnsTrue}) {
			val_ptr^ = max_val <= 1.0 ? clamp(_quick_input_val, min_val, 0.95) : clamp(_quick_input_val, max(0.01, min_val), 50.0)
			im.CloseCurrentPopup()
		}
		im.SameLine()
		if im.Button("Apply") {
			val_ptr^ = max_val <= 1.0 ? clamp(_quick_input_val, min_val, 0.95) : clamp(_quick_input_val, max(0.01, min_val), 50.0)
			im.CloseCurrentPopup()
		}
		im.Separator()
		if im.MenuItem(fmt.ctprintf("%s  Reset to Default (%.2f)", icons.ICON_MD_REFRESH, default_val)) {
			val_ptr^ = default_val
		}
		im.EndPopup()
	}
}

// ─────────────────────────────────────────────────────────────
// MAIN EDITOR WINDOW
// ─────────────────────────────────────────────────────────────
@(editor_window={id="input_manager", title="Input Manager", icon="KEYBOARD", width=860, height=660})
input_manager_window_draw :: proc() {
	p := thm.palette()

	// Open modals from root ID scope
	if _trigger_open_selector {
		_trigger_open_selector = false
		_selector_open = true
		_selector_search_buf = {}
		_selector_focus_search = true
		im.OpenPopup("Select Input Binding", {})
	}
	if _trigger_open_listener {
		_trigger_open_listener = false
		_listener_open = true
		_listener_ready = false
		im.OpenPopup("Listening for Input", {})
	}
	if _trigger_open_rename {
		_trigger_open_rename = false
		_rename_modal_open = true
		im.OpenPopup("Rename Input Action", {})
	}
	if _trigger_open_delete {
		_trigger_open_delete = false
		_delete_modal_open = true
		im.OpenPopup("Delete Input Action", {})
	}
	if _trigger_open_manual {
		_trigger_open_manual = false
		_manual_modal_open = true
		_manual_focus = true
		im.OpenPopup("Manual Number Input", {})
	}

	// Header + Non-Intrusive Odin Architecture Transparency Pill
	im.TextColored(p.accent, "Haati Input Manager V2 (Zero-JSON Pure Odin + 16B Hot Table)")
	im.SameLine(0, 10)
	im.PushStyleColorImVec4(.Button, thm.with_alpha(p.accent, 0.16))
	im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(p.accent, 0.30))
	im.PushStyleColorImVec4(.Text, p.accent)
	_ = im.SmallButton(fmt.ctprintf("%s How It Works & Limits##im_arch_tip", icons.ICON_MD_INFO))
	im.PopStyleColor(3)
	widgets.tooltip_delayed(_TIP_ARCH_OVERVIEW, 0.25)

	src_path := engine.input_actions_source_path(context.temp_allocator)
	act_cnt  := input_mgr.get_action_count()
	im.TextDisabled("Source: %s  |  Slots: %d / %d discrete u8 + Move (254) & Look (255)", fmt.ctprintf("%s", src_path), i32(act_cnt), i32(engine.ACTION_ID_MAX_DISCRETE))
	widgets.tooltip_delayed(_TIP_PINNED_ID_COL, 0.35)
	im.SameLine(0, 8)
	if im.SmallButton(fmt.ctprintf("%s Reload .odin##im_rel", icons.ICON_MD_REFRESH)) {
		engine.input_actions_reload_for_active_project()
		engine.input_actions_ensure_synced_to_hot_table()
		_set_status_banner("Reloaded pinned u8 actions from input_actions.odin.")
	}
	widgets.tooltip_delayed("Re-parse input_actions.odin from disk into RAM (useful after hand-editing in Code Studio).")

	if status_s := widgets.buf_str(_status_banner_buf[:]); status_s != "" && (im.GetTime() - _status_banner_time) < 8.0 {
		im.TextColored(p.status_success, "%s", fmt.ctprintf("%s %s", icons.ICON_MD_CHECK, status_s))
	}
	im.Separator()

	if im.CollapsingHeader("Global Input Settings (Mouse, Gamepad & Triggers)", {.DefaultOpen}) {
		im.Columns(2, "settings_cols", false)
		im.SetColumnWidth(0, 400)

		_draw_slider_with_dropdown("Mouse Sensitivity", &input_mgr.settings.mouse_sensitivity, 0.05, 5.0, 1.0, "%.2fx")
		_draw_slider_with_dropdown("Mouse Yaw Mult (X)", &input_mgr.settings.mouse_yaw_mult, 0.05, 5.0, 1.0, "%.2fx")
		_draw_slider_with_dropdown("Mouse Pitch Mult (Y)", &input_mgr.settings.mouse_pitch_mult, 0.05, 5.0, 1.0, "%.2fx")

		im.NextColumn()
		_draw_slider_with_dropdown("Gamepad Look Sensitivity", &input_mgr.settings.gamepad_sensitivity, 0.1, 5.0, 1.0, "%.2fx",
			"Angular speed multiplier for Right Analog Stick feeding the Look (255) channel.")
		_draw_slider_with_dropdown("Stick Deadzone", &input_mgr.settings.deadzone, 0.0, 0.5, 0.15, "%.2f",
			"Radial deadzone applied to Left (Move 254) and Right (Look 255) analog sticks with smooth [dz..1] rescaling.")
		_draw_slider_with_dropdown("Trigger Press Threshold", &input_mgr.settings.trigger_threshold, 0.1, 0.85, engine.INPUT_TRIGGER_THRESHOLD, "%.2f",
			"Analog LT/RT activation threshold (with 0.15 hysteresis release band so triggers never chatter).")
		im.Checkbox("Invert Look Y-Axis", &input_mgr.settings.invert_y)
		im.SameLine(0, 10)
		if im.SmallButton("Reset Settings") {
			input_mgr.settings.mouse_sensitivity   = 1.0
			input_mgr.settings.mouse_yaw_mult      = 1.0
			input_mgr.settings.mouse_pitch_mult    = 1.0
			input_mgr.settings.gamepad_sensitivity = 1.0
			input_mgr.settings.deadzone            = 0.15
			input_mgr.settings.trigger_threshold   = engine.INPUT_TRIGGER_THRESHOLD
			input_mgr.settings.invert_y            = false
		}
		im.Columns(1)
	}

	im.Spacing()
	if im.CollapsingHeader("Live Input Telemetry & 16-Byte Hot-Table Cache", {.DefaultOpen}) {
		mv  := input_mgr.get_movement_vector()
		lk  := input_mgr.get_look_vector()
		tel := engine.hot_input_telemetry()
		mv_info := engine.hot_input_bucket_inspect(engine.HOT_ACTION_MOVE)
		lk_info := engine.hot_input_bucket_inspect(engine.HOT_ACTION_LOOK)

		im.Columns(3, "telemetry_cols", false)
		im.SetColumnWidth(0, 130)
		im.SetColumnWidth(1, 260)

		// 2D Movement Radar Widget (WASD + Left Stick)
		canvas_pos  := im.GetCursorScreenPos()
		canvas_size := im.Vec2{106, 106}
		center      := im.Vec2{canvas_pos.x + canvas_size.x * 0.5, canvas_pos.y + canvas_size.y * 0.5}
		radius: f32 = 46.0

		dl := im.GetWindowDrawList()
		im.DrawList_AddRectFilled(dl, canvas_pos, {canvas_pos.x + canvas_size.x, canvas_pos.y + canvas_size.y}, im.ColorConvertFloat4ToU32({0.12, 0.14, 0.18, 1.0}), 6.0)
		im.DrawList_AddCircle(dl, center, radius, im.ColorConvertFloat4ToU32({0.30, 0.35, 0.45, 1.0}), 32, 1.5)
		im.DrawList_AddLine(dl, {center.x - radius, center.y}, {center.x + radius, center.y}, im.ColorConvertFloat4ToU32({0.20, 0.25, 0.30, 1.0}), 1.0)
		im.DrawList_AddLine(dl, {center.x, center.y - radius}, {center.x, center.y + radius}, im.ColorConvertFloat4ToU32({0.20, 0.25, 0.30, 1.0}), 1.0)
		dot_pos := im.Vec2{center.x + mv.x * radius, center.y - mv.y * radius}
		im.DrawList_AddLine(dl, center, dot_pos, im.ColorConvertFloat4ToU32({0.2, 0.8, 0.4, 0.6}), 2.0)
		im.DrawList_AddCircleFilled(dl, dot_pos, 5.0, im.ColorConvertFloat4ToU32({0.2, 0.9, 0.5, 1.0}))
		im.Dummy(canvas_size)
		widgets.tooltip_delayed("Dedicated Move channel (ID 254): blends digital Move_Forward/Back/Left/Right with SDL3 Left Analog Stick.")

		im.NextColumn()
		im.Text("Dedicated Analog Channels:")
		im.TextColoredUnformatted({0.2, 0.9, 0.5, 1.0}, fmt.ctprintf("  Move (#254): X %+.2f  Y %+.2f  [%d active]", mv.x, mv.y, mv_info.active_slots))
		im.TextColoredUnformatted({0.4, 0.8, 1.0, 1.0}, fmt.ctprintf("  Look (#255): dX %+.2f dY %+.2f [%d active]", lk.x, lk.y, lk_info.active_slots))
		pads_on := 0
		for pad in 0 ..< input.MAX_GAMEPADS do if input.gamepad_connected(pad) do pads_on += 1
		widgets.text_disabledf("  Connected Gamepads: %d / %d", pads_on, input.MAX_GAMEPADS)

		im.NextColumn()
		im.Text("16-Byte Hot Table Stats:")
		widgets.tooltip_delayed(_TIP_TELEMETRY, 0.30)
		widgets.text_disabledf("  Slots: %d active / %d total (%d B)", tel.active_slots, tel.total_slots, tel.total_slots * size_of(engine.Hot_Input_Slot))
		widgets.text_disabledf("  Lazy Trims: %d  |  Dispatches: %d", tel.trim_passes, tel.dispatch_calls)
		widgets.text_disabledf("  Stolen-Release Cancels: %d  |  Pruned: %d", tel.stolen_cancels, tel.dead_slots_pruned)
		im.Columns(1)
	}

	im.Spacing()
	if im.CollapsingHeader("Action Mappings & Live Priority Routing (Pinned u8 IDs)", {.DefaultOpen}) {
		if !_show_add_action {
			if act_cnt >= int(engine.ACTION_ID_MAX_DISCRETE) do im.BeginDisabled()
			if im.Button("+ Add Action (Allocates Free u8 ID)") {
				_show_add_action = true
				_new_action_buf[0] = 0
			}
			if act_cnt >= int(engine.ACTION_ID_MAX_DISCRETE) do im.EndDisabled()
			widgets.tooltip_delayed("Adds a new Odin Action enum variant in the first free u8 slot (1..253) and writes input_actions.odin immediately.")
		} else {
			avail_w := im.GetContentRegionAvail().x
			input_w := max(avail_w - 310.0, 140.0)
			im.TextColored({0.4, 0.8, 1.0, 1.0}, "Action Ident:")
			im.SameLine()
			im.SetNextItemWidth(input_w)
			add_sub := im.InputTextWithHint("##NewActionName", "e.g. Parry, Fire_Primary", cstring(raw_data(_new_action_buf[:])), len(_new_action_buf), {.EnterReturnsTrue})
			im.SameLine()
			if im.Button("Add", {70, 0}) || add_sub {
				name := strings.trim_space(widgets.buf_str(_new_action_buf[:]))
				if len(name) > 0 {
					aid := input_mgr.add_custom_action(name)
					if aid != engine.ACTION_ID_NONE {
						if d, ok_d := input_mgr.get_action_def(aid); ok_d {
							_set_status_banner(fmt.tprintf("Added #%d '%s' to input_actions.odin.", u8(aid), d.name))
						}
					}
					_show_add_action = false
				}
			}
			im.SameLine()
			if im.Button("Cancel", {70, 0}) {
				_show_add_action = false
			}
		}

		im.Spacing()
		table_flags := im.TableFlags_RowBg | im.TableFlags_BordersOuter | im.TableFlags_BordersInnerH
		if im.BeginTable("##ActionMappingsV2", 8, table_flags) {
			im.TableSetupColumn("#ID", {.WidthFixed}, 42)
			im.TableSetupColumn("Action (2x: Rename)", {.WidthFixed}, 150)
			im.TableSetupColumn("State", {.WidthFixed}, 60)
			im.TableSetupColumn("Routing (0..63)", {.WidthFixed}, 112)
			im.TableSetupColumn("Primary PC", {.WidthStretch})
			im.TableSetupColumn("Secondary PC", {.WidthStretch})
			im.TableSetupColumn("Gamepad", {.WidthStretch})
			im.TableSetupColumn("Del", {.WidthFixed}, 38)

			// Custom header row with non-intrusive delayed architectural tooltips on each column!
			im.TableNextRow({.Headers})
			hdr_tips := [8]cstring{
				_TIP_PINNED_ID_COL,
				"Odin enum identifier in project:input_actions.\nDouble-Click or Right-Click to Rename (auto-rewrites scripts & Blueprints).",
				"Live hardware state across all 3 binding slots (Keyboard + Mouse + Gamepad).",
				_TIP_ROUTING_COL,
				_TIP_CHORD_SLOTS,
				_TIP_CHORD_SLOTS,
				_TIP_CHORD_SLOTS,
				"Frees this u8 slot without shifting other Action IDs.\nScans project scripts & Blueprints before confirming.",
			}
			for col_i in 0 ..< 8 {
				im.TableSetColumnIndex(i32(col_i))
				im.TableHeader(im.TableGetColumnName(i32(col_i)))
				widgets.tooltip_delayed(hdr_tips[col_i], 0.35)
			}

			defs := input_mgr.list_active_actions(context.temp_allocator)
			for def in defs {
				down := input_mgr.is_action_down_id(def.id)
				binfo := engine.hot_input_bucket_inspect(u8(def.id))

				im.PushIDInt(i32(def.id))
				im.TableNextRow()

				// Col 0: Pinned u8 ID
				im.TableNextColumn()
				im.TextDisabled("#%d", i32(def.id))
				widgets.tooltip_delayed(fmt.ctprintf("Pinned Action_ID = %d (u8).\nDeleting other actions will NEVER shift #%d.", u8(def.id), u8(def.id)), 0.45)

				// Col 1: Action Name
				im.TableNextColumn()
				_ = im.Selectable(fmt.ctprintf("%s##ActRow_%d", def.name, u8(def.id)), false)
				if im.BeginPopupContextItem(fmt.ctprintf("##ActionCtxMenu_%d", u8(def.id))) {
					if im.MenuItem(fmt.ctprintf("%s  Rename & Rewrite Scripts...", icons.ICON_MD_EDIT)) {
						_open_rename_modal(def.id)
					}
					im.Separator()
					if im.MenuItem(fmt.ctprintf("%s  Delete Action...", icons.ICON_MD_DELETE)) {
						_open_delete_modal(def.id)
					}
					im.EndPopup()
				}
				widgets.tooltip_delayed("Double-Click or Right-Click: Rename (auto-rewrites scripts) or Delete", 0.45)
				if im.IsItemHovered() && im.IsMouseDoubleClicked(.Left) {
					_open_rename_modal(def.id)
				}

				// Col 2: Live Hardware State
				im.TableNextColumn()
				if down {
					im.TextColored({0.2, 1.0, 0.4, 1.0}, "DOWN")
				} else {
					im.TextDisabled("idle")
				}

				// Col 3: Live Priority Routing Badge
				im.TableNextColumn()
				if binfo.active_slots > 0 {
					mode_tag := binfo.top_passthrough ? "PASS" : "EXCL"
					col_r := binfo.top_passthrough ? im.Vec4{0.45, 0.85, 1.0, 1.0} : im.Vec4{1.0, 0.78, 0.28, 1.0}
					im.TextColored(col_r, "%s", fmt.ctprintf("P%d %s (%d)", binfo.top_priority, mode_tag, binfo.active_slots))
					widgets.tooltip_delayed(fmt.ctprintf(
						"Active listeners: %d (total slots: %d, %d B)\nTop owner: %s (Priority %d / 63, %s)\nLatched (held): %s",
						binfo.active_slots, binfo.total_slots, binfo.total_slots * size_of(engine.Hot_Input_Slot),
						binfo.top_target != "" ? binfo.top_target : "<none>",
						binfo.top_priority,
						binfo.top_passthrough ? "Passthrough" : "Exclusive",
						binfo.is_latched ? "Yes" : "No",
					), 0.25)
				} else if binfo.total_slots > 0 {
					im.TextDisabled("muted (%d)", i32(binfo.total_slots))
					widgets.tooltip_delayed("All bound slots for this action are currently masked out (State_Mask), muted, or parked at nil (0 ns dispatch).", 0.35)
				} else {
					im.TextDisabled("0 bound")
				}

				// Col 4..6: Primary PC / Secondary PC / Gamepad chord slots
				for slot_i in 0 ..< 3 {
					im.TableNextColumn()
					s_str := input_mgr.format_slot_display(def, slot_i, context.temp_allocator)
					if im.Button(fmt.ctprintf("%s##Slot_%d_%d", s_str, u8(def.id), slot_i), {-1, 0}) {
						_selector_action_id    = def.id
						_selector_slot         = slot_i
						_selector_filter_cat   = slot_i == 2 ? 3 : 0
						_selector_mods         = def.chords[slot_i].mods
						_selector_search_buf   = {}
						_trigger_open_selector = true
					}
					if im.IsItemClicked(.Right) {
						_listener_action_id    = def.id
						_listener_slot         = slot_i
						_trigger_open_listener = true
					}
					widgets.tooltip_delayed("Left-Click: Searchable Selector (+ Ctrl/Shift/Alt mods)\nRight-Click: Direct Live Listener (Key / Mouse / Wheel / Gamepad)", 0.45)
				}

				// Col 7: Delete button
				im.TableNextColumn()
				im.PushStyleColorImVec4(.Button, {0.72, 0.18, 0.18, 1.0})
				im.PushStyleColorImVec4(.ButtonHovered, {0.92, 0.25, 0.25, 1.0})
				im.PushStyleColorImVec4(.Text, {1.0, 1.0, 1.0, 1.0})
				if im.Button(fmt.ctprintf("%s##Del_%d", icons.ICON_MD_CLOSE, u8(def.id)), {-1, 0}) {
					_open_delete_modal(def.id)
				}
				im.PopStyleColor(3)
				widgets.tooltip_delayed("Delete action (scans scripts & Blueprints first; never shifts other u8 IDs)", 0.45)

				im.PopID()
			}
			im.EndTable()
		}
	}

	im.Spacing()
	if im.CollapsingHeader("Odin Script Integration Guide (V15 Zero-String u8 API)") {
		im.TextColored({1.0, 0.85, 0.3, 1.0}, "Zero-string u8 enum binding + script-private state masks (no global mask coupling):")
		full_code := `package my_player

import hot "haati:engine/hot_api"
import act "project:input_actions" // Auto-managed pure Odin u8 enum (zero JSON!)

// Each script defines its OWN private state flags (32 bits per entity — zero engine coupling):
Player_State :: enum u8 { Grounded, Air, Stunned }
Player_Mask  :: bit_set[Player_State; u32]

@(event = "init")
on_init :: proc(st: ^State, self: hot.Hot_Entity) {
	// Zero-string compile-time u8 binding! Priority 0..63 (higher wins; exclusive by default):
	_ = hot.bind_input(self, act.Action.Jump, "On_Ground_Jump", Player_Mask{.Grounded}, priority = 1)
	_ = hot.bind_input(self, act.Action.Jump, "On_Air_Glide",   Player_Mask{.Air},      priority = 1)

	// Dedicated analog 2D vector channels (ID 254 = Move WASD+LStick, ID 255 = Look Mouse+RStick):
	_ = hot.bind_move(self, "On_Move", priority = 1)
	_ = hot.bind_look(self, "On_Look", priority = 1)

	hot.set_mask(self, Player_Mask{.Grounded}) // ~1 ns dirty bit flip; lazy branch-trim on next fire!
}

// Live swap or park at nil without unbinding:
//   hot.swap_input(st.jump_handle, "On_Double_Jump")
//   hot.swap_input(st.jump_handle, "") // parks at nil (0 ns); auto-cancels if held!`
		widgets.copyable_code_block("ig_full_code_v2", full_code, "Haati V15 Zero-String Input Snippet")
	}

	_draw_selector_modal()
	_draw_listener_modal()
	_draw_rename_modal()
	_draw_delete_modal()
	_draw_manual_input_modal()
}

@(menu_item={path="Window/Input Manager", shortcut=""})
input_manager_window_open :: proc() {
	wnd.open("input_manager")
}

@(phase={key=Shutdown, mode=Editor})
_input_manager_editor_shutdown :: proc() {
	_clear_ref_hits(&_rename_ref_hits)
	_clear_ref_hits(&_delete_ref_hits)
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	if _rename_old_name != "" {
		delete(_rename_old_name)
		_rename_old_name = ""
	}
	if _delete_action_name != "" {
		delete(_delete_action_name)
		_delete_action_name = ""
	}
	delete(_rename_ref_hits)
	_rename_ref_hits = nil
	delete(_delete_ref_hits)
	_delete_ref_hits = nil
}
