package editor

// =============================================================================
// HAATI ENGINE & GAME CONSTRUCTION MANUAL (`view_manual.odin`)
// =============================================================================
// Built-in, searchable, low-friction user manual explaining how every major
// subsystem in Haati (purpose-built Destructive CSG & Action fork of MoonHug)
// is intended to work, how a game is constructed end-to-end, and the
// "Rubber-Duck Audit" simplifications baked directly into the workflow.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import cs "haati:editor/code_studio"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import wnd "haati:editor/window"
import "../engine"
import im "haati:external/odin-imgui"

@(private = "file")
_Manual_Chapter :: struct {
	title:    string,
	subtitle: string,
	keywords: string,
	bullets:  []string,
	tip:      string,
}

@(private = "file")
_MANUAL_CHAPTERS := [7]_Manual_Chapter{
	{
		title    = "1. Project Hub & Game Structure",
		subtitle = "Isolated Projects, Core Modules vs Plugins, Scenes, and Play/Package",
		keywords = "project hub game architecture scene entity component core_components plugin play simulate package",
		bullets  = {
			"1. Create an Isolated Project: Launch with --project-hub (or hold Shift) to create or open a project in its own folder (`haati.project` + `assets/`). Use the collapsible PROJECT / ENGINE Quick Access sections in File Explorer to browse either tree cleanly.",
			"2. Core Modules vs Optional Plugins: Always-on engine subsystems (CAD/CSG, Physics 3D/SDF, Audio, Motion, Input, Text, Sprites) live in `core_components/`; optional add-ons and demos live in `plugins/` and can be toggled in Project Settings -> Plugins.",
			"3. Build Scenes (`HTSCN001`): Compose entities with `@(component)` structs in Scene3D, greybox with Destructible `CSGVolume` brushes, and layer art meshes, lights, audio sources, and `ArmatureDeformedMesh` rigs.",
			"4. Author Gameplay Logic: Store project scripts in `assets/scripts/` as paired `<name>.odin` + `<name>.bodin` (visual graph + pure Odin) or pure `.odin` modules using domain packages (`hot.`, `csg.`, `phys.`, `vfx.`, `audio.`, `anim.`, `move.`).",
			"5. Iterate & Ship: Press Play/Simulate to test live; Blueprint VM swaps in <0.1 ms, Hot Reload v2.5 patches native Odin proc bodies in-place, and the Package toolbar button exports a standalone `.pak` build.",
		},
		tip = "Use File Explorer's collapsible PROJECT and ENGINE headers to keep engine internals tucked away while working on your game assets.",
	},
	{
		title    = "2. CAD, Faker CSG & SDF Physics",
		subtitle = "Destructible Blockout, Right-Click Booleans, Mesh Stamps & Macklin SDF Physics",
		keywords = "cad csg boolean union subtract intersect join brush stack faker mesh stamp impact sdf physics macklin pivot",
		bullets  = {
			"CAD Blockout Tools: Switch to CAD Mode in Scene3D to draw Boxes, Cylinders, Wedges, Polygon Extrusions, Stairs, and Arches as `CSGVolume` brushes.",
			"Right-Click Booleans: Ctrl+Click 2+ CSG objects and Right-Click in Scene3D to Union (A+B), Subtract (A-B), Intersect (A&B), or Join Brushes Non-Destructively. Subtract consumes Tool B by default (use 'Keep Tool B' for repeat stamping).",
			"Brush Stack & Pivots: '-' Subtract brushes carve '+' Additive brushes above them. Use [Up]/[Down]/[Dup]/[Move '-' Cuts Last], 'Center Pivot to Geometry', and 'Drop Bottom to Y=0' from the CAD panel or context menu.",
			"Faker CSG Hybrid & Mesh Stamps: Lightweight convex half-space CSG + 64^3 voxel SDF hulls drive collision and runtime carving (`csg.mesh_stamp` / `csg.mesh_stamp_impact`), while visual meshes deform or swap cleanly without non-manifold slivers.",
			"Pure-Odin Physics: `core_components/physics_sdf` implements Macklin local-optimization SDF collision and XPBD/SI solvers; `core_components/physics3d` wraps 3D rigidbodies, colliders, ropes, gravity fields, and composable movement helpers (`move.`).",
		},
		tip = "Use 'Smart Clean & Simplify' before baking static background architecture that never needs runtime destruction.",
	},
	{
		title    = "3. Blueprint Studio (.odin + .bodin V3)",
		subtitle = "Zero-JSON V3 Sidecar, Register Bytecode VM, Compound Expand & Delegates",
		keywords = "bodin blueprint visual script compound expand bubble shift click delegate input bind tick variables",
		bullets  = {
			"Paired Source + Zero-JSON Sidecar: Each visual script lives in `assets/scripts/` as pure `<name>.odin` source plus a compact binary `<name>.bodin` (`HTBDN003`) layout sidecar — zero JSON parse tax and clean Git diffs on your `.odin` code.",
			"Sub-Millisecond Live VM: Visual graphs compile to the in-engine Register Bytecode VM in <0.1 ms, while native `@(hot_proc)` builds compile the exact same `.odin` file directly into native x64 machine code.",
			"In-Place Compound Expand: Click `+` on a helper proc call node to expand its body inside a collapsible comment bubble right in the graph (or `Shift+Click` to open it in a free-space pocket); click `-` to collapse it back cleanly.",
			"Zero-Cost Idle & Explicit Delegates: `Event_Tick` is opt-in (0.00 ms when absent). Wire `Event_Init -> Bind_Input_Action` with a cyan Delegate pin to bind/unbind actions dynamically mid-gameplay.",
			"Studio Interop: Ctrl-drag a struct field or proc name from Odin Micro-Studio straight onto the Blueprint canvas to spawn its node, or press F12 to jump between the `.odin` text and its Visual Graph.",
		},
		tip = "Keep heavy math or low-level loops in small pure `.odin` helper procs and compose gameplay flow cleanly in Blueprint Studio.",
	},
	{
		title    = "4. Odin Micro-Studio & Hot Reload v2.5",
		subtitle = "Embedded Odin IDE, Struct Padding Inspector, Drum Focus & 2-Tier Hot Reload",
		keywords = "odin micro studio ide autocomplete padding align drum focus range smart fold hot reload v2.5 obj relaunch",
		bullets  = {
			"Embedded Odin IDE: Includes syntax highlighting, async background `odin check` diagnostics, Ctrl+Space autocomplete, Find/Replace, symbol outline, Smart Fold / Collapse All, and Call-Site navigation.",
			"Struct Layout & Alignment Lens: Hover any struct header to inspect exact byte offsets, alignment, and internal/tail padding bytes, or click Auto-Align to pack fields by descending alignment automatically.",
			"Drum Focus & Ergonomics: Toggle Drum Focus and tune the Focus (up to 3.0x) and Range sliders to magnify active lines, use `Ctrl+Wheel` for smooth vector font zoom, and press `F11` for Zen Enlarge.",
			"Editable Core Scripts (With Guardrail): Engine and `core_components/` files open unlocked with a visible `[Core Script]` warning banner so you can tune or extend engine behavior directly at your discretion.",
			"Hot Reload v2.5 (2-Tier): Tier 1 compiles only the edited package to a tiny `.obj` and hot-patches proc bodies in RAM without restarting Vulkan; Tier 2 (SHM Relaunch) handles struct layout / signature changes while preserving editor camera, selection, and scene state.",
		},
		tip = "Use `F7` (or the toolbar Reload button) after editing scripts — Visual VM updates instantly, and native Odin reloads route automatically to the safest tier.",
	},
	{
		title    = "5. Materials, GI, Motion & Spatial Audio",
		subtitle = "Material Shader Graph v2, Dual GI Solvers, Control Rig Motion & Audio Mixer",
		keywords = "material shader graph glsl lumen sdfgi brickmap shadow atlas motion control rig curve audio mixer occlusion",
		bullets  = {
			"Material Shader Graph (`material_editor`): Author PBR and custom fragment shaders visually alongside live preview meshes and inspectable shader code; click any material slot in Inspector to jump straight to its graph.",
			"Lighting & Dual Real-Time GI: Lights default to `ambient = 0.0` (use Scene3D `[Unlit]` or `[FakeLight]` when blocking out dark rooms). Switch between **Screen-Probe Lumen** and **Cascaded SDFGI** backed by a 0.20 m sparse voxel Brickmap, 2-cascade World SDF, 4096x4096 Shadow Atlas, GTAO/DFAO, and wall-occluded SSR + ReflectionProbes.",
			"Motion & Curve Studio (`haati_motion_studio`): Inspect imported skeletal rigs (`ArmatureDeformedMesh`), edit animation curves, and map humanoid clips onto Control Rig controls regardless of bone naming.",
			"Spatial Audio Mixer (`haati_audio_mixer`): Mix Master/SFX/Music/Voice buses, tune 3D rolloff attenuation, and enable ray-traced obstacle occlusion + low-pass filtering against scene geometry (reverb DSP planned post-0.1).",
		},
		tip = "In Inspector, asset dropdowns load thumbnails asynchronously in the background so browsing large texture/mesh libraries never stalls the UI.",
	},
	{
		title    = "6. Wolf Guard V4, Overwatch & Packaging",
		subtitle = "Proactive Crash Isolation, Privacy-Safe Telemetry & Standalone .pak Export",
		keywords = "wolf guard overwatch recorder crash hang privacy redaction package pak standalone exe app",
		bullets  = {
			"Wolf Guard V4 ('Bodyguard, Not Necromancer'): Quarantines faulting editor surfaces in-process, clamps NaN/Inf transforms proactively, and snapshots unsaved scenes asynchronously into a 32 MB double-buffered binary Shared-Memory Vault (`HTWG0004`).",
			"Overwatch Flight Recorder: Click the red Record dot in the top-right corner to launch out-of-process `builds/Haati_Overwatch.exe`. Captures frame-phase timings, worker thread utilization, and click breadcrumbs with 0 ns cost when stopped.",
			"Privacy-Redacted Diagnostics: Crash dumps, hang stack traces, and recovery metadata strip host OS user paths (`C:\\Users\\<name>`) to `<engine>/...`, `<project>/...`, or `<user>/...` before writing logs.",
			"Standalone Packaging (`Package` / `haati package`): Packs your boot scene, project scenes, transitive asset dependencies, and `packages/essentials/*` into a `.pak` archive alongside a standalone player executable (automatically falling back to precompiled `haati.res` when Windows `rc.exe` is absent).",
		},
		tip = "Right-click the Overwatch Record dot to drop manual timeline markers or open `logs/overwatch/overwatch_latest.md` in Odin Micro-Studio.",
	},
	{
		title    = "7. Essential Shortcuts & Quick Reference",
		subtitle = "Viewport, Blueprint Studio, Odin Micro-Studio & Build CLI Commands",
		keywords = "shortcuts hotkeys f1 f7 f11 f12 ctrl click shift click undo cli haati.bat haati.sh",
		bullets  = {
			"Global & Panels: `[F1]` Manual | `[F7]` VM Compile / Hot Reload | `[Ctrl+1..5]` Scene3D / Game / Inspector / Hierarchy / File Explorer | `[Ctrl+S]` Save | `[Ctrl+Z / Ctrl+Y]` Undo / Redo.",
			"Scene3D Viewport: `[Q/W/E/R]` Select / Move / Rotate / Scale | `[F]` Frame Selected | `[Ctrl+Click]` Multi-Select for CSG Booleans | Right-Click -> Boolean / Pivot tools.",
			"Blueprint Studio: `[F12]` Toggle Odin <-> Visual Graph | `[+]` / `[-]` Compound Expand / Collapse in-place | `[Shift+Click]` Expand into free-space pocket | Right-Click canvas -> Add Node.",
			"Odin Micro-Studio: `[Ctrl+Space]` Autocomplete | `[Ctrl+F]` Find & Replace | `[Ctrl+Wheel]` Smooth Font Zoom | `[F11]` Zen Enlarge | `[Ctrl+Drag]` Drag symbol to Blueprint or reorder code.",
			"CLI (`haati.bat` / `./haati.sh`): `setup`, `run [--project-hub]`, `check`, `test [--adversarial|--stress]`, `build`, `overwatch`, `package --project=<dir>`, `scene-info <file.scene>`.",
		},
		tip = "Run `haati.bat check` and `haati.bat test` inside `Haati_Engine/` before tagging a build to verify zero `-vet-unused` warnings and zero allocator leaks.",
	},
}

