package editor

import "base:runtime"
import "core:slice"
import "core:strings"
import "core:strconv"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:sync"
import "core:thread"
import "core:time"
import im "haati:external/odin-imgui"
import "haati:editor/runconfig"
import "../engine"
import "../engine/log"
import "haati:editor/icons"
import "haati:editor/widgets"
import "haati:engine_editor/asset_pipeline"
import thm "haati:editor/theme"
import wnd "haati:editor/window"
import "menu"

// The toolbar's own vertical padding. Balanced breathing room around clean tonal pills.
TOOLBAR_PAD_Y :: 5

// One row of framed widgets plus the toolbar padding, from the live style and
// font so a theme's FramePadding or a font change never clips the buttons.
toolbar_height :: proc() -> f32 {
	return im.GetFrameHeight() + TOOLBAR_PAD_Y * 2
}

// Live-state play snapshot lives in library/ (never assets/): the AssetDB
// walk must not see it, or refresh would mint a guid for a transient file.
_PLAY_SCENE_SNAPSHOT_PATH :: "library/state_cache/play_scene_snapshot.scene"

_play_thread: ^thread.Thread
_play_proc_mu: sync.Mutex
_play_active_proc: os.Process
_play_has_proc: bool
_play_shutting_down: bool

// Which stage the play thread is in, so the toolbar can say "Compiling" for the
// several seconds of `odin build` instead of claiming the game is already
// running. Written by the play thread, read by the UI thread every frame —
// atomic because that is a cross-thread scalar, not because the two ever race
// for a decision.
Play_Phase :: enum i32 {
    Idle,
    Compiling,
    Packaging,
    Running,
}

_play_phase: Play_Phase
_pkg_last_result: i32 // 0 = none, 1 = ok, -1 = failed
_pkg_open_requested: bool
_pkg_initialized: bool
_pkg_save_scene_before_build: bool = true
_pkg_launch_after_build: bool = true
_pkg_include_console: bool = false
_pkg_name_buf:  [128]u8
_pkg_scene_buf: [260]u8
_pkg_out_buf:   [260]u8
_pkg_last_summary_buf: [320]u8

@(private = "file")
_sanitize_exe_stem :: proc(raw: string, allocator := context.temp_allocator) -> string {
    trimmed := strings.trim_space(raw)
    if trimmed == "" do return strings.clone("HaatiGame", allocator)
    b := strings.builder_make(context.temp_allocator)
    for r in trimmed {
        if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '_' || r == '-' {
            strings.write_rune(&b, r)
        } else if r == ' ' {
            strings.write_byte(&b, '_')
        }
    }
    res := strings.trim(strings.to_string(b), "_-")
    if res == "" do return strings.clone("HaatiGame", allocator)
    out, _ := strings.clone(res, allocator)
    return out
}

@(private = "file")
_sync_packager_defaults :: proc(force_scene := false) {
    need_scene := force_scene
    if !_pkg_initialized {
        _pkg_initialized = true
        def_name := "HaatiGame"
        if engine.has_active_project() {
            def_name = _sanitize_exe_stem(engine.active_project_name(), context.temp_allocator)
        }
        widgets.buf_set(_pkg_name_buf[:], def_name)

        if engine.has_active_project() {
            proj := engine.active_project_root()
            out_default, _ := filepath.join({proj, "builds", "dist"}, context.temp_allocator)
            out_norm, _ := strings.replace_all(out_default, "\\", "/", context.temp_allocator)
            widgets.buf_set(_pkg_out_buf[:], out_norm)
        } else {
            widgets.buf_set(_pkg_out_buf[:], "builds/dist")
        }
        need_scene = true
    }

    if need_scene || widgets.buf_str(_pkg_scene_buf[:]) == "" {
        if scene := engine.sm_scene_get_active(); scene != nil && len(scene.path) > 0 {
            norm, _ := strings.replace_all(scene.path, "\\", "/", context.temp_allocator)
            widgets.buf_set(_pkg_scene_buf[:], norm)
        } else {
            widgets.buf_set(_pkg_scene_buf[:], "assets/packaged_startup.scene")
        }
    }
}

@(menu_item={path="File/Package Standalone Game...", order=50, shortcut=""})
package_standalone_game_menu :: proc() {
    _sync_packager_defaults()
    _pkg_open_requested = true
}

// A run configuration = one Odin PROGRAM in a package's run_configs/ folder
// (docs/Plugins.md). The Play button compiles the selected one and runs it from
// the REPO ROOT with the scene snapshot path as its argument; the config builds
// and runs the game, forwarding that argument. Odin rather than sh because Odin
// is already a hard dependency, so configs work on every OS the editor does.
Run_Config :: struct {
    id:     string,  // "pkg/name" — persisted in editor_settings.run_config
    label:  cstring, // "pkg: name" — dropdown row
    source: string,  // repo-root-relative path to the config's .odin file
}

_run_configs: [dynamic]Run_Config

