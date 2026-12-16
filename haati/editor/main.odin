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
import hierarchy "haati:editor/hierarchy"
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
import vs "haati:editor/visual_script"
import cs "haati:editor/code_studio"
import nc "haati:editor/node_canvas"
import mat_studio "haati:editor/material_studio"
import hooks "haati:editor/plugin_hooks"
import file_explorer "haati:editor/file_explorer"
import "../engine/registration"
import "core:os"
import "../engine"
import "haati:engine_editor/asset_pipeline"
import "haati:editor/progress"
import crash_journal "../engine/crash_journal"
import "core:path/filepath"
import "../engine/log"
import "core:encoding/uuid"
import "core:strconv"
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

@(private = "file")
_run_headless_import_cli :: proc() -> bool {
    want_import := false
    passed_project := false
    for arg in os.args[1:] {
        if arg == "--import-only" do want_import = true
        if arg == "--project" || strings.has_prefix(arg, "--project=") do passed_project = true
    }
    if !want_import do return false
    _, hub_mode := engine.editor_boot_resolve_roots(os.args[1:])
    defer engine.project_roots_shutdown()
    defer engine.job_system_shutdown()
    if passed_project && (hub_mode || !engine.has_active_project()) {
        fmt.eprintln("[Pipeline] --import-only: --project path failed validation; refusing to import fallback engine assets")
        os.exit(1)
    }
    registration.register_packages()
    registration.register_type_guids()
    phase_editor_run(.SerializationInit)
    phase_editor_run(.ImportersInit)
    engine.asset_catalog_auto = true
    engine.asset_catalog_defer_writes = true
    asset_pipeline.asset_pipeline_init()
    engine.asset_db_init("assets")
    all_ok := asset_pipeline.asset_pipeline_import_all()
    _ = engine.asset_db_save_binary_cache()
    engine.asset_catalog_flush_deferred()
    if !all_ok {
        fmt.eprintln("[Pipeline] --import-only: one or more assets failed to import")
        os.exit(1)
    }
    return true
}

