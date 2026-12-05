package engine

import "base:runtime"
import "core:crypto"
import "core:encoding/json"
import "core:encoding/uuid"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"
import "log"

// Locating the engine root (Haati_Engine/ or pre-split moonhug-main/), active
// external game project root (<Parent>/<ProjectName>/), and managing the
// Project Hub launcher state (`<engine_root>/UserSettings/launcher.json`).
//
// Two-Root Design:
// - `engine_root()` ALWAYS resolves the Haati engine repository root (containing
//   `haati/` and `tools/mh/mh.odin`) so `tools/odin`, `plugins/`, `haati/packages/`,
//   `builds/`, and `EditorIcon.png` live cleanly inside `Haati_Engine/`.
// - `active_project_root()` holds the external user game project currently open
//   (when `has_active_project()` is true), and `cwd` is set to it so `"assets"`,
//   `"library"`, `"ProjectSettings"`, `"UserSettings"`, and `"imgui.ini"` stay
//   100% isolated inside the project folder with ZERO persistent junctions back
//   into `Haati_Engine/`.
// - When no `last_project_path` exists (or `--project-hub` / Shift on launch),
//   the editor enters Startup Project Hub mode with `cwd == engine_haati_dir()`.

@(private = "file")
_ROOT_MARKERS :: [?]string{"assets", "ProjectSettings"}

@(private = "file") _cached_engine_root: string
@(private = "file") _active_project_root: string
@(private = "file") _active_project_name: string
@(private = "file") _project_hub_startup_mode: bool

@(private = "file")
_norm_slashes :: proc(p: string, allocator := context.temp_allocator) -> string {
    if p == "" do return strings.clone("", allocator)
    s, _ := strings.replace_all(p, "\\", "/", context.temp_allocator)
    for len(s) > 1 && strings.has_suffix(s, "/") {
        if len(s) == 3 && s[1] == ':' do break
        s = s[:len(s)-1]
    }
    res, _ := strings.clone(s, allocator)
    return res
}

// paths_equal compares two filesystem paths after cleaning/normalizing slashes
// (case-insensitive on Windows and default macOS APFS/HFS+; exact on Linux).
paths_equal :: proc(a, b: string) -> bool {
    if a == "" && b == "" do return true
    if a == "" || b == "" do return false
    ca, cb: string
    {
        context.allocator = context.temp_allocator
        ca, _ = filepath.clean(a, context.temp_allocator)
        cb, _ = filepath.clean(b, context.temp_allocator)
    }
    na := _norm_slashes(ca, context.temp_allocator)
    nb := _norm_slashes(cb, context.temp_allocator)
    when ODIN_OS == .Windows || ODIN_OS == .Darwin {
        return strings.equal_fold(na, nb)
    } else {
        return na == nb
    }
}

@(private = "file")
_is_project_root :: proc(dir: string) -> bool {
    for marker in _ROOT_MARKERS {
        p, err := filepath.join({dir, marker}, context.temp_allocator)
        if err != nil || !os.is_dir(p) do return false
    }
    return true
}

// project_root_find returns the haati/ directory at or above `start`.
project_root_find :: proc(start: string, allocator := context.temp_allocator) -> (root: string, ok: bool) {
    dir := start
    for {
        if _is_project_root(dir) {
            r, _ := strings.clone(dir, allocator)
            return r, true
        }
        for child_name in ([?]string{"haati", "moonhug"}) {
            if nested, jerr := filepath.join({dir, child_name}, context.temp_allocator); jerr == nil && _is_project_root(nested) {
                r, _ := strings.clone(nested, allocator)
                return r, true
            }
        }
        parent: string
        {
            context.allocator = context.temp_allocator
            parent = filepath.dir(dir)
        }
        if parent == dir do return "", false
        dir = parent
    }
}

// project_chdir_root anchors the process at the haati/ directory (used by headless
// tools/tests; the editor uses `editor_boot_resolve_roots` so missing projects
// open the Project Hub instead of panicking).
project_chdir_root :: proc() -> string {
    cwd, err := os.get_working_directory(context.temp_allocator)
    if err != nil {
        panic("cannot read the working directory")
    }
    found, ok := project_root_find(cwd)
    if !ok {
        if exe_dir, eerr := os.get_executable_directory(context.temp_allocator); eerr == nil && exe_dir != "" {
            found, ok = project_root_find(exe_dir)
        }
    }
    if !ok {
        log.errorf(
            "cannot locate the haati project directory from cwd %q — looked for a directory containing both %q and %q, here and in every parent",
            cwd,
            _ROOT_MARKERS[0],
            _ROOT_MARKERS[1],
        )
        panic("no haati project directory found")
    }
    if found == cwd do return found
    if serr := os.set_working_directory(found); serr != nil {
        log.errorf("cannot enter the haati project directory %q: %v", found, serr)
        panic("cannot enter the haati project directory")
    }
    log.infof("[startup] working directory normalized: %q -> %q", cwd, found)
    return found
}

// _resolve_repo_root_from walks upward from `start` checking for `tools/mh/mh.odin`
// or a `haati/` (legacy `moonhug/`) directory.
@(private = "file")
_resolve_repo_root_from :: proc(start: string, allocator := context.temp_allocator) -> (string, bool) {
    if start == "" do return "", false
    dir := start
    for {
        mh_probe, merr := filepath.join({dir, "tools", "mh", "mh.odin"}, context.temp_allocator)
        if merr == nil && os.exists(mh_probe) {
            return _norm_slashes(dir, allocator), true
        }
        for child_name in ([?]string{"haati", "moonhug"}) {
            child, jerr := filepath.join({dir, child_name}, context.temp_allocator)
            if jerr == nil && os.is_dir(child) {
                return _norm_slashes(dir, allocator), true
            }
        }
        parent: string
        {
            context.allocator = context.temp_allocator
            parent = filepath.dir(dir)
        }
        if parent == dir do break
        dir = parent
    }
    return "", false
}

// resolve_repo_root returns the cached engine root (or walks up from exe_dir,
// then cwd) containing `tools/mh/mh.odin` or `haati/`.
resolve_repo_root :: proc(allocator := context.temp_allocator) -> string {
    if _cached_engine_root != "" {
        r, _ := strings.clone(_cached_engine_root, allocator)
        return r
    }
    // Check executable directory FIRST so launching builds/Haati.exe against an
    // external project cwd still pins to this engine checkout.
    if exe_dir, eerr := os.get_executable_directory(context.temp_allocator); eerr == nil && exe_dir != "" {
        if root, ok := _resolve_repo_root_from(exe_dir, allocator); ok {
            return root
        }
    }
    cwd, err := os.get_working_directory(context.temp_allocator)
    if err != nil {
        r, _ := strings.clone("..", allocator)
        return r
    }
    if root, ok := _resolve_repo_root_from(cwd, allocator); ok {
        return root
    }
    parent: string
    {
        context.allocator = context.temp_allocator
        parent = filepath.dir(cwd)
    }
    r, _ := strings.clone(parent, allocator)
    return r
}

// engine_root returns and caches the normalized engine root (`Haati_Engine` or repo root).
engine_root :: proc(allocator := context.temp_allocator) -> string {
    if _cached_engine_root == "" {
        resolved := resolve_repo_root(context.temp_allocator)
        if resolved != "" {
            _cached_engine_root = _norm_slashes(resolved, runtime.default_allocator())
        }
    }
    r, _ := strings.clone(_cached_engine_root, allocator)
    return r
}

engine_haati_dir :: proc(allocator := context.temp_allocator) -> string {
    p, _ := filepath.join({engine_root(context.temp_allocator), "haati"}, context.temp_allocator)
    return _norm_slashes(p, allocator)
}

engine_plugins_dir :: proc(allocator := context.temp_allocator) -> string {
    p, _ := filepath.join({engine_root(context.temp_allocator), "plugins"}, context.temp_allocator)
    return _norm_slashes(p, allocator)
}

// engine_packages_dir returns `"packages"` when cwd is `engine_haati_dir()`, else `<engine_root>/haati/packages`.
engine_packages_dir :: proc(allocator := context.temp_allocator) -> string {
    if cwd, err := os.get_working_directory(context.temp_allocator); err == nil {
        if paths_equal(cwd, engine_haati_dir(context.temp_allocator)) {
            r, _ := strings.clone("packages", allocator)
            return r
        }
    }
    p, _ := filepath.join({engine_root(context.temp_allocator), "haati", "packages"}, context.temp_allocator)
    return _norm_slashes(p, allocator)
}

engine_file_path :: proc(rel: string, allocator := context.temp_allocator) -> string {
    p, _ := filepath.join({engine_root(context.temp_allocator), rel}, context.temp_allocator)
    return _norm_slashes(p, allocator)
}