// Editor cwd is normalized to moonhug/, so packages sit at "packages" and
// config source paths get the "haati/" prefix back for the repo-root spawn.
_scan_run_configs :: proc() {
    for &rc in _run_configs {
        delete(rc.id)
        delete(rc.label)
        delete(rc.source)
    }
    clear(&_run_configs)

    pkgs_root := engine.engine_packages_dir(context.temp_allocator)
    if pkgs_root == "" do pkgs_root = "packages"
    pkgs_dir, err := os.open(pkgs_root)
    if err != nil do return
    defer os.close(pkgs_dir)
    pkgs, rerr := os.read_dir(pkgs_dir, -1, context.temp_allocator)
    if rerr != nil do return
    defer os.file_info_slice_delete(pkgs, context.temp_allocator)

    for pkg in pkgs {
        // Symlinked packages (samples installed via symlink) read as
        // .Symlink — follow them like every other package scan.
        if pkg.type != .Directory {
            full, _ := filepath.join({pkgs_root, pkg.name}, context.temp_allocator)
            if pkg.type != .Symlink || !os.is_dir(full) do continue
        }
        rc_path, _ := filepath.join({pkgs_root, pkg.name, "run_configs"}, context.temp_allocator)
        rc_dir, rc_err := os.open(rc_path)
        if rc_err != nil do continue
        defer os.close(rc_dir)
        files, f_err := os.read_dir(rc_dir, -1, context.temp_allocator)
        if f_err != nil do continue
        defer os.file_info_slice_delete(files, context.temp_allocator)
        for file in files {
            if file.type == .Directory || !strings.has_suffix(file.name, ".odin") do continue
            name := strings.trim_suffix(file.name, ".odin")
            append(&_run_configs, Run_Config{
                id     = fmt.aprintf("%s/%s", pkg.name, name),
                label  = fmt.caprintf("%s: %s", pkg.name, name),
                source = fmt.aprintf("haati/packages/%s/run_configs/%s", pkg.name, file.name),
            })
        }
    }
}

// Selected config, resolving the persisted id; empty selection prefers the
// debug config (call-stack capture for console logs), then the first.
_selected_run_config :: proc() -> ^Run_Config {
    for &rc in _run_configs {
        if rc.id == editor_settings.run_config do return &rc
    }
    for &rc in _run_configs {
        if strings.has_suffix(rc.id, "run_debug") do return &rc
    }
    if len(_run_configs) > 0 do return &_run_configs[0]
    return nil
}

_select_run_config :: proc(id: string) {
    if editor_settings.run_config != "" do delete(editor_settings.run_config, runtime.default_allocator())
    editor_settings.run_config = strings.clone(id, runtime.default_allocator())
}

// --- Composition -------------------------------------------------------------
//
// The toolbar is COMPOSED from registered items, not drawn by one proc:
//
//   @(toolbar={zone="center", order=0}) on proc()  -> a widget in that zone
//
// Three zones. Left starts at the window edge, center is centred on the bar,
// right ends at the window edge. Items sort by order inside a zone. Every
// control the editor ships is itself a registered item (simulate_view.odin and
// below), so a plugin's button and the Play button reach the bar the same way,
// and there is no built-in list that a package would have to be spliced into.
//
// Zone widths are measured by drawing the items once off-screen per frame, the
// way the view tab bar does (view_chrome.odin). An item therefore declares no
// width, but it should keep its own width state-independent (size a button
// slot to its widest glyph) or the zone shifts as it changes.

Toolbar_Zone :: enum { Left, Center, Right }

Toolbar_Item :: struct {
    zone:   Toolbar_Zone,
    draw:   proc(),
    order:  int,
    // The @(toolbar) that created the item, as rendered by the generator.
    // Shown in the item's tooltip with debug tooltips on.
    origin: string,
}

@(private = "file") _toolbar_items: [dynamic]Toolbar_Item

// Registered once at startup from view_chrome_generated.odin. Process-global,
// so never borrows the caller's allocator.
toolbar_add_item :: proc(zone: Toolbar_Zone, draw: proc(), order := 0, origin := "") {
    context.allocator = runtime.default_allocator()
    append(&_toolbar_items, Toolbar_Item{zone = zone, draw = draw, order = order, origin = origin})
}

toolbar_shutdown :: proc() {
    context.allocator = runtime.default_allocator()
    delete(_toolbar_items)
    _toolbar_items = nil
}

@(private = "file")
_toolbar_items_for :: proc(zone: Toolbar_Zone) -> []Toolbar_Item {
    out := make([dynamic]Toolbar_Item, context.temp_allocator)
    for it in _toolbar_items do if it.zone == zone && it.draw != nil do append(&out, it)
    slice.sort_by(out[:], proc(a, b: Toolbar_Item) -> bool { return a.order < b.order })
    return out[:]
}

// Draws a zone's items from where the cursor is. Items are separated by
// ItemSpacing, and each draws under its origin so debug tooltips can name the
// attribute that registered it.
@(private = "file")
_toolbar_draw_items :: proc(items: []Toolbar_Item) {
    for it, i in items {
        if i > 0 do im.SameLine(0, im.GetStyle().ItemSpacing.x)
        prev := widgets.ui_origin_push(it.origin)
        it.draw()
        widgets.ui_origin_pop(prev)
    }
}

@(private = "package")
_toolbar_measuring: bool

// Width of a zone, by drawing it once off-screen. Its own id scope, or every
// item exists twice under one id and imgui reports the conflict.
@(private = "file")
_toolbar_measure :: proc(items: []Toolbar_Item) -> f32 {
    if len(items) == 0 do return 0
    _toolbar_measuring = true
    defer _toolbar_measuring = false
    start := im.GetCursorPos()
    im.SetCursorPos(im.Vec2{-10000, start.y})
    im.PushID("##measure")
    im.BeginGroup()
    _toolbar_draw_items(items)
    im.EndGroup()
    w := im.GetItemRectSize().x
    im.PopID()
    im.SetCursorPos(start)
    return w
}

