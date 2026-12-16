package editor_visuals

// Editor Visuals & Accessibility module for Haati.
// Provides global/per-window font scaling, Ctrl + Mouse Wheel zoom,
// and Unreal Engine / Godot style folder color marking.

import "base:runtime"
import "core:strings"

Editor_Visuals_Settings :: struct {
	enable_folder_colors:    bool,
	outline_color:           [4]f32,
	outline_scale:           f32,
	outline_thickness:       f32,
	outline_cross_size:      f32,
}

@(project_settings={name="Editor Visuals"})
settings := Editor_Visuals_Settings{
	enable_folder_colors    = true,
	outline_color           = {1.0, 0.60, 0.10, 1.0},
	outline_scale           = 1.02,
	outline_thickness       = 1.0,
	outline_cross_size      = 0.8,
}

External_IDE_Choice :: enum {
	Auto_Detect = 0,
	VS_Code,
	Cursor,
	Antigravity,
	Rider,
	Custom,
}

Graph_Wire_Style_Choice :: enum {
	Smooth_Bezier   = 0,
	Electronic_45   = 1,
	Electric_Jagged = 2,
	Orthogonal_90   = 3,
	Electronic_75   = 4,
}

Present_Mode_Choice :: enum {
	VSync               = 0,
	Mailbox_Low_Latency = 1,
	Immediate_Uncapped  = 2,
}

Viewport_Unfocused_Mode :: enum {
	Smart_30Hz  = 0,
	Always_Live = 1,
	Strict_Idle = 2,
}

Native_Reload_Mode :: enum {
	Seamless_Doppelganger = 0,
	Low_Memory_Sequential = 1,
}

Editor_Appearance_Settings :: struct {
	ui_scale:                 f32                     `decor:header("Display & Tooltips") decor:range(0.75, 1.75) decor:tooltip(desc="Global font & widget scale across editor panels.")`,
	tooltip_idle_delay_sec:   f32                     `decor:range(0.10, 2.00) decor:tooltip(desc="Seconds the mouse must rest calmly before showing IDE/Graph hover tooltips.")`,
	animated_search_focus:    bool                    `decor:tooltip(desc="Playfully enlarge and pop-forward the hovered or keyboard-selected row across Add Node, Add Component, Blueprint Picker, Search Everywhere, and Autocomplete lists.")`,
	present_mode:             Present_Mode_Choice     `decor:header("Multi-Window & Frame Pacing") decor:tooltip(desc="Swapchain presentation mode. VSync locks to display refresh by default to avoid runaway GPU load and coil whine.")`,
	foreground_fps_cap:       int                     `decor:range(0, 500) decor:tooltip(desc="Active foreground FPS cap when Present Mode is Mailbox or Immediate (default 240 for hardware safety; set 0 for Unlimited).")`,
	viewport_unfocused_mode:  Viewport_Unfocused_Mode `decor:tooltip(desc="How visible 3D Scene/Game viewports behave while you work in another panel (Blueprint/Code Studio): Smart 30Hz paces continuous live VFX/probes at ~30 FPS while flushing hot-reloads/edits immediately; Hidden viewports always cost 0%.")`,
	keep_secondary_alive_min: bool                    `decor:tooltip(desc="Keep popped-out secondary OS windows live when the main editor window is minimized.")`,
	background_fps_cap:       int                     `decor:range(15, 144) decor:tooltip(desc="Frame pacing cap (FPS) when minimized or unfocused.")`,
}

@(project_settings={name="Editor & Appearance"})
appearance_settings := Editor_Appearance_Settings{
	ui_scale                 = 1.00,
	tooltip_idle_delay_sec   = 0.55,
	animated_search_focus    = true,
	present_mode             = .VSync,
	foreground_fps_cap       = 240,
	viewport_unfocused_mode  = .Smart_30Hz,
	keep_secondary_alive_min = true,
	background_fps_cap       = 60,
}