active_project_root :: proc() -> string {
    return _active_project_root
}

has_active_project :: proc() -> bool {
    return _active_project_root != ""
}

is_project_hub_startup :: proc() -> bool {
    return _project_hub_startup_mode
}

active_project_name :: proc() -> string {
    if _active_project_name != "" do return _active_project_name
    return "Haati Engine"
}

// project_slug_from_name normalizes a folder/project name into a valid Odin package slug.
project_slug_from_name :: proc(name: string, allocator := context.temp_allocator) -> string {
    b := strings.builder_make(context.temp_allocator)
    for r in name {
        if r >= 'A' && r <= 'Z' {
            strings.write_byte(&b, u8(r) + 32)
        } else if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '_' {
            strings.write_byte(&b, u8(r))
        } else if r == '-' || r == ' ' {
            strings.write_byte(&b, '_')
        }
    }
    s := strings.trim(strings.to_string(b), "_")
    if s == "" {
        r, _ := strings.clone("project", allocator)
        return r
    }
    if s[0] >= '0' && s[0] <= '9' {
        pref := strings.concatenate({"p_", s}, context.temp_allocator)
        r, _ := strings.clone(pref, allocator)
        return r
    }
    r, _ := strings.clone(s, allocator)
    return r
}

active_project_slug :: proc(allocator := context.temp_allocator) -> string {
    if _active_project_root != "" {
        base: string
        {
            context.allocator = context.temp_allocator
            base = filepath.base(_active_project_root)
        }
        return project_slug_from_name(base, allocator)
    }
    r, _ := strings.clone("", allocator)
    return r
}

enter_project_hub_startup_mode :: proc() {
    if _active_project_root != "" {
        delete(_active_project_root, runtime.default_allocator())
        _active_project_root = ""
    }
    if _active_project_name != "" {
        delete(_active_project_name, runtime.default_allocator())
        _active_project_name = ""
    }
    _project_hub_startup_mode = true
    haati_dir := engine_haati_dir(context.temp_allocator)
    if haati_dir != "" && os.is_dir(haati_dir) {
        _ = os.set_working_directory(haati_dir)
    }
}

project_roots_shutdown :: proc() {
    if _cached_engine_root != "" {
        delete(_cached_engine_root, runtime.default_allocator())
        _cached_engine_root = ""
    }
    sync.rw_mutex_lock(&_odin_tc_mu)
    if _odin_tc_custom_path != "" {
        delete(_odin_tc_custom_path, runtime.default_allocator())
        _odin_tc_custom_path = ""
    }
    _odin_tc_mode = .Auto_Bundled_First
    _odin_tc_setup_done = false
    sync.rw_mutex_unlock(&_odin_tc_mu)
    if _active_project_root != "" {
        delete(_active_project_root, runtime.default_allocator())
        _active_project_root = ""
    }
    if _active_project_name != "" {
        delete(_active_project_name, runtime.default_allocator())
        _active_project_name = ""
    }
    _project_hub_startup_mode = false
}

// --- Safe Directory Link Helpers (NTFS Junction on Windows) -----------------

os_create_dir_link :: proc(link_path, target_dir: string) -> bool {
    abs_target := target_dir
    if resolved, aerr := filepath.abs(target_dir, context.temp_allocator); aerr == nil {
        abs_target = resolved
    }
    when ODIN_OS == .Windows {
        win_link, _ := strings.replace_all(link_path, "/", "\\", context.temp_allocator)
        win_target, _ := strings.replace_all(abs_target, "/", "\\", context.temp_allocator)
        return bg_process_create_ntfs_junction(win_link, win_target)
    } else {
        parent: string
        {
            context.allocator = context.temp_allocator
            parent = filepath.dir(link_path)
        }
        if parent != "" && parent != "." {
            _ = os.make_directory_all(parent)
        }
        if linfo, lerr := os.lstat(link_path, context.temp_allocator); lerr == nil && linfo.type == .Symlink {
            _ = os.remove(link_path)
        }
        return os.symlink(abs_target, link_path) == nil
    }
}

// os_remove_dir_link removes a junction/symlink WITHOUT traversing into its target.
os_remove_dir_link :: proc(link_path: string) -> bool {
    when ODIN_OS == .Windows {
        win_link, _ := strings.replace_all(link_path, "/", "\\", context.temp_allocator)
        return bg_process_remove_ntfs_junction(win_link)
    } else {
        return os.remove(link_path) == nil
    }
}

// --- Launcher Config (`<engine_root>/UserSettings/launcher.json`) -----------

Launcher_Recent_Entry :: struct {
    name:             string,
    path:             string,
    last_opened_unix: i64,
}

Launcher_Config :: struct {
    last_project_path:         string,
    custom_workspace_dir:      string,
    hub_zoom:                  f32,
    hub_nav_width:             f32,
    hub_left_ratio:            f32,
    hub_lists_ratio:           f32,
    hub_right_top_ratio:       f32,
    recent_projects:           [dynamic]Launcher_Recent_Entry,
    odin_toolchain_mode:       int,
    custom_odin_path:          string,
    odin_toolchain_setup_done: bool,
}

Odin_Toolchain_Mode :: enum u8 {
    Auto_Bundled_First = 0, // Bundled tools/odin -> Custom path -> System PATH -> ODIN_ROOT
    Custom_Path        = 1, // User-configured folder or odin[.exe] path only
    System_PATH        = 2, // System PATH / ODIN_ROOT (skips bundled tools/odin)
}

Odin_Toolchain_Source :: enum u8 {
    None = 0,
    Bundled,
    Custom,
    System_PATH,
    Env_Odin_Root,
}

Odin_Toolchain_Info :: struct {
    exe_path:    string,
    root_dir:    string, // Directory containing base/, core/, vendor/
    version_str: string, // Optional, populated when run_version_check == true
    source:      Odin_Toolchain_Source,
    has_base:    bool,
    has_core:    bool,
    has_vendor:  bool,
    ok:          bool,
}

@(private = "file") _odin_tc_mu:         sync.RW_Mutex
@(private = "file") _odin_tc_mode:       Odin_Toolchain_Mode = .Auto_Bundled_First
@(private = "file") _odin_tc_custom_path: string
@(private = "file") _odin_tc_setup_done: bool

@(private = "file")
_launcher_config_path :: proc(custom_config_path := "") -> string {
    if custom_config_path != "" do return _norm_slashes(custom_config_path, context.temp_allocator)
    return engine_file_path("UserSettings/launcher.json", context.temp_allocator)
}

launcher_free_config :: proc(cfg: ^Launcher_Config, allocator := context.allocator) {
    if cfg == nil do return
    if cfg.last_project_path != "" {
        delete(cfg.last_project_path, allocator)
    }
    if cfg.custom_workspace_dir != "" {
        delete(cfg.custom_workspace_dir, allocator)
    }
    if cfg.custom_odin_path != "" {
        delete(cfg.custom_odin_path, allocator)
    }
    for e in cfg.recent_projects {
        if e.name != "" do delete(e.name, allocator)
        if e.path != "" do delete(e.path, allocator)
    }
    delete(cfg.recent_projects)
    cfg^ = {}
}

launcher_load_config :: proc(custom_config_path := "", allocator := context.allocator) -> Launcher_Config {
    _ = async_io_flush()
    cfg: Launcher_Config
    cfg.recent_projects = make([dynamic]Launcher_Recent_Entry, allocator)
    path := _launcher_config_path(custom_config_path)
    data, err := os.read_entire_file(path, context.temp_allocator)
    if err != nil || len(data) == 0 do return cfg

    parsed: Launcher_Config
    if json.unmarshal(data, &parsed, allocator = context.temp_allocator) != nil {
        return cfg
    }
    if parsed.last_project_path != "" {
        cfg.last_project_path = _norm_slashes(parsed.last_project_path, allocator)
    }
    if parsed.custom_workspace_dir != "" {
        cfg.custom_workspace_dir = _norm_slashes(parsed.custom_workspace_dir, allocator)
    }
    cfg.hub_zoom                  = parsed.hub_zoom
    cfg.hub_nav_width             = parsed.hub_nav_width
    cfg.hub_left_ratio            = parsed.hub_left_ratio
    cfg.hub_lists_ratio           = parsed.hub_lists_ratio
    cfg.hub_right_top_ratio       = parsed.hub_right_top_ratio
    cfg.odin_toolchain_mode       = parsed.odin_toolchain_mode
    cfg.odin_toolchain_setup_done = parsed.odin_toolchain_setup_done
    if parsed.custom_odin_path != "" {
        cfg.custom_odin_path = _norm_slashes(parsed.custom_odin_path, allocator)
    }
    for entry in parsed.recent_projects {
        if entry.path == "" do continue
        norm_p := _norm_slashes(entry.path, context.temp_allocator)
        dup := false
        for ex in cfg.recent_projects {
            if paths_equal(ex.path, norm_p) {
                dup = true
                break
            }
        }
        if dup do continue
        disp := entry.name
        if disp == "" {
            context.allocator = context.temp_allocator
            disp = filepath.base(norm_p)
        }
        n_copy, _ := strings.clone(disp, allocator)
        p_copy, _ := strings.clone(norm_p, allocator)
        append(&cfg.recent_projects, Launcher_Recent_Entry{
            name             = n_copy,
            path             = p_copy,
            last_opened_unix = entry.last_opened_unix,
        })
    }
    return cfg
}