draw_tool_bar :: proc() {
    vp := im.GetMainViewport()
    p := thm.palette()
    im.SetNextWindowPos(vp.WorkPos, {}, {0, 0})
    im.SetNextWindowSize(im.Vec2{vp.WorkSize.x, toolbar_height()}, {})
    im.PushStyleVarImVec2(.WindowPadding, im.Vec2{im.GetStyle().WindowPadding.x, TOOLBAR_PAD_Y})
    im.PushStyleVar(.WindowBorderSize, 0)
    im.PushStyleColorImVec4(.WindowBg, p.bg_canvas)
    open := im.Begin("##ToolBar", nil, {.NoTitleBar, .NoResize, .NoMove, .NoScrollbar, .NoCollapse, .NoBringToFrontOnFocus, .NoNavFocus, .NoDocking})
    im.PopStyleColor()
    im.PopStyleVar(2)
    if !open {
        im.End()
        return
    }
    defer {
        // Crisp 1px hairline seam along bottom of toolbar (highlights in sim_running hue during Play)
        dl := im.GetWindowDrawList()
        wpos := im.GetWindowPos()
        wsz  := im.GetWindowSize()
        seam_col := sim_is_paused() ? p.status_warning : (sim_is_active() ? p.sim_running : p.border_subtle)
        seam_h: f32 = sim_is_active() ? 2.0 : 1.0
        im.DrawList_AddLine(dl, {wpos.x, wpos.y + wsz.y - 1}, {wpos.x + wsz.x, wpos.y + wsz.y - 1}, im.GetColorU32ImVec4(seam_col), seam_h)
        im.End()
    }

    style := im.GetStyle()
    avail := im.GetContentRegionAvail().x
    // GetContentRegionAvail is a WIDTH and SetCursorPosX takes a POSITION, so
    // the right edge is this start plus that width.
    content_x := im.GetCursorPosX()

    zones: [Toolbar_Zone][]Toolbar_Item
    widths: [Toolbar_Zone]f32
    for z in Toolbar_Zone {
        zones[z] = _toolbar_items_for(z)
        widths[z] = _toolbar_measure(zones[z])
    }

    // Center is centred on the bar, right ends at its edge. Both are clamped
    // to sit after whatever came before, so a narrow window degrades to "as
    // far along as fits" instead of overlapping.
    targets := [Toolbar_Zone]f32{
        .Left   = content_x,
        .Center = content_x + (avail - widths[.Center]) * 0.5,
        .Right  = content_x + avail - widths[.Right],
    }
    drew := false
    for z in Toolbar_Zone {
        if len(zones[z]) == 0 do continue
        x := targets[z]
        if drew {
            im.SameLine(0, 0)
            x = max(x, im.GetCursorPosX() + style.ItemSpacing.x)
        }
        im.SetCursorPosX(x)
        _toolbar_draw_items(zones[z])
        drew = true
    }
}

// --- The editor's own items ----------------------------------------------------
//
// Widths are state-independent: each button slot is sized to its widest glyph
// and the combo to its widest label, so the bar never shifts when a run starts
// or a config is picked.

MOD_HINT :: "\nAlt: dev run (no export), Shift: run last build, Alt+Shift: build only"
NO_CONFIGS :: cstring("No run configs")

// Explicit ### ids: the labels are icon-only, and imgui derives ids from
// labels, so a Simulate button showing the same glyph would share the id.
BUTTON_PLAY_TEXT :: cstring(icons.ICON_MD_RUN_CONFIG + "###RunConfigPlay")
BUTTON_SCENE_TEXT :: cstring(icons.ICON_MD_CONSTRUCTION + "###BuildRunCurrentScene")

_toolbar_button_size :: proc(label: cstring) -> im.Vec2 {
    style := im.GetStyle()
    // hide_text_after_double_hash: the ### id suffix is not drawn, so it must
    // not be measured either.
    size := im.CalcTextSize(label, nil, true, -1)
    size.x += style.FramePadding.x * 2
    size.y += style.FramePadding.y * 2
    return size
}

@(toolbar={zone="left", order=0})
_toolbar_inline_menus :: proc() {
    menu.draw_inline_menus(_toolbar_measuring)
}