Code_IDE_Settings :: struct {
	prefer_external_ide:     bool                     `decor:header("External IDE") decor:tooltip(desc="Open .odin source files in an external IDE instead of the built-in Odin Micro-Studio (.bodin still opens in Blueprint Studio).")`,
	external_ide:            External_IDE_Choice      `decor:tooltip(desc="External IDE preset used for .odin files when Prefer External IDE is enabled or Open in External IDE is clicked.")`,
	custom_ide_executable:   string                   `decor:tooltip(desc="Custom external IDE executable path (used when External IDE is Custom, or as fallback).")`,
	ide_sandbox_mode:        bool                     `decor:header("Odin Micro-Studio & Sandbox") decor:tooltip(desc="Compile Blueprint VM scripts in RAM on F7 with WolfGuard exception trapping; editing pure native .odin files saves dirty tabs and triggers native SHM relaunch.")`,
	native_reload_mode:      Native_Reload_Mode       `decor:tooltip(desc="How F7 native .odin rebuilds hand off the editor window. Seamless (Doppelganger) boots the rebuilt editor hidden behind the live window and swaps on Frame #1 (~0 ms blink; auto-falls back to Sequential if free RAM is below 1.5 GB). Low-Memory (Sequential) closes the old editor before launching the replacement to halve peak RAM/VRAM.")`,
	enable_wolf_guard:   bool                     `decor:tooltip(desc="Keep an idle 0% CPU out-of-process Wolf Guard Crash Guardian & Kernel RAM Vault active to resurrect unsaved scene, camera, and dirty Code Studio tabs after a hard crash and quarantine the crashing script.")`,
	problem_check_delay_sec: f32                      `decor:range(0.25, 3.00) decor:tooltip(desc="Repeatable idle delay (seconds) after your last keystroke before checking code for errors/warnings.")`,
	ide_explorer_zoom:       f32                      `decor:header("Pane Zooms") decor:range(0.75, 2.00) decor:tooltip(desc="Independent zoom scale for the Micro-Studio Explorer/Structure pane.")`,
	ide_code_zoom:           f32                      `decor:range(0.75, 2.40) decor:tooltip(desc="Independent zoom scale for the Micro-Studio code editor surface.")`,
	ide_problems_zoom:       f32                      `decor:range(0.75, 2.00) decor:tooltip(desc="Independent zoom scale for the Micro-Studio Problems & Output dock.")`,
	ide_show_breadcrumbs:    bool                     `decor:header("Blueprint & Graph Studio") decor:tooltip(desc="Show file > proc/struct breadcrumb scope bar above the code editor.")`,
	ide_show_error_lens:     bool                     `decor:tooltip(desc="Show inline diagnostic text next to lines once idle problem check finishes.")`,
	ide_drum_focus_enabled:  bool                     `decor:tooltip(desc="Text IDE Drum-Roll Focus Mode (ON by default): smoothly magnifies the active caret line while gently tapering outer lines vertically (never fights Ctrl+MouseWheel zoom).")`,
	ide_drum_focus_boost:    f32                      `decor:range(1.00, 3.00) decor:tooltip(desc="Active-line magnification factor when Text IDE Drum-Roll Focus Mode is enabled (1.00x..3.00x, decoupled from Ctrl+MouseWheel base zoom).")`,
	ide_drum_focus_range:    f32                      `decor:range(2.0, 28.0) decor:tooltip(desc="Number of lines above and below the active caret line affected by the Drum Focus wave (2..28 lines).")`,
	graph_wire_style:        Graph_Wire_Style_Choice  `decor:tooltip(desc="Default global wire routing style across Blueprint, Motion, VFX, and Audio graph studios.")`,
	graph_auto_bake_on_save: bool                     `decor:tooltip(desc="Automatically transpile/bake .bodin native Odin code when saving a Blueprint graph.")`,
}