@(private = "file")
_manual_state: struct {
	selected_chapter: int,
	search_buf:       [128]byte,
}

@(toolbar={zone="right", order=19})
_toolbar_manual_button :: proc() {
	if widgets.icon_button_centered(icons.ICON_MD_HELP, "###ToolbarManualBtn", _toolbar_button_size(BUTTON_PLAY_TEXT)) {
		wnd.open("engine_manual")
	}
	widgets.tooltip("Haati Engine & Game Manual (F1)\nQuick guide to Project Hub, CAD/Faker CSG, Blueprint Studio, Odin Micro-Studio, Materials/Audio, Overwatch & Packaging")
}

@(menu_item={path="Help/Haati Engine & Game Manual", order=0, shortcut="F1"})
menu_open_engine_manual :: proc() {
	wnd.open("engine_manual")
}

@(menu_item={path="Window/Haati Engine Manual", order=-10, shortcut=""})
menu_window_open_engine_manual :: proc() {
	wnd.open("engine_manual")
}

@(private = "file")
_chapter_matches_query :: proc(ch: _Manual_Chapter, q_lower: string) -> bool {
	if q_lower == "" do return true
	if strings.contains(strings.to_lower(ch.title, context.temp_allocator), q_lower)    do return true
	if strings.contains(strings.to_lower(ch.subtitle, context.temp_allocator), q_lower) do return true
	if strings.contains(strings.to_lower(ch.keywords, context.temp_allocator), q_lower) do return true
	for b in ch.bullets {
		if strings.contains(strings.to_lower(b, context.temp_allocator), q_lower) do return true
	}
	return false
}

