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
_pkg_name_buf:    [128]u8
_pkg_scene_buf:   [260]u8
_pkg_out_buf:     [260]u8
_pkg_title_buf:   [128]u8
_pkg_ver_buf:     [64]u8
_pkg_company_buf: [128]u8
_pkg_bundle_buf:  [160]u8
_pkg_icon_buf:    [260]u8
_pkg_summary_mu:       sync.Mutex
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
            if m, mok := engine.project_read_manifest(proj, context.temp_allocator); mok {
                widgets.buf_set(_pkg_title_buf[:],   m.window_title != "" ? m.window_title : m.name)
                widgets.buf_set(_pkg_ver_buf[:],     m.version != "" ? m.version : "0.1.0")
                widgets.buf_set(_pkg_company_buf[:], m.company)
                widgets.buf_set(_pkg_bundle_buf[:],  m.bundle_id)
                widgets.buf_set(_pkg_icon_buf[:],    m.icon)
            } else {
                widgets.buf_set(_pkg_title_buf[:],   def_name)
                widgets.buf_set(_pkg_ver_buf[:],     "0.1.0")
                widgets.buf_set(_pkg_company_buf[:], "")
                widgets.buf_set(_pkg_bundle_buf[:],  "")
                widgets.buf_set(_pkg_icon_buf[:],    "")
            }
        } else {
            widgets.buf_set(_pkg_out_buf[:],     "builds/dist")
            widgets.buf_set(_pkg_title_buf[:],   def_name)
            widgets.buf_set(_pkg_ver_buf[:],     "0.1.0")
            widgets.buf_set(_pkg_company_buf[:], "")
            widgets.buf_set(_pkg_bundle_buf[:],  "")
            widgets.buf_set(_pkg_icon_buf[:],    "")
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

@(private = "file")
_save_packager_manifest_meta :: proc() {
    if !engine.has_active_project() do return
    proj := engine.active_project_root(context.temp_allocator)
    m, ok := engine.project_read_manifest(proj, context.temp_allocator)
    if !ok {
        m.name = engine.active_project_name(context.temp_allocator)
    }
    m.window_title = strings.trim_space(widgets.buf_str(_pkg_title_buf[:]))
    m.version      = strings.trim_space(widgets.buf_str(_pkg_ver_buf[:]))
    m.company      = strings.trim_space(widgets.buf_str(_pkg_company_buf[:]))
    m.bundle_id    = strings.trim_space(widgets.buf_str(_pkg_bundle_buf[:]))
    m.icon         = strings.trim_space(widgets.buf_str(_pkg_icon_buf[:]))
    _ = engine.project_write_manifest(proj, m)
}

@(menu_item={path="File/Package Standalone Game...", order=50, shortcut=""})
package_standalone_game_menu :: proc() {
    _sync_packager_defaults()
    _pkg_open_requested = true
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
    if _toolbar_items.allocator.procedure == nil {
        _toolbar_items = make([dynamic]Toolbar_Item, 0, 16, runtime.default_allocator())
    }
    append(&_toolbar_items, Toolbar_Item{zone = zone, draw = draw, order = order, origin = origin})
}

toolbar_shutdown :: proc() {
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

// Reference icon button size shared by icon-only toolbar buttons.
BUTTON_PLAY_TEXT :: cstring(icons.ICON_MD_RUN_CONFIG + "###RunConfigPlay")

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
    clicked_pkg := widgets.toggle_button(
        icons.ICON_MD_DEPLOYED_CODE + " Package###ToolbarPackageBtn",
        is_busy || popup_open,
        {0, 0},
        p.accent_soft,
    )
    if _toolbar_measuring do return
    pkg_btn_max := im.GetItemRectMax()
    if clicked_pkg && !popup_open {
        _sync_packager_defaults()
        im.OpenPopup("##toolbar_package_popup")
    }
    if !popup_open && !im.IsPopupOpen("##toolbar_package_popup") {
        widgets.tooltip("Package Standalone Game (.exe + .pak + runtime DLLs)\nAlso available in File -> Package Standalone Game...")
    }

    if vp := im.GetMainViewport(); vp != nil {
        im.SetNextWindowViewport(vp.ID_)
    }
    im.SetNextWindowPos({pkg_btn_max.x, pkg_btn_max.y + 4.0}, .Always, {1.0, 0.0})
    im.SetNextWindowSizeConstraints({420, 0}, {560, 640}, nil, nil)
    if im.BeginPopup("##toolbar_package_popup") {
        if im.IsWindowAppearing() {
            _sync_packager_defaults()
        }
        widgets.popup_header(icons.ICON_MD_DEPLOYED_CODE, "Package Standalone Game")
        im.TextDisabled("Builds an optimized standalone executable + packed .pak archive via haati package.")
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
        if im.CollapsingHeader("App Identity, Version & Icon") {
            meta_commit := false
            im.AlignTextToFramePadding()
            im.TextUnformatted("Window Title")
            im.SetNextItemWidth(-1)
            widgets.input_text_buf("##pkg_title", _pkg_title_buf[:])
            if im.IsItemDeactivatedAfterEdit() do meta_commit = true

            im.AlignTextToFramePadding()
            im.TextUnformatted("Version (e.g. 0.1.0)")
            im.SetNextItemWidth(-1)
            widgets.input_text_buf("##pkg_ver", _pkg_ver_buf[:])
            if im.IsItemDeactivatedAfterEdit() do meta_commit = true

            im.AlignTextToFramePadding()
            im.TextUnformatted("Company / Publisher")
            im.SetNextItemWidth(-1)
            widgets.input_text_buf("##pkg_company", _pkg_company_buf[:])
            if im.IsItemDeactivatedAfterEdit() do meta_commit = true

            im.AlignTextToFramePadding()
            im.TextUnformatted("Bundle / App ID (e.g. com.studio.game)")
            im.SetNextItemWidth(-1)
            widgets.input_text_buf("##pkg_bundle", _pkg_bundle_buf[:])
            if im.IsItemDeactivatedAfterEdit() do meta_commit = true

            im.AlignTextToFramePadding()
            im.TextUnformatted("App Icon (.png or .ico, project-relative)")
            im.SetNextItemWidth(-1)
            widgets.input_text_buf("##pkg_icon", _pkg_icon_buf[:])
            if im.IsItemDeactivatedAfterEdit() do meta_commit = true
            widgets.tooltip("Embedded into the Windows .exe resource, runtime window/taskbar icon, macOS bundle, and Linux .desktop launcher.")

            if meta_commit && engine.has_active_project() {
                _save_packager_manifest_meta()
            }
        }

        im.Spacing()
        im.Separator()
        im.Checkbox("Save Active Scene Before Packaging", &_pkg_save_scene_before_build)
        widgets.tooltip("Saves your current live scene edits and refreshes library/catalog.bin before packing the .pak archive.")
        im.Checkbox("Launch Standalone Game After Build", &_pkg_launch_after_build)
        im.Checkbox("Include Debug Console Window", &_pkg_include_console)
        widgets.tooltip("Keep standard stdout/stderr console attached on Windows instead of -subsystem:windows.")

        summary_local: [320]u8
        sync.mutex_lock(&_pkg_summary_mu)
        summary_local = _pkg_last_summary_buf
        sync.mutex_unlock(&_pkg_summary_mu)
        summary := widgets.buf_str(summary_local[:])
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
        sim_blocking := sim_is_active()
        if sim_blocking {
            widgets.text_coloredf({0.95, 0.72, 0.22, 1.0}, "%s  Stop Play Mode before packaging.", icons.ICON_MD_WARNING)
        }
        im.BeginDisabled(is_busy || sim_blocking)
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
            wnd.request_focus_by_title(icons.TITLE_OUTPUT)
        }
        im.EndPopup()
    }
}

