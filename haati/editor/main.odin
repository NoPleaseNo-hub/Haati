package editor

import "core:fmt"
// Debug builds only (the tracking allocator below) — @(require) keeps -vet
// from reading it as unused in a release build.
@(require) import "base:runtime"
@(require) import "core:mem"
import sdl "vendor:sdl3"
import gfx "../engine/gfx"
import input "../engine/input"
import strings "core:strings"
import im "haati:external/odin-imgui"
import "haati:engine/gizmos"
import file_explorer_editor "haati:editor/file_explorer/editor"
import im_sdl "haati:external/odin-imgui/imgui_impl_sdl3"
import im_sdlgpu "haati:external/odin-imgui/imgui_impl_sdlgpu3"
import "inspector"
import "haati:editor/icons"
import "menu"
import thm "haati:editor/theme"
import clip "clipboard"
import "undo"
import wnd "haati:editor/window"
import "haati:editor/widgets"
import "haati:editor/preview"
import editor_visuals "haati:editor/editor_visuals"
import "haati:editor/handles"
import "../engine/registration"
import "core:os"
import "../engine"
import "haati:engine_editor/asset_pipeline"
import "haati:editor/progress"
import crash_journal "../engine/crash_journal"
import "core:path/filepath"
import "../engine/log"
import "core:encoding/uuid"
import "core:time"

@(private = "file")
_wants_alloc_tracking :: proc() -> bool {
    for arg in os.args[1:] {
        if arg == "--track-allocs" do return true
    }
    if v, ok := os.lookup_env("HAATI_TRACK_ALLOCS", context.temp_allocator); ok && v == "1" {
        return true
    }
    return false
}

main :: proc() {
    if wolf_guard_check_guardian_cli() do return
    _run_editor_session()
    relaunch_execute_pending_direct_switch()
}