// Standalone Game Packager (.exe + .pak + runtime DLLs) in the right toolbar cluster.
// Replaces the legacy internal `packages/*/run_configs/*.odin` selector.
@(toolbar={zone="right", order=5})
_toolbar_package_game :: proc() {
    p := thm.palette()
    phase := sync.atomic_load(&_play_phase)
    last_res := sync.atomic_load(&_pkg_last_result)

    phase_text := ""
    phase_col := p.text_muted
    switch phase {
    case .Packaging:
        phase_text = "(packaging...)"
        phase_col  = p.accent
    case .Compiling:
        phase_text = "(compiling...)"
        phase_col  = p.accent
    case .Running:
        phase_text = "(running...)"
        phase_col  = p.sim_running
    case .Idle:
        if last_res < 0 {
            phase_text = "(package failed)"
            phase_col  = im.Vec4{0.96, 0.36, 0.34, 1.0}
        }
    }
    if phase_text != "" {
        im.AlignTextToFramePadding()
        widgets.text_colored(phase_col, phase_text)
        im.SameLine(0, im.GetStyle().ItemSpacing.x)
    }

    if _pkg_open_requested && !_toolbar_measuring {
        _pkg_open_requested = false
        _sync_packager_defaults()
        im.OpenPopup("##toolbar_package_popup")
    }

    is_busy := phase != .Idle
    popup_open := !_toolbar_measuring && im.IsPopupOpen("##toolbar_package_popup", {})
    if widgets.toggle_button(
        icons.ICON_MD_DEPLOYED_CODE + " Package###ToolbarPackageBtn",
        is_busy || popup_open,
        {0, 0},
        p.accent_soft,
    ) {
        _sync_packager_defaults()
        im.OpenPopup("##toolbar_package_popup")
    }
    widgets.tooltip("Package Standalone Game (.exe + .pak + runtime DLLs)\nAlso available in File -> Package Standalone Game...")

    im.SetNextWindowSizeConstraints({420, 0}, {560, 640}, nil, nil)
    if im.BeginPopup("##toolbar_package_popup") {
        if im.IsWindowAppearing() {
            _sync_packager_defaults()
        }
        widgets.popup_header(icons.ICON_MD_DEPLOYED_CODE, "Package Standalone Game")
        im.TextDisabled("Builds an optimized standalone executable + packed .pak archive via mh package.")
        im.Spacing()

        im.AlignTextToFramePadding()
        im.TextUnformatted("Executable Name")
        im.SetNextItemWidth(-1)
        widgets.input_text_buf("##pkg_name", _pkg_name_buf[:])

        im.Spacing()
        im.AlignTextToFramePadding()
        im.TextUnformatted("Startup Scene")
        im.SameLine(im.GetContentRegionAvail().x - 102)
        if im.SmallButton("Use Active Scene") {
            _sync_packager_defaults(force_scene = true)
        }
        im.SetNextItemWidth(-1)
        widgets.input_text_buf("##pkg_scene", _pkg_scene_buf[:])

        im.Spacing()
        im.AlignTextToFramePadding()
        im.TextUnformatted("Output Folder")
        im.SetNextItemWidth(-1)
        widgets.input_text_buf("##pkg_out", _pkg_out_buf[:])

        im.Spacing()
        im.Separator()
        im.Checkbox("Save Active Scene Before Packaging", &_pkg_save_scene_before_build)
        widgets.tooltip("Saves your current live scene edits and refreshes library/catalog.json before packing the .pak archive.")
        im.Checkbox("Launch Standalone Game After Build", &_pkg_launch_after_build)
        im.Checkbox("Include Debug Console Window", &_pkg_include_console)
        widgets.tooltip("Keep standard stdout/stderr console attached on Windows instead of -subsystem:windows.")

        summary := widgets.buf_str(_pkg_last_summary_buf[:])
        if summary != "" || is_busy {
            im.Spacing()
            im.Separator()
            if is_busy {
                widgets.text_coloredf(p.accent, "%s  Packaging / running standalone build... (see Output log)", icons.ICON_MD_DEPLOYED_CODE)
            } else if last_res > 0 {
                widgets.text_coloredf({0.25, 0.90, 0.52, 1.0}, "Built: %s", summary)
            } else if last_res < 0 {
                widgets.text_coloredf({0.96, 0.36, 0.34, 1.0}, "%s  %s", icons.ICON_MD_ERROR, summary)
            }
        }

        im.Spacing()
        im.Separator()
        im.BeginDisabled(is_busy)
        btn_lbl: cstring = _pkg_launch_after_build \
            ? icons.ICON_MD_ROCKET_LAUNCH + "  Build & Launch Standalone" \
            : icons.ICON_MD_DEPLOYED_CODE + "  Build Standalone (.exe + .pak)"
        if widgets.button_colored(btn_lbl, p.accent, {260, 0}) {
            start_standalone_package_build(_pkg_launch_after_build)
        }
        im.EndDisabled()
        im.SameLine()
        if im.Button("Output Log", {-1, 0}) {
            menu.show_output = true
            wnd.open(icons.TITLE_OUTPUT)
        }
        im.EndPopup()
    }
}

// Quick Antigravity Theme & Density Switcher in the main toolbar.
@(toolbar={zone="right", order=15})
_toolbar_theme_quick_picker :: proc() {
    if im.Button(icons.ICON_MD_PALETTE + "###ToolbarThemeBtn", _toolbar_button_size(BUTTON_PLAY_TEXT)) {
        im.OpenPopup("##toolbar_theme_popup")
    }
    widgets.tooltip(fmt.ctprintf("Editor Theme: %s\nClick to switch theme or open Visuals Studio", thm.display_name(thm.active())))

    if im.BeginPopup("##toolbar_theme_popup") {
        p := thm.palette()
        im.TextColored(p.accent, icons.ICON_MD_PALETTE + "  Theme")
        im.Separator()
        for t in thm.Theme_Id {
            tp := thm.preset_palette(t)
            im.ColorButton(fmt.ctprintf("##sw_%d", int(t)), tp.accent, {.NoTooltip, .NoDragDrop}, {12, 12})
            im.SameLine(0, 6)
            if im.MenuItem(thm.display_name(t), nil, thm.active() == t) {
                menu.set_theme(t)
            }
        }
        im.Separator()
        im.TextDisabled("Density")
        if im.MenuItem("Compact", nil, thm.density() == .Compact) do thm.set_density(.Compact)
        if im.MenuItem("Clean (Antigravity)", nil, thm.density() == .Clean) do thm.set_density(.Clean)
        if im.MenuItem("Spacious", nil, thm.density() == .Spacious) do thm.set_density(.Spacious)
        im.Separator()
        if im.MenuItem(icons.ICON_MD_TUNE + "  Themes & Visuals Studio...") {
            wnd.open("editor_visuals")
        }
        im.EndPopup()
    }
}