// Quick Antigravity Theme & Density Switcher in the main toolbar.
@(toolbar={zone="right", order=15})
_toolbar_theme_quick_picker :: proc() {
    slot := _toolbar_button_size(BUTTON_PLAY_TEXT)
    if _toolbar_measuring {
        im.Dummy(slot)
        return
    }
    was_open := im.IsPopupOpen("##toolbar_theme_popup")
    clicked  := widgets.icon_button_centered(icons.ICON_MD_PALETTE, "###ToolbarThemeBtn", slot)
    btn_max  := im.GetItemRectMax()
    if clicked && !was_open {
        im.OpenPopup("##toolbar_theme_popup")
    }
    if !was_open && !im.IsPopupOpen("##toolbar_theme_popup") {
        widgets.tooltip(fmt.ctprintf("Editor Theme: %s\nClick to switch theme or open Visuals Studio", thm.display_name(thm.active())))
    }

    // Pin inside the main viewport and right-align cleanly below the toolbar button so
    // ImGui never creates/destroys a transient secondary OS viewport or jumps on Frame 2.
    if vp := im.GetMainViewport(); vp != nil {
        im.SetNextWindowViewport(vp.ID_)
    }
    im.SetNextWindowPos({btn_max.x, btn_max.y + 4.0}, .Always, {1.0, 0.0})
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
        if im.MenuItem("Clean (Default)", nil, thm.density() == .Clean) do thm.set_density(.Clean)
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
    if widgets.icon_button_centered(icons.ICON_MD_REFRESH, "###ToolbarRelaunchBtn", _toolbar_button_size(BUTTON_PLAY_TEXT)) do relaunch_request()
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
        env         = engine.env_with_bundled_odin_root(),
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
            msg := fmt.tprintf("Packaging failed (exit code %d) — check Output Log", code)
            sync.mutex_lock(&_pkg_summary_mu)
            widgets.buf_set(_pkg_last_summary_buf[:], msg)
            sync.mutex_unlock(&_pkg_summary_mu)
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

start_standalone_package_build :: proc(launch_after := true) {
    if sim_is_active() {
        log.warning("[Packager] Cannot package standalone game while Play Mode is active — stop simulation first.")
        output_view_append_line("[Packager] Blocked: stop Play Mode before packaging so runtime simulation state is never saved over your scene.")
        return
    }
    if _play_thread != nil && !thread.is_done(_play_thread) {
        return
    }
    if _play_thread != nil {
        thread.join(_play_thread)
        thread.destroy(_play_thread)
        _play_thread = nil
    }
    _sync_packager_defaults()
    if engine.has_active_project() {
        _save_packager_manifest_meta()
    }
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

    if _pkg_save_scene_before_build && !sim_is_active() {
        if scene := engine.sm_scene_get_active(); scene != nil {
            save_target := scene.path
            if len(save_target) == 0 {
                save_target = scene_rel
            }
            if len(save_target) > 0 && engine.path_is_writable_in_active_project(save_target) {
                {
                    prev_a := context.allocator
                    context.allocator = context.temp_allocator
                    dir := filepath.dir(save_target)
                    context.allocator = prev_a
                    if len(dir) > 0 && dir != "." {
                        os.make_directory_all(dir)
                    }
                }
                if engine.scene_save(scene, save_target) {
                    asset_pipeline.asset_db_refresh_async()
                    if widgets.buf_str(_pkg_scene_buf[:]) == "" || scene.path == save_target {
                        norm_s, _ := strings.replace_all(save_target, "\\", "/", context.temp_allocator)
                        scene_rel = norm_s
                        widgets.buf_set(_pkg_scene_buf[:], norm_s)
                    }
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
    if cli_bin, cli_ok := _cached_haati_cli(repo_root, context.temp_allocator); cli_ok {
        append(&pkg_cmd, cli_bin, "package")
    } else {
        append(&pkg_cmd, odin_exe, "run", "tools/haati", "--", "package")
    }
    append(&pkg_cmd,
        fmt.tprintf("--out=%s", out_abs_norm),
        fmt.tprintf("--name=%s", app_name),
        fmt.tprintf("--scene=%s", scene_rel),
    )
    if engine.has_active_project() {
        proj_norm, _ := strings.replace_all(engine.active_project_root(), "\\", "/", context.temp_allocator)
        append(&pkg_cmd, fmt.tprintf("--project=%s", proj_norm))
    } else {
        append(&pkg_cmd, "--no-project")
    }
    if _pkg_include_console {
        append(&pkg_cmd, "--console")
    }

    exe_abs, _ := filepath.join({out_abs, fmt.tprintf("%s%s", app_name, runconfig.EXE_SUFFIX)}, context.temp_allocator)
    exe_disp, _ := strings.replace_all(exe_abs, "\\", "/", context.temp_allocator)
    pkg_msg := fmt.tprintf("%s + %s.pak", exe_disp, app_name)
    sync.mutex_lock(&_pkg_summary_mu)
    widgets.buf_set(_pkg_last_summary_buf[:], pkg_msg)
    sync.mutex_unlock(&_pkg_summary_mu)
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
    data.run_command = _clone_command(run_parts[:], pa) if len(run_parts) > 0 else nil
    if data.build_command == nil || (len(run_parts) > 0 && data.run_command == nil) {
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
    kill_pid := 0
    if _play_has_proc {
        kill_pid = _play_active_proc.pid
        _ = os.process_kill(_play_active_proc)
    }
    sync.mutex_unlock(&_play_proc_mu)
    when ODIN_OS == .Windows {
        // Terminate any grandchild process (e.g. `odin build` or launched game) still holding
        // inherited stdout/stderr pipe handles so stdout/stderr reader threads receive EOF.
        if kill_pid > 0 {
            if tp, tok := engine.bg_process_start_to_file("", {"taskkill.exe", "/F", "/T", "/PID", fmt.tprintf("%d", kill_pid)}); tok {
                _, _ = engine.bg_process_wait(&tp, 2000)
            }
        }
    } else {
        _ = kill_pid
    }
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