@(private = "file")
_run_editor_session :: proc() {
    boot_t0 := time.tick_now()
    track_enabled := false
    when ODIN_DEBUG {
        track: mem.Tracking_Allocator
        if _wants_alloc_tracking() {
            track_enabled = true
            mem.tracking_allocator_init(&track, context.allocator)
            // Never panic inside `tracking_allocator_proc` while `track.mutex` is locked:
            // sandboxed UI panels unwind via `longjmp`, which would skip `defer mutex_unlock`
            // and deadlock every allocator call on the next frame.
            track.bad_free_callback = proc(t: ^mem.Tracking_Allocator, memory: rawptr, location: runtime.Source_Code_Location) {
                mem.tracking_allocator_bad_free_callback_add_to_array(t, memory, location)
                runtime.print_string("[Tracking_Allocator] bad free @ ")
                runtime.print_caller_location(location)
                runtime.print_byte('\n')
            }
            context.allocator = mem.tracking_allocator(&track)
        }

        defer if track_enabled {
            for _, entry in track.allocation_map {
                fmt.eprintf("leak %v bytes @ %v\n", entry.size, entry.location)
            }
            for entry in track.bad_free_array {
                fmt.eprintf("bad free @ %v\n", entry.location)
            }
            mem.tracking_allocator_destroy(&track)
        }
    }
    _ = track_enabled

    // Resolve Haati_Engine/ vs external active game project root (or Project Hub
    // startup mode when no last_project_path exists / --project-hub is passed).
    _, hub_mode := engine.editor_boot_resolve_roots(os.args[1:])
    defer engine.project_roots_shutdown()
    engine.async_io_init()
    defer engine.async_io_shutdown()
    t_roots := time.tick_now()

    // Before anything that can fault: from here on a crash lands in
    // logs/crash_<pid>.log with a stack (docs/CrashJournal.md).
    crash_journal.init(VERSION)
    // Must be set HERE, not inside init: assertion_failure_proc lives on the
    // context, so it only persists in the scope that assigns it.
    context.assertion_failure_proc = crash_journal.assertion_failure
    for arg in os.args[1:] {
        if arg == "--crash-test" {
            fmt.eprintfln("crash journal self-test: writing %s and faulting", crash_journal.path())
            crash_journal.test_crash()
        }
    }

    win_w, win_h, win_x, win_y := load_editor_settings()
    has_saved_settings := win_w > 0 && win_h > 0
    startup_title := engine.is_project_hub_startup() \
        ? "Haati Editor — Project Hub" \
        : fmt.tprintf("%s — %s", WINDOW_TITLE, engine.active_project_name())
    // Window starts hidden so saved geometry applies before first present.
    if !gfx.init(strings.clone_to_cstring(startup_title, context.temp_allocator), has_saved_settings ? win_w : 1020, has_saved_settings ? win_h : 660, show = false) {
        fmt.eprintln("gfx init failed (is SDL3 installed? brew install sdl3)")
        return
    }
    t_gfx := time.tick_now()
    defer gfx.shutdown()
    defer engine.reflection_probes_reset()
    defer engine.world_sdf_reset()
    defer editor_settings_shutdown()

    // Hold Shift on launch (when not given an explicit --project=) to enter Project Hub.
    if !hub_mode && !relaunch_has_explicit_project_arg(os.args[1:]) {
        mods := sdl.GetModState()
        if (.LSHIFT in mods || .RSHIFT in mods) {
            engine.enter_project_hub_startup_mode()
            sdl.SetWindowTitle(gfx.window(), "Haati Editor — Project Hub")
        }
    }

    if engine.is_project_hub_startup() {
        dx, dy, dw, dh := gfx.display_usable_bounds()
        hw := clamp(i32(1140), 720, max(dw - 80, 720))
        hh := clamp(i32(720), 480, max(dh - 80, 480))
        gfx.set_window_geometry(dx + (dw - hw) / 2, dy + (dh - hh) / 2, hw, hh)
    } else if has_saved_settings && win_x != NO_SAVED_WINDOW_POS && win_y != NO_SAVED_WINDOW_POS && window_rect_visible_on_any_display(win_x, win_y, win_w, win_h) {
        gfx.set_window_geometry(win_x, win_y, win_w, win_h)
    } else if has_saved_settings {
        dx, dy, dw, dh := gfx.display_usable_bounds()
        cw := clamp(win_w, 320, max(dw, 320))
        ch := clamp(win_h, 240, max(dh, 240))
        gfx.set_window_geometry(dx + (dw - cw) / 2, dy + (dh - ch) / 2, cw, ch)
    } else {
        apply_default_window_size()
    }
    // NOTE: Do NOT call `gfx.show_window()` here! Keeping the window hidden until
    // ImGui, editor fonts, GPU pipelines, and the dark theme are initialized prevents
    // the Win32 `#FFFFFF` white window flashbang during startup & relaunch!
    dock_icon_pending := true

    // Setup ImGui
    im.CHECKVERSION()
    ctx := im.CreateContext()
    // Before imgui's first frame reads imgui.ini (the loading screen renders
    // frames during startup): the plugin window declarations, then the saved
    // window placement renamed onto the windows' current ids.
    _register_editor_windows()
    migrate_imgui_ini()
    defer im.DestroyContext(ctx)

    // Enable docking (drag window title bars to dock/undock) and
    // multi-viewports: a panel dragged outside the main window (or popped
    // out with its title-bar button, window/viewports.odin) becomes its own
    // OS window. The SDL3 + SDL_GPU backends implement the platform side.
    io := im.GetIO()
    io.ConfigFlags += {.DockingEnable}
    io.ConfigMacOSXBehaviors = (ODIN_OS == .Darwin)
    if wnd.platform_supports_multi_viewport() {
        io.ConfigFlags += {.ViewportsEnable}
    }
    // Popped-out panels are independent top-level OS windows (own taskbar
    // entry, alt-tab like any app window), not owned by the main window.
    io.ConfigViewportsNoDefaultParent = true
    io.ConfigWindowsMoveFromTitleBarOnly = true
    io.ConfigInputTrickleEventQueue = false

    // Load UI fonts (default text font + merged Material Symbols icons). Must run
    // before the backend builds the font atlas texture.
    editor_fonts_init()

    // SDL3 platform backend (input, DisplaySize, clipboard, text input) +
    // SDLGPU3 renderer backend.
    im_sdl.InitForSDLGPU(gfx.window())
    defer im_sdl.Shutdown()
    imgui_gpu_info := im_sdlgpu.InitInfo{
        Device               = gfx.device(),
        ColorTargetFormat    = gfx.swapchain_format(),
        MSAASamples          = ._1,
        SwapchainComposition = .SDR,
        // Popped-out windows must not add vsync waits of their own
        // (viewport_platform.odin).
        PresentMode          = viewport_secondary_present_mode(gfx.device(), gfx.window()),
    }
    im_sdlgpu.Init(&imgui_gpu_info)
    defer im_sdlgpu.Shutdown()
    // After both backends installed their platform callbacks: keep SDL from
    // destroying imgui's OS windows behind its back (viewport_platform.odin).
    viewport_platform_install()

    apply_editor_theme()
    // Apply window/taskbar icon before showing the window so the Haati logo is present from frame 0!
    set_dock_icon(engine.engine_file_path("EditorIcon.png", context.temp_allocator))
    // From here reports draw pumped frames — startup shows dark-themed progress
    // instead of a white/black flash (progress_overlay.odin).
    progress_overlay_install()
    defer widgets.splash_logo_shutdown()
    gfx.show_window()
    t_imgui := time.tick_now()

    // Init user context and world
    uc := new(engine.UserContext)
    context.user_ptr = uc
    uc.is_editor = true // engine.application_is_editor; never changes at runtime
    engine.job_system_init()
    defer engine.editor_frame_pump_shutdown()
    defer engine.job_system_shutdown()
    defer engine.hot_cartridge_shutdown()

    w := new(engine.World)
    engine.w_init(w)
    engine.ctx_get().world = w

    undo_stack := new(undo.Undo_Stack)
    undo.init(undo_stack)
    undo.install(undo_stack)
    // Selection restore/record goes through hooks (undo can't import editor).
    selection_undo_install()
    defer selection_undo_shutdown()
    defer { undo.destroy(undo_stack); free(undo_stack) }

    defer { engine.world_destroy_all(w); free(w) }
    defer free(uc)

    engine.odin_toolchain_load_from_launcher()
    progress.begin("Starting Haati")
    phase_editor_run(.EditorInit)
    progress.end()
    t_ed_init := time.tick_now()
    defer engine.job_flush_commits()
    defer phase_editor_run(.EditorShutdown)

    auto_rebuild_on_boot := !engine.is_project_hub_startup() &&
        engine.has_active_project() &&
        !relaunch_is_project_rebuilt_env() &&
        relaunch_needs_project_rebuild(engine.active_project_root())

    if !engine.is_project_hub_startup() && !auto_rebuild_on_boot {
        queue_scenes_from_settings()
    }
    frames_presented := 0

    // Resolve which host Simulate ticks, from the generated table
    // (sim_hosts_generated.odin) and the persisted setting. Must follow
    // load_editor_settings.
    simulate_init()
    defer simulate_shutdown()
    if !engine.is_project_hub_startup() && !auto_rebuild_on_boot {
        // Reopen what was open last session — declarations must exist first.
        if len(editor_settings.open_window_ids) > 0 {
            wnd.open_saved(editor_settings.open_window_ids[:])
        } else {
            wnd.open("file_explorer")
            wnd.open("hierarchy")
            wnd.open("inspector")
        }

        // Guarantee all docked windows in imgui.ini are reopened so ImGui doesn't drop or collapse tabs
        docked_ids := docked_window_ids_from_imgui_ini(context.temp_allocator)
        if len(docked_ids) > 0 {
            wnd.open_saved(docked_ids)
        }
    }
    defer wnd.shutdown()
    defer preview.shutdown()
    editor_defaults_migrate_legacy() // one-time migration of UserSettings/editor_defaults.json -> EngineSettings/
    _register_project_settings()     // @(project_settings) vars -> Settings tabs (Tier 1 backdrop + Tier 2 Engine + Tier 3 Project Overrides)
    project_plugins_register()       // the Plugins tab: plugins/ with a link toggle each
    editor_defaults_init()           // sync loaded settings -> live UI/IDE/Graph/External IDE subsystems
    defer editor_defaults_shutdown()
    defer settings_shutdown()
    defer thumbnails_shutdown()
    defer asset_previews_shutdown()
    defer preview_world_shutdown()
    mcp_bridge_init() // agent bridge on loopback TCP (docs/McpBridge.md)
    defer mcp_bridge_shutdown()
    defer relaunch_shm_cleanup()
    overwatch_controller_init()
    defer overwatch_recorder_shutdown()
    wolf_guard_init()
    defer wolf_guard_shutdown()
    studio_windows_init()
    menu.window_icon_lookup = wnd.icon_by_plain_title
    progress_overlay_uninstall()
    t_post := time.tick_now()
    boot_logged := false
    proc_catalog_kicked := false
    if auto_rebuild_on_boot {
        relaunch_request_project(engine.active_project_root(), skip_shm_snapshot = true)
    }

    for !menu.quit_requested && !gfx.quit_requested() {
        frame_start_ns := sdl.GetTicksNS()
        engine.overwatch_frame_begin()
        engine.overwatch_phase_begin(.Asset_Refresh, "frame_housekeeping")
        relaunch_tick()
        studio_windows_frame_tick()
        overwatch_recorder_tick(gfx.delta_time())
        if !auto_rebuild_on_boot && !menu.quit_requested {
            wolf_guard_tick(frames_presented, gfx.delta_time())
        }
        // Startup scenes load here, one per frame, once the dock layout has
        // settled (imgui sizes docked windows over the first few frames) —
        // the user sees the full layout, then scenes appear, instead of a
        // blank window behind a blocking load.
        SCENE_LOAD_WARMUP_FRAMES :: 3
        if !engine.is_project_hub_startup() && !auto_rebuild_on_boot {
            if frames_presented >= SCENE_LOAD_WARMUP_FRAMES do load_next_pending_scene()
            relaunch_shm_tick_restore(frames_presented)
            if !proc_catalog_kicked && frames_presented >= SCENE_LOAD_WARMUP_FRAMES + 1 {
                proc_catalog_kicked = true
                engine.proc_catalog_refresh_async()
            }
        }

        // Events feed both the editor input snapshot and imgui (the SDL3
        // backend owns keyboard/mouse/text/clipboard/DisplaySize/DeltaTime).
        gfx.poll_events(viewport_platform_process_sdl_event)

        // Unity-style Auto Refresh: re-scan assets when the editor window
        // regains focus (git checkouts, external editors). Incremental
        // mtime-diff — an unchanged tree costs one stat pass.
        // Runs asynchronously off the main thread so that window focus
        // never stalls rendering or freezes the frame loop!
        if input.focus_gained() {
            if !engine.is_project_hub_startup() && !auto_rebuild_on_boot {
                asset_pipeline.asset_db_refresh_async()
            }
            if dock_icon_pending {
                dock_icon_pending = false
                set_dock_icon(engine.engine_file_path("EditorIcon.png", context.temp_allocator))
            }
        }
        if !engine.is_project_hub_startup() && !auto_rebuild_on_boot {
            if asset_pipeline.asset_db_refresh_tick() {
                project_dir_cache_invalidate()
                studio_windows_on_asset_db_refreshed()
            }
        }
        engine.overwatch_phase_end(.Asset_Refresh)

        // Skip GPU command buffer creation & offscreen rendering when minimized/hidden ONLY if no
        // popped-out secondary OS windows exist; otherwise keep the frame lifeline running for secondary windows!
        win_flags := sdl.GetWindowFlags(gfx.window())
        has_secondary_lifeline := editor_defaults.keep_secondary_alive_min && (viewport_any_secondary_window() || wnd.any_popped_or_outside())
        if (.MINIMIZED in win_flags || .HIDDEN in win_flags) && !sim_is_active() && !has_secondary_lifeline {
            mcp_bridge_tick()
            _ = sdl.WaitEventTimeout(nil, 50)
            free_all(context.temp_allocator)
            continue
        }

        if !gfx.frame_begin() do continue
        tex_flushed := engine.texture_flush_pending_upserts()
        mat_flushed := engine.material_flush_pending_commits()
        if tex_flushed > 0 || mat_flushed > 0 {
            scene_view_invalidate_rt()
            game_view_invalidate_rt()
        }
        progress_overlay_frame_scope(true)

        // Apply any pending selection operations from other windows or plugins
        hierarchy_apply_pending_select()

        // Publish the selection for package editor windows (the read side of
        // the UserContext inspector channel — engine/user_context.odin).
        // Once per frame rather than at every mutation site: selection moves
        // from clicks, picking, pending-select and undo restore alike.
        engine.inspector_set_active_selection(sel_scene_active())
        engine.inspector_set_inspected_selection(sel_scene_inspected_active())
        engine.inspector_set_selection_all(sel_scene_items())

        // Thumbnail generation before ANY view draws: scene previews spawn and
        // destroy live content within this call, so nothing leaks into the
        // frame's visible rendering (thumbnails.odin).
        thumbnails_tick()

        // Agent bridge: before views draw, so screenshot readbacks see the
        // PREVIOUS frame's submitted render targets (mcp_bridge.odin).
        mcp_bridge_tick()

        // Start ImGui frame
        im_sdlgpu.NewFrame()
        im_sdl.NewFrame()
        viewport_platform_sync_drag_mouse()
        im.NewFrame()
        im.GetStyle().FontScaleMain = wnd.get_main_scale()
        text_input_escape_frame() // Escape commits text fields (text_input.odin)

        skip_for_mixed_hz := false
        if engine.is_project_hub_startup() {
            skip_for_mixed_hz = viewport_begin_mixed_hz_frame()
            wnd.run_guarded_surface("builtin_project_hub_startup", nil, project_hub_draw_startup_screen, false)
            widgets.dialog_draw()
        } else {
            menu.process_shortcuts()
            draw_tool_bar()
            wnd.apply_pending_dock_ops()
            // Dockspace host under the toolbar; must precede the dockable views'
            // Begin() calls (dock.odin — builds the default layout on first run).
            draw_dockspace()

            _process_undo_shortcuts()
            _process_duplicate_shortcut()
            _process_hotswap_shortcut()
            // Ctrl+Shift+T: Reopen most recently closed editor tab (LIFO stack)
            if !im.GetIO().WantTextInput && im.GetIO().KeyCtrl && im.GetIO().KeyShift && im.IsKeyPressed(.T, false) {
                if reopened, ok := wnd.reopen_last_closed(); ok {
                    engine.overwatch_record_event(.Window_Tab, "Shortcut", fmt.tprintf("Reopened closed tab '%s' (Ctrl+Shift+T)", reopened))
                }
            }

            // A Play requested LAST frame starts here: the frame in between let
            // every editor preview restore the world it had posed, so the
            // snapshot captures authored values and tracks release together
            // (sim.request_start).
            sim_start_pending()

            // Advance the in-editor simulation before the views draw, so hierarchy,
            // inspector and scene all show the same frame. Placed AFTER the toolbar
            // so a Stop pressed this frame takes effect before the tick, never
            // ticking a scene that is already being torn down.
            // The game reads input only while the Game view has focus
            // (view_game.odin); editor views read it unblocked.
            // Application focus for the game is the Game view's focus during a
            // run (view_game.odin); the tick is the game scope, editor views
            // read outside it.
            game_view_frame_begin()
            // Gameplay gizmos measure against the game camera: the sim draws them
            // once, and the game view is the one they are for (docs/Gizmos.md).
            if v, ok := _game_gizmo_view(); ok do gizmos.set_view(v)
            input.set_app_focused(!sim_is_active() || game_view_focused)
            input.set_game_scope(true)
            _ = engine.job_drain_commits(2.0)
            engine.editor_frame_pump_run()
            engine.overwatch_phase_begin(.Sim_Tick, "sim_tick")
            sim_tick(gfx.delta_time())
            if sim_is_active() {
                engine.debug_print_hud_tick(gfx.delta_time())
            } else {
                // Live Edit-Mode GPU SDF particle preview so VFX rigs simulate in Scene View immediately.
                engine.gpu_vfx_tick(gfx.delta_time())
            }
            engine.overwatch_phase_end(.Sim_Tick)
            input.set_game_scope(false)

            // ImGui UI
            engine.overwatch_phase_begin(.Editor_UI, "editor_views")
            scene_2d_sync_viewport()
            project_selection_frame_sync()

            if menu.show_console {
                wnd.run_guarded_surface("builtin_console", icons.TITLE_CONSOLE, draw_console_view)
            }

            if menu.show_history {
                wnd.run_guarded_surface("builtin_history", icons.TITLE_HISTORY, draw_history_view)
            }

            // Package editor views (animation, playable graph, ...) — each owns
            // its own visibility flag (editor/preview).
            wnd.run_guarded_surface("builtin_preview_views", nil, preview.draw_views, false)
            engine.overwatch_phase_end(.Editor_UI)

            // The scrub preview poses the world ONLY for the scene/game render:
            // apply here, restore right after, so every other consumer of the
            // world this frame (saves, undo, inspector) sees authored values.
            preview.apply_all()
            skip_for_mixed_hz = viewport_begin_mixed_hz_frame()
            // Handles and gizmo hooks record once per frame, before any view
            // renders: every view draws the same shapes (gizmo_pass.odin).
            engine.overwatch_phase_begin(.Gizmo_Pass, "gizmo_pass")
            wnd.run_guarded_surface("builtin_gizmo_pass", nil, gizmo_pass, false)
            engine.overwatch_phase_end(.Gizmo_Pass)
            if menu.show_scene {
                engine.overwatch_phase_begin(.Scene_3D_View, "Scene3D")
                wnd.run_guarded_surface("builtin_scene_3d", icons.TITLE_SCENE, draw_scene_view)
                engine.overwatch_phase_end(.Scene_3D_View)
            }

            if menu.show_scene_2d {
                engine.overwatch_phase_begin(.Scene_2D_View, "Scene2D")
                wnd.run_guarded_surface("builtin_scene_2d", icons.TITLE_SCENE_2D, draw_scene_2d_view)
                engine.overwatch_phase_end(.Scene_2D_View)
            }

            if menu.show_game {
                engine.overwatch_phase_begin(.Game_View, "Game")
                wnd.run_guarded_surface("builtin_game", icons.TITLE_GAME, draw_game_view)
                engine.overwatch_phase_end(.Game_View)
            }
            preview.restore_all()

            engine.overwatch_phase_begin(.Plugin_Windows, "plugin_windows")
            if menu.show_input_debug {
                wnd.run_guarded_surface("builtin_input_debug", icons.TITLE_INPUT_DEBUG, draw_input_debug)
            }

            if menu.show_output {
                wnd.run_guarded_surface("builtin_output", icons.TITLE_OUTPUT, draw_output_view)
            }

            // Plugin-opened windows (editor/window, docs/Plugins.md).
            wnd.draw_all()
            wnd.run_guarded_surface("builtin_floating_tabs", nil, tab_menu_draw_floating_nodes, false)
            wnd.run_guarded_surface("builtin_studio_popups", nil, studio_windows_draw_popups, false)
            wnd.run_guarded_surface("builtin_unified_catalog", nil, file_explorer_editor.unified_catalog_draw_modal, false)
            wnd.run_guarded_surface("builtin_project_hub", nil, project_hub_draw_modal, false)

            draw_about_popup()
            // Confirmations and other modal questions (widgets/dialog.odin).
            widgets.dialog_draw()
            widgets.code_jump_popup_draw()
            wolf_guard_draw_recovery_banner()
            relaunch_draw_error_banner()
            draw_odin_toolchain_first_run_banner(is_in_hub = false)
            draw_status_bar()
            draw_pending_scene_overlay()
            draw_boot_project_rebuild_overlay(auto_rebuild_on_boot)
            engine.overwatch_phase_end(.Plugin_Windows)

            // Import settings undo steps: a finished change to a settings document
            // becomes one step (inspector/import_settings_docs.odin).
            inspector.import_settings_track(_frame_may_finish_edit())

            // Selection undo steps (Unity model): diff selection against the
            // frame's baseline after all views handled input.
            selection_undo_track()
        }

        // Render. Scene/game views already encoded their offscreen passes
        // into this frame's command buffer during the UI calls above; imgui's
        // copy passes (PrepareDrawData) must come BEFORE the swapchain render
        // pass, and its draw happens inside it (pass_end callback).
        engine.overwatch_phase_begin(.Swapchain_Present, "swapchain_present")
        t_pres_0 := sdl.GetTicksNS()
        im.Render()
        swap_bg := thm.palette().bg_canvas
        swapped := !skip_for_mixed_hz && gfx.pass_begin_swapchain([4]f32{swap_bg.x, swap_bg.y, swap_bg.z, 1}, depth = false)
        if swapped {
            viewport_note_main_presented()
            dd := im.GetDrawData()
            im_sdlgpu.PrepareDrawData(dd, gfx.command_buffer())
            gfx.pass_end(proc(cmd: ^sdl.GPUCommandBuffer, rp: ^sdl.GPURenderPass) {
                im_sdlgpu.RenderDrawData(im.GetDrawData(), cmd, rp)
            })
        }
        t_pres_acq := sdl.GetTicksNS()
        // Services pending "editor" screenshot (returns capture_failed cleanly if !swapped).
        mcp_bridge_capture_frame()
        gfx.frame_end()
        t_pres_sub := sdl.GetTicksNS()
        imgui_present_platform_windows()
        t_pres_plat := sdl.GetTicksNS()
        editor_defaults_sync_live_frame_pacing()
        cur_flags := sdl.GetWindowFlags(gfx.window())
        any_focused := viewport_any_editor_window_has_focus()
        hot_st_pace, _, _, _, _ := engine.hot_cartridge_status()
        any_3d_vis := editor_any_3d_viewport_visible()
        any_3d_foc := editor_any_3d_viewport_focused()
        vp_mode := editor_visuals.Viewport_Unfocused_Mode(editor_defaults.viewport_unfocused_mode)
        allow_3d_continuous := any_3d_vis && (any_3d_foc || vp_mode == .Always_Live)
        editor_interactive := (sim_is_active() && (any_3d_foc || (any_3d_vis && vp_mode == .Always_Live))) ||
            viewport_is_mouse_dragging() ||
            handles.dragging() ||
            scene_flythrough_active ||
            _frame_tween_active ||
            _band_active ||
            (im.IsAnyItemActive() && (im.IsMouseDown(.Left) || im.IsMouseDown(.Right) || im.IsMouseDown(.Middle))) ||
            (allow_3d_continuous && (preview.is_frame_active() ||
                engine.gpu_vfx_has_active_work() ||
                engine.reflection_probes_has_pending_work() ||
                engine.world_sdf_has_pending_work())) ||
            hot_st_pace == .Compiling ||
            relaunch_pending() ||
            thumbnails_has_pending_work() ||
            mcp_bridge_has_pending_work() ||
            !boot_logged ||
            len(_pending_scene_loads) > 0

        idle_slept := false
        if (.MINIMIZED in cur_flags || .HIDDEN in cur_flags) && !has_secondary_lifeline && !viewport_is_mouse_dragging() {
            if (!swapped || viewport_any_secondary_window()) && !gfx.swapchain_waited_this_frame {
                _ = sdl.WaitEventTimeout(nil, i32(editor_defaults_background_delay_ms()))
                idle_slept = true
            }
        } else if !any_focused && !viewport_is_mouse_dragging() && !sim_is_active() {
            if (!swapped || viewport_any_secondary_window()) && !gfx.swapchain_waited_this_frame {
                _ = sdl.WaitEventTimeout(nil, i32(editor_defaults_background_delay_ms()))
                idle_slept = true
            }
        } else if !editor_interactive && viewport_idle_ms(t_pres_plat) >= 250.0 {
            // Idle Edit Mode: sleep cleanly on OS event queue (0% busy-spin CPU, < 0.5 ms input wakeup).
            _ = sdl.WaitEventTimeout(nil, 33)
            idle_slept = true
        } else if !gfx.swapchain_waited_this_frame {
            target_ns: u64 = 0
            if editor_defaults.present_mode == 0 {
                if !swapped || viewport_any_secondary_window() {
                    hz := f64(viewport_target_refresh_hz())
                    target_ns = u64(1_000_000_000.0 / max(hz, 30.0))
                }
            } else {
                cap_hz := editor_defaults_foreground_cap_hz()
                if cap_hz > 0.0 {
                    target_ns = u64(1_000_000_000.0 / cap_hz)
                }
            }
            if target_ns > 0 {
                elapsed_ns := sdl.GetTicksNS() - frame_start_ns
                if elapsed_ns < target_ns {
                    rem_ns := target_ns - elapsed_ns
                    if sim_is_active() {
                        rem_ms := rem_ns / 1_000_000
                        if rem_ms > 2 {
                            sdl.Delay(u32(rem_ms - 1))
                        }
                        rem2_ns := target_ns - (sdl.GetTicksNS() - frame_start_ns)
                        if rem2_ns > 0 && rem2_ns <= 2_500_000 {
                            sdl.DelayPrecise(rem2_ns)
                        }
                    } else {
                        rem_ms := rem_ns / 1_000_000
                        if rem_ms >= 1 {
                            sdl.Delay(u32(rem_ms))
                        }
                    }
                }
            }
        }
        t_pres_end := sdl.GetTicksNS()
        if !idle_slept && t_pres_end > t_pres_0 + 16_700_000 {
            acq_ms   := f32(f64(t_pres_acq  - t_pres_0)    / 1_000_000.0)
            sub_ms   := f32(f64(t_pres_sub  - t_pres_acq)  / 1_000_000.0)
            plat_ms  := f32(f64(t_pres_plat - t_pres_sub)  / 1_000_000.0)
            pace_ms  := f32(f64(t_pres_end  - t_pres_plat) / 1_000_000.0)
            total_ms := f32(f64(t_pres_end  - t_pres_0)    / 1_000_000.0)
            engine.overwatch_record_event(.Frame_Spike, "PresentSplit",
                fmt.tprintf("AcqDraw:%.1fms Submit:%.1fms PlatWin:%.1fms Pace:%.1fms", acq_ms, sub_ms, plat_ms, pace_ms),
                total_ms)
        }
        engine.overwatch_phase_end(.Swapchain_Present)

        @(static) _settings_autosave_sec: f32 = 0
        @(static) _last_autosave_hash: u64 = 0
        if input.focused() && !engine.is_project_hub_startup() && !auto_rebuild_on_boot && !im.IsAnyItemActive() && !im.IsMouseDown(.Left) && !im.IsMouseDown(.Right) {
            _settings_autosave_sec += gfx.delta_time()
            if _settings_autosave_sec >= 4.0 {
                _settings_autosave_sec = 0.0
                cur_hash := _compute_editor_settings_autosave_hash()
                if cur_hash != _last_autosave_hash {
                    _last_autosave_hash = cur_hash
                    engine.overwatch_phase_begin(.Editor_UI, "autosave_editor_settings")
                    save_editor_settings()
                    engine.overwatch_phase_end(.Editor_UI)
                }
            }
        }

        engine.overwatch_frame_end(gfx.delta_time(), sim_is_active())
        progress_overlay_frame_scope(false)
        if !boot_logged {
            boot_logged = true
            t_first := time.tick_now()
            ms :: #force_inline proc(a, b: time.Tick) -> f64 {
                return time.duration_milliseconds(time.tick_diff(a, b))
            }
            msg := fmt.tprintf(
                "[Boot] ready in %.1f ms (roots=%.1f gfx=%.1f imgui+fonts=%.1f EditorInit=%.1f post=%.1f frame0=%.1f)",
                ms(boot_t0, t_first),
                ms(boot_t0, t_roots),
                ms(t_roots, t_gfx),
                ms(t_gfx, t_imgui),
                ms(t_imgui, t_ed_init),
                ms(t_ed_init, t_post),
                ms(t_post, t_first),
            )
            log.info(msg)
            fmt.println(msg)
        }
        frames_presented += 1

        free_all(context.temp_allocator)
    }

    if !engine.is_project_hub_startup() && !auto_rebuild_on_boot {
        save_editor_settings()
        settings_save_all()
    }
}