// Relaunch: rebuild and restart the editor the way it was started
// (editor/relaunch.odin). The separator keeps it apart from the run configs,
// which build and run the GAME. Last in the zone, so it is the far-right item.
@(toolbar={zone="right", order=20})
_toolbar_relaunch :: proc() {
    im.SeparatorEx({.Vertical})
    im.SameLine(0, im.GetStyle().ItemSpacing.x)
    pending := relaunch_pending()
    im.BeginDisabled(pending)
    if im.Button(icons.ICON_MD_REFRESH, _toolbar_button_size(BUTTON_PLAY_TEXT)) do relaunch_request()
    im.EndDisabled()
    widgets.tooltip(
        pending \
            ? fmt.ctprintf("Relaunch Editor\nbuilding: %s", relaunch_command()) \
            : fmt.ctprintf("Relaunch Editor\n%s", relaunch_command()),
        im.HoveredFlags_AllowWhenDisabled)
}

RunPlayData :: struct {
    alloc:          mem.Allocator,
    run_dir:        string,
    launch_dir:     string,
    is_package_job: bool,
    build_command:  []string, // compile the run config or run `mh package`
    run_command:    []string, // then execute it (or launch packaged standalone exe)
}

_destroy_run_play_data :: proc(data: ^RunPlayData) {
    a := data.alloc
    delete(data.run_dir, a)
    if data.launch_dir != "" do delete(data.launch_dir, a)
    _delete_command(data.build_command, a)
    _delete_command(data.run_command, a)
    free(data, a)
}

// Commands cross a thread boundary and outlive the frame that built them, so
// every element is owned rather than borrowed from temp storage.
@(private="file")
_clone_command :: proc(parts: []string, a: mem.Allocator) -> []string {
    out, err := make([]string, len(parts), a)
    if err != nil do return nil
    for p, i in parts {
        out[i], _ = strings.clone(p, a)
    }
    return out
}

@(private="file")
_delete_command :: proc(cmd: []string, a: mem.Allocator) {
    for s in cmd do delete(s, a)
    delete(cmd, a)
}

// Runs one child to completion on the given pipe write-ends, returning its exit
// code (negative when it never started).
@(private="file")
_run_child :: proc(run_dir: string, command: []string, out_w, err_w: ^os.File) -> int {
    sync.mutex_lock(&_play_proc_mu)
    shutting_down := _play_shutting_down
    sync.mutex_unlock(&_play_proc_mu)
    if shutting_down do return -1

    process, err := os.process_start({
        working_dir = run_dir,
        command     = command,
        stdout      = out_w,
        stderr      = err_w,
    })
    if err != nil {
        output_view_append_line(fmt.tprintf("run error: %v (%v)", err, command))
        return -1
    }

    sync.mutex_lock(&_play_proc_mu)
    if _play_shutting_down {
        sync.mutex_unlock(&_play_proc_mu)
        _ = os.process_kill(process)
        _, _ = os.process_wait(process)
        return -1
    }
    _play_active_proc = process
    _play_has_proc = true
    sync.mutex_unlock(&_play_proc_mu)

    for {
        sync.mutex_lock(&_play_proc_mu)
        if _play_shutting_down && _play_has_proc {
            _ = os.process_kill(process)
        }
        state, wait_err := os.process_wait(process, 20 * time.Millisecond)
        if wait_err == os.General_Error.Timeout {
            sync.mutex_unlock(&_play_proc_mu)
            continue
        }
        _play_has_proc = false
        _play_active_proc = {}
        sync.mutex_unlock(&_play_proc_mu)
        if wait_err != nil {
            output_view_append_line(fmt.tprintf("--- wait error: %v ---", wait_err))
            return -1
        }
        return state.exit_code
    }
}