launcher_save_config :: proc(cfg: ^Launcher_Config, custom_config_path := "") -> bool {
    if cfg == nil do return false
    path := _launcher_config_path(custom_config_path)
    opts := json.Marshal_Options{
        spec       = .JSON,
        pretty     = true,
        use_spaces = true,
        spaces     = 2,
    }
    data, merr := json.marshal(cfg^, opts, context.temp_allocator)
    if merr != nil do return false
    return async_io_write_file(path, data, ensure_dir = true, atomic = true)
}

launcher_record_open_project :: proc(project_dir: string, project_name := "", custom_config_path := "") -> bool {
    if project_dir == "" do return false
    abs_raw, aerr := filepath.abs(project_dir, context.temp_allocator)
    norm_dir := _norm_slashes(abs_raw if aerr == nil else project_dir, context.temp_allocator)

    disp := project_name
    if disp == "" {
        disp = project_read_display_name(norm_dir, context.temp_allocator)
    }
    if disp == "" {
        context.allocator = context.temp_allocator
        disp = filepath.base(norm_dir)
    }

    alloc := runtime.default_allocator()
    cfg := launcher_load_config(custom_config_path, alloc)
    defer launcher_free_config(&cfg, alloc)

    if cfg.last_project_path != "" {
        delete(cfg.last_project_path, alloc)
    }
    cfg.last_project_path, _ = strings.clone(norm_dir, alloc)

    for i := len(cfg.recent_projects) - 1; i >= 0; i -= 1 {
        if paths_equal(cfg.recent_projects[i].path, norm_dir) {
            if cfg.recent_projects[i].name != "" do delete(cfg.recent_projects[i].name, alloc)
            if cfg.recent_projects[i].path != "" do delete(cfg.recent_projects[i].path, alloc)
            ordered_remove(&cfg.recent_projects, i)
        }
    }

    now_unix := time.now()._nsec / 1_000_000_000
    n_copy, _ := strings.clone(disp, alloc)
    p_copy, _ := strings.clone(norm_dir, alloc)
    inject_at(&cfg.recent_projects, 0, Launcher_Recent_Entry{
        name             = n_copy,
        path             = p_copy,
        last_opened_unix = now_unix,
    })

    MAX_RECENTS :: 16
    for len(cfg.recent_projects) > MAX_RECENTS {
        last := pop(&cfg.recent_projects)
        if last.name != "" do delete(last.name, alloc)
        if last.path != "" do delete(last.path, alloc)
    }

    return launcher_save_config(&cfg, custom_config_path)
}

launcher_remove_recent_project :: proc(project_dir: string, custom_config_path := "") -> bool {
    if project_dir == "" do return false
    alloc := runtime.default_allocator()
    cfg := launcher_load_config(custom_config_path, alloc)
    defer launcher_free_config(&cfg, alloc)

    if cfg.last_project_path != "" && paths_equal(cfg.last_project_path, project_dir) {
        delete(cfg.last_project_path, alloc)
        cfg.last_project_path = ""
    }
    for i := len(cfg.recent_projects) - 1; i >= 0; i -= 1 {
        if paths_equal(cfg.recent_projects[i].path, project_dir) {
            if cfg.recent_projects[i].name != "" do delete(cfg.recent_projects[i].name, alloc)
            if cfg.recent_projects[i].path != "" do delete(cfg.recent_projects[i].path, alloc)
            ordered_remove(&cfg.recent_projects, i)
        }
    }
    return launcher_save_config(&cfg, custom_config_path)
}

launcher_clear_last_project :: proc(custom_config_path := "") -> bool {
    alloc := runtime.default_allocator()
    cfg := launcher_load_config(custom_config_path, alloc)
    defer launcher_free_config(&cfg, alloc)
    if cfg.last_project_path != "" {
        delete(cfg.last_project_path, alloc)
        cfg.last_project_path = ""
    }
    return launcher_save_config(&cfg, custom_config_path)
}

launcher_save_hub_preferences :: proc(
    zoom:             f32,
    nav_width:        f32,
    left_ratio:       f32,
    lists_ratio:      f32,
    right_top_ratio:  f32,
    custom_ws_dir:    string = "",
    update_ws_dir:    bool = false,
    custom_config_path := "",
) -> bool {
    alloc := runtime.default_allocator()
    cfg := launcher_load_config(custom_config_path, alloc)
    defer launcher_free_config(&cfg, alloc)
    cfg.hub_zoom            = zoom
    cfg.hub_nav_width       = nav_width
    cfg.hub_left_ratio      = left_ratio
    cfg.hub_lists_ratio     = lists_ratio
    cfg.hub_right_top_ratio = right_top_ratio
    if update_ws_dir {
        if cfg.custom_workspace_dir != "" {
            delete(cfg.custom_workspace_dir, alloc)
            cfg.custom_workspace_dir = ""
        }
        if custom_ws_dir != "" {
            cfg.custom_workspace_dir = _norm_slashes(custom_ws_dir, alloc)
        }
    }
    return launcher_save_config(&cfg, custom_config_path)
}

// --- Project Manifest (`haati.project`), Validation & Scaffolding ----------

PROJECT_MANIFEST_FILE :: "haati.project"

Project_Template_Kind :: enum u8 {
    Standard_3D         = 0,
    Destructible_CSG_3D = 1,
    Starter_2D          = 2,
    Odin_Gameplay_3D    = 3,
}

Project_Manifest :: struct {
    name:           string,
    engine_version: string,
    main_scene:     string,
    template:       string,
    created_unix:   i64,
}

project_read_display_name :: proc(dir: string, allocator := context.temp_allocator) -> string {
    if dir == "" {
        r, _ := strings.clone("", allocator)
        return r
    }
    manifest_p, merr := filepath.join({dir, PROJECT_MANIFEST_FILE}, context.temp_allocator)
    if merr == nil {
        if data, rerr := os.read_entire_file(manifest_p, context.temp_allocator); rerr == nil && len(data) > 0 {
            m: Project_Manifest
            if json.unmarshal(data, &m, allocator = context.temp_allocator) == nil && m.name != "" {
                r, _ := strings.clone(m.name, allocator)
                return r
            }
        }
    }
    base: string
    {
        context.allocator = context.temp_allocator
        base = filepath.base(dir)
    }
    r, _ := strings.clone(base, allocator)
    return r
}

project_dir_has_odin_code :: proc(dir: string) -> bool {
    if dir == "" || !os.is_dir(dir) do return false
    _walk_odin :: proc(cur: string, depth: int) -> bool {
        if depth > 4 do return false
        h, err := os.open(cur)
        if err != nil do return false
        defer os.close(h)
        entries, rerr := os.read_dir(h, -1, context.temp_allocator)
        if rerr != nil do return false
        defer os.file_info_slice_delete(entries, context.temp_allocator)
        for e in entries {
            if strings.has_prefix(e.name, ".") do continue
            if e.type == .Directory {
                if e.name == "library" || e.name == "UserSettings" || e.name == "ProjectSettings" ||
                   e.name == "builds" || e.name == "logs" || e.name == "external" ||
                   e.name == "samples" || e.name == "cache" || e.name == "Temp" {
                    continue
                }
                sub, jerr := filepath.join({cur, e.name}, context.temp_allocator)
                if jerr == nil && _walk_odin(sub, depth + 1) do return true
            } else if e.type == .Regular {
                lo := strings.to_lower(e.name, context.temp_allocator)
                if strings.has_suffix(lo, ".odin") && !strings.has_suffix(lo, "_mhgraph_generated.odin") {
                    return true
                }
            }
        }
        return false
    }
    return _walk_odin(dir, 0)
}