// Popped-out panels (imgui multi-viewport): create, move, resize, destroy
// their OS windows, then draw each into its own swapchain. Every path that
// ends an imgui frame calls this — the main loop and the progress overlay's
// pumped frames — or the extra windows would freeze while that path runs.
// After gfx.frame_end: the main command buffer (scene/game render targets
// the panels show) is submitted first, on the same GPU queue.
imgui_present_platform_windows :: proc() {
    if .ViewportsEnable not_in im.GetIO().ConfigFlags do return
    viewport_platform_frame_tick()
    im.UpdatePlatformWindows()
    im.RenderPlatformWindowsDefault()
}

@(phase={key=engine.Phase.EditorInit, order=0, mode=Editor})
editor_init :: proc() {
    registration.register_packages()
    // Type keys before the phases, the same order as the app and the tests:
    // SerializationInit subscribers look them up.
    registration.register_type_guids()
    inspector.init()
    phase_editor_run(.SerializationInit)
    phase_editor_run(.ImportersInit)
    clip.init()
    _init_context_menu_registry()
    _register_asset_previews()
    init_project_view()
    progress.report("Scanning assets")
    if !engine.is_project_hub_startup() {
        engine.asset_catalog_auto = true         // editor maintains library/catalog.json
        engine.asset_catalog_defer_writes = true // coalesce scan + import pass writes into one
        asset_pipeline.asset_pipeline_init()
        if engine.asset_db_init_cached("assets") {
            // Warm cache hit (`library/asset_db.bin`): kick async multi-core delta check
            // in the background so startup never blocks on synchronous disk/meta scanning.
            asset_pipeline.asset_db_refresh_async()
        } else {
            asset_pipeline.asset_pipeline_import_all()
            engine.asset_catalog_flush_deferred()
            _ = engine.asset_db_save_binary_cache()
        }
    }
    progress.report("Initializing caches")
    engine.texture_cache_init()
    engine.mesh_cache_init()
    engine.material_cache_init()
    engine.shader_cache_init()
    if !engine.is_project_hub_startup() {
        engine.proc_catalog_init_deferred()
    }

    init_scene_view()
    init_scene_2d_view()
    init_game_view()
    setup_menu_items()

    return

    setup_menu_items :: proc() {
        _register_menu_items()
        _register_view_chrome()
        _load_user_settings() // @(user_settings) vars -> UserSettings/*.json
        register_create_asset_menus()
        register_component_menus()

        top_order := make(map[string]int)
        defer delete(top_order)

        top_order["File"] = 0
        top_order["Edit"] = 4
        top_order["Assets"] = 8
        // Create submenu pinned to the top of the Assets menu (Unity).
        top_order["Assets/Create"] = -100
        top_order["GameObject"] = 10 // creation band also mirrors into the hierarchy popup
        top_order["Component"] = 15
        top_order["Tools"] = 20 // plugin/tooling menu items (e.g. packages)
        // Window menu sits before Help (Unity). Submenus first: General,
        // then domain groups (Animation), separator at -7, Theme, Reset
        // Layout (item order 20).
        top_order["Window"] = 25
        top_order["Window/General"] = -20
        top_order["Window/Animation"] = -15
        top_order["Window/Theme"] = 10
        top_order["Help"] = 30
        menu.sort_top_menu(top_order)
    }
}