@(editor_window={id="engine_manual", title="Haati Engine Manual", icon="MENU_BOOK", width=880, height=660})
engine_manual_window_draw :: proc() {
	p := thm.palette()

	// Header & Instant Filter Bar
	im.TextColored(p.accent, icons.ICON_MD_MENU_BOOK + "  Haati Engine v0.1.0-alpha — User & Game Construction Manual")
	im.SameLine()
	avail_hdr := im.GetContentRegionAvail().x
	if avail_hdr > 170 {
		im.SetCursorPosX(im.GetCursorPosX() + avail_hdr - 165)
		if im.SmallButton(fmt.ctprintf("%s Open MANUAL.md", icons.ICON_MD_DESCRIPTION)) {
			repo_root := engine.resolve_repo_root(context.temp_allocator)
			md_abs, _ := filepath.join({repo_root, "MANUAL.md"}, context.temp_allocator)
			if os.exists(md_abs) {
				cs.open_file_in_studio(md_abs)
				wnd.open("odin_micro_studio")
			}
		}
		widgets.tooltip("Open the full Markdown MANUAL.md inside Odin Micro-Studio")
	}

	sr := widgets.search_bar(_manual_state.search_buf[:], widgets.Search_Bar_Opts{
		id    = "##manual_search",
		hint  = "Filter manual topics (e.g. boolean, .bodin, expand, hot reload, material, audio, package, overwatch)...",
		mode  = .Toolbar,
		width = max(120.0, im.GetContentRegionAvail().x),
	})
	q_low := strings.to_lower(sr.query, context.temp_allocator)

	im.Separator()

	// 2-Column Layout: Chapter Rail (Left) | Clean Reader + 1-Click Tool Launchers (Right)
	if im.BeginTable("##haati_manual_layout", 2, im.TableFlags_Resizable | im.TableFlags_BordersInnerV) {
		im.TableSetupColumn("Chapters", {.WidthFixed}, 235.0)
		im.TableSetupColumn("Guide", {.WidthStretch})
		im.TableNextRow()

		// Left Column: Chapter List
		im.TableSetColumnIndex(0)
		if im.BeginChild("##manual_chapters_nav", {0, 0}, {}) {
			first_match := -1
			for ch, idx in _MANUAL_CHAPTERS {
				if !_chapter_matches_query(ch, q_low) do continue
				if first_match < 0 do first_match = idx
				is_sel := (_manual_state.selected_chapter == idx)
				if im.Selectable(fmt.ctprintf("%s", ch.title), is_sel) {
					_manual_state.selected_chapter = idx
				}
			}
			if first_match >= 0 && !_chapter_matches_query(_MANUAL_CHAPTERS[_manual_state.selected_chapter], q_low) {
				_manual_state.selected_chapter = first_match
			}
			if first_match < 0 {
				im.TextDisabled("No chapters match filter.")
			}
		}
		im.EndChild()

		// Right Column: Active Chapter Content & Interactive Quick-Launchers
		im.TableSetColumnIndex(1)
		if im.BeginChild("##manual_chapter_body", {0, 0}, {}) {
			ch_idx := clamp(_manual_state.selected_chapter, 0, len(_MANUAL_CHAPTERS) - 1)
			ch := _MANUAL_CHAPTERS[ch_idx]

			im.TextColored(p.accent, "%s", fmt.ctprintf("%s", ch.title))
			im.TextDisabled("%s", fmt.ctprintf("%s", ch.subtitle))
			im.Separator()
			im.Spacing()

			for bullet in ch.bullets {
				im.PushStyleColorImVec4(.Text, p.accent)
				im.Bullet()
				im.PopStyleColor()
				im.SameLine()
				im.TextWrapped("%s", fmt.ctprintf("%s", bullet))
				im.Spacing()
			}

			im.Spacing()
			im.Separator()
			im.TextColored({0.35, 0.94, 0.68, 1.0}, "%s", fmt.ctprintf("Tip: %s", ch.tip))

			// Contextual 1-Click Studio Launchers
			im.Spacing()
			im.Separator()
			im.TextDisabled("Quick Jump:")
			switch ch_idx {
			case 0:
				if im.Button(fmt.ctprintf("%s Open File Explorer", icons.ICON_MD_FOLDER)) {
					wnd.open("file_explorer")
				}
				im.SameLine()
				if im.Button(fmt.ctprintf("%s Project Settings", icons.ICON_MD_SETTINGS)) {
					wnd.open("project_settings")
				}
			case 1:
				if im.Button(fmt.ctprintf("%s Open CAD & CSG Panel", icons.ICON_MD_ARCHITECTURE)) {
					wnd.open("cad_csg_panel")
				}
				im.SameLine()
				if im.Button(fmt.ctprintf("%s Macklin Physics Lab", icons.ICON_MD_TUNE)) {
					wnd.open("physics_sdf_lab")
				}
			case 2:
				if im.Button(fmt.ctprintf("%s Open Blueprint Studio (.bodin)", icons.ICON_MD_ACCOUNT_TREE)) {
					wnd.open("haati_visual_script")
				}
				im.SameLine()
				if im.Button(fmt.ctprintf("%s Open Input Manager", icons.ICON_MD_KEYBOARD)) {
					wnd.open("input_manager")
				}
			case 3:
				if im.Button(fmt.ctprintf("%s Open Odin Micro-Studio", icons.ICON_MD_CODE)) {
					wnd.open("odin_micro_studio")
				}
				im.SameLine()
				if im.Button(fmt.ctprintf("%s Hot Reload / Rebuild (F7)", icons.ICON_MD_PLAY_ARROW)) {
					trigger_unified_hot_swap()
				}
			case 4:
				if im.Button(fmt.ctprintf("%s Material Shader Graph", icons.ICON_MD_PALETTE)) {
					wnd.open("material_editor")
				}
				im.SameLine()
				if im.Button(fmt.ctprintf("%s Audio Mixer", icons.ICON_MD_VOLUME_UP)) {
					wnd.open("haati_audio_mixer")
				}
				im.SameLine()
				if im.Button(fmt.ctprintf("%s Motion & Curve Studio", icons.ICON_MD_MOVIE)) {
					wnd.open("haati_motion_studio")
				}
			case 5, 6:
				if im.Button(fmt.ctprintf("%s Toggle Overwatch Recorder", icons.ICON_MD_RECORD)) {
					if overwatch_recorder_is_active() {
						overwatch_recorder_stop("Stopped from Haati Manual")
					} else {
						overwatch_recorder_start(false)
					}
				}
				im.SameLine()
				if im.Button(fmt.ctprintf("%s Open Blueprint Studio", icons.ICON_MD_ACCOUNT_TREE)) {
					wnd.open("haati_visual_script")
				}
			}
		}
		im.EndChild()

		im.EndTable()
	}
}