project_read_main_scene :: proc(project_dir := "", allocator := context.temp_allocator) -> string {
    dir := project_dir != "" ? project_dir : _active_project_root
    if dir == "" do dir = "."
    m_path, jerr := filepath.join({dir, PROJECT_MANIFEST_FILE}, context.temp_allocator)
    if jerr != nil do return ""
    if raw, err := os.read_entire_file(m_path, context.temp_allocator); err == nil {
        manifest: Project_Manifest
        if json.unmarshal(raw, &manifest, allocator = context.temp_allocator) == nil && manifest.main_scene != "" {
            return _norm_slashes(manifest.main_scene, allocator)
        }
    }
    return ""
}

project_is_valid_dir :: proc(dir: string) -> bool {
    if dir == "" || !os.is_dir(dir) do return false
    er := engine_root(context.temp_allocator)
    eh := engine_haati_dir(context.temp_allocator)
    if er != "" && paths_equal(dir, er) do return false
    if eh != "" && paths_equal(dir, eh) do return false

    for marker in ([?]string{PROJECT_MANIFEST_FILE, "assets", "ProjectSettings", "Scenes", "Levels"}) {
        cand, jerr := filepath.join({dir, marker}, context.temp_allocator)
        if jerr == nil && os.exists(cand) do return true
    }
    return project_dir_has_odin_code(dir)
}