// The scenes to reopen, resolved once at startup. The main loop loads ONE
// per frame after the first full frame presented — views and dock layout
// are ready, each scene appears on the next frame, and the UI never blanks
// behind a blocking load.
_pending_scene_loads: [dynamic]string

queue_scenes_from_settings :: proc() {
    seen_guids := make(map[uuid.Identifier]bool, context.temp_allocator)
    seen_paths := make(map[string]bool, context.temp_allocator)

    for guid_str in editor_settings.open_scene_guids {
        guid, err := uuid.read(guid_str)
        if err != nil || guid == {} do continue
        if seen_guids[guid] do continue
        path, ok := engine.asset_db_get_path(guid)
        if !ok || len(path) == 0 do continue
        norm_p, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
        if seen_paths[norm_p] do continue
        seen_guids[guid] = true
        seen_paths[norm_p] = true
        append(&_pending_scene_loads, strings.clone(norm_p))
    }
    for path in editor_settings.open_scene_paths {
        if len(path) == 0 do continue
        clean_p, _ := filepath.clean(path, context.temp_allocator)
        norm_p, _ := strings.replace_all(clean_p, "\\", "/", context.temp_allocator)
        if guid, gok := engine.asset_db_get_guid(norm_p); gok && guid != {} {
            if seen_guids[guid] do continue
            if db_path, pok := engine.asset_db_get_path(guid); pok && len(db_path) > 0 {
                norm_p, _ = strings.replace_all(db_path, "\\", "/", context.temp_allocator)
            }
            seen_guids[guid] = true
        }
        if seen_paths[norm_p] do continue
        if os.exists(norm_p) {
            seen_paths[norm_p] = true
            append(&_pending_scene_loads, strings.clone(norm_p))
        } else {
            alt, _ := filepath.join({"packages", norm_p}, context.temp_allocator)
            norm_alt, _ := strings.replace_all(alt, "\\", "/", context.temp_allocator)
            if !seen_paths[norm_alt] && os.exists(norm_alt) {
                seen_paths[norm_alt] = true
                append(&_pending_scene_loads, strings.clone(norm_alt))
            }
        }
    }
    if len(_pending_scene_loads) == 0 {
        fallback := engine.project_read_main_scene("", context.temp_allocator)
        if fallback == "" && os.exists("assets/scenes/main.scene") {
            fallback = "assets/scenes/main.scene"
        }
        if fallback != "" && os.exists(fallback) {
            append(&_pending_scene_loads, strings.clone(fallback))
        }
    }
}

