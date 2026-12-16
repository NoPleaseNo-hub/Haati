package editor

// =============================================================================
// ODIN MICRO-STUDIO & NIAGARA VISUAL SCRIPT STUDIO REGISTRATION (`studio_views.odin`)
// =============================================================================

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import im "haati:external/odin-imgui"
import cs "haati:editor/code_studio"
import file_explorer "haati:editor/file_explorer"
import icons "haati:editor/icons"
import "inspector"
import mat_studio "haati:editor/material_studio"
import thm "haati:editor/theme"
import "undo"
import vs "haati:editor/visual_script"
import widgets "haati:editor/widgets"
import wnd "haati:editor/window"
import "../engine"

@(private = "file")
_last_hotswap_frame: i32 = -1
@(private = "file")
_hotswap_flash_timer: f32 = 0.0

@(private = "file")
_open_ide_bridge :: proc(abs_path: string, line: int) -> bool {
	return file_explorer.open_script_in_external_ide(abs_path, line)
}

open_in_blueprint_studio :: proc(path_hint: string) {
	resolved_graph := ""
	lo := strings.to_lower(path_hint, context.temp_allocator)
	if strings.has_suffix(lo, ".bodin") {
		resolved_graph = path_hint
	} else if strings.has_suffix(lo, "_mhgraph_generated.odin") {
		base := filepath.base(path_hint)
		stem := strings.trim_suffix(base, "_mhgraph_generated.odin")
		candidates_roots := [?]string{
			engine.active_project_root(),
			engine.engine_root(context.temp_allocator),
			engine.engine_haati_dir(context.temp_allocator),
			engine.resolve_repo_root(context.temp_allocator),
		}
		for root in candidates_roots {
			if root == "" do continue
			bodin_cand, _ := filepath.join({root, "assets", "scripts", fmt.tprintf("%s.bodin", stem)}, context.temp_allocator)
			if os.exists(bodin_cand) {
				resolved_graph = bodin_cand
				break
			}
		}
		if resolved_graph == "" && os.exists(path_hint) {
			resolved_graph = path_hint
		}
	} else if strings.has_suffix(lo, ".odin") && path_hint != "" {
		// Lift ANY plain `.odin` file directly into Visual Graph (using sibling `.bodin` overlay if present).
		resolved_graph = path_hint
	}
	if resolved_graph != "" {
		if !vs.open_blueprint_in_studio(resolved_graph) {
			return
		}
	}
	vs.set_studio_view_mode_graph()
	wnd.open("haati_visual_script")
}

studio_windows_init :: proc() {
	cs.install_editor_hooks(relaunch_request, _open_ide_bridge)
	cs.install_blueprint_switch_hook(open_in_blueprint_studio)
	wnd.on_jump_to_fault_hook = proc(file: string, line: int) {
		if cs.open_file_in_studio(file, line) {
			wnd.open("odin_micro_studio")
		}
	}
	wnd.on_window_closing_hook = proc(id: string) -> bool {
		if id != "odin_micro_studio" || !cs.has_unsaved_tabs() do return true
		dirty_titles := cs.unsaved_tab_titles(context.temp_allocator)
		names := len(dirty_titles) > 0 ? strings.join(dirty_titles, ", ", context.temp_allocator) : "open script tabs"
		widgets.dialog_open(widgets.Dialog{
			title       = "Unsaved Script Changes",
			description = fmt.tprintf("You have unsaved edits in: %s.\nSave or discard before closing Odin Micro-Studio?", names),
			icon        = icons.ICON_MD_WARNING,
			buttons     = {
				{
					label      = "Save All & Close",
					is_default = true,
					action     = proc() {
						_ = cs.save_all_dirty_tabs()
						if !cs.has_unsaved_tabs() {
							wnd.close("odin_micro_studio")
						}
					},
				},
				{
					label     = "Discard & Close",
					is_danger = true,
					action    = proc() {
						cs.discard_all_dirty_tabs()
						wnd.close("odin_micro_studio")
					},
				},
				{
					label     = "Cancel",
					is_cancel = true,
				},
			},
		})
		return false
	}
	file_explorer.on_asset_deleted = proc(guid: engine.Asset_GUID, path: string) {
		_ = path
		if !engine.asset_guid_is_empty(guid) {
			undo.purge_asset(undo.get(), guid)
			inspector.unload()
		}
	}
}