project_validate_new_name :: proc(name: string) -> (trimmed: string, err_msg: string, ok: bool) {
    trimmed = strings.trim_space(name)
    if trimmed == "" {
        return "", "Enter a project name.", false
    }
    if trimmed == "." || trimmed == ".." {
        return "", "Project name cannot be '.' or '..'.", false
    }
    for c in trimmed {
        switch c {
        case '<', '>', ':', '"', '/', '\\', '|', '?', '*':
            return "", "Project name cannot contain < > : \" / \\ | ? *", false
        }
        if c < 32 {
            return "", "Project name contains invalid control characters.", false
        }
    }
    upper := strings.to_upper(trimmed, context.temp_allocator)
    for reserved in ([?]string{"CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "LPT1", "LPT2"}) {
        if upper == reserved {
            return "", "Project name uses a reserved system name.", false
        }
    }
    return trimmed, "", true
}

// project_scaffold_new creates `<parent_dir>/<project_name>` with `haati.project`,
// starter `assets/scenes/main.scene` (+ `.meta` UUID), folders, optional template Odin code, and initial `editor_settings.json`.
project_scaffold_new :: proc(
    parent_dir: string,
    project_name: string,
    allocator := context.temp_allocator,
    template: Project_Template_Kind = .Standard_3D,
) -> (created_dir: string, err_msg: string, ok: bool) {
    clean_name, v_err, v_ok := project_validate_new_name(project_name)
    if !v_ok {
        return "", v_err, false
    }
    clean_parent := _norm_slashes(strings.trim_space(parent_dir), context.temp_allocator)
    if clean_parent == "" || !os.is_dir(clean_parent) {
        return "", "Parent folder does not exist.", false
    }
    target_raw, jerr := filepath.join({clean_parent, clean_name}, context.temp_allocator)
    if jerr != nil {
        return "", "Invalid target folder path.", false
    }
    target := _norm_slashes(target_raw, context.temp_allocator)
    if os.exists(target) {
        if !os.is_dir(target) {
            return "", "A file with that name already exists at the target path.", false
        }
        if h, oerr := os.open(target); oerr == nil {
            entries, rerr := os.read_dir(h, -1, context.temp_allocator)
            os.close(h)
            if rerr == nil {
                defer os.file_info_slice_delete(entries, context.temp_allocator)
                if len(entries) > 0 {
                    return "", "Target project folder already exists and is not empty.", false
                }
            }
        }
    }

    subdirs := [?]string{
        "",
        "assets",
        "assets/scenes",
        "UserSettings",
    }
    for sub in subdirs {
        dir_p := target
        if sub != "" {
            dir_p, _ = filepath.join({target, sub}, context.temp_allocator)
        }
        if os.make_directory_all(dir_p) != nil {
            return "", fmt.tprintf("Could not create directory %s", dir_p), false
        }
    }

    context.random_generator = crypto.random_generator()
    scene_guid := uuid.generate_v4()
    scene_guid_str := uuid.to_string(scene_guid, context.temp_allocator)

    meta_json := fmt.tprintf("{\n  \"guid\": %q\n}\n", scene_guid_str)
    meta_path, _ := filepath.join({target, "assets", "scenes", "main.scene.meta"}, context.temp_allocator)
    if os.write_entire_file(meta_path, transmute([]u8)meta_json) != nil {
        return "", "Failed to write main.scene.meta", false
    }

    cam_proj_line := template == .Starter_2D ? "      \"projection\": 1,\n" : "      \"projection\": 0,\n"
    starter_scene := strings.concatenate({
        "{\n  \"schema_version\": 2,\n  \"root\": 1,\n  \"transforms\": [\n",
        "    {\n      \"local_id\": 1,\n      \"name\": \"Root\",\n      \"is_active\": true,\n      \"position\": [0.0, 0.0, 0.0],\n      \"rotation\": [0.0, 0.0, 0.0, 1.0],\n      \"scale\": [1.0, 1.0, 1.0],\n      \"render_layer\": 1,\n      \"parent\": {\"pptr\": {\"local_id\": 0, \"guid\": \"00000000-0000-0000-0000-000000000000\"}},\n      \"children\": [\n        {\"pptr\": {\"local_id\": 2, \"guid\": \"00000000-0000-0000-0000-000000000000\"}},\n        {\"pptr\": {\"local_id\": 4, \"guid\": \"00000000-0000-0000-0000-000000000000\"}}\n      ],\n      \"components\": []\n    },\n",
        "    {\n      \"local_id\": 2,\n      \"name\": \"Main Camera\",\n      \"is_active\": true,\n      \"position\": [0.0, 2.0, 8.0],\n      \"rotation\": [0.0, 0.0, 0.0, 1.0],\n      \"scale\": [1.0, 1.0, 1.0],\n      \"render_layer\": 1,\n      \"parent\": {\"pptr\": {\"local_id\": 1, \"guid\": \"00000000-0000-0000-0000-000000000000\"}},\n      \"children\": [],\n      \"components\": [{\"local_id\": 3}]\n    },\n",
        "    {\n      \"local_id\": 4,\n      \"name\": \"Directional Light\",\n      \"is_active\": true,\n      \"position\": [0.0, 6.0, 0.0],\n      \"rotation\": [-0.38268343, 0.0, 0.0, 0.92387953],\n      \"scale\": [1.0, 1.0, 1.0],\n      \"render_layer\": 1,\n      \"parent\": {\"pptr\": {\"local_id\": 1, \"guid\": \"00000000-0000-0000-0000-000000000000\"}},\n      \"children\": [],\n      \"components\": [{\"local_id\": 5}]\n    }\n",
        "  ],\n  \"nested_scenes\": [],\n  \"breadcrumbs\": [],\n  \"components\": [\n",
        "    {\n      \"__type\": \"7a3b9c1d-2e4f-5a6b-8c7d-9e0f1a2b3c4d\",\n      \"base\": {\"enabled\": true, \"local_id\": 3},\n      \"order\": 0,\n",
        cam_proj_line,
        "      \"fov\": 60.0,\n      \"orthographic_size\": 6.0,\n      \"near_clip\": 0.3,\n      \"far_clip\": 1000.0,\n      \"clear_color\": [0.14, 0.20, 0.30, 1.0],\n      \"render_layer_mask\": 4294967295\n    },\n",
        "    {\n      \"__type\": \"9f36ee91-34b6-4636-a360-ee872af0436b\",\n      \"base\": {\"enabled\": true, \"local_id\": 5},\n      \"type\": 0,\n      \"color\": [1.0, 0.98, 0.92, 1.0],\n      \"intensity\": 1.2,\n      \"range\": 10.0,\n      \"spot_angle\": 30.0,\n      \"inner_spot_angle\": 21.8,\n      \"ambient\": 0.15,\n      \"cast_shadows\": true,\n      \"shadow_strength\": 0.72,\n      \"shadow_ground_y\": 0.0,\n      \"shadow_bias\": 0.0015\n    }\n  ]\n}\n",
    }, context.temp_allocator)
    scene_path, _ := filepath.join({target, "assets", "scenes", "main.scene"}, context.temp_allocator)
    if os.write_entire_file(scene_path, transmute([]u8)starter_scene) != nil {
        return "", "Failed to write starter assets/scenes/main.scene", false
    }

    is_2d := template == .Starter_2D
    init_ed_settings := strings.concatenate({
        "{\n  \"open_scene_guids\": [\"", scene_guid_str, "\"],\n",
        "  \"open_scene_paths\": [\"assets/scenes/main.scene\"],\n",
        "  \"has_view_state\": true,\n",
        "  \"show_scene\": ", is_2d ? "false" : "true", ",\n",
        "  \"show_scene_2d\": ", is_2d ? "true" : "false", ",\n",
        "  \"show_game\": false,\n",
        "  \"show_console\": true,\n",
        "  \"show_output\": true\n}\n",
    }, context.temp_allocator)
    ed_settings_path, _ := filepath.join({target, "UserSettings", "editor_settings.json"}, context.temp_allocator)
    _ = os.write_entire_file(ed_settings_path, transmute([]u8)init_ed_settings)

    // Optional plugin manifest & starter Odin gameplay script for Destructible CSG / Odin Gameplay templates
    if template == .Destructible_CSG_3D {
        mh_plug := "{\n  \"deps\": [\"cad_csg\", \"physics3d\", \"physics_sdf\"]\n}\n"
        plug_p, _ := filepath.join({target, "mh_plugin.json"}, context.temp_allocator)
        _ = os.write_entire_file(plug_p, transmute([]u8)mh_plug)
    } else if template == .Odin_Gameplay_3D {
        slug := project_slug_from_name(clean_name, context.temp_allocator)
        mh_plug := "{\n  \"deps\": [\"physics3d\", \"physics_sdf\"]\n}\n"
        plug_p, _ := filepath.join({target, "mh_plugin.json"}, context.temp_allocator)
        _ = os.write_entire_file(plug_p, transmute([]u8)mh_plug)

        starter_odin := fmt.tprintf(
            "package %s\n\nimport \"haati:engine\"\n\n// Attach `%s_Controller` to any GameObject in Inspector -> Add Component.\n@(component={{menu=\"Gameplay/StarterController\"}})\nStarterController :: struct {{\n\tusing base: engine.CompData,\n\tspeed:      f32,\n}}\n\nreset_StarterController :: proc(c: ^StarterController) {{\n\tif c == nil do return\n\tc.speed = 5.0\n}}\n",
            slug, clean_name,
        )
        odin_p, _ := filepath.join({target, "game_starter.odin"}, context.temp_allocator)
        _ = os.write_entire_file(odin_p, transmute([]u8)starter_odin)
    }

    tmpl_name := "standard_3d"
    switch template {
    case .Standard_3D:         tmpl_name = "standard_3d"
    case .Destructible_CSG_3D: tmpl_name = "destructible_csg_3d"
    case .Starter_2D:          tmpl_name = "starter_2d"
    case .Odin_Gameplay_3D:    tmpl_name = "odin_gameplay_3d"
    }

    now_unix := time.now()._nsec / 1_000_000_000
    manifest := Project_Manifest{
        name           = clean_name,
        engine_version = "1.0.0",
        main_scene     = "assets/scenes/main.scene",
        template       = tmpl_name,
        created_unix   = now_unix,
    }
    m_opts := json.Marshal_Options{spec = .JSON, pretty = true, use_spaces = true, spaces = 2}
    if m_bytes, merr := json.marshal(manifest, m_opts, context.temp_allocator); merr == nil {
        m_path, _ := filepath.join({target, PROJECT_MANIFEST_FILE}, context.temp_allocator)
        if os.write_entire_file(m_path, m_bytes) != nil {
            return "", "Failed to write haati.project", false
        }
    }

    abs_target := target
    if resolved, aerr := filepath.abs(target, context.temp_allocator); aerr == nil {
        abs_target = _norm_slashes(resolved, context.temp_allocator)
    }
    out_dir, _ := strings.clone(abs_target, allocator)
    return out_dir, "", true
}

// editor_boot_resolve_roots determines whether the editor opens `last_project_path`
// directly or starts in the Project Hub (`--project-hub` or missing/unset last project).
// Never panics on missing project folders.
editor_boot_resolve_roots :: proc(args: []string, custom_launcher_path := "") -> (active_proj: string, hub_mode: bool) {
    _ = engine_root(context.temp_allocator)

    force_hub := false
    cli_proj := ""
    for arg in args {
        if arg == "--project-hub" {
            force_hub = true
        } else if strings.has_prefix(arg, "--project=") {
            cli_proj = strings.trim_space(arg[len("--project="):])
        }
    }
    if force_hub {
        enter_project_hub_startup_mode()
        return "", true
    }

    candidate := cli_proj
    if candidate == "" {
        if env_p, ok := os.lookup_env("HAATI_PROJECT", context.temp_allocator); ok && env_p != "" {
            candidate = strings.trim_space(env_p)
        }
    }
    if candidate == "" {
        alloc := runtime.default_allocator()
        cfg := launcher_load_config(custom_launcher_path, alloc)
        if cfg.last_project_path != "" {
            candidate = strings.clone(cfg.last_project_path, context.temp_allocator)
        }
        launcher_free_config(&cfg, alloc)
    }

    if candidate != "" && os.is_dir(candidate) {
        abs_p := candidate
        if resolved, aerr := filepath.abs(candidate, context.temp_allocator); aerr == nil {
            abs_p = resolved
        }
        norm_p := _norm_slashes(abs_p, context.temp_allocator)
        if os.set_working_directory(norm_p) == nil {
            if _active_project_root != "" do delete(_active_project_root, runtime.default_allocator())
            if _active_project_name != "" do delete(_active_project_name, runtime.default_allocator())
            _active_project_root = strings.clone(norm_p, runtime.default_allocator())
            disp := project_read_display_name(norm_p, context.temp_allocator)
            _active_project_name = strings.clone(disp, runtime.default_allocator())
            _project_hub_startup_mode = false
            _ = launcher_record_open_project(norm_p, disp, custom_launcher_path)
            return _active_project_root, false
        }
    }

    enter_project_hub_startup_mode()
    return "", true
}

// Sets active in-memory Odin toolchain resolution policy & optional custom root/binary path.
odin_toolchain_set_config :: proc(mode: Odin_Toolchain_Mode, custom_path: string, setup_done := true) {
    norm := _norm_slashes(strings.trim_space(custom_path), context.temp_allocator)
    sync.rw_mutex_lock(&_odin_tc_mu)
    defer sync.rw_mutex_unlock(&_odin_tc_mu)
    _odin_tc_mode = mode
    _odin_tc_setup_done = setup_done
    if _odin_tc_custom_path != "" {
        delete(_odin_tc_custom_path, runtime.default_allocator())
        _odin_tc_custom_path = ""
    }
    if norm != "" {
        _odin_tc_custom_path = strings.clone(norm, runtime.default_allocator())
    }
}

// Returns active in-memory Odin toolchain resolution policy & custom path.
odin_toolchain_get_config :: proc(allocator := context.temp_allocator) -> (mode: Odin_Toolchain_Mode, custom_path: string, setup_done: bool) {
    sync.rw_mutex_shared_lock(&_odin_tc_mu)
    defer sync.rw_mutex_shared_unlock(&_odin_tc_mu)
    mode = _odin_tc_mode
    setup_done = _odin_tc_setup_done
    if _odin_tc_custom_path != "" {
        custom_path, _ = strings.clone(_odin_tc_custom_path, allocator)
    }
    return
}

// Loads Odin toolchain policy & custom path from `<engine_root>/UserSettings/launcher.json`.
odin_toolchain_load_from_launcher :: proc(custom_config_path := "") {
    alloc := runtime.default_allocator()
    cfg := launcher_load_config(custom_config_path, alloc)
    defer launcher_free_config(&cfg, alloc)
    m := Odin_Toolchain_Mode(clamp(cfg.odin_toolchain_mode, 0, 2))
    odin_toolchain_set_config(m, cfg.custom_odin_path, cfg.odin_toolchain_setup_done)
}

// Persists Odin toolchain policy & custom path to `<engine_root>/UserSettings/launcher.json` and updates active config.
odin_toolchain_save_to_launcher :: proc(
    mode:               Odin_Toolchain_Mode,
    custom_path:        string,
    mark_setup_done :=  true,
    custom_config_path := "",
) -> bool {
    alloc := runtime.default_allocator()
    cfg := launcher_load_config(custom_config_path, alloc)
    defer launcher_free_config(&cfg, alloc)
    cfg.odin_toolchain_mode = int(mode)
    if mark_setup_done {
        cfg.odin_toolchain_setup_done = true
    }
    if cfg.custom_odin_path != "" {
        delete(cfg.custom_odin_path, alloc)
        cfg.custom_odin_path = ""
    }
    trimmed := _norm_slashes(strings.trim_space(custom_path), context.temp_allocator)
    if trimmed != "" {
        cfg.custom_odin_path = strings.clone(trimmed, alloc)
    }
    odin_toolchain_set_config(mode, trimmed, cfg.odin_toolchain_setup_done)
    return launcher_save_config(&cfg, custom_config_path)
}

odin_toolchain_free_info :: proc(info: ^Odin_Toolchain_Info, allocator := context.allocator) {
    if info == nil do return
    if info.exe_path != ""    do delete(info.exe_path, allocator)
    if info.root_dir != ""    do delete(info.root_dir, allocator)
    if info.version_str != "" do delete(info.version_str, allocator)
    info^ = {}
}

@(private = "file")
_probe_odin_version_line :: proc(exe_path: string, allocator := context.temp_allocator) -> string {
    if exe_path == "" || !os.exists(exe_path) || os.is_dir(exe_path) do return ""
    repo_root := resolve_repo_root(context.temp_allocator)
    probe_dir, _ := filepath.join({repo_root, "builds"}, context.temp_allocator)
    if probe_dir == "" || !os.is_dir(probe_dir) {
        if cwd, cerr := os.get_working_directory(context.temp_allocator); cerr == nil {
            probe_dir = cwd
        }
    }
    _ = os.make_directory_all(probe_dir)
    stamp := time.now()._nsec
    log_path, _ := filepath.join({probe_dir, fmt.tprintf(".odin_ver_probe_%d.tmp", stamp)}, context.temp_allocator)
    defer _ = os.remove(log_path)

    cmd := [?]string{exe_path, "version"}
    p, started := bg_process_start_to_file(filepath.dir(exe_path), cmd[:], nil, log_path)
    if !started do return ""
    exited, code := bg_process_wait(&p, 3500)
    if !exited || code != 0 do return ""
    raw, rerr := os.read_entire_file(log_path, context.temp_allocator)
    if rerr != nil || len(raw) == 0 do return ""
    for raw_ln in strings.split_lines(string(raw), context.temp_allocator) {
        ln := strings.trim_space(strings.trim_suffix(raw_ln, "\r"))
        if ln != "" {
            res, _ := strings.clone(ln, allocator)
            return res
        }
    }
    return ""
}

// Validates a candidate Odin directory (`C:/Odin`) or binary (`C:/Odin/odin.exe`) and inspects stdlib folders.
validate_odin_toolchain :: proc(
    path_or_dir:       string,
    run_version_check := false,
    allocator := context.temp_allocator,
) -> Odin_Toolchain_Info {
    info: Odin_Toolchain_Info
    clean := _norm_slashes(strings.trim_space(path_or_dir), context.temp_allocator)
    if clean == "" do return info

    exe_ext :: ".exe" when ODIN_OS == .Windows else ""
    bin_name := strings.concatenate({"odin", exe_ext}, context.temp_allocator)

    cand_exe := ""
    cand_root := ""
    if os.is_dir(clean) {
        cand_root = clean
        cand_exe, _ = filepath.join({clean, bin_name}, context.temp_allocator)
    } else {
        cand_exe = clean
        cand_root = filepath.dir(clean)
    }
    cand_exe = _norm_slashes(cand_exe, context.temp_allocator)
    cand_root = _norm_slashes(cand_root, context.temp_allocator)

    if !os.exists(cand_exe) || os.is_dir(cand_exe) {
        return info
    }

    b_dir, _ := filepath.join({cand_root, "base"}, context.temp_allocator)
    c_dir, _ := filepath.join({cand_root, "core"}, context.temp_allocator)
    v_dir, _ := filepath.join({cand_root, "vendor"}, context.temp_allocator)

    info.exe_path, _ = strings.clone(cand_exe, allocator)
    info.root_dir, _ = strings.clone(cand_root, allocator)
    info.has_base    = os.is_dir(b_dir)
    info.has_core    = os.is_dir(c_dir)
    info.has_vendor  = os.is_dir(v_dir)
    info.ok          = true
    if run_version_check {
        info.version_str = _probe_odin_version_line(cand_exe, allocator)
    }
    return info
}

// Returns true when bundled `<engine_root>/tools/odin/odin[.exe]` is present.
resolve_odin_bundled_available :: proc() -> bool {
    exe_ext :: ".exe" when ODIN_OS == .Windows else ""
    bin_name := strings.concatenate({"odin", exe_ext}, context.temp_allocator)
    repo_root := resolve_repo_root(context.temp_allocator)
    if repo_root == "" do return false
    bundled, _ := filepath.join({repo_root, "tools", "odin", bin_name}, context.temp_allocator)
    return os.exists(bundled) && !os.is_dir(bundled)
}

// Finds an external Odin compiler from system PATH or `ODIN_ROOT` env var (excluding bundled tools/odin).
resolve_odin_system_path :: proc(allocator := context.temp_allocator) -> (exe_path: string, ok: bool) {
    exe_ext :: ".exe" when ODIN_OS == .Windows else ""
    bin_name := strings.concatenate({"odin", exe_ext}, context.temp_allocator)
    repo_root := resolve_repo_root(context.temp_allocator)
    bundled_dir, _ := filepath.join({repo_root, "tools", "odin"}, context.temp_allocator)

    if env_root, eok := os.lookup_env("ODIN_ROOT", context.temp_allocator); eok && env_root != "" {
        if !paths_equal(env_root, bundled_dir) {
            cand, _ := filepath.join({env_root, bin_name}, context.temp_allocator)
            if os.exists(cand) && !os.is_dir(cand) {
                return _norm_slashes(cand, allocator), true
            }
        }
    }
    if path_env, found := os.lookup_env("PATH", context.temp_allocator); found {
        sep := ";" when ODIN_OS == .Windows else ":"
        for dir in strings.split(path_env, sep, context.temp_allocator) {
            if dir == "" || paths_equal(dir, bundled_dir) do continue
            p, perr := filepath.join({dir, bin_name}, context.temp_allocator)
            if perr == nil && os.exists(p) && !os.is_dir(p) {
                return _norm_slashes(p, allocator), true
            }
        }
    }
    return "", false
}

// Resolves the active Odin compiler executable & stdlib root according to user toolchain settings.
resolve_odin_toolchain :: proc(allocator := context.temp_allocator) -> Odin_Toolchain_Info {
    mode, custom_path, _ := odin_toolchain_get_config(context.temp_allocator)
    repo_root := resolve_repo_root(context.temp_allocator)
    bundled_dir, _ := filepath.join({repo_root, "tools", "odin"}, context.temp_allocator)

    try_candidate :: proc(path_or_dir: string, src: Odin_Toolchain_Source, alloc: runtime.Allocator) -> (Odin_Toolchain_Info, bool) {
        if path_or_dir == "" do return {}, false
        v := validate_odin_toolchain(path_or_dir, false, alloc)
        if !v.ok do return {}, false
        v.source = src
        return v, true
    }

    switch mode {
    case .Auto_Bundled_First:
        if info, ok := try_candidate(bundled_dir, .Bundled, allocator); ok do return info
        if info, ok := try_candidate(custom_path, .Custom, allocator); ok do return info
        if sys_exe, sok := resolve_odin_system_path(context.temp_allocator); sok {
            if info, ok := try_candidate(sys_exe, .System_PATH, allocator); ok do return info
        }
        if info, ok := try_candidate(ODIN_ROOT, .Env_Odin_Root, allocator); ok do return info

    case .Custom_Path:
        if info, ok := try_candidate(custom_path, .Custom, allocator); ok do return info
        return Odin_Toolchain_Info{}

    case .System_PATH:
        if sys_exe, sok := resolve_odin_system_path(context.temp_allocator); sok {
            if info, ok := try_candidate(sys_exe, .System_PATH, allocator); ok do return info
        }
        if !paths_equal(ODIN_ROOT, bundled_dir) {
            if info, ok := try_candidate(ODIN_ROOT, .Env_Odin_Root, allocator); ok do return info
        }
        return Odin_Toolchain_Info{}
    }
    return Odin_Toolchain_Info{}
}

// Resolves the Odin root directory containing `base/`, `core/`, `vendor/` for the active toolchain.
resolve_odin_root :: proc(allocator := context.temp_allocator) -> (root: string, ok: bool) {
    info := resolve_odin_toolchain(context.temp_allocator)
    if !info.ok || (!info.has_core && !info.has_base) do return "", false
    r, _ := strings.clone(info.root_dir, allocator)
    return r, true
}

// resolve_host_tool locates a bundled/env/PATH CLI binary in deterministic priority order:
// For `"odin"`, honors `resolve_odin_toolchain`; for other tools:
// `<repo_root>/<bundled_rel_dir>/<name>[.exe]` -> `$env_var/<name>[.exe]` -> `PATH`.
resolve_host_tool :: proc(
    name: string,
    bundled_rel_dir: string,
    env_var := "",
    fallback_bare := true,
    allocator := context.temp_allocator,
) -> (string, bool) {
    if name == "odin" {
        info := resolve_odin_toolchain(context.temp_allocator)
        if info.ok && info.exe_path != "" {
            r, _ := strings.clone(info.exe_path, allocator)
            return r, true
        }
        if fallback_bare {
            r, _ := strings.clone(name, allocator)
            return r, false
        }
        return "", false
    }

    exe_ext :: ".exe" when ODIN_OS == .Windows else ""
    bin_name := strings.concatenate({name, exe_ext}, context.temp_allocator)

    repo_root := resolve_repo_root(context.temp_allocator)
    if repo_root != "" && bundled_rel_dir != "" {
        bundled, berr := filepath.join({repo_root, bundled_rel_dir, bin_name}, context.temp_allocator)
        if berr == nil && os.exists(bundled) && !os.is_dir(bundled) {
            r, _ := strings.clone(bundled, allocator)
            return r, true
        }
    }
    if env_var != "" {
        if custom_dir, custom_ok := os.lookup_env(env_var, context.temp_allocator); custom_ok && custom_dir != "" {
            cand, cerr := filepath.join({custom_dir, bin_name}, context.temp_allocator)
            if cerr == nil && os.exists(cand) && !os.is_dir(cand) {
                r, _ := strings.clone(cand, allocator)
                return r, true
            }
        }
    }
    if path_env, found := os.lookup_env("PATH", context.temp_allocator); found {
        sep := ";" when ODIN_OS == .Windows else ":"
        for dir in strings.split(path_env, sep, context.temp_allocator) {
            if dir == "" do continue
            p, perr := filepath.join({dir, bin_name}, context.temp_allocator)
            if perr == nil && os.exists(p) && !os.is_dir(p) {
                r, _ := strings.clone(p, allocator)
                return r, true
            }
        }
    }
    if fallback_bare {
        r, _ := strings.clone(name, allocator)
        return r, false
    }
    return "", false
}

// =============================================================================
// Shared Folder-Aware Odin Package Resolution & Script Naming Helpers
// =============================================================================

// Sanitizes a folder or asset name into a valid Odin `package` identifier.
// When `preserve_case == false` (default): `"My Scripts"` -> `"my_scripts"`, `"3d-props"` -> `"pkg_3d_props"`, `"struct"` -> `"pkg_struct"`.
// When `preserve_case == true`: keeps exact letter casing (`"test_Scripts"` -> `"test_Scripts"`) to match `prebuild/packages_gen`.
sanitize_odin_package_ident :: proc(raw: string, allocator := context.temp_allocator, preserve_case := false) -> string {
    t := strings.trim_space(raw)
    if t == "" do return ""
    b := strings.builder_make(0, len(t) + 4, context.temp_allocator)
    prev_us := false
    for r in t {
        if r >= 'A' && r <= 'Z' {
            strings.write_byte(&b, preserve_case ? byte(r) : byte(r - 'A' + 'a'))
            prev_us = false
        } else if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
            strings.write_byte(&b, byte(r))
            prev_us = false
        } else if r == '_' || r == '-' || r == ' ' || r == '.' || r == '/' || r == '\\' {
            if strings.builder_len(b) > 0 && !prev_us {
                strings.write_byte(&b, '_')
                prev_us = true
            }
        }
    }
    s := strings.trim(strings.to_string(b), "_")
    if s == "" do return ""
    if s[0] >= '0' && s[0] <= '9' {
        s = fmt.tprintf("pkg_%s", s)
    }
    lo := preserve_case ? strings.to_lower(s, context.temp_allocator) : s
    switch lo {
    case "package", "import", "foreign", "when", "if", "else", "for", "switch", "in",
         "not_in", "do", "case", "break", "continue", "fallthrough", "defer", "return",
         "proc", "struct", "union", "enum", "bit_set", "bit_field", "map", "dynamic",
         "auto_cast", "cast", "transmute", "distinct", "opaque", "using", "inline",
         "no_inline", "size_of", "align_of", "offset_of", "type_of", "typeid", "context",
         "or_else", "or_return", "or_break", "or_continue", "nil", "true", "false":
        s = fmt.tprintf("pkg_%s", s)
    }
    res, _ := strings.clone(s, allocator)
    return res
}