main :: proc() {
    if wolf_guard_check_guardian_cli() do return
    if _run_headless_import_cli() do return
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
    // startup mode when no last_project_path exists, --project-hub is passed, or
    // Shift is held on launch without an explicit --project= arg).
    boot_args := os.args[1:]
    if !relaunch_has_explicit_project_arg(boot_args) && engine.os_shift_key_held() {
        shift_args := make([dynamic]string, 0, len(boot_args) + 1, context.temp_allocator)
        append(&shift_args, ..boot_args)
        append(&shift_args, "--project-hub")
        boot_args = shift_args[:]
    }
    _, hub_mode := engine.editor_boot_resolve_roots(boot_args)
    defer engine.project_roots_shutdown()
    engine.async_io_init()
    defer engine.async_io_shutdown()
    t_roots := time.tick_now()

    hub_crash_log_dir :: proc(alloc := context.temp_allocator) -> string {
        if tmp, terr := os.temp_dir(alloc); terr == nil && tmp != "" {
            return strings.concatenate({strings.trim_right(tmp, "/\\"), "/haati_hub_logs"}, alloc)
        }
        return ""
    }

    // Before anything that can fault: from here on a crash lands in
    // logs/crash_<pid>.log with a stack (docs/CrashJournal.md).
    // In Project Hub startup mode (CWD = Haati_Engine/haati), route crash logs
    // into OS temp storage so the engine repo stays completely clean.
    crash_log_dir := hub_crash_log_dir(context.temp_allocator) if (hub_mode || engine.is_project_hub_startup()) else ""
    crash_journal.init(VERSION, crash_log_dir)
    crash_journal.set_privacy_roots(engine.engine_root(context.temp_allocator), engine.active_project_root(context.temp_allocator))
    // Must be set HERE, not inside init: assertion_failure_proc lives on the
    // context, so it only persists in the scope that assigns it.
    context.assertion_failure_proc = crash_journal.assertion_failure
    for arg in os.args[1:] {
        if arg == "--crash-test" {
            fmt.eprintfln("crash journal self-test: writing %s and faulting", crash_journal.path())
            crash_journal.test_crash()
        }
    }

    // Seamless Doppelganger boot (Two-Phase Pre-Warm-Then-Snap):
    //   Pre-Warm: init SDL3 + Vulkan + Fonts + ImGui + AssetDB hidden while old editor stays live,
    //             then write `doppelganger_warm_file` and wait at 0% CPU for `doppelganger_snap_file`.
    //   Stage 1:  apply fresh settings + OS RAM SHM snapshot (0 disk double-load), run 2 unthrottled
    //             hidden frames to settle ImGui dock layout & 3D RTs, then reveal all windows at once.
    //   Stage 2:  present the first visible swapchain frame (`swapped == true`) and write `"ready"`!
    dop_ready_env, dop_has_env := os.lookup_env("MH_DOPPELGANGER_READY_FILE", context.temp_allocator)
    doppelganger_ready_file := strings.clone(strings.trim_space(dop_ready_env)) if dop_has_env && strings.trim_space(dop_ready_env) != "" else ""
    defer delete(doppelganger_ready_file)
    dop_warm_env, dop_has_warm := os.lookup_env("MH_DOPPELGANGER_WARM_FILE", context.temp_allocator)
    doppelganger_warm_file := strings.clone(strings.trim_space(dop_warm_env)) if dop_has_warm && strings.trim_space(dop_warm_env) != "" else ""
    defer delete(doppelganger_warm_file)
    dop_snap_env, dop_has_snap := os.lookup_env("MH_DOPPELGANGER_SNAP_FILE", context.temp_allocator)
    doppelganger_snap_file := strings.clone(strings.trim_space(dop_snap_env)) if dop_has_snap && strings.trim_space(dop_snap_env) != "" else ""
    defer delete(doppelganger_snap_file)
    doppelganger_parent_pid := u32(0)
    if ppid_env, has_ppid := os.lookup_env("MH_DOPPELGANGER_PARENT_PID", context.temp_allocator); has_ppid {
        if parsed_ppid, pok := strconv.parse_u64(strings.trim_space(ppid_env)); pok && parsed_ppid > 0 {
            doppelganger_parent_pid = u32(parsed_ppid)
        }
    }
    doppelganger_stage := 1 if doppelganger_ready_file != "" else 0 // 0=off, 1=hidden warmup, 2=shown waiting 1st swapchain present
    doppelganger_snap_t0: time.Tick
    defer if doppelganger_stage != 0 && doppelganger_ready_file != "" {
        // Abnormal early exit before handoff completed -> wake old editor immediately.
        _ = os.write_entire_file(doppelganger_ready_file, "failed")
    }

    win_w, win_h, win_x, win_y := load_editor_settings()
    has_saved_settings := win_w > 0 && win_h > 0
    startup_title := engine.is_project_hub_startup() \
        ? "Haati Editor — Project Hub" \
        : fmt.tprintf("%s — %s", WINDOW_TITLE, engine.active_project_name())
    // Window starts hidden so saved geometry applies before first present.
    if !gfx.init(strings.clone_to_cstring(startup_title, context.temp_allocator), has_saved_settings ? win_w : 1020, has_saved_settings ? win_h : 660, show = false) {
        fmt.eprintln("gfx init failed — check GPU drivers and SDL3 runtime")
        return
    }
    t_gfx := time.tick_now()
    defer gfx.shutdown()
    defer engine.reflection_probes_reset()
    defer engine.world_sdf_reset()
    defer editor_settings_shutdown()

    // Hold Shift on launch (when not given an explicit --project=) to enter Project Hub
    // (fallback for OSes where Shift state is only available after SDL init).
    if !hub_mode && !engine.is_project_hub_startup() && !relaunch_has_explicit_project_arg(os.args[1:]) {
        mods := sdl.GetModState()
        if (.LSHIFT in mods || .RSHIFT in mods) {
            engine.enter_project_hub_startup_mode()
            crash_journal.set_log_dir(hub_crash_log_dir(context.temp_allocator))
            editor_settings_shutdown()
            has_saved_settings = false
            sdl.SetWindowTitle(gfx.window(), "Haati Editor — Project Hub")
        }
    }

    _apply_window_geometry_from_settings :: proc(has_saved: bool, w, h, x, y: i32) {
        if engine.is_project_hub_startup() {
            dx, dy, dw, dh := gfx.display_usable_bounds()
            hw := clamp(i32(1140), 720, max(dw - 80, 720))
            hh := clamp(i32(720), 480, max(dh - 80, 480))
            gfx.set_window_geometry(dx + (dw - hw) / 2, dy + (dh - hh) / 2, hw, hh)
        } else if has_saved && x != NO_SAVED_WINDOW_POS && y != NO_SAVED_WINDOW_POS && window_rect_visible_on_any_display(x, y, w, h) {
            gfx.set_window_geometry(x, y, w, h)
            if editor_settings.maximized do gfx.maximize_window()
        } else if has_saved {
            dx, dy, dw, dh := gfx.display_usable_bounds()
            cw := clamp(w, 320, max(dw, 320))
            ch := clamp(h, 240, max(dh, 240))
            gfx.set_window_geometry(dx + (dw - cw) / 2, dy + (dh - ch) / 2, cw, ch)
            if editor_settings.maximized do gfx.maximize_window()
        } else {
            apply_default_window_size()
            if editor_settings.maximized do gfx.maximize_window()
        }
    }
    _apply_window_geometry_from_settings(has_saved_settings, win_w, win_h, win_x, win_y)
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
    if !engine.is_project_hub_startup() {
        migrate_imgui_ini()
    }
    defer im.DestroyContext(ctx)

    // Enable docking (drag window title bars to dock/undock) and
    // multi-viewports: a panel dragged outside the main window (or popped
    // out with its title-bar button, window/viewports.odin) becomes its own
    // OS window. The SDL3 + SDL_GPU backends implement the platform side.
    io := im.GetIO()
    if engine.is_project_hub_startup() {
        // Never write a stray imgui.ini into Haati_Engine/haati during Project Hub startup.
        io.IniFilename = nil
    }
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
    defer viewport_platform_set_suppress_secondary_show(false)

    apply_editor_theme()
    // Apply window/taskbar icon before showing the window so the Haati logo is present from frame 0!
    set_dock_icon(engine.engine_file_path("EditorIcon.png", context.temp_allocator))
    // During hidden Doppelganger warmup, skip progress_overlay (avoids invisible GPU frames,
    // splash PNG decode, and premature imgui.ini loading before the live snap arrives) and
    // hold secondary OS pop-out windows hidden while keeping ImGui::UpdatePlatformWindows active!
    defer widgets.splash_logo_shutdown()
    if doppelganger_stage == 0 {
        progress_overlay_install()
        gfx.show_window()
    } else {
        viewport_platform_set_suppress_secondary_show(true)
    }
    t_imgui := time.tick_now()

    // Init user context and world (LIFO defer order: `uc` MUST outlive `w`, `undo_stack`, and `selection_undo`)
    uc := new(engine.UserContext)
    context.user_ptr = uc
    defer {
        context.user_ptr = nil
        free(uc)
    }
    uc.is_editor = true // engine.application_is_editor; never changes at runtime
    defer log.shutdown()
    engine.job_system_init()
    engine.async_io_init()
    defer engine.gas_shutdown()
    defer engine.editor_frame_pump_shutdown()
    defer engine.hot_cartridge_shutdown()

    phases_inited := false
    defer if phases_inited do phase_editor_run(.Shutdown)

    w := new(engine.World)
    engine.w_init(w)
    engine.ctx_get().world = w
    defer { engine.world_destroy_all(w); engine.ctx_get().world = nil; free(w) }

    undo_stack := new(undo.Undo_Stack)
    undo.init(undo_stack)
    undo.install(undo_stack)
    defer { undo.install(nil); undo.destroy(undo_stack); free(undo_stack) }
    // Selection restore/record goes through hooks (undo can't import editor).
    selection_undo_install()
    defer selection_undo_shutdown()

    engine.odin_toolchain_load_from_launcher()
    progress.begin("Starting Haati")
    phase_editor_run(.EditorInit)
    phase_editor_run(.Init)
    phases_inited = true
    progress.end()
    t_ed_init := time.tick_now()
    defer phase_editor_run(.EditorShutdown)
    // Registered AFTER EditorShutdown/world/Shutdown defers so LIFO joins ALL worker threads
    // and drains commits FIRST while audio/mixers, asset_db, caches, and logger are still alive.
    defer {
        engine.os_folder_pick_begin_shutdown()
        _ = engine.job_flush_commits()
        engine.job_system_shutdown()
        engine.async_io_shutdown()
    }
    menu.on_file_save = _editor_file_save_active
    defer menu.on_file_save = nil
    wnd.on_surface_fault_cleanup_hook = gfx.pass_abort_if_active
    defer wnd.on_surface_fault_cleanup_hook = nil
    _quit_confirmed = false

    auto_rebuild_on_boot := !engine.is_project_hub_startup() &&
        engine.has_active_project() &&
        !relaunch_is_project_rebuilt_env() &&
        relaunch_needs_project_rebuild(engine.active_project_root())

    _bootstrap_workspace_panels_and_scenes :: proc(skip_scene_guid: engine.Asset_GUID = {}, skip_scene_path: string = "") {
        queue_scenes_from_settings(skip_scene_guid, skip_scene_path)
        // Reopen ONLY what was open last session — never force-reopen intentionally closed windows from stale imgui.ini entries!
        if editor_settings.has_open_windows {
            if len(editor_settings.open_window_ids) > 0 {
                wnd.open_saved(editor_settings.open_window_ids[:])
            }
        } else if len(editor_settings.open_window_ids) > 0 {
            wnd.open_saved(editor_settings.open_window_ids[:])
        } else {
            wnd.open("file_explorer")
            wnd.open("hierarchy")
            wnd.open("inspector")
            docked_ids := docked_window_ids_from_imgui_ini(context.temp_allocator)
            if len(docked_ids) > 0 {
                wnd.open_saved(docked_ids)
            }
        }
        // Restore popped-out OS window tags & focused window id before first draw
        if len(editor_settings.popped_window_ids) > 0 {
            wnd.restore_popped_ids(editor_settings.popped_window_ids[:])
        }
        if editor_settings.focused_window_id != "" {
            wnd.focus_id(editor_settings.focused_window_id)
        }
        // Restore open Code Studio script tabs (including core scripts) at their saved line & scroll position
        if len(editor_settings.code_studio_tabs) > 0 {
            cs.restore_open_tabs(editor_settings.code_studio_tabs[:], editor_settings.code_studio_active_tab)
        }
    }

    frames_presented := 0

    // Resolve which host Simulate ticks, from the generated table
    // (sim_hosts_generated.odin) and the persisted setting. Must follow
    // load_editor_settings.
    simulate_init()
    defer simulate_shutdown()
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
    defer mcp_bridge_shutdown()
    defer relaunch_shm_cleanup()
    overwatch_controller_init()
    defer overwatch_recorder_shutdown()
    defer wolf_guard_shutdown()
    studio_windows_init()
    menu.window_icon_lookup = wnd.icon_by_plain_title
    progress_overlay_uninstall()
    t_post := time.tick_now()

    // Two-Phase Pre-Warm-Then-Snap barrier: cold SDL3/Vulkan/Fonts/EditorInit/AssetDB
    // work is 100% done. Signal `"warm"` and wait silently (0% CPU, draining async AssetDB)
    // until the live old editor flushes fresh-to-the-millisecond state and writes `snap_file`.
    dop_explicit_shm := ""
    if doppelganger_stage == 1 && doppelganger_warm_file != "" && doppelganger_snap_file != "" {
        _ = os.write_entire_file(doppelganger_warm_file, "warm")
        t_warm_wait := time.tick_now()
        t_last_pid_chk := t_warm_wait
        snap_received := false
        for time.tick_since(t_warm_wait) < 10 * time.Minute {
            if os.exists(doppelganger_snap_file) {
                if raw_snap, serr := os.read_entire_file(doppelganger_snap_file, context.temp_allocator); serr == nil {
                    dop_explicit_shm = strings.clone(strings.trim_space(string(raw_snap)), context.temp_allocator)
                    snap_received = true
                    break
                }
            }
            _ = sdl.WaitEventTimeout(nil, 5)
            gfx.poll_events(viewport_platform_process_sdl_event)
            _ = engine.job_drain_commits(1.0)
            if !engine.is_project_hub_startup() && !auto_rebuild_on_boot {
                if asset_pipeline.asset_db_refresh_tick() {
                    project_dir_cache_invalidate()
                    asset_previews_invalidate()
                    studio_windows_on_asset_db_refreshed()
                }
            }
            if gfx.quit_requested() {
                doppelganger_stage = 0
                return
            }
            if doppelganger_parent_pid > 0 && time.tick_since(t_last_pid_chk) >= 100 * time.Millisecond {
                t_last_pid_chk = time.tick_now()
                if alive, _ := engine.relaunch_pid_is_alive(doppelganger_parent_pid); !alive {
                    doppelganger_stage = 0
                    return
                }
            }
        }
        if !snap_received || dop_explicit_shm == "cancel" {
            doppelganger_stage = 0
            return
        }
        doppelganger_snap_t0 = time.tick_now()
        // Reload fresh editor_settings flushed milliseconds ago by the live old editor.
        editor_settings_shutdown()
        win_w, win_h, win_x, win_y = load_editor_settings()
        has_saved_settings = win_w > 0 && win_h > 0
        _apply_window_geometry_from_settings(has_saved_settings, win_w, win_h, win_x, win_y)
        apply_editor_theme()
        editor_defaults_sync_from_settings(true)
    } else {
        doppelganger_snap_t0 = t_post
    }

    // Consume OS RAM SHM snapshot ONCE before bootstrapping panels/scenes so the active
    // scene is loaded directly from RAM instead of double-loading from disk on Frame 3!
    early_shm_snap: engine.Relaunch_SHM_Snapshot
    has_early_shm := false
    if !engine.is_project_hub_startup() && !auto_rebuild_on_boot {
        if dop_explicit_shm == "none" {
            relaunch_shm_mark_restored()
        } else {
            early_shm_snap, has_early_shm = relaunch_shm_read_pending(dop_explicit_shm)
        }
    }
    defer if has_early_shm do engine.relaunch_shm_snapshot_destroy(&early_shm_snap)

    workspace_bootstrapped := false
    if !engine.is_project_hub_startup() && !auto_rebuild_on_boot {
        skip_guid := engine.Asset_GUID(early_shm_snap.scene_guid) if (has_early_shm && early_shm_snap.has_scene_bytes) else engine.Asset_GUID{}
        skip_path := early_shm_snap.scene_path if (has_early_shm && early_shm_snap.has_scene_bytes) else ""
        _bootstrap_workspace_panels_and_scenes(skip_guid, skip_path)
        workspace_bootstrapped = true
        if has_early_shm {
            _ = relaunch_apply_snapshot(&early_shm_snap)
            log.infof("[relaunch] Restored live scene (%d bytes), 3D camera, and %d selected item(s) directly from OS RAM", len(early_shm_snap.scene_bytes), len(early_shm_snap.selected_lids))
            engine.relaunch_shm_snapshot_destroy(&early_shm_snap)
            has_early_shm = false
        }
    }
    // Deferred until after Pre-Warm barrier so a pre-warming/cancelled Doppelganger
    // never clobbers the live old editor's MCP port file or spawns a duplicate watchdog!
    if !engine.is_project_hub_startup() {
        mcp_bridge_init() // agent bridge on loopback TCP (docs/McpBridge.md)
    }
    wolf_guard_init()
    boot_logged := false
    proc_catalog_kicked := false
    startup_scene_ensured := false
    if auto_rebuild_on_boot {
        if !relaunch_request_project(engine.active_project_root(), skip_shm_snapshot = true) {
            auto_rebuild_on_boot = false
            if !workspace_bootstrapped && !engine.is_project_hub_startup() {
                _bootstrap_workspace_panels_and_scenes()
                workspace_bootstrapped = true
            }
        }
    }

    for !(_quit_confirmed || ((menu.quit_requested || gfx.quit_requested()) && !_editor_intercept_quit_if_dirty())) {
        frame_start_ns := sdl.GetTicksNS()
        engine.overwatch_frame_begin()
        engine.overwatch_phase_begin(.Asset_Refresh, "frame_housekeeping")
        relaunch_tick()
        if auto_rebuild_on_boot && !relaunch_pending() && !menu.quit_requested {
            // Boot auto-rebuild failed: recover full editor workspace, scenes, WolfGuard,
            // AssetDB refresh, and settings persistence so the user can fix compile errors.
            auto_rebuild_on_boot = false
            if !workspace_bootstrapped && !engine.is_project_hub_startup() {
                _bootstrap_workspace_panels_and_scenes()
                workspace_bootstrapped = true
            }
        }
        studio_windows_frame_tick()
        engine.playtest_capture_record_frame(gfx.delta_time() * 1000.0)
        overwatch_recorder_tick(gfx.delta_time())
        if !auto_rebuild_on_boot && !menu.quit_requested {
            wolf_guard_tick(frames_presented, gfx.delta_time())
        }
        // Startup scenes load here, one per frame, once the dock layout has
        // settled (imgui sizes docked windows over the first few frames) —
        // the user sees the full layout, then scenes appear, instead of a
        // blank window behind a blocking load.
        SCENE_LOAD_WARMUP_FRAMES :: 3
        scene_warmup_frames := 0 if doppelganger_stage != 0 else SCENE_LOAD_WARMUP_FRAMES
        if !engine.is_project_hub_startup() && !auto_rebuild_on_boot {
            if frames_presented >= scene_warmup_frames do load_next_pending_scene()
            relaunch_shm_tick_restore(frames_presented)
            if !startup_scene_ensured && frames_presented >= scene_warmup_frames + 1 && len(_pending_scene_loads) == 0 {
                startup_scene_ensured = true
                if engine.sm_scene_get_active() == nil && engine.sm_loaded_scene_count() == 0 {
                    if sc_new := engine.sm_ensure_active_scene(); sc_new != nil {
                        log.info("[Editor] No valid scene loaded on startup — opened a fresh untitled 3D scene.")
                        scene_view_invalidate_rt()
                        game_view_invalidate_rt()
                    }
                }
            }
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
                asset_previews_invalidate()
                studio_windows_on_asset_db_refreshed()
            }
        }
        engine.overwatch_phase_end(.Asset_Refresh)

        // Skip GPU command buffer creation & offscreen rendering when minimized/hidden ONLY if no
        // popped-out secondary OS windows exist; otherwise keep the frame lifeline running for secondary windows!
        win_flags := sdl.GetWindowFlags(gfx.window())
        has_secondary_lifeline := editor_defaults.keep_secondary_alive_min && (viewport_any_secondary_window() || wnd.any_popped_or_outside())
        if (.MINIMIZED in win_flags || (.HIDDEN in win_flags && doppelganger_stage == 0)) && !sim_is_active() && !has_secondary_lifeline {
            _ = engine.job_drain_commits(1.0)
            mcp_bridge_tick()
            mcp_bridge_cancel_pending_window_shot()
            engine.overwatch_frame_end(gfx.delta_time(), sim_is_active())
            engine.material_resolve_cache_invalidate()
            free_all(context.temp_allocator)
            _ = sdl.WaitEventTimeout(nil, 50)
            continue
        }

        if !gfx.frame_begin() {
            mcp_bridge_cancel_pending_window_shot()
            engine.overwatch_frame_end(gfx.delta_time(), sim_is_active())
            engine.material_resolve_cache_invalidate()
            free_all(context.temp_allocator)
            continue
        }
        tex_flushed := engine.texture_flush_pending_upserts()
        mat_flushed := engine.material_flush_pending_commits()
        if tex_flushed > 0 || mat_flushed > 0 {
            scene_view_invalidate_rt()
            game_view_invalidate_rt()
            asset_previews_invalidate()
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
        wnd.sync_main_scale()

        // Drain async job commits unconditionally every frame (including Project Hub
        // startup mode so async OS folder pickers always deliver their results!).
        _ = engine.job_drain_commits(2.0)

        skip_for_mixed_hz := false
        motion_preview_active := false
        if engine.is_project_hub_startup() {
            skip_for_mixed_hz = viewport_begin_mixed_hz_frame()
            wnd.run_guarded_surface("builtin_project_hub_startup", nil, project_hub_draw_startup_screen, false)
            wolf_guard_draw_recovery_banner()
            relaunch_draw_status_banner()
            relaunch_draw_error_banner()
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
            engine.editor_frame_pump_run()
            mat_studio.tick_background()
            file_explorer.tick_background()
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
            motion_preview_active = hooks.motion_apply_preview()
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
            } else if scene_2d_is_preview_active() {
                scene_2d_stop_previews()
            }

            if menu.show_game {
                engine.overwatch_phase_begin(.Game_View, "Game")
                wnd.run_guarded_surface("builtin_game", icons.TITLE_GAME, draw_game_view)
                engine.overwatch_phase_end(.Game_View)
            }
            hooks.motion_restore_preview()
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
            wnd.run_guarded_surface("builtin_unified_catalog", nil, hierarchy.unified_catalog_draw_modal, false)
            wnd.run_guarded_surface("builtin_project_hub", nil, project_hub_draw_modal, false)

            draw_about_popup()
            // Confirmations and other modal questions (widgets/dialog.odin).
            widgets.dialog_draw()
            widgets.code_jump_popup_draw()
            wolf_guard_draw_recovery_banner()
            relaunch_draw_status_banner()
            relaunch_draw_error_banner()
            draw_odin_toolchain_first_run_banner(is_in_hub = false)
            draw_status_bar()
            draw_pending_scene_overlay()
            draw_boot_project_rebuild_overlay(auto_rebuild_on_boot)
            wnd.clear_pending_viewport_close_requests()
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
        // During Doppelganger Stage 1 (hidden warmup), ALWAYS run `UpdatePlatformWindows()`
        // so ImGui's multi-viewport frame counter stays in sync (otherwise Frame 1 `NewFrame()`
        // aborts on `FrameCountPlatformEnded != FrameCount`!). Secondary OS windows remain hidden
        // via `viewport_platform_set_suppress_secondary_show(true)` until Stage 2 reveals all windows together.
        if doppelganger_stage == 1 {
            if .ViewportsEnable in im.GetIO().ConfigFlags {
                im.UpdatePlatformWindows()
            }
        } else {
            imgui_present_platform_windows()
        }
        t_pres_plat := sdl.GetTicksNS()
        // End Swapchain_Present timing and Overwatch active-frame measurement BEFORE
        // intentional idle/background sleep so OS wait time is never misreported as
        // a 500ms Swapchain_Present frame spike!
        if t_pres_plat > t_pres_0 + 16_700_000 {
            acq_ms   := f32(f64(t_pres_acq  - t_pres_0)    / 1_000_000.0)
            sub_ms   := f32(f64(t_pres_sub  - t_pres_acq)  / 1_000_000.0)
            plat_ms  := f32(f64(t_pres_plat - t_pres_sub)  / 1_000_000.0)
            total_ms := f32(f64(t_pres_plat - t_pres_0)    / 1_000_000.0)
            engine.overwatch_record_event(.Frame_Spike, "PresentSplit",
                fmt.tprintf("AcqDraw:%.1fms Submit:%.1fms PlatWin:%.1fms", acq_ms, sub_ms, plat_ms),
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
            motion_preview_active ||
            (allow_3d_continuous && (preview.is_frame_active() ||
                engine.gpu_vfx_has_active_work() ||
                engine.reflection_probes_has_pending_work() ||
                engine.world_sdf_has_pending_work())) ||
            hot_st_pace == .Compiling ||
            widgets.focus_list_has_active_anim() ||
            (any_focused && nc.canvas_has_active_wire_anim()) ||
            relaunch_pending() ||
            thumbnails_has_pending_work() ||
            mcp_bridge_has_pending_work() ||
            file_explorer.fe_has_pending_async_work() ||
            mat_studio.has_pending_async_work() ||
            !boot_logged ||
            len(_pending_scene_loads) > 0

        has_sec_vp := viewport_any_secondary_window()
        main_mbx   := gfx.is_main_mailbox_active()
        _idle_sleep_until_event_or_work :: proc(max_wait_ms: int, auto_rebuild: bool) {
            waited := 0
            for waited < max_wait_ms {
                slice_ms := min(50, max_wait_ms - waited)
                if sdl.WaitEventTimeout(nil, i32(slice_ms)) {
                    break
                }
                waited += slice_ms
                relaunch_tick()
                mcp_bridge_tick()
                if engine.job_drain_commits(0.5) > 0 {
                    break
                }
                mat_studio.tick_background()
                file_explorer.tick_background()
                if !engine.is_project_hub_startup() && !auto_rebuild {
                    if asset_pipeline.asset_db_refresh_tick() {
                        project_dir_cache_invalidate()
                        asset_previews_invalidate()
                        studio_windows_on_asset_db_refreshed()
                        break
                    }
                }
                hst, _, _, _, _ := engine.hot_cartridge_status()
                if menu.quit_requested ||
                   relaunch_pending() ||
                   thumbnails_has_pending_work() ||
                   mcp_bridge_has_pending_work() ||
                   file_explorer.fe_has_pending_async_work() ||
                   mat_studio.has_pending_async_work() ||
                   hst == .Compiling {
                    break
                }
            }
        }
        if doppelganger_stage == 0 {
            if (.MINIMIZED in cur_flags || .HIDDEN in cur_flags) && !has_secondary_lifeline && !viewport_is_mouse_dragging() {
                if wnd.should_apply_background_throttle(swapped, has_sec_vp, main_mbx, gfx.swapchain_waited_this_frame) {
                    _idle_sleep_until_event_or_work(max(int(editor_defaults_background_delay_ms()), 500), auto_rebuild_on_boot)
                }
            } else if !any_focused && !viewport_is_mouse_dragging() && !sim_is_active() {
                if wnd.should_apply_background_throttle(swapped, has_sec_vp, main_mbx, gfx.swapchain_waited_this_frame) {
                    bg_ms := max(int(editor_defaults_background_delay_ms()), 500) if !editor_interactive else int(editor_defaults_background_delay_ms())
                    _idle_sleep_until_event_or_work(bg_ms, auto_rebuild_on_boot)
                } else if !editor_interactive && viewport_idle_ms(t_pres_plat) >= 250.0 {
                    _idle_sleep_until_event_or_work(500, auto_rebuild_on_boot)
                }
            } else if !editor_interactive && viewport_idle_ms(t_pres_plat) >= 250.0 {
                // Event-driven Idle Edit Mode: wait up to 500ms on OS events (0% CPU, <0.5ms input wakeup,
                // ≤ 2 Hz gentle heartbeat instead of 30 Hz swapchain burn).
                _idle_sleep_until_event_or_work(500, auto_rebuild_on_boot)
            } else if !gfx.swapchain_waited_this_frame {
                target_ns := wnd.compute_frame_pace_target_ns(
                    editor_defaults.present_mode,
                    editor_defaults_foreground_cap_hz(),
                    f64(viewport_target_refresh_hz()),
                    sim_is_active(),
                    swapped,
                    has_sec_vp,
                    main_mbx,
                    gfx.swapchain_waited_this_frame,
                )
                if target_ns > 0 {
                    elapsed_ns := sdl.GetTicksNS() - frame_start_ns
                    if elapsed_ns < target_ns {
                        rem_ns := target_ns - elapsed_ns
                        if sim_is_active() {
                            if rem_ns > 2_000_000 {
                                sdl.DelayNS(rem_ns - 1_000_000)
                            }
                            elapsed2_ns := sdl.GetTicksNS() - frame_start_ns
                            if elapsed2_ns < target_ns {
                                rem2_ns := target_ns - elapsed2_ns
                                if rem2_ns <= 2_500_000 {
                                    sdl.DelayPrecise(rem2_ns)
                                }
                            }
                        } else {
                            // Nanosecond OS sleep (zero integer-ms truncation and zero busy-spin CPU).
                            sdl.DelayNS(rem_ns)
                        }
                    }
                }
            }
        }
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

        // Seamless Doppelganger 2-stage reveal:
        //   Stage 1 (hidden warmup): 2 unthrottled frames settle ImGui dock layout + 3D RTs,
        //            then reveal main + secondary OS windows simultaneously.
        //   Stage 2 (shown): wait until a REAL visible swapchain present (`swapped == true`)
        //            completes before signaling `"ready"` so the old editor exits with 0 ms blink!
        if doppelganger_stage == 1 {
            if engine.is_project_hub_startup() || auto_rebuild_on_boot || (len(_pending_scene_loads) == 0 && frames_presented >= 2) || frames_presented >= 20 {
                gfx.show_window()
                viewport_platform_set_suppress_secondary_show(false)
                doppelganger_stage = 2
            }
        } else if doppelganger_stage == 2 {
            if swapped || frames_presented >= 25 {
                if doppelganger_ready_file != "" {
                    _ = os.write_entire_file(doppelganger_ready_file, "ready")
                }
                snap_ms := time.duration_milliseconds(time.tick_diff(doppelganger_snap_t0, time.tick_now()))
                prewarm_ms := time.duration_milliseconds(time.tick_diff(boot_t0, t_post))
                log.infof("[relaunch] Seamless Doppelganger presented restored Frame #1 and signaled handoff (prewarm=%.1f ms, snap_to_reveal=%.1f ms)", prewarm_ms, snap_ms)
                doppelganger_stage = 0
            }
        }

        engine.material_resolve_cache_invalidate()
        free_all(context.temp_allocator)
    }

    wolf_guard_notify_clean_exit()

    if relaunch_skip_exit_save() {
        // Doppelganger already inherited our pre-handoff settings & imgui.ini; never clobber on exit!
        io.IniFilename = nil
    } else if !engine.is_project_hub_startup() && !auto_rebuild_on_boot {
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
    // Wait for secondary windows if needed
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
            _ = asset_pipeline.asset_pipeline_import_all()
            _ = engine.asset_db_save_binary_cache()
        }
        // Always release write deferral (both warm and cold boot) so subsequent asset
        // refreshes and saves immediately update `library/catalog.bin`.
        engine.asset_catalog_flush_deferred()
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
        // then plugin groups, separator at -7, Theme, Reset
        // Layout (item order 20).
        top_order["Window"] = 25
        top_order["Window/General"] = -20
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

queue_scenes_from_settings :: proc(skip_scene_guid: engine.Asset_GUID = {}, skip_scene_path: string = "") {
    seen_guids := make(map[uuid.Identifier]bool, context.temp_allocator)
    seen_paths := make(map[string]bool, context.temp_allocator)
    has_shm_active := skip_scene_guid != {} || skip_scene_path != ""
    if skip_scene_guid != {} {
        seen_guids[uuid.Identifier(skip_scene_guid)] = true
        if db_p, pok := engine.asset_db_get_path(uuid.Identifier(skip_scene_guid)); pok && len(db_p) > 0 {
            norm_db, _ := strings.replace_all(db_p, "\\", "/", context.temp_allocator)
            seen_paths[norm_db] = true
        }
    }
    if skip_scene_path != "" {
        clean_s, _ := filepath.clean(skip_scene_path, context.temp_allocator)
        norm_s, _ := strings.replace_all(clean_s, "\\", "/", context.temp_allocator)
        seen_paths[norm_s] = true
        if g, gok := engine.asset_db_get_guid(norm_s); gok && g != {} {
            seen_guids[g] = true
        }
    }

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
    if len(_pending_scene_loads) == 0 && !has_shm_active {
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
        engine.asset_catalog_flush_deferred()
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
    if !engine.is_project_hub_startup() {
        _save_user_settings()
    }
    menu.shutdown_menu()
    view_chrome_shutdown()
    rotation_euler_cache_shutdown()
    vec3_gizmo_shutdown()
    visual_script_runner_inspector_shutdown()
    output_view_shutdown()
    handles.handles_shutdown()
    wnd.shutdown()
    log.info("Editor Shutdown")
}

// Saves the active scene to its file (the hierarchy header menu's Save).
@(menu_item={path="File/Save Scene", order=1, shortcut=""})
scene_save_menu :: proc() {
	if sim_is_active() {
		log.warning("[Editor] Cannot save scene while Play Mode is active — stop simulation first.")
		return
	}
	scene := engine.sm_scene_get_active()
	if scene == nil do return
	if len(scene.path) == 0 {
		_prompt_save_untitled_scene()
		return
	}
	engine.scene_save(scene, scene.path)
}

@(private = "file")
_quit_confirmed := false
@(private = "file")
_pending_save_untitled_scene: ^engine.Scene

@(private = "file")
_prompt_save_untitled_scene :: proc(target_scene: ^engine.Scene = nil) {
	_pending_save_untitled_scene = target_scene
	wnd.show_rename_dialog("Save Scene As", "assets/scenes/untitled.scene", proc(new_path: string) {
		target := _pending_save_untitled_scene
		_pending_save_untitled_scene = nil
		if sim_is_active() do return
		scene: ^engine.Scene = nil
		if sm := engine.ctx_scene_manager(); sm != nil && target != nil {
			for i in 0 ..< sm.count {
				if sm.loaded[i] == target {
					scene = target
					break
				}
			}
			// Target scene was unloaded while the Save dialog was open — abort instead of clobbering another scene.
			if scene == nil do return
		} else {
			scene = engine.sm_scene_get_active()
		}
		if scene == nil do return
		trimmed := strings.trim_space(new_path)
		if trimmed == "" do return
		if !strings.has_suffix(strings.to_lower(trimmed, context.temp_allocator), ".scene") {
			trimmed = strings.concatenate({trimmed, ".scene"}, context.temp_allocator)
		}
		if !engine.path_is_writable_in_active_project(trimmed) {
			log.warningf("[Editor] Refusing to save scene outside active project or into read-only/symlink path: %s", trimmed)
			return
		}
		if dir := filepath.dir(trimmed); dir != "" && dir != "." {
			if !engine.path_is_writable_in_active_project(dir) {
				log.warningf("[Editor] Refusing to create directory outside active project: %s", dir)
				return
			}
			_ = os.make_directory_all(dir)
		}
		if engine.scene_save(scene, trimmed) {
			if scene.path != "" do delete(scene.path)
			scene.path = strings.clone(trimmed)
			asset_pipeline.asset_db_refresh_async()
		}
	}, proc() {
		_pending_save_untitled_scene = nil
	})
}

@(private = "file")
_editor_file_save_active :: proc() {
	// Route Ctrl+S to the currently focused authoring studio first.
	if cs.is_embedded_blueprint_script_focused() {
		if !cs.save_handled_this_frame() {
			cs.mark_save_handled_this_frame()
			if vs.compile_and_save_v2(false) {
				cs.clear_embedded_scoped_dirty()
			}
		}
		return
	}
	if cs.code_studio_has_focus() {
		_ = cs.save_active_tab()
		return
	}
	if vs.visual_script_has_focus() {
		_ = vs.compile_and_save_v2(false)
		return
	}
	if mat_studio.mat_editor_has_focus() {
		_ = mat_studio.mat_editor_save_active()
		return
	}
	if hooks.motion.is_focused != nil && hooks.motion.is_focused() {
		if hooks.motion.save_active != nil do _ = hooks.motion.save_active()
		return
	}

	// Non-studio focus: save Inspector asset docs and dirty scenes (blocked during Play Mode).
	inspector.save_to_file()
	if sim_is_active() {
		log.warning("[Editor] Cannot save scene while Play Mode is active — stop simulation first.")
		return
	}
	sm := engine.ctx_scene_manager()
	if sm == nil do return
	scene_2d_stop_previews()
	first_untitled_dirty: ^engine.Scene = nil
	for i in 0 ..< sm.count {
		scene := sm.loaded[i]
		if scene == nil || !scene.dirty do continue
		if len(scene.path) == 0 {
			if first_untitled_dirty == nil do first_untitled_dirty = scene
			continue
		}
		engine.scene_save(scene, scene.path)
	}
	if first_untitled_dirty != nil {
		_prompt_save_untitled_scene(first_untitled_dirty)
	}
}

@(private = "package")
_editor_collect_dirty_surfaces_filtered :: proc(include_scene: bool, allocator := context.temp_allocator) -> []string {
	dirty := make([dynamic]string, 0, 6, allocator)
	if include_scene {
		if sim_is_active() {
			if sim_had_dirty_scene_at_start() {
				append(&dirty, "Scene")
			}
		} else {
			if sm := engine.ctx_scene_manager(); sm != nil {
				for i in 0 ..< sm.count {
					sc := sm.loaded[i]
					if sc != nil && sc.dirty {
						append(&dirty, "Scene")
						break
					}
				}
			}
		}
	}
	if inspector.asset_docs_has_dirty() do append(&dirty, "Asset Inspector")
	if cs.has_unsaved_tabs() {
		dirty_titles := cs.unsaved_tab_titles(context.temp_allocator)
		if len(dirty_titles) > 0 {
			append(&dirty, fmt.tprintf("Code Studio (%s)", strings.join(dirty_titles, ", ", context.temp_allocator)))
		} else {
			append(&dirty, "Code Studio")
		}
	}
	if vs.has_unsaved_changes() do append(&dirty, "Blueprint Studio")
	if mat_studio.mat_editor_has_unsaved_changes() do append(&dirty, "Material Studio")
	if hooks.motion.has_unsaved_changes != nil && hooks.motion.has_unsaved_changes() do append(&dirty, "Motion Studio")
	return dirty[:]
}

@(private = "file")
_editor_collect_dirty_surfaces :: proc(allocator := context.temp_allocator) -> []string {
	return _editor_collect_dirty_surfaces_filtered(include_scene = true, allocator = allocator)
}

@(private = "file")
_editor_save_all_dirty :: proc() -> bool {
	all_ok := true
	if sim_is_active() && sim_had_dirty_scene_at_start() {
		// Restore pre-Play scene snapshot first so we save authored scene state, never live Play state.
		sim_stop()
	}
	_, doc_failed := inspector.asset_docs_save_dirty()
	if doc_failed > 0 do all_ok = false

	if !sim_is_active() {
		scene_2d_stop_previews()
		if sm := engine.ctx_scene_manager(); sm != nil {
			first_untitled_dirty: ^engine.Scene = nil
			for i in 0 ..< sm.count {
				sc := sm.loaded[i]
				if sc == nil || !sc.dirty do continue
				if len(sc.path) == 0 {
					if first_untitled_dirty == nil do first_untitled_dirty = sc
					continue
				}
				if !engine.scene_save(sc, sc.path) {
					all_ok = false
				}
			}
			if first_untitled_dirty != nil {
				_prompt_save_untitled_scene(first_untitled_dirty)
				all_ok = false
			}
		}
	}
	// Flush Blueprint Studio BEFORE Code Studio so embedded `.odin` / `_emb_scoped` edits
	// compile & save atomically before clearing `_emb_scoped.dirty`!
	if vs.has_unsaved_changes() || cs.is_embedded_scoped_dirty() {
		if vs.compile_and_save_v2(false) {
			cs.clear_embedded_scoped_dirty()
		} else {
			all_ok = false
		}
	}
	_ = cs.save_all_dirty_tabs()
	if cs.has_unsaved_tabs() do all_ok = false
	if mat_studio.mat_editor_has_unsaved_changes() {
		if !mat_studio.mat_editor_save_active(sync_save = true) do all_ok = false
	}
	if hooks.motion.has_unsaved_changes != nil && hooks.motion.has_unsaved_changes() {
		if hooks.motion.save_active == nil || !hooks.motion.save_active() do all_ok = false
	}
	return all_ok
}

@(private = "file")
_unsaved_dialog_on_proceed: proc()

@(private = "package")
_confirm_quit_action :: proc() {
	_quit_confirmed = true
}

@(private = "package")
_editor_prompt_unsaved_before_action :: proc(verb: string, on_proceed: proc(), save_lbl := "Save All & Continue", discard_lbl := "Discard & Continue", include_scene := true) -> bool {
	if engine.is_project_hub_startup() do return false
	dirty := _editor_collect_dirty_surfaces_filtered(include_scene, context.temp_allocator)
	if len(dirty) == 0 do return false
	_unsaved_dialog_on_proceed = on_proceed
	desc := fmt.tprintf("You have unsaved changes in: %s.\nSave before %s?", strings.join(dirty, ", ", context.temp_allocator), verb)
	widgets.dialog_open(widgets.Dialog{
		title       = "Unsaved Changes",
		description = desc,
		icon        = icons.ICON_MD_WARNING,
		buttons     = {
			{
				label      = save_lbl,
				is_default = true,
				action     = proc() {
					cb := _unsaved_dialog_on_proceed
					_unsaved_dialog_on_proceed = nil
					if _editor_save_all_dirty() {
						if cb != nil do cb()
					} else {
						relaunch_cancel_pending_switch()
						if !wnd.is_rename_dialog_open() && !widgets.dialog_is_open() {
							rem := _editor_collect_dirty_surfaces(context.temp_allocator)
							rem_txt := len(rem) > 0 ? strings.join(rem, ", ", context.temp_allocator) : "active editors"
							widgets.dialog_open(widgets.Dialog{
								title       = "Save Failed",
								description = fmt.tprintf("Could not save all changes (%s). Fix any compile/read-only errors or choose Discard to continue.", rem_txt),
								icon        = icons.ICON_MD_ERROR,
								buttons     = {{label = "OK", is_default = true}},
							})
						}
					}
				},
			},
			{
				label     = discard_lbl,
				is_danger = true,
				action    = proc() {
					cb := _unsaved_dialog_on_proceed
					_unsaved_dialog_on_proceed = nil
					if cb != nil do cb()
				},
			},
			{
				label     = "Cancel",
				is_cancel = true,
				action    = proc() {
					_unsaved_dialog_on_proceed = nil
					relaunch_cancel_pending_switch()
				},
			},
		},
	})
	return true
}

@(private = "file")
_editor_intercept_quit_if_dirty :: proc() -> bool {
	if _relaunch_exiting_for_rebuild || engine.is_project_hub_startup() do return false
	if !_editor_prompt_unsaved_before_action("quitting Haati Editor", _confirm_quit_action, "Save All & Quit", "Discard & Quit") {
		return false
	}
	menu.quit_requested = false
	gfx.clear_quit_request()
	return true
}

@(menu_item={path="Assets/Create/Scene", order=0, shortcut=""})
scene_create_menu :: proc() {
	dir := projectViewData.currentPath
	if dir == "" || file_explorer.fe_canonical_path(dir) == file_explorer.fe_canonical_path(project_packages_path()) || !engine.path_is_writable_in_active_project(dir) {
		return
	}
	scene := engine.scene_new()
	defer engine.scene_destroy(scene)
	save_path, ok_u := _project_unique_dest(dir, "Scene.scene")
	if ok_u && engine.path_is_writable_in_active_project(save_path) {
		if engine.scene_save(scene, save_path) {
			asset_pipeline.asset_db_refresh_async()
			project_dir_cache_invalidate()
		}
	}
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
	h = _fnv1a_mix_str(h, vs.active_blueprint_path())
	for id in wnd.open_ids(context.temp_allocator) {
		h = _fnv1a_mix_str(h, id)
	}
	for pid in wnd.popped_ids(context.temp_allocator) {
		h = _fnv1a_mix_str(h, pid)
	}
	h = _fnv1a_mix_str(h, wnd.last_focused_id())
	h = _fnv1a_mix_i32(h, i32(menu.show_console ? 1 : 0) | (i32(menu.show_scene ? 1 : 0) << 1) | (i32(menu.show_scene_2d ? 1 : 0) << 2) | (i32(menu.show_game ? 1 : 0) << 3) | (i32(menu.show_output ? 1 : 0) << 4) | (i32(menu.show_history ? 1 : 0) << 5))
	h = _fnv1a_mix_i32(h, i32(wnd.get_main_scale() * 100.0))
	h = _fnv1a_mix_i32(h, i32(scene_cam_pos.x * 10.0))
	h = _fnv1a_mix_i32(h, i32(scene_cam_pos.y * 10.0))
	h = _fnv1a_mix_i32(h, i32(scene_cam_pos.z * 10.0))
	snap_tabs, snap_act := cs.snapshot_open_tabs(context.temp_allocator)
	h = _fnv1a_mix_str(h, snap_act)
	for st in snap_tabs {
		h = _fnv1a_mix_str(h, st.path)
		h = _fnv1a_mix_i32(h, i32(st.cursor_pos))
		h = _fnv1a_mix_i32(h, i32(st.scroll_y))
	}
	return h == 0 ? 1 : h
}