// One pending scene per call (the per-frame step). The frame presented just
// before this call drew the loading overlay, so THAT is what the user sees
// while the load blocks.
load_next_pending_scene :: proc() {
    if len(_pending_scene_loads) == 0 do return
    path := _pending_scene_loads[0]
    ordered_remove(&_pending_scene_loads, 0)
    defer delete(path)

    // Guard against loading a duplicate copy of an already-loaded scene.
    if sm := engine.ctx_scene_manager(); sm != nil {
        if guid, gok := engine.asset_db_get_guid(path); gok && guid != {} {
            if engine.sm_scene_find_by_guid(engine.Asset_GUID(guid)) != nil {
                return
            }
        }
        for i in 0 ..< sm.count {
            sc := sm.loaded[i]
            if sc != nil && sc.path == path {
                return
            }
        }
    }

    // No pumped frames here — an overlay-only frame would blank the views.
    progress_overlay_frame_scope(true)
    defer progress_overlay_frame_scope(false)
    sc := engine.scene_load_additive_path(path)
    if sc != nil && engine.sm_scene_get_active() == nil {
        engine.sm_scene_set_active(sc)
    }
    scene_view_invalidate_rt()
    game_view_invalidate_rt()
}

// Drawn as part of the NORMAL frame while scene loads are pending — the
// views stay visible behind it.
draw_pending_scene_overlay :: proc() {
    if len(_pending_scene_loads) == 0 do return
    vp := im.GetMainViewport()
    im.SetNextWindowPos(
        im.Vec2{vp.Pos.x + vp.Size.x * 0.5, vp.Pos.y + vp.Size.y * 0.5},
        .Always, im.Vec2{0.5, 0.5},
    )
    scale := wnd.get_main_scale()
    im.SetNextWindowSize(im.Vec2{440 * scale, 0}, .Always)
    if im.Begin("##scene_loading", nil,
        {.NoTitleBar, .NoResize, .NoMove, .NoCollapse, .NoSavedSettings, .NoDocking}) {
        im.TextUnformatted("Loading scene")
        im.ProgressBar(-1 * f32(im.GetTime()), im.Vec2{-1, 0}, "")
        im.TextDisabled("%s", fmt.ctprintf("%s", _pending_scene_loads[0]))
    }
    im.End()
}