// Extracts the `package <name>` identifier from raw Odin source (ignoring leading comments & `#+` build tags).
extract_odin_package_name :: proc(src: string, allocator := context.temp_allocator) -> (pkg_name: string, line_1based: int, found: bool) {
    if len(src) == 0 do return "", 0, false
    in_block_comment := false
    line_no := 0
    for raw_ln in strings.split_lines(src, context.temp_allocator) {
        line_no += 1
        ln := strings.trim_space(strings.trim_suffix(raw_ln, "\r"))
        if in_block_comment {
            if idx := strings.index(ln, "*/"); idx >= 0 {
                in_block_comment = false
                ln = strings.trim_space(ln[idx + 2:])
            } else {
                continue
            }
        }
        if strings.has_prefix(ln, "/*") {
            if idx := strings.index(ln[2:], "*/"); idx >= 0 {
                ln = strings.trim_space(ln[idx + 4:])
            } else {
                in_block_comment = true
                continue
            }
        }
        if ln == "" || strings.has_prefix(ln, "//") || strings.has_prefix(ln, "#+") do continue
        if strings.has_prefix(ln, "package") && (len(ln) == 7 || ln[7] == ' ' || ln[7] == '\t') {
            rest := strings.trim_space(ln[7:])
            if cm := strings.index(rest, "//"); cm >= 0 do rest = strings.trim_space(rest[:cm])
            if cm := strings.index(rest, "/*"); cm >= 0 do rest = strings.trim_space(rest[:cm])
            end := 0
            for end < len(rest) {
                c := rest[end]
                if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' {
                    end += 1
                } else {
                    break
                }
            }
            if end > 0 {
                res, _ := strings.clone(rest[:end], allocator)
                return res, line_no, true
            }
            return "", line_no, true
        }
        // First non-comment code line is not `package` -> file is missing a package declaration
        break
    }
    return "", 0, false
}