@(project_settings={name="Code & Script IDE"})
code_ide_settings := Code_IDE_Settings{
	prefer_external_ide     = false,
	external_ide            = .Auto_Detect,
	custom_ide_executable   = "",
	ide_sandbox_mode        = true,
	native_reload_mode      = .Seamless_Doppelganger,
	enable_wolf_guard   = true,
	problem_check_delay_sec = 0.90,
	ide_explorer_zoom       = 1.00,
	ide_code_zoom           = 1.00,
	ide_problems_zoom       = 1.00,
	ide_show_breadcrumbs    = true,
	ide_show_error_lens     = true,
	ide_drum_focus_enabled  = true,
	ide_drum_focus_boost    = 1.25,
	ide_drum_focus_range    = 5.0,
	graph_wire_style        = .Electronic_45,
	graph_auto_bake_on_save = true,
}

get_outline_color :: proc() -> [4]f32 {
	if settings.outline_color.a <= 0.01 do return {1.0, 0.60, 0.10, 1.0}
	return settings.outline_color
}

get_outline_scale :: proc() -> f32 {
	if settings.outline_scale <= 0.01 do return 1.02
	return settings.outline_scale
}

get_outline_thickness :: proc() -> f32 {
	if settings.outline_thickness <= 0.01 do return 1.0
	return settings.outline_thickness
}

get_outline_cross_size :: proc() -> f32 {
	if settings.outline_cross_size <= 0.01 do return 0.8
	return settings.outline_cross_size
}

Folder_Color_Entry :: struct {
	folder_key: string,
	color:      [4]f32,
}

@(private = "file")
_folder_colors: [dynamic]Folder_Color_Entry

@(private = "file")
_initialized: bool = false

_ensure_initialized :: proc() {
	if _initialized do return
	_initialized = true
	_folder_colors = make([dynamic]Folder_Color_Entry, runtime.default_allocator())

	// Default Unreal/Godot-style folder color markings
	set_folder_color("scripts",       {0.75, 0.45, 1.0, 1.0})  // Royal Purple (Gameplay Scripts)
	set_folder_color("physics3d",     {0.20, 0.85, 0.95, 1.0}) // Cyan (3D Physics)
	set_folder_color("input_manager", {0.30, 0.92, 0.50, 1.0}) // Emerald Green (Input)
	set_folder_color("control_rig",   {1.00, 0.60, 0.20, 1.0}) // Amber Orange (Control Rig)
	set_folder_color("assets",        {0.95, 0.85, 0.30, 1.0}) // Goldenrod
	set_folder_color("skeletons",     {0.90, 0.40, 0.55, 1.0}) // Rose
	set_folder_color("scenes",        {0.35, 0.65, 1.0, 1.0})  // Sapphire Blue
	set_folder_color("editor",        {0.55, 0.70, 0.85, 1.0}) // Slate
}

get_folder_color :: proc(path: string) -> (col: [4]f32, found: bool) {
	_ensure_initialized()
	if !settings.enable_folder_colors do return {}, false

	for entry in _folder_colors {
		if strings.contains(path, entry.folder_key) {
			return entry.color, true
		}
	}
	return {}, false
}

set_folder_color :: proc(folder_key: string, col: [4]f32) {
	_ensure_initialized()
	for &entry in _folder_colors {
		if entry.folder_key == folder_key {
			entry.color = col
			return
		}
	}
	append(&_folder_colors, Folder_Color_Entry{
		folder_key = strings.clone(folder_key, runtime.default_allocator()),
		color = col,
	})
}

clear_folder_color :: proc(folder_key: string) {
	_ensure_initialized()
	for i in 0 ..< len(_folder_colors) {
		if _folder_colors[i].folder_key == folder_key {
			delete(_folder_colors[i].folder_key, runtime.default_allocator())
			ordered_remove(&_folder_colors, i)
			return
		}
	}
}

get_all_folder_colors :: proc() -> []Folder_Color_Entry {
	_ensure_initialized()
	return _folder_colors[:]
}

get_shared_font_name :: proc() -> string {
	return "Roboto-Medium"
}

@(phase={key=engine.Phase.EditorShutdown, mode=Editor})
_editor_visuals_shutdown :: proc() {
	def_alloc := runtime.default_allocator()
	for entry in _folder_colors {
		delete(entry.folder_key, def_alloc)
	}
	delete(_folder_colors)
	_folder_colors = nil
	_initialized = false
}