studio_windows_frame_tick :: proc() {
	if _hotswap_flash_timer > 0 {
		dt := im.GetCurrentContext() != nil ? im.GetIO().DeltaTime : f32(0.016)
		_hotswap_flash_timer = max(_hotswap_flash_timer - dt, 0)
	}
}

studio_windows_draw_popups :: proc() {
	cs.draw_scoped_node_popup()
}

studio_windows_on_asset_db_refreshed :: proc() {
	vs.invalidate_blueprint_assets_cache()
	engine.visual_script_invalidate_cached_graph()
}

studio_windows_shutdown :: proc() {
	wnd.on_jump_to_fault_hook = nil
	wnd.on_window_closing_hook = nil
	file_explorer.on_asset_deleted = nil
	mat_studio.mat_editor_shutdown()
	vs.shutdown_visual_script_studio()
	cs.shutdown_studio()
	engine.hot_cartridge_unload_all()
}

@(editor_window={id="odin_micro_studio", title="Odin Micro-Studio", icon="CODE", width=1060, height=700})
odin_micro_studio_window :: proc() {
	cs.draw_micro_studio_window()
}

@(editor_window={id="haati_visual_script", title="Blueprint Studio", icon="ACCOUNT_TREE", width=1280, height=800})
unified_graph_studio_window :: proc() {
	vs.draw_visual_script_studio_window()
}

@(menu_item={path="Window/Odin Micro-Studio", order=-12, shortcut=""})
menu_open_odin_micro_studio :: proc() {
	wnd.open("odin_micro_studio")
}

@(menu_item={path="Window/Blueprint Studio", order=-11, shortcut=""})
menu_open_unified_graph_studio :: proc() {
	wnd.open("haati_visual_script")
}

// Single unified entry point for F7 / Tools menu / top toolbar Compile & Rebuild button:
// runs instant VM compile for pure Blueprint graphs, or flushes native Odin edits and triggers
// zero-DLL native SHM Rebuild & Relaunch with full LLVM/Odin inlining.
trigger_unified_hot_swap :: proc() {
	if im.GetCurrentContext() != nil {
		cur_f := im.GetFrameCount()
		if cur_f == _last_hotswap_frame do return
		_last_hotswap_frame = cur_f
	}
	if mat_studio.mat_editor_handle_compile_shortcut() {
		_hotswap_flash_timer = 1.2
		return
	}
	if cs.flush_and_trigger_hot_swap() {
		return
	}
	// If the user saved native `.odin` edits in Micro-Studio and pressed F7 / top Bolt,
	// prioritize rebuilding `Haati.exe` instead of letting an unrelated background Blueprint intercept it!
	if cs.needs_native_rebuild() && (cs.is_studio_window_focused() || !vs.has_unbaked_changes()) {
		relaunch_request()
		return
	}
	if vs.trigger_bake_and_hot_swap() {
		_hotswap_flash_timer = 1.2
		return
	}
	relaunch_request()
}

@(menu_item={path="Tools/Capture Playtest Snapshot (F9)", order=95, shortcut="F9"})
menu_capture_playtest_snapshot :: proc() {
	_, _ = engine.playtest_capture_dump_now(
		cs.capture_active_ide_snapshot(context.temp_allocator),
		vs.active_blueprint_path(),
	)
}

_process_hotswap_shortcut :: proc() {
	if im.GetTopMostPopupModal() != nil do return
	if im.IsKeyPressed(.F7, false) {
		trigger_unified_hot_swap()
	}
}