// Shown while linking a project's Odin scripts into the editor on first launch so
// the silent background rebuild never looks like a freeze or Wolf Guard crash.
draw_boot_project_rebuild_overlay :: proc(active: bool) {
    if !active || !relaunch_pending() do return
    vp := im.GetMainViewport()
    im.SetNextWindowPos(
        im.Vec2{vp.Pos.x + vp.Size.x * 0.5, vp.Pos.y + vp.Size.y * 0.5},
        .Always, im.Vec2{0.5, 0.5},
    )
    scale := wnd.get_main_scale()
    im.SetNextWindowSize(im.Vec2{460 * scale, 0}, .Always)
    if im.Begin("##boot_project_rebuild", nil,
        {.NoTitleBar, .NoResize, .NoMove, .NoCollapse, .NoSavedSettings, .NoDocking}) {
        im.TextUnformatted(fmt.ctprintf("Compiling project scripts for '%s'...", engine.active_project_name()))
        im.ProgressBar(-1 * f32(im.GetTime()), im.Vec2{-1, 0}, "")
        im.TextDisabled("Linking project Odin components into the editor binary. Haati will reopen automatically.")
    }
    im.End()
}

@(phase={key=engine.Phase.EditorShutdown, order=0, mode=Editor})
editor_shutdown :: proc() {
    join_play_thread()
    asset_pipeline.asset_db_refresh_shutdown()
    if !engine.is_project_hub_startup() && engine.asset_db.root_path == "assets" && engine.asset_db.pipeline == .Import {
        _ = engine.asset_db_save_binary_cache()
        engine._artifact_index_save()
    }
    engine.proc_catalog_shutdown()
    odin_toolchain_ui_shutdown()
    shutdown_game_view()
    shutdown_scene_2d_view()
    shutdown_scene_view()
    engine.texture_cache_shutdown()
    engine.mesh_cache_shutdown()
    engine.material_cache_shutdown()
    engine.shader_cache_shutdown()
    engine.asset_db_shutdown()
    engine.sm_shutdown()
    engine.scene_lib_shutdown()
    studio_windows_shutdown()
    project_hub_shutdown()
    relaunch_shutdown()
    for p in _pending_scene_loads do delete(p)
    delete(_pending_scene_loads)
    _pending_scene_loads = nil
    _shutdown_context_menu_registry()
    inspector.shutdown_registries()
    shutdown_hierarchy_views()
    shutdown_project_view()
    _save_user_settings()
    menu.shutdown_menu()
    view_chrome_shutdown()
    rotation_euler_cache_shutdown()
    log.info("Editor Shutdown")
    log.shutdown()
}