// Resolves the canonical Odin `package <name>` for `dir` matching `prebuild/packages_gen` 1:1:
// 1. Inside an active Haati game project (or any ancestor folder with `ProjectSettings/`), OR
//    under `packages/<root>[/<sub>]` / `plugins/<root>[/<sub>]`:
//    returns `<root>` for the root directory, or `<root>_<sub_with_slashes_underscored>` (exact
//    folder casing, e.g. `Test/Scripts` -> `test_Scripts`), with `strict_rule = true`.
// 2. Otherwise, if sibling `.odin` files already exist in `dir` (excluding `exclude_file`),
//    matches their majority `package <name>` with `strict_rule = true`.
// 3. Otherwise derives cleanly from the sanitized folder basename (`strict_rule = false`).
expected_odin_package_for_dir :: proc(
    dir:          string,
    exclude_file: string = "",
    allocator := context.temp_allocator,
) -> (pkg_name: string, strict_rule: bool) {
    clean_dir, _ := filepath.clean(dir, context.temp_allocator)
    norm_dir := _norm_slashes(clean_dir, context.temp_allocator)
    norm_trim := strings.trim_right(norm_dir, "/")
    exclude_base := filepath.base(exclude_file) if len(exclude_file) > 0 else ""

    // Helper: format `<slug>` or `<slug>_<sub>` preserving sub-folder casing exactly like `prebuild/packages_gen`
    _format_pkg_with_sub :: proc(slug, sub_rel: string, alloc: runtime.Allocator) -> string {
        clean_slug := sanitize_odin_package_ident(slug, context.temp_allocator, preserve_case = false)
        if clean_slug == "" do return ""
        sub_t := strings.trim(sub_rel, "/")
        if sub_t == "" {
            r, _ := strings.clone(clean_slug, alloc)
            return r
        }
        flat_sub := sanitize_odin_package_ident(sub_t, context.temp_allocator, preserve_case = true)
        if flat_sub == "" {
            r, _ := strings.clone(clean_slug, alloc)
            return r
        }
        return fmt.aprintf("%s_%s", clean_slug, flat_sub, allocator = alloc)
    }

    // 1a. Active external project root (`<proj_root>[/<sub>]` -> `<slug>` or `<slug>_<sub>`)
    if has_active_project() {
        proj_root := strings.trim_right(_norm_slashes(active_project_root(), context.temp_allocator), "/")
        slug := active_project_slug(context.temp_allocator)
        if slug != "" && proj_root != "" {
            if norm_trim == "." || norm_trim == "" || paths_equal(norm_trim, proj_root) {
                return _format_pkg_with_sub(slug, "", allocator), true
            }
            proj_pref := strings.concatenate({proj_root, "/"}, context.temp_allocator)
            if len(norm_trim) > len(proj_pref) && paths_equal(norm_trim[:len(proj_pref)], proj_pref) {
                return _format_pkg_with_sub(slug, norm_trim[len(proj_pref):], allocator), true
            }
        }
    }

    // 1b. Installed `packages/<root>[/<sub>]` or `plugins/<root>[/<sub>]` path (matches `packages_gen.odin`!)
    low_norm := strings.to_lower(norm_trim, context.temp_allocator)
    for marker in ([?]string{"/packages/", "/plugins/", "packages/", "plugins/"}) {
        if idx := strings.index(low_norm, marker); idx >= 0 {
            if (marker == "packages/" || marker == "plugins/") && idx > 0 do continue
            rest := strings.trim(norm_trim[idx + len(marker):], "/")
            if rest != "" {
                if sl := strings.index_byte(rest, '/'); sl >= 0 {
                    root_seg := rest[:sl]
                    sub_seg  := rest[sl + 1:]
                    if pkg := _format_pkg_with_sub(root_seg, sub_seg, allocator); pkg != "" {
                        return pkg, true
                    }
                } else {
                    if pkg := _format_pkg_with_sub(rest, "", allocator); pkg != "" {
                        return pkg, true
                    }
                }
            }
        }
    }

    // 1c. Ancestor walk for standalone external project directory containing `ProjectSettings/` (e.g. `Test/Scripts` -> `test_Scripts`)
    // Skip engine root itself (`haati/` lives inside `Haati_Engine`, which is not a user package!)
    eng_r := strings.trim_right(_norm_slashes(engine_root(context.temp_allocator), context.temp_allocator), "/")
    if norm_trim != "" && norm_trim != "." && (eng_r == "" || !strings.has_prefix(low_norm, strings.to_lower(eng_r, context.temp_allocator))) {
        probe := norm_trim
        sub_acc := ""
        for step := 0; step < 8 && probe != "" && probe != "."; step += 1 {
            ps_dir, _ := filepath.join({probe, "ProjectSettings"}, context.temp_allocator)
            if os.is_dir(ps_dir) {
                proj_base := filepath.base(probe)
                if pkg := _format_pkg_with_sub(proj_base, sub_acc, allocator); pkg != "" {
                    return pkg, true
                }
                break
            }
            parent := strings.trim_right(_norm_slashes(filepath.dir(probe), context.temp_allocator), "/")
            if parent == "" || parent == probe do break
            seg := filepath.base(probe)
            sub_acc = sub_acc == "" ? seg : fmt.tprintf("%s/%s", seg, sub_acc)
            probe = parent
        }
    }

    // 2. Non-project folder: match existing sibling `.odin` files first (majority vote)
    if clean_dir != "" {
        if h, err := os.open(clean_dir); err == nil {
            defer os.close(h)
            if entries, rerr := os.read_dir(h, -1, context.temp_allocator); rerr == nil {
                defer os.file_info_slice_delete(entries, context.temp_allocator)
                votes := make(map[string]int, 4, context.temp_allocator)
                first_pkg := ""
                for e in entries {
                    if e.type == .Directory do continue
                    if len(exclude_base) > 0 && paths_equal(e.name, exclude_base) do continue
                    if !strings.has_suffix(strings.to_lower(e.name, context.temp_allocator), ".odin") do continue
                    sib_path, _ := filepath.join({clean_dir, e.name}, context.temp_allocator)
                    if raw, ferr := os.read_entire_file(sib_path, context.temp_allocator); ferr == nil {
                        if pn, _, ok_p := extract_odin_package_name(string(raw), context.temp_allocator); ok_p && pn != "" {
                            if first_pkg == "" do first_pkg = pn
                            votes[pn] = votes[pn] + 1
                        }
                    }
                }
                best_pkg := ""
                best_cnt := 0
                for k, v in votes {
                    if v > best_cnt || (v == best_cnt && k == first_pkg) {
                        best_pkg = k
                        best_cnt = v
                    }
                }
                if best_pkg != "" {
                    res, _ := strings.clone(best_pkg, allocator)
                    return res, true
                }
            }
        }
    }

    // 3. Fallback: sanitized folder basename
    base := filepath.base(strings.trim(norm_trim, "/"))
    if len(base) > 0 && base != "." && base != ".." {
        if clean_base := sanitize_odin_package_ident(base, allocator, preserve_case = false); clean_base != "" {
            return clean_base, false
        }
    }
    if slug := active_project_slug(allocator); slug != "" {
        return slug, false
    }
    res, _ := strings.clone("game", allocator)
    return res, false
}