@(toolbar={zone="center", order=10})
_draw_hot_swap_toolbar_button :: proc() {
	style := im.GetStyle()
	p := thm.palette()
	pad := style.FramePadding.x * 2
	slot := im.Vec2{
		max(im.CalcTextSize(icons.ICON_MD_BOLT, nil, false, -1).x,
			im.CalcTextSize(icons.ICON_MD_SYNC, nil, false, -1).x) + pad,
		0,
	}

	hot_st, hot_gen, hot_ms, hot_msg, hot_err := engine.hot_cartridge_status()
	compiling   := hot_st == .Compiling
	failed      := hot_st == .Compile_Failed || hot_st == .Schema_Changed
	rolled_back := hot_st == .Rolled_Back
	dirty       := vs.has_unbaked_changes() || cs.has_dirty_hot_buffers() || cs.needs_native_rebuild()
	flashing    := _hotswap_flash_timer > 0 && !failed && !rolled_back && !compiling

	bg_col := style.Colors[im.Col.Button]
	fg_col := style.Colors[im.Col.Text]
	glyph: cstring = compiling ? icons.ICON_MD_SYNC + "###HotSwapBtn" : icons.ICON_MD_BOLT + "###HotSwapBtn"

	if compiling {
		bg_col = thm.with_alpha(p.accent, 0.34)
		fg_col = p.accent
	} else if failed {
		bg_col = thm.with_alpha(p.status_error, 0.30)
		fg_col = p.status_error
	} else if rolled_back {
		bg_col = thm.with_alpha(p.status_warning, 0.32)
		fg_col = p.status_warning
	} else if flashing {
		bg_col = thm.with_alpha(p.status_success, 0.30)
		fg_col = p.status_success
	} else if dirty {
		bg_col = thm.with_alpha(p.status_warning, 0.28)
		fg_col = p.status_warning
	} else {
		fg_col = p.accent
	}

	im.PushStyleColorImVec4(.Button, bg_col)
	im.PushStyleColorImVec4(.ButtonHovered, thm.lerp_col(bg_col, thm.rgb(0xFFFFFF), 0.14))
	im.PushStyleColorImVec4(.ButtonActive, thm.lerp_col(bg_col, thm.rgb(0x000000), 0.14))
	im.PushStyleColorImVec4(.Text, fg_col)
	if im.ButtonWithFlags(glyph, slot) {
		trigger_unified_hot_swap()
	}
	im.PopStyleColor(4)

	if compiling {
		widgets.tooltip("Compile / Native Rebuild (F7)\nCompiling native binary...")
	} else if failed {
		tip_s := hot_err != "" ? hot_err : (hot_msg != "" ? hot_msg : "Compile failed — click to retry (F7)")
		widgets.tooltip(fmt.ctprintf("Compile / Native Rebuild (F7)\n%s", tip_s))
	} else if rolled_back {
		tip_s := hot_err != "" ? fmt.tprintf("%s\n%s", hot_msg, hot_err) : (hot_msg != "" ? hot_msg : "WolfGuard isolated a script fault")
		widgets.tooltip(fmt.ctprintf("Compile / Native Rebuild (F7)\n%s", tip_s))
	} else if dirty {
		widgets.tooltip("Compile / Native Rebuild (F7)\nUnsaved Blueprint/Odin edits ready — compiles VM live or triggers native SHM rebuild!")
	} else if hot_gen > 0 {
		widgets.tooltip(fmt.ctprintf("Compile / Native Rebuild (F7)\nActive Gen #%d (%.0f ms)%s", hot_gen, hot_ms, hot_msg != "" ? fmt.tprintf("\n%s", hot_msg) : ""))
	} else {
		widgets.tooltip("Compile / Native Rebuild (F7)\nCompiles Visual Graphs into the instant VM, or triggers native SHM Rebuild for Odin code & project libraries!")
	}
}

@(menu_item={path="Tools/Compile & Native Rebuild", order=1, shortcut="F7"})
menu_trigger_hot_cartridge_build :: proc() {
	trigger_unified_hot_swap()
}