// Saves the active scene to its file (the hierarchy header menu's Save).
@(menu_item={path="File/Save Scene", order=1, shortcut=""})
scene_save_menu :: proc() {
	scene := engine.sm_scene_get_active()
	if scene == nil || len(scene.path) == 0 do return
	engine.scene_save(scene, scene.path)
}

@(menu_item={path="Assets/Create/Scene", order=0, shortcut=""})
scene_create_menu :: proc() {
	scene := engine.scene_new()
	save_path, _ := filepath.join({projectViewData.currentPath, "Scene.scene"}, context.temp_allocator)
	engine.scene_save(scene, save_path)
}

// Creates a prefab variant of the currently-selected scene asset, written
// alongside it as "<name>_Variant.scene". Registered into the same menu system
// as "Create/Scene", so it appears in the project panel's right-click menu and
// the top Assets menu. Acts on projectViewData.selectedFile (the asset the user
// last clicked); no-op with a console note if no .scene is selected.
@(menu_item={path="Assets/Create/Scene Variant", order=-10, shortcut=""})
scene_create_variant_menu :: proc() {
	if !strings.has_suffix(projectViewData.selectedFile, ".scene") {
		fmt.println("[Editor] Create Scene Variant: select a .scene asset first")
		return
	}
	// selectedFile holds the FULL path (search results span folders).
	create_scene_variant(projectViewData.selectedFile)
}