_run_play_thread_proc :: proc(user_data: rawptr) {
    data := (^RunPlayData)(user_data)
    a := data.alloc
    run_dir := data.run_dir
    launch_dir := data.launch_dir
    is_package_job := data.is_package_job
    build_command := data.build_command
    run_command := data.run_command
    free(data, a)
    defer delete(run_dir, a)
    defer if launch_dir != "" do delete(launch_dir, a)
    defer _delete_command(build_command, a)
    defer _delete_command(run_command, a)
    // Every exit path clears the phase, including the pipe failures below.
    defer sync.atomic_store(&_play_phase, Play_Phase.Idle)

    context.allocator = runtime.default_allocator()
    defer free_all(context.temp_allocator)

    // Ephemeral run_config_* binaries are removed before & after launch;
    // packaged standalone executables (`is_package_job`) are shipping artifacts and must persist!
    config_exe := (!is_package_job && len(run_command) > 0) ? run_command[0] : ""
    if config_exe != "" do os.remove(config_exe)
    defer if config_exe != "" do os.remove(config_exe)

    stdout_r, stdout_w, stdout_err := os.pipe()
    if stdout_err != nil {
        output_view_append_line("Failed to create stdout pipe")
        return
    }
    defer os.close(stdout_r)

    stderr_r, stderr_w, stderr_err := os.pipe()
    if stderr_err != nil {
        os.close(stdout_w)
        output_view_append_line("Failed to create stderr pipe")
        return
    }
    defer os.close(stderr_r)

    // BOTH streams drain on their own threads, for the whole session and across
    // both children. Two reasons, and each alone would force it:
    //   - waiting on a child while nothing reads its pipe deadlocks the moment
    //     the child fills the buffer, and an `odin build` error page easily does.
    //   - alternating BLOCKING reads on one thread starve stdout whenever stderr
    //     is silent, which used to make app logs arrive in late bursts.
    // output_view_append is mutex-guarded and log.intake_remote is queued, so
    // both readers are safe off the main thread.
    stderr_thread := thread.create_and_start_with_poly_data(stderr_r, proc(fd: ^os.File) {
        context.allocator = runtime.default_allocator()
        defer free_all(context.temp_allocator)
        buf: [4096]byte
        for {
            free_all(context.temp_allocator)
            n, read_err := os.read(fd, buf[:])
            if n > 0 {
                output_view_append(nil, buf[:n])
            }
            if read_err != nil || n == 0 do return
        }
    })
    if stderr_thread == nil {
        os.close(stdout_w)
        os.close(stderr_w)
        output_view_append_line("Failed to start stderr reader thread")
        return
    }

    // stdout is consumed line-wise: the app's mh_log prints a machine-tagged
    // format that routes into the editor console, untagged lines go to Output.
    stdout_thread := thread.create_and_start_with_poly_data(stdout_r, proc(fd: ^os.File) {
        context.allocator = runtime.default_allocator()
        defer free_all(context.temp_allocator)
        linebuf := make([dynamic]byte)
        defer delete(linebuf)
        buf: [4096]byte
        for {
            free_all(context.temp_allocator)
            n, read_err := os.read(fd, buf[:])
            if n > 0 {
                _play_consume_stdout(&linebuf, buf[:n])
            }
            if read_err != nil || n == 0 {
                if len(linebuf) > 0 {
                    _play_dispatch_line(string(linebuf[:]))
                }
                return
            }
        }
    })
    if stdout_thread == nil {
        os.close(stdout_w)
        os.close(stderr_w)
        thread.join(stderr_thread)
        thread.destroy(stderr_thread)
        output_view_append_line("Failed to start stdout reader thread")
        return
    }

    // Compile the run config, then run it. A config that fails to compile never
    // launches, and its diagnostics are already in the console by then.
    //
    // The config itself builds the game before launching it, so Running covers
    // that second compile too — the editor cannot see where one ends and the
    // other begins without the config reporting it.
    code := _run_child(run_dir, build_command, stdout_w, stderr_w)
    build_ok := code == 0
    if is_package_job {
        sync.atomic_store(&_pkg_last_result, build_ok ? 1 : -1)
        if !build_ok {
            widgets.buf_set(_pkg_last_summary_buf[:], fmt.tprintf("Packaging failed (exit code %d) — check Output Log", code))
        }
    }
    if build_ok && len(run_command) > 0 {
        sync.atomic_store(&_play_phase, Play_Phase.Running)
        child_dir := launch_dir if launch_dir != "" else run_dir
        code = _run_child(child_dir, run_command, stdout_w, stderr_w)
    }

    // Dropping the parent's write ends is what gives the readers EOF. Join
    // before reporting so the exit line lands after the output it describes.
    os.close(stdout_w)
    os.close(stderr_w)
    thread.join(stdout_thread)
    thread.destroy(stdout_thread)
    thread.join(stderr_thread)
    thread.destroy(stderr_thread)

    if build_ok {
        if is_package_job && len(run_command) == 0 {
            output_view_append_line("--- standalone game packaged successfully ---")
        } else {
            output_view_append_line(fmt.tprintf("--- exit code %d ---", code))
        }
    } else if is_package_job {
        output_view_append_line(fmt.tprintf("--- standalone packaging failed (exit code %d) ---", code))
    } else {
        output_view_append_line(fmt.tprintf("--- run config failed to build (exit code %d) ---", code))
    }
}

// Append a stdout chunk and dispatch every complete line in the buffer.
_play_consume_stdout :: proc(linebuf: ^[dynamic]byte, chunk: []byte) {
    append(linebuf, ..chunk)
    for {
        nl := -1
        for b, i in linebuf {
            if b == '\n' {
                nl = i
                break
            }
        }
        if nl < 0 do break
        _play_dispatch_line(string(linebuf[:nl]))
        remove_range(linebuf, 0, nl + 1)
    }
}

// Tagged mh_log lines become console entries (via the thread-safe intake
// queue); everything else goes to the Output view.
_play_dispatch_line :: proc(line: string) {
    l := line
    if len(l) > 0 && l[len(l)-1] == '\r' {
        l = l[:len(l)-1]
    }
    if strings.has_prefix(l, log.STDOUT_TAG) {
        rest := l[len(log.STDOUT_TAG):]
        parts := strings.split_n(rest, "|", 7, context.temp_allocator)
        if len(parts) == 7 {
            lvl_i, lvl_ok := strconv.parse_int(parts[0])
            t_ns, _ := strconv.parse_i64(parts[1]) // 0 on failure -> intake stamps now()
            line_no, line_ok := strconv.parse_int(parts[3])
            if lvl_ok && line_ok && lvl_i >= 0 && lvl_i <= int(max(log.Level)) {
                // Stack field: frames joined by STACK_SEP; empty when the app
                // wasn't a debug build.
                frames: []string
                if parts[5] != "" {
                    frames = strings.split(parts[5], log.STACK_SEP, context.temp_allocator)
                }
                log.intake_remote(log.Level(lvl_i), time.Time{_nsec = t_ns}, parts[2], line_no, parts[4], parts[6], frames)
                return
            }
        }
    }
    output_view_append_line(l)
}

