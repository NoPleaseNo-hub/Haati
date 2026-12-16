#+feature dynamic-literals
package app

import "haati:engine"
import gfx "haati:engine/gfx"
import "haati:engine/gizmos"
import input "haati:engine/input"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:encoding/uuid"
import stbi "vendor:stb/image"
import sdl "vendor:sdl3"
import "haati:engine/crash_journal"
import "haati:engine/log"

HAATI_DEBUG_TOOLS :: #config(HAATI_DEBUG_TOOLS, ODIN_DEBUG)

// The catalog to boot from (docs/AssetPipeline.md "Asset catalog and
// builds"): --catalog[=path] overrides, default = the editor-maintained
// in-place catalog. The app has no scan mode.
_catalog_path: string

main :: proc() {
    // Machine-tagged log lines: the editor's play pipe parses them back into
    // its console (standalone runs just see the tagged text in the terminal).
    log.stdout_tagged = true
    crash_journal.init()
    context.assertion_failure_proc = crash_journal.sandbox_assertion_failure_proc
    defer engine.vfs_unmount()

    for arg in os.args[1:] {
        if arg == "--catalog" {
            _catalog_path = engine.ASSET_CATALOG_PATH
        } else if strings.has_prefix(arg, "--catalog=") {
            raw_cat := arg[len("--catalog="):]
            if !filepath.is_abs(raw_cat) {
                if abs_cat, aerr := filepath.abs(raw_cat, context.temp_allocator); aerr == nil && abs_cat != "" {
                    raw_cat = abs_cat
                }
            }
            _catalog_path = raw_cat
        }
    }

    // Check beside-exe packaged export FIRST (`<exe>_data/catalog.bin`,
    // `<stem>_data/catalog.bin`, or `<stem>.pak`) so a packaged dist exe
    // launched inside a dev checkout never hijacks the repo's dev catalog.
    packaged_beside_exe := false
    if _catalog_path == "" {
        if exe, eerr := os.get_executable_path(context.temp_allocator); eerr == nil {
            ext := filepath.ext(exe)
            stem := strings.trim_suffix(exe, ext)
            beside_exe     := strings.concatenate({exe, "_data/catalog.bin"}, context.temp_allocator)
            beside_stem    := strings.concatenate({stem, "_data/catalog.bin"}, context.temp_allocator)
            pak_beside_exe := strings.concatenate({exe, ".pak"}, context.temp_allocator)
            pak_path       := strings.concatenate({stem, ".pak"}, context.temp_allocator)
            if os.exists(beside_exe) {
                _catalog_path = beside_exe
                packaged_beside_exe = true
            } else if os.exists(beside_stem) {
                _catalog_path = beside_stem
                packaged_beside_exe = true
            } else if os.exists(pak_beside_exe) && engine.vfs_mount_pak(pak_beside_exe) {
                _catalog_path = "catalog.bin"
                packaged_beside_exe = true
            } else if os.exists(pak_path) && engine.vfs_mount_pak(pak_path) {
                _catalog_path = "catalog.bin"
                packaged_beside_exe = true
            }
        }
    }

    // Normalize runtime cwd: packaged builds stay anchored to their exe/data dir;
    // dev launches inside a checkout normalize to Haati_Engine/.
    if packaged_beside_exe {
        if exe, eerr := os.get_executable_path(context.temp_allocator); eerr == nil {
            _ = os.set_working_directory(filepath.dir(exe))
        }
    } else {
        in_repo := false
        if cwd, cerr := os.get_working_directory(context.temp_allocator); cerr == nil {
            if _, ok := engine.project_root_find(cwd); ok {
                engine.project_chdir_root()
                in_repo = true
            }
        }
        if !in_repo {
            if exe, eerr := os.get_executable_path(context.temp_allocator); eerr == nil {
                _ = os.set_working_directory(filepath.dir(exe))
            }
        }
    }

    if _catalog_path != "" && !engine.vfs_is_mounted() {
        data_dir := filepath.dir(_catalog_path)
        if data_dir != "" && data_dir != "." {
            if filepath.base(data_dir) == "library" {
                proj_root := filepath.dir(data_dir)
                if proj_root != "" && proj_root != "." && os.set_working_directory(proj_root) == nil {
                    _catalog_path = strings.concatenate({"library/", filepath.base(_catalog_path)}, context.temp_allocator)
                }
            } else if os.set_working_directory(data_dir) == nil {
                _catalog_path = filepath.base(_catalog_path)
            }
        }
    }

    app_title: cstring = "Haati App"
    app_slug := "haati_app"
    app_company := "Haati"
    app_bundle_id := ""
    app_icon_path := ""
    if manifest, mok := engine.project_read_manifest_vfs(context.temp_allocator); mok {
        disp := manifest.window_title != "" ? manifest.window_title : manifest.name
        if disp != "" {
            app_title = strings.clone_to_cstring(disp, context.temp_allocator)
        }
        if manifest.name != "" {
            app_slug = engine.sanitize_odin_package_ident(manifest.name, context.temp_allocator)
        }
        if manifest.company != "" {
            app_company = manifest.company
        }
        if manifest.bundle_id != "" {
            app_bundle_id = manifest.bundle_id
        }
        if manifest.icon != "" {
            app_icon_path = manifest.icon
        }
    }
    engine.set_runtime_app_identity(app_company, app_slug)
    app_id_str := app_bundle_id != "" ? app_bundle_id : strings.concatenate({"com.haati.game.", app_slug}, context.temp_allocator)
    app_id := strings.clone_to_cstring(app_id_str, context.temp_allocator)

    win_w: i32 = 1280
    win_h: i32 = 720
    fullscreen := false
    borderless := false
    allow_debug_draw := HAATI_DEBUG_TOOLS
    for arg in os.args[1:] {
        if strings.has_prefix(arg, "--width=") {
            if v, ok := strconv.parse_int(arg[len("--width="):]); ok && v >= 320 && v <= 7680 do win_w = i32(v)
        } else if strings.has_prefix(arg, "--height=") {
            if v, ok := strconv.parse_int(arg[len("--height="):]); ok && v >= 240 && v <= 4320 do win_h = i32(v)
        } else if arg == "--fullscreen" {
            fullscreen = true
        } else if arg == "--borderless" {
            borderless = true
        } else if arg == "--debug-draw" {
            allow_debug_draw = true
        }
    }
    if !gfx.init(app_title, win_w, win_h, show = true, app_id = app_id, fullscreen = fullscreen, borderless = borderless) {
        log.error("gfx init failed")
        return
    }
    defer gfx.shutdown()
    _apply_app_window_icon(app_icon_path)

    uc := new(engine.UserContext)
    defer free(uc)
    uc.is_editor = false  // standalone binary (engine.application_is_editor)
    uc.is_playing = true  // for the process lifetime (engine.application_is_playing)
    context.user_ptr = uc
    engine.job_system_init()
    engine.async_io_init()

	w := new(engine.World)
	engine.w_init(w)
	engine.ctx_get().world = w
	inited := false
	entered_play := false
	defer {
		if entered_play {
			phase_run(Phase.ExitingPlayMode)
		}
		// Tear down scenes and destroy all world components BEFORE Phase.Shutdown so
		// component destructors (AudioSource, PlayableDirector, RigidBody, CSG, etc.)
		// run while plugin registries, mixers, and physics worlds are still alive.
		engine.sm_shutdown()
		engine.scene_lib_shutdown()
		engine.world_destroy_all(w)
		engine.ctx_get().world = nil
		free(w)
		if inited {
			phase_run(Phase.Shutdown)
		}
		engine.world_sdf_reset()
		engine.reflection_probes_reset()
		engine.hot_cartridge_shutdown()
		engine.texture_cache_shutdown()
		engine.mesh_cache_shutdown()
		engine.material_cache_shutdown()
		engine.shader_cache_shutdown()
		engine.asset_db_shutdown()
		engine.project_settings_shutdown()
		log.shutdown()
	}
	// Registered AFTER the cleanup defer so LIFO joins ALL worker threads and drains
	// final commits FIRST while worlds, mixers, caches, and logger are still alive.
	defer {
		_ = engine.job_flush_commits()
		engine.job_system_shutdown()
		engine.async_io_shutdown()
	}

	phase_run(Phase.Init)
	inited = true

    // Scene selection, in order: explicit path via first non-flag program arg
    // (the editor's Play button passes its active scene), then the catalog's
    // exported boot scene, then the menu scene by GUID (the dev fallback so
    // the asset can move freely).
    scene_path: string
    for arg in os.args[1:] {
        if strings.has_prefix(arg, "--") do continue
        if len(arg) > 0 && scene_path == "" do scene_path = arg
    }
    if scene_path == "" {
        if boot := engine.asset_db_boot_scene(); boot != {} {
            scene_path, _ = engine.asset_db_get_path(uuid.Identifier(boot))
        }
    }
    if scene_path != "" && engine.vfs_exists(scene_path) {
        engine.scene_load_single_path(scene_path)
    } else if scene_path != "" {
        log.errorf("scene not found: %s", scene_path)
    } else {
        log.error("no boot scene specified (pass a scene path or export a catalog with a boot scene)")
    }
    phase_run(Phase.EnteredPlayMode)
    entered_play = true

    input.set_game_scope(true) // the whole frame is the game's; window focus gates it
    for arg in os.args[1:] {
        if arg == "--overwatch" {
            _, _ = engine.overwatch_extend_hooks()
        }
    }
    defer if engine.overwatch_hooks_extended() do engine.overwatch_retract_hooks("Standalone app exited")

    for !gfx.quit_requested() {
        engine.overwatch_frame_begin()
        gfx.poll_events()

        // Avoid 100% CPU busy-spin and GPU command floods when minimized, hidden, or occluded.
        win_flags := sdl.GetWindowFlags(gfx.window())
        if .MINIMIZED in win_flags || .HIDDEN in win_flags || .OCCLUDED in win_flags {
            _ = engine.job_drain_commits(1.0)
            _ = sdl.WaitEventTimeout(nil, 50)
            engine.overwatch_frame_end(gfx.delta_time(), false)
            engine.material_resolve_cache_invalidate()
            free_all(context.temp_allocator)
            continue
        }

        if !gfx.frame_begin() {
            _ = engine.job_drain_commits(1.0)
            _ = sdl.WaitEventTimeout(nil, 16)
            engine.overwatch_frame_end(0, false)
            engine.material_resolve_cache_invalidate()
            free_all(context.temp_allocator)
            continue
        }

        // Gameplay gizmos measure against the camera they show in: the one
        // render_world_cameras draws last, at framebuffer pixel size (docs/Gizmos.md).
        if cam := engine.camera_active(); cam != nil {
            ps := gfx.pixel_size()
            gizmos.set_view(engine.camera_render_view(cam, f32(max(ps.x, 1)), f32(max(ps.y, 1))))
        }

        // Fixed-rate sim ticks first (0..k this frame, accumulator-driven —
        // docs/FixedTick.md), then the per-frame view tick.
        engine.overwatch_phase_begin(.Sim_Tick, "app_sim")
        _ = engine.job_drain_commits(2.0)
        _ = engine.texture_flush_pending_upserts()
        _ = engine.material_flush_pending_commits()
        raw_dt := gfx.delta_time()
        engine.begin_frame_time(raw_dt)
        fdt   := engine.scaled_fixed_dt()
        steps := engine.fixed_frame_ticks(raw_dt)
        for _ in 0 ..< steps {
            engine.fixed_tick_begin()
            input.fixed_latch()
            __fixed_update(fdt)
            engine.fixed_tick_advance()
        }
        engine.sim_update_begin()
        __update(engine.scaled_dt(raw_dt))
        engine.sim_update_end()
        engine.overwatch_phase_end(.Sim_Tick)

        // F3 toggles the DebugDraw phase (gated to debug builds or explicit `--debug-draw`).
        if allow_debug_draw && input.key_pressed(.F3) {
            engine.debug_draw_enabled = !engine.debug_draw_enabled
        }

        // World cameras render (the canvases with them); the pass stays open
        // with the world view_proj set, so debug draw rides it.
        engine.overwatch_phase_begin(.Game_View, "app_render")
        if engine.render_world_cameras() {
            if engine.debug_draw_enabled do phase_run(.DebugDraw)
            gfx.pass_end()
        }
        engine.overwatch_phase_end(.Game_View)

        engine.overwatch_phase_begin(.Swapchain_Present, "app_present")
        gfx.frame_end()
        engine.overwatch_phase_end(.Swapchain_Present)
        engine.overwatch_frame_end(raw_dt, true)

        engine.material_resolve_cache_invalidate()
        free_all(context.temp_allocator)
    }
}