// Suggests a clean folder-matched filename (e.g. `player.odin` or `player_2.odin`) inside `dir`
// so newly created `.odin` and `.bodin` scripts naturally reflect their folder/package name.
suggest_new_script_filename :: proc(dir: string, ext: string, allocator := context.temp_allocator) -> string {
    clean_ext := ext
    if clean_ext != "" && !strings.has_prefix(clean_ext, ".") {
        clean_ext = fmt.tprintf(".%s", clean_ext)
    }
    clean_dir, _ := filepath.clean(dir, context.temp_allocator)
    norm_trim := strings.trim(_norm_slashes(clean_dir, context.temp_allocator), "/")
    base := sanitize_odin_package_ident(filepath.base(norm_trim), context.temp_allocator)
    if base == "" || base == "assets" {
        if pkg, _ := expected_odin_package_for_dir(dir, "", context.temp_allocator); pkg != "" && pkg != "assets" {
            base = pkg
        }
    }
    if base == "" {
        base = clean_ext == ".bodin" ? "new_blueprint" : "new_script"
    }

    cand := fmt.tprintf("%s%s", base, clean_ext)
    if clean_dir != "" {
        check_p, _ := filepath.join({clean_dir, cand}, context.temp_allocator)
        // For `.bodin` pairs, also avoid colliding with an existing sibling `.odin` of the same stem
        check_odin := clean_ext == ".bodin" ? fmt.tprintf("%s.odin", strings.trim_suffix(check_p, ".bodin")) : ""
        if os.exists(check_p) || (check_odin != "" && os.exists(check_odin)) {
            for idx := 2; idx <= 99; idx += 1 {
                cand_i := fmt.tprintf("%s_%d%s", base, idx, clean_ext)
                cp, _ := filepath.join({clean_dir, cand_i}, context.temp_allocator)
                co := clean_ext == ".bodin" ? fmt.tprintf("%s.odin", strings.trim_suffix(cp, ".bodin")) : ""
                if !os.exists(cp) && (co == "" || !os.exists(co)) {
                    cand = cand_i
                    break
                }
            }
        }
    }
    res, _ := strings.clone(cand, allocator)
    return res
}

// Returns true if another `.odin` file in `dir` (excluding `exclude_file`) declares any of `decl_names`
// at package scope (`<name> :: ...`), used to prevent duplicate `State`/`on_init`/`on_tick` redeclarations
// when multiple Blueprint `.odin` files live in the same Odin package directory.
dir_has_sibling_odin_decl :: proc(dir: string, exclude_file: string, decl_names: []string) -> bool {
    if dir == "" || len(decl_names) == 0 do return false
    clean_dir, _ := filepath.clean(dir, context.temp_allocator)
    exclude_base := filepath.base(exclude_file) if len(exclude_file) > 0 else ""
    h, err := os.open(clean_dir)
    if err != nil do return false
    defer os.close(h)
    entries, rerr := os.read_dir(h, -1, context.temp_allocator)
    if rerr != nil do return false
    defer os.file_info_slice_delete(entries, context.temp_allocator)

    for e in entries {
        if e.type == .Directory do continue
        if len(exclude_base) > 0 && paths_equal(e.name, exclude_base) do continue
        if !strings.has_suffix(strings.to_lower(e.name, context.temp_allocator), ".odin") do continue
        sib_path, _ := filepath.join({clean_dir, e.name}, context.temp_allocator)
        raw, ferr := os.read_entire_file(sib_path, context.temp_allocator)
        if ferr != nil do continue
        for raw_ln in strings.split_lines(string(raw), context.temp_allocator) {
            ln := strings.trim_space(strings.trim_suffix(raw_ln, "\r"))
            if ln == "" || strings.has_prefix(ln, "//") do continue
            for dn in decl_names {
                if strings.has_prefix(ln, dn) && len(ln) > len(dn) {
                    rest := strings.trim_left_space(ln[len(dn):])
                    if strings.has_prefix(rest, "::") {
                        return true
                    }
                }
            }
        }
    }
    return false
}