// Compiles the given run config (an Odin program, see Run_Config) and runs it —
// bare for Play (the config's own scene), with the live-scene snapshot path for
// the Build button. `id` only names the config binary, so two packages can each
// ship a run.odin without colliding.
// Toolbar modifier state at click time, forwarded to the config as flags the
// rc procs honor (runconfig.FLAGS): plain = build, export, run the export.
Run_Mode :: enum {
	Build_And_Run,
	Dev,        // Alt: build, run against the live library catalog, no export
	Run_Only,   // Shift: run the last build, no compile, no staging
	Build_Only, // Alt+Shift: build and stage, no run
}

_run_mode_from_modifiers :: proc() -> Run_Mode {
	io := im.GetIO()
	if io.KeyAlt && io.KeyShift do return .Build_Only
	if io.KeyAlt do return .Dev
	if io.KeyShift do return .Run_Only
	return .Build_And_Run
}

run_app_play :: proc(id: string, source: string, with_current_scene := false, mode := Run_Mode.Build_And_Run) {
    if _play_thread != nil && !thread.is_done(_play_thread) {
        return
    }
    if _play_thread != nil {
        thread.join(_play_thread)
        thread.destroy(_play_thread)
        _play_thread = nil
    }
    console_clear_on_play()
    // Configs run from the REPO ROOT — the one canonical build cwd.
    // The app normalizes its own runtime cwd back to haati/.
    repo_root := engine.resolve_repo_root(context.temp_allocator)

    // Config binaries sit in builds/ beside the game binaries they produce.
    // Always rebuilt, so there is no staleness to invalidate and nothing to
    // clean up. -file compiles the single config source, -ignore-unknown-
    // attributes lets a config import engine or editor packages.
    safe_id, _ := strings.replace_all(id, "/", "_", context.temp_allocator)
    config_exe := fmt.tprintf("builds/run_config_%s%s", safe_id, runconfig.EXE_SUFFIX)
    odin_exe := engine.resolve_odin_binary(context.temp_allocator)
    build_parts := []string{
        odin_exe, "build", source, "-file",
        "-ignore-unknown-attributes", "-collection:haati=haati", "-collection:moonhug=haati",
        fmt.tprintf("-out:%s", config_exe),
    }

    // The binary to RUN must be an absolute path. os.process_start resolves
    // command[0] in the PARENT, before the child chdir's to working_dir: a bare
    // name goes through PATH, but anything containing a '/' is opened relative to
    // the EDITOR's cwd (moonhug/), not the repo root. Only `odin` and `sh` got
    // away with being relative, because PATH resolved them.
    config_exe_abs, _ := filepath.join({repo_root, config_exe}, context.temp_allocator)

    // The Play button passes NOTHING: a run config works with its own pinned
    // scene, so its build reproduces bare launches exactly. The Build button
    // passes the LIVE scene state (a snapshot of the in-memory scene written
    // outside assets/, so refresh never mints a guid for it) — unsaved edits
    // run as-is, like Unity entering play mode with a dirty scene. The rc run
    // procs forward it to the game; nested prefabs still resolve by guid.
    run_parts := make([dynamic]string, context.temp_allocator)
    append(&run_parts, config_exe_abs)
    if with_current_scene {
        if scene := engine.sm_scene_get_active(); scene != nil {
            play_path := scene.path
            if snapshot, sok := engine.scene_serialize(scene); sok {
                defer delete(snapshot)
                os.make_directory("library") // library/ is gitignored; fresh clones lack it
                os.make_directory("library/state_cache")
                if os.write_entire_file(_PLAY_SCENE_SNAPSHOT_PATH, snapshot) == nil {
                    play_path = _PLAY_SCENE_SNAPSHOT_PATH
                }
            }
            if len(play_path) > 0 do append(&run_parts, play_path)
        }
    }
    switch mode {
    case .Dev:        append(&run_parts, "--dev")
    case .Build_Only: append(&run_parts, "--build-only")
    case .Run_Only:   append(&run_parts, "--run-only")
    case .Build_And_Run:
    }

    pa := runtime.default_allocator()
    data, derr := new(RunPlayData, pa)
    if derr != nil {
        return
    }
    data.alloc = pa
    rd, cerr := strings.clone(repo_root, pa)
    if cerr != nil {
        free(data, pa)
        return
    }
    data.run_dir = rd
    data.build_command = _clone_command(build_parts, pa)
    data.run_command = _clone_command(run_parts[:], pa)
    if data.build_command == nil || data.run_command == nil {
        _destroy_run_play_data(data)
        return
    }

    // Set before the spawn, not inside the thread, so there is no frame where the
    // thread is alive but the toolbar still reads Idle.
    sync.atomic_store(&_play_phase, Play_Phase.Compiling)
    _play_thread = thread.create_and_start_with_data(data, _run_play_thread_proc)
    if _play_thread == nil {
        sync.atomic_store(&_play_phase, Play_Phase.Idle)
        _destroy_run_play_data(data)
    }
}

