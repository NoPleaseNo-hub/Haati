#+feature dynamic-literals
package app

import "haati:engine"
import tween "haati:packages/tween"
import gfx "haati:engine/gfx"
import "haati:engine/gizmos"
import input "haati:engine/input"
import "core:encoding/json"
import "core:os"
import "core:fmt"
import "core:path/filepath"
import "core:strings"
import "core:encoding/uuid"
import "haati:engine/crash_journal"
import "haati:engine/log"

MENU_SCENE_GUID :: "b794d34b-3067-4b7e-ac2d-5cd46c16c5c1"

// The catalog to boot from (docs/AssetPipeline.md "Asset catalog and
// builds"): --catalog[=path] overrides, default = the editor-maintained
// in-place catalog. The app has no scan mode.
_catalog_path: string

main :: proc() {
    // Machine-tagged log lines: the editor's play pipe parses them back into
    // its console (standalone runs just see the tagged text in the terminal).
    log.stdout_tagged = true
    crash_journal.init()
    defer engine.vfs_unmount()

    // Normalize the runtime cwd to Haati_Engine/ when launched inside a checkout, or
    // to the executable directory when shipped standalone.
    in_repo := false
    if cwd, cerr := os.get_working_directory(context.temp_allocator); cerr == nil {
        if _, ok := engine.project_root_find(cwd); ok {
            engine.project_chdir_root()
            in_repo = true
        }
    }
    if !in_repo {
        if exe, eerr := os.get_executable_path(context.temp_allocator); eerr == nil {
            exe_dir: string
            {
                context.allocator = context.temp_allocator
                exe_dir = filepath.dir(exe)
            }
            _ = os.set_working_directory(exe_dir)
        }
    }

    for arg in os.args[1:] {
        if arg == "--catalog" {
            _catalog_path = engine.ASSET_CATALOG_PATH
        } else if strings.has_prefix(arg, "--catalog=") {
            _catalog_path = arg[len("--catalog="):]
        }
    }
    // Launched bare, the binary finds its own export: <exe>_data/catalog.json,
    // <stem>_data/catalog.json, or <stem>.pak beside it.
    if _catalog_path == "" {
        if exe, eerr := os.get_executable_path(context.temp_allocator); eerr == nil {
            ext: string
            {
                context.allocator = context.temp_allocator
                ext = filepath.ext(exe)
            }
            stem := strings.trim_suffix(exe, ext)
            beside_exe  := strings.concatenate({exe, "_data/catalog.json"}, context.temp_allocator)
            beside_stem := strings.concatenate({stem, "_data/catalog.json"}, context.temp_allocator)
            pak_path    := strings.concatenate({stem, ".pak"}, context.temp_allocator)
            if os.exists(beside_exe) {
                _catalog_path = beside_exe
            } else if os.exists(beside_stem) {
                _catalog_path = beside_stem
            } else if os.exists(pak_path) {
                if engine.vfs_mount_pak(pak_path) {
                    _catalog_path = "catalog.json"
                }
            }
            if !in_repo && _catalog_path != "" && !engine.vfs_is_mounted() {
                data_dir: string
                {
                    context.allocator = context.temp_allocator
                    data_dir = filepath.dir(_catalog_path)
                }
                _ = os.set_working_directory(data_dir)
            }
        }
    }

    app_title: cstring = "Haati App"
    if pdata, perr := engine.vfs_read_entire_file(engine.PROJECT_MANIFEST_FILE, context.temp_allocator); perr == nil && len(pdata) > 0 {
        m: engine.Project_Manifest
        if json.unmarshal(pdata, &m, allocator = context.temp_allocator) == nil && m.name != "" {
            app_title = strings.clone_to_cstring(m.name, context.temp_allocator)
        }
    }
    if !gfx.init(app_title, 1280, 720) {
        log.error("gfx init failed")
        return
    }
    defer gfx.shutdown()

    uc := new(engine.UserContext)
    uc.is_editor = false  // standalone binary (engine.application_is_editor)
    uc.is_playing = true  // for the process lifetime (engine.application_is_playing)
    context.user_ptr = uc
    engine.job_system_init()
    defer engine.job_system_shutdown()

    w := new(engine.World)
    engine.w_init(w)
    engine.ctx_get().world = w

    phase_run(Phase.Init)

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
    if scene_path == "" {
        if guid, gerr := uuid.read(MENU_SCENE_GUID); gerr == nil {
            scene_path, _ = engine.asset_db_get_path(guid)
        }
    }
    if engine.vfs_exists(scene_path) {
        engine.scene_load_single_path(scene_path)
        scene_loaded()
    } else {
        log.errorf("scene not found: %s", scene_path)
    }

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
        if !gfx.frame_begin() {
            free_all(context.temp_allocator)
            continue
        }

        // Gameplay gizmos measure against the camera they show in: the one
        // render_world_cameras draws last, at the window size (docs/Gizmos.md).
        if cam := engine.camera_active(); cam != nil {
            ws := gfx.window_size()
            gizmos.set_view(engine.camera_render_view(cam, f32(ws.x), f32(ws.y)))
        }

        // Fixed-rate sim ticks first (0..k this frame, accumulator-driven —
        // docs/FixedTick.md), then the per-frame view tick.
        engine.overwatch_phase_begin(.Sim_Tick, "app_sim")
        _ = engine.job_drain_commits(2.0)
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

        // F3 toggles the DebugDraw phase (collider wireframes etc).
        if input.key_pressed(.F3) {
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

        free_all(context.temp_allocator)
    }

    _ = engine.job_flush_commits()
    phase_run(Phase.Shutdown)
}

Phase_Extra :: enum {
    Test,
}

BULLET_SCENE_GUID :: "7db918ca-bee2-4f8a-92de-dc4bec1b7cb9"

@(phase={key=Phase.Init})
app_init :: proc() {
    log.info("App Init")
    register_app_components()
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
        log.errorf("no catalog at %s — run the editor once (it maintains library/catalog.json) or pass --catalog=<path>", _catalog_path)
    }
    engine.texture_cache_init()
    engine.mesh_cache_init()
    engine.material_cache_init()
    engine.shader_cache_init()
    tween.tween_init()

    log.info("App Init done")
}

setup_player_animations :: proc()
{
    it := engine.pool_iterator(players(engine.ctx_world()))
    for p, _ in engine.pool_next(&it) {
        for &ht, i in p.animations{
        	anim_key := fmt.tprintf("Anim%d", i)
         	tween.tween_register(anim_key, &ht)
        }
        break
    }
}

@(phase={key=Phase.Shutdown})
app_shutdown :: proc() {
    log.info("App Shutdown")
}

@(update={order=1})
tween_tick :: proc(dt: f32) {
    tween.tween_tick_running(dt, {})
}