Phase_Extra :: enum {
    Test,
}

@(private = "file")
_apply_app_window_icon :: proc(icon_rel: string) {
    cands := [3]string{icon_rel, "icon.png", "assets/icon.png"}
    for c in cands {
        if c == "" do continue
        if strings.has_suffix(strings.to_lower(c, context.temp_allocator), ".ico") do continue
        data, err := engine.vfs_read_entire_file(c, context.temp_allocator)
        if err != nil || len(data) == 0 do continue
        w, h, ch: i32
        pixels := stbi.load_from_memory(raw_data(data), i32(len(data)), &w, &h, &ch, 4)
        if pixels != nil {
            defer stbi.image_free(pixels)
            if gfx.set_window_icon_rgba(pixels, w, h) do return
        }
    }
}

@(phase={key=Phase.Init, mode=App})
app_init :: proc() {
    log.info("App Init")
    register_packages()
    register_type_guids()
    phase_run(.SerializationInit)
    phase_run(.ImportersInit)
    // The app ALWAYS runs the catalog pipeline — the editor maintains
    // library/catalog.json (dev runs read it in place), exports carry their
    // own. There is no scan mode: scanning and importing are editor machinery
    // (engine_editor), not linked into this binary.
    if _catalog_path == "" do _catalog_path = engine.ASSET_CATALOG_PATH
    if !engine.asset_db_init_from_catalog(_catalog_path) {
        log.errorf("no catalog at %s — run the editor once (it maintains library/catalog.bin) or pass --catalog=<path>", _catalog_path)
    }
    _catalog_path = "" // consumed; avoid keeping a temp-allocator slice past frame 1
    __load_project_settings()
    engine.texture_cache_init()
    engine.mesh_cache_init()
    engine.material_cache_init()
    engine.shader_cache_init()

    log.info("App Init done")
}

@(phase={key=Phase.Shutdown, mode=App})
app_shutdown :: proc() {
    log.info("App Shutdown")
}