@(menu_separator={path="Assets/Create", order=-9})
scene_create_variant_separator :: proc() {}

// True on a frame where an edit may have just finished: a widget was let go, a
// mouse button went up, or a key was pressed. Only then can a document differ
// from its last recorded state, so the import settings check runs on those
// frames alone and idle frames cost nothing (comparing a model with 40 clips
// takes about a quarter of a millisecond).
@(private = "file")
_frame_may_finish_edit :: proc() -> bool {
	@(static) was_active: bool
	active := im.IsAnyItemActive()
	defer was_active = active
	if active do return false
	if was_active do return true
	for released in im.GetIO().MouseReleased do if released do return true
	for k in int(im.Key.NamedKey_BEGIN) ..< int(im.Key.NamedKey_END) {
		if im.IsKeyPressed(im.Key(k), false) do return true
	}
	return false
}

// Ctrl+Z / Ctrl+Shift+Z live on the Edit/Undo and Edit/Redo menu items
// (hierarchy_menu.odin) — only the Ctrl+Y redo alias is handled here.
_process_undo_shortcuts :: proc() {
	redo_chord_y := im.KeyChord(im.Key.ImGuiMod_Ctrl) | im.KeyChord(im.Key.Y)
	if im.Shortcut(redo_chord_y, {.RouteGlobal}) {
		if _edit_can_redo() {
			edit_redo_menu()
		}
	}
}

// Fallback global Ctrl+D dispatcher when focused child panels consume im.Shortcut.
_process_duplicate_shortcut :: proc() {
	io := im.GetIO()
	if io.WantTextInput || im.GetFrameCount() == _duplicate_handled_frame do return
	if im.GetTopMostPopupModal() != nil do return
	ctrl_or_cmd := io.KeyCtrl || io.KeySuper
	if ctrl_or_cmd && !io.KeyAlt && !io.KeyShift && im.IsKeyPressed(.D, false) {
		if _edit_can_duplicate() {
			hierarchy_duplicate_menu()
		}
	}
}

@(private = "file")
_fnv1a_mix_str :: #force_inline proc(h: u64, s: string) -> u64 {
	acc := h
	for i := 0; i < len(s); i += 1 {
		acc = (acc ~ u64(s[i])) * 1099511628211
	}
	return (acc ~ 0xFF) * 1099511628211
}

@(private = "file")
_fnv1a_mix_i32 :: #force_inline proc(h: u64, v: i32) -> u64 {
	u := u32(v)
	acc := h
	acc = (acc ~ u64(u & 0xFF)) * 1099511628211
	acc = (acc ~ u64((u >> 8) & 0xFF)) * 1099511628211
	acc = (acc ~ u64((u >> 16) & 0xFF)) * 1099511628211
	acc = (acc ~ u64((u >> 24) & 0xFF)) * 1099511628211
	return acc
}

// Computes a fast 64-bit FNV-1a fingerprint of persisted editor session state so
// the 4s autosave check performs zero JSON marshaling or disk writes when idle.
@(private = "file")
_compute_editor_settings_autosave_hash :: proc() -> u64 {
	h: u64 = 14695981039346656037
	ws := gfx.window_size()
	h = _fnv1a_mix_i32(h, ws.x)
	h = _fnv1a_mix_i32(h, ws.y)
	if !gfx.is_wayland_video_driver() {
		wp := gfx.window_position()
		h = _fnv1a_mix_i32(h, wp.x)
		h = _fnv1a_mix_i32(h, wp.y)
	}
	if sc := engine.sm_scene_get_active(); sc != nil {
		h = _fnv1a_mix_str(h, sc.path)
	}
	h = _fnv1a_mix_str(h, editor_settings.project_settings_tab)
	for r in wnd.registered(context.temp_allocator) {
		if wnd.is_open(r.id) {
			h = _fnv1a_mix_str(h, r.id)
		}
	}
	return h == 0 ? 1 : h
}
