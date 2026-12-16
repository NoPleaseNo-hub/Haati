package editor

// Input Debug window (Help/Input Debug) — for diagnosing the "keyboard dies
// until restart" bug. Everything here is drawable with the mouse alone. When
// keys stop working: open this, press keys, and read which layer went dark:
//
//   1. SDL counters not increasing  → the OS/SDL stopped delivering key
//      events to the window (app focus / key-window problem).
//   2. Counters increase but probes stay false → imgui io state stuck
//      (AppFocusLost, stuck modifier, backend event handling).
//   3. Probes work but views don't react → an editor-side gate is stuck
//      (rename state machines, window focus gating) — shown below.

import im "haati:external/odin-imgui"
import input "../engine/input"
import "menu"
import "haati:editor/icons"
import "haati:editor/widgets"

draw_input_debug :: proc() {
	if !im.Begin(icons.TITLE_INPUT_DEBUG, &menu.show_input_debug, {}) {
		im.End()
		return
	}
	defer im.End()

	im.SeparatorText("frame timing")
	io_fps := im.GetIO()
	widgets.textf("fps: %.1f   frame: %.2f ms", io_fps.Framerate, 1000.0 / max(io_fps.Framerate, 0.001))

	im.SeparatorText("SDL layer (before imgui)")
	kd, ku, fg, fl := input.debug_counters()
	widgets.textf("key events: %d down / %d up  (press keys — must increase)", kd, ku)
	widgets.textf("window focused: %v  (gained %d / lost %d)", input.focused(), fg, fl)

	im.SeparatorText("imgui io")
	io := im.GetIO()
	widgets.textf("WantCaptureKeyboard: %v   WantTextInput: %v", io.WantCaptureKeyboard, io.WantTextInput)
	widgets.textf("NavActive: %v   AppFocusLost: %v", io.NavActive, io.AppFocusLost)
	widgets.textf("mods: ctrl=%v shift=%v alt=%v super=%v (stuck true = lost KEY_UP)",
		io.KeyCtrl, io.KeyShift, io.KeyAlt, io.KeySuper)
	widgets.textf("live probes: W=%v A=%v S=%v D=%v space=%v",
		im.IsKeyDown(.W), im.IsKeyDown(.A), im.IsKeyDown(.S), im.IsKeyDown(.D), im.IsKeyDown(.Space))

	im.SeparatorText("editor gates")
	widgets.textf("any item active: %v (stuck true blocks every view's key handling)", im.IsAnyItemActive())
	widgets.textf("scene view hovered: %v", scene_view_hovered)
}