start_standalone_package_build :: proc(launch_after := true) {
    if _play_thread != nil && !thread.is_done(_play_thread) {
        return
    }
    if _play_thread != nil {
        thread.join(_play_thread)
        thread.destroy(_play_thread)
        _play_thread = nil
    }
    _sync_packager_defaults()
    console_clear_on_play()
    output_view_clear()

    repo_root := engine.resolve_repo_root(context.temp_allocator)
    odin_exe  := engine.resolve_odin_binary(context.temp_allocator)

    app_name := _sanitize_exe_stem(widgets.buf_str(_pkg_name_buf[:]), context.temp_allocator)
    widgets.buf_set(_pkg_name_buf[:], app_name)

    scene_rel := strings.trim_space(widgets.buf_str(_pkg_scene_buf[:]))
    if scene_rel == "" {
        scene_rel = "assets/packaged_startup.scene"
        widgets.buf_set(_pkg_scene_buf[:], scene_rel)
    }

    if _pkg_save_scene_before_build {
        if scene := engine.sm_scene_get_active(); scene != nil {
            save_target := scene.path
            if len(save_target) == 0 {
                save_target = scene_rel
            }
            if len(save_target) > 0 {
                {
                    prev_a := context.allocator
                    context.allocator = context.temp_allocator
                    dir := filepath.dir(save_target)
                    context.allocator = prev_a
                    if len(dir) > 0 && dir != "." {
                        os.make_directory_all(dir)
                    }
                }
                engine.scene_save(scene, save_target)
                asset_pipeline.asset_db_refresh_async()
                if widgets.buf_str(_pkg_scene_buf[:]) == "" || scene.path == save_target {
                    norm_s, _ := strings.replace_all(save_target, "\\", "/", context.temp_allocator)
                    scene_rel = norm_s
                    widgets.buf_set(_pkg_scene_buf[:], norm_s)
                }
            }
        }
    }

    out_raw := strings.trim_space(widgets.buf_str(_pkg_out_buf[:]))
    if out_raw == "" {
        out_raw = "builds/dist"
        widgets.buf_set(_pkg_out_buf[:], out_raw)
    }
    out_abs := out_raw
    if !filepath.is_abs(out_abs) {
        base_dir := engine.active_project_root() if engine.has_active_project() else repo_root
        out_abs, _ = filepath.join({base_dir, out_raw}, context.temp_allocator)
    }
    out_abs_norm, _ := strings.replace_all(out_abs, "\\", "/", context.temp_allocator)

    pkg_cmd := make([dynamic]string, context.temp_allocator)
    append(&pkg_cmd,
        odin_exe, "run", "tools/mh", "--", "package",
        fmt.tprintf("--out=%s", out_abs_norm),
        fmt.tprintf("--name=%s", app_name),
        fmt.tprintf("--scene=%s", scene_rel),
    )
    if engine.has_active_project() {
        proj_norm, _ := strings.replace_all(engine.active_project_root(), "\\", "/", context.temp_allocator)
        append(&pkg_cmd, fmt.tprintf("--project=%s", proj_norm))
    }
    if _pkg_include_console {
        append(&pkg_cmd, "--console")
    }

    exe_abs, _ := filepath.join({out_abs, fmt.tprintf("%s%s", app_name, runconfig.EXE_SUFFIX)}, context.temp_allocator)
    exe_disp, _ := strings.replace_all(exe_abs, "\\", "/", context.temp_allocator)
    widgets.buf_set(_pkg_last_summary_buf[:], fmt.tprintf("%s + %s.pak", exe_disp, app_name))
    output_view_append_line(fmt.tprintf("[Packager] Building standalone game -> %s", exe_disp))

    run_parts := make([dynamic]string, context.temp_allocator)
    if launch_after {
        append(&run_parts, exe_abs)
    }

    pa := runtime.default_allocator()
    data, derr := new(RunPlayData, pa)
    if derr != nil do return
    data.alloc = pa
    data.is_package_job = true
    rd, cerr := strings.clone(repo_root, pa)
    if cerr != nil {
        free(data, pa)
        return
    }
    ld, lerr := strings.clone(out_abs, pa)
    if lerr != nil {
        delete(rd, pa)
        free(data, pa)
        return
    }
    data.run_dir = rd
    data.launch_dir = ld
    data.build_command = _clone_command(pkg_cmd[:], pa)
    data.run_command = _clone_command(run_parts[:], pa)
    if data.build_command == nil || data.run_command == nil {
        _destroy_run_play_data(data)
        return
    }

    sync.atomic_store(&_pkg_last_result, 0)
    sync.atomic_store(&_play_phase, Play_Phase.Packaging)
    _play_thread = thread.create_and_start_with_data(data, _run_play_thread_proc)
    if _play_thread == nil {
        sync.atomic_store(&_play_phase, Play_Phase.Idle)
        _destroy_run_play_data(data)
    }
}

join_play_thread :: proc() {
    sync.mutex_lock(&_play_proc_mu)
    _play_shutting_down = true
    if _play_has_proc {
        _ = os.process_kill(_play_active_proc)
    }
    sync.mutex_unlock(&_play_proc_mu)
    if _play_thread != nil {
        thread.join(_play_thread)
        thread.destroy(_play_thread)
        _play_thread = nil
    }
    sync.mutex_lock(&_play_proc_mu)
    _play_has_proc = false
    _play_active_proc = {}
    _play_shutting_down = false
    sync.mutex_unlock(&_play_proc_mu)
}
