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
import catalog "catalog"
import gfx "gfx"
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

@(private = "file") _roots_mu: sync.RW_Mutex
@(private = "file") _cached_engine_root: string
@(private = "file") _active_project_root: string
@(private = "file") _active_project_name: string
@(private = "file") _project_hub_startup_mode: bool
@(private = "file") _runtime_app_org: string
@(private = "file") _runtime_app_slug: string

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
    ca, _ := filepath.clean(a, context.temp_allocator)
    cb, _ := filepath.clean(b, context.temp_allocator)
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
        parent := filepath.dir(dir)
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
        haati_probe, herr := filepath.join({dir, "tools", "haati", "haati.odin"}, context.temp_allocator)
        if herr == nil && os.exists(haati_probe) {
            return _norm_slashes(dir, allocator), true
        }
        for child_name in ([?]string{"haati", "moonhug"}) {
            child, jerr := filepath.join({dir, child_name}, context.temp_allocator)
            if jerr == nil && os.is_dir(child) {
                return _norm_slashes(dir, allocator), true
            }
        }
        parent := filepath.dir(dir)
        if parent == dir do break
        dir = parent
    }
    return "", false
}

// resolve_repo_root returns the cached engine root (or walks up from exe_dir,
// then cwd) containing `tools/mh/mh.odin` or `haati/`.
resolve_repo_root :: proc(allocator := context.temp_allocator) -> string {
    sync.rw_mutex_shared_lock(&_roots_mu)
    if _cached_engine_root != "" {
        r, _ := strings.clone(_cached_engine_root, allocator)
        sync.rw_mutex_shared_unlock(&_roots_mu)
        return r
    }
    sync.rw_mutex_shared_unlock(&_roots_mu)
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
    parent := filepath.dir(cwd)
    r, _ := strings.clone(parent, allocator)
    return r
}

// engine_root returns and caches the normalized engine root (`Haati_Engine` or repo root).
engine_root :: proc(allocator := context.temp_allocator) -> string {
    sync.rw_mutex_shared_lock(&_roots_mu)
    if _cached_engine_root != "" {
        r, _ := strings.clone(_cached_engine_root, allocator)
        sync.rw_mutex_shared_unlock(&_roots_mu)
        return r
    }
    sync.rw_mutex_shared_unlock(&_roots_mu)

    resolved := resolve_repo_root(context.temp_allocator)
    sync.rw_mutex_lock(&_roots_mu)
    if _cached_engine_root == "" && resolved != "" {
        _cached_engine_root = _norm_slashes(resolved, runtime.default_allocator())
    }
    r, _ := strings.clone(_cached_engine_root, allocator)
    sync.rw_mutex_unlock(&_roots_mu)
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

engine_core_components_dir :: proc(allocator := context.temp_allocator) -> string {
    p, _ := filepath.join({engine_root(context.temp_allocator), "core_components"}, context.temp_allocator)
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

active_project_root :: proc(allocator := context.temp_allocator) -> string {
    sync.rw_mutex_shared_lock(&_roots_mu)
    defer sync.rw_mutex_shared_unlock(&_roots_mu)
    if _active_project_root == "" do return ""
    r, _ := strings.clone(_active_project_root, allocator)
    return r
}

has_active_project :: proc() -> bool {
    sync.rw_mutex_shared_lock(&_roots_mu)
    defer sync.rw_mutex_shared_unlock(&_roots_mu)
    return _active_project_root != ""
}

is_project_hub_startup :: proc() -> bool {
    sync.rw_mutex_shared_lock(&_roots_mu)
    defer sync.rw_mutex_shared_unlock(&_roots_mu)
    return _project_hub_startup_mode
}

active_project_name :: proc(allocator := context.temp_allocator) -> string {
    sync.rw_mutex_shared_lock(&_roots_mu)
    defer sync.rw_mutex_shared_unlock(&_roots_mu)
    if _active_project_name != "" {
        r, _ := strings.clone(_active_project_name, allocator)
        return r
    }
    return "Haati Engine"
}

// project_slug_from_name normalizes a folder/project name into a valid, keyword-safe,
// collision-safe Odin package slug. Mirrors tools/haati/project_link.odin::_slug_from_dir
// so engine scaffolding, active_project_slug, expected_odin_package_for_dir, and CLI
// compile-time mounting always agree 1:1.
project_slug_from_name :: proc(name: string, allocator := context.temp_allocator) -> string {
    // Check raw stripped characters first so a user folder literally named `pkg_1` stays `pkg_1`,
    // whereas digit-leading names (`123 Test`) map to `p_123_test` (matching `tools/haati/project_link.odin`).
    t := strings.trim_space(name)
    raw_starts_digit := false
    for r in t {
        if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') {
            break
        }
        if r >= '0' && r <= '9' {
            raw_starts_digit = true
            break
        }
    }
    s := sanitize_odin_package_ident(name, context.temp_allocator, preserve_case = false)
    if s == "" {
        s = "game_project"
    } else if raw_starts_digit && strings.has_prefix(s, "pkg_") && len(s) > 4 {
        s = fmt.tprintf("p_%s", s[4:])
    }
    // Avoid colliding with built-in engine core_components/<slug>, plugins/<slug>,
    // or another installed haati/packages/<slug> pointing elsewhere.
    er := engine_root(context.temp_allocator)
    if er != "" {
        apr := strings.trim_right(_norm_slashes(active_project_root(context.temp_allocator), context.temp_allocator), "/")
        _builtin_collides :: proc(root, cand, cur_proj: string) -> bool {
            c1, _ := filepath.join({root, "core_components", cand}, context.temp_allocator)
            if os.is_dir(c1) do return true
            c2, _ := filepath.join({root, "plugins", cand}, context.temp_allocator)
            if os.is_dir(c2) do return true
            c3, _ := filepath.join({root, "haati", "packages", cand}, context.temp_allocator)
            if os.is_dir(c3) {
                if cur_proj != "" {
                    if tgt, lerr := os.read_link(c3, context.temp_allocator); lerr == nil && tgt != "" {
                        abs_t, aerr := filepath.abs(tgt, context.temp_allocator)
                        if aerr != nil do abs_t = tgt
                        norm_t := strings.trim_right(_norm_slashes(abs_t, context.temp_allocator), "/")
                        if paths_equal(norm_t, cur_proj) do return false
                    }
                }
                return true
            }
            return false
        }
        if _builtin_collides(er, s, apr) {
            base := fmt.tprintf("proj_%s", s)
            s = base
            for suffix := 2; _builtin_collides(er, s, apr); suffix += 1 {
                s = fmt.tprintf("%s_%d", base, suffix)
            }
        }
    }
    r, _ := strings.clone(s, allocator)
    return r
}

active_project_slug :: proc(allocator := context.temp_allocator) -> string {
    apr := active_project_root(context.temp_allocator)
    if apr != "" {
        base := filepath.base(apr)
        return project_slug_from_name(base, allocator)
    }
    r, _ := strings.clone("", allocator)
    return r
}

// Canonical read-only guard for engine-owned package/plugin/core assets.
// Handles BOTH relative (`packages/...`, `plugins/...`, `core_components/...`, `haati/packages/...`)
// and absolute `<engine_root>/...` paths emitted by `asset_db` when an external project is active.
path_is_readonly_engine_asset :: proc(path: string) -> bool {
    t := strings.trim_space(path)
    if t == "" do return false

    // Validate and strip Windows verbatim/NT prefixes (`\\?\`, `\\.\`, `\??\`, `//?/`, `//./`, `/??/`),
    // failing closed on NT/device namespaces (`GLOBALROOT`, `Volume{...}`, `Device`, raw drive).
    // Resolve Windows drive-relative (`C:../foo`) or root-relative (`\Users\...`) paths BEFORE `filepath.clean`.
    when ODIN_OS == .Windows {
        stripped, ok_dev := os_strip_device_prefix(t, context.temp_allocator)
        if !ok_dev do return true
        t = stripped
        is_drive_rel := len(t) >= 2 && ((t[0] >= 'a' && t[0] <= 'z') || (t[0] >= 'A' && t[0] <= 'Z')) && t[1] == ':' && (len(t) == 2 || (t[2] != '\\' && t[2] != '/'))
        is_root_rel := len(t) >= 1 && (t[0] == '\\' || t[0] == '/') && !(len(t) >= 2 && (t[1] == '\\' || t[1] == '/'))
        if is_drive_rel || is_root_rel {
            if abs_p, aerr := filepath.abs(t, context.temp_allocator); aerr == nil && abs_p != "" {
                t = abs_p
            }
        }
    }

    is_abs := filepath.is_abs(t)
    cleaned := t
    if c, cerr := filepath.clean(t, context.temp_allocator); cerr == nil && c != "" {
        cleaned = c
    }
    norm := strings.trim_right(_norm_slashes(cleaned, context.temp_allocator), "/")
    for strings.has_prefix(norm, "./") do norm = norm[2:]
    low := strings.to_lower(norm, context.temp_allocator)

    _is_inside_dir :: proc(abs_norm, root_dir: string) -> bool {
        if root_dir == "" do return false
        rc := root_dir
        if c, cerr := filepath.clean(root_dir, context.temp_allocator); cerr == nil && c != "" {
            rc = c
        }
        r := strings.trim_right(_norm_slashes(rc, context.temp_allocator), "/")
        if r == "" do return false
        if paths_equal(abs_norm, r) do return true
        pref := strings.concatenate({r, "/"}, context.temp_allocator)
        return len(abs_norm) > len(pref) && paths_equal(abs_norm[:len(pref)], pref)
    }

    _matches_rel_root :: proc(low_path, prefix: string) -> bool {
        return low_path == prefix || (len(low_path) > len(prefix) && strings.has_prefix(low_path, prefix) && low_path[len(prefix)] == '/')
    }

    // Relative engine/package paths (`packages[/...]`, `plugins[/...]`, `core_components[/...]`,
    // `haati/packages[/...]`, `../plugins[/...]`, etc.) are ALWAYS read-only engine assets — never
    // prefix `active_project_root()` onto them, and never match user paths like `assets/packages/...`.
    if !is_abs {
        for p in ([?]string{
            "packages", "plugins", "core_components", "tools",
            "haati/packages", "haati/plugins", "haati/core_components", "haati/assets",
            "haati/engine", "haati/editor", "haati/hot_scripts",
            "../plugins", "../core_components", "../haati",
        }) {
            if _matches_rel_root(low, p) do return true
        }
        // Always continue into canonical real-path resolution below so relative paths crossing
        // in-project symlinks/NTFS junctions (`assets/eng_link/foo.scene`) cannot bypass the guard.
        if abs_p, aerr := filepath.abs(cleaned, context.temp_allocator); aerr == nil && abs_p != "" {
            if ac, acerr := filepath.clean(abs_p, context.temp_allocator); acerr == nil && ac != "" {
                norm = strings.trim_right(_norm_slashes(ac, context.temp_allocator), "/")
                low = strings.to_lower(norm, context.temp_allocator)
            } else {
                norm = strings.trim_right(_norm_slashes(abs_p, context.temp_allocator), "/")
                low = strings.to_lower(norm, context.temp_allocator)
            }
        }
    }

    abs_norm := norm
    // Resolve real filesystem target (following any symlinks/NTFS junctions along ancestors)
    // so an in-project junction pointing into `Haati_Engine/` cannot bypass the read-only guard.
    real_norm := os_resolve_real_path(t, context.temp_allocator)
    if has_active_project() {
        er := engine_root(context.temp_allocator)
        pr := active_project_root(context.temp_allocator)
        real_er := er != "" ? os_resolve_real_path(er, context.temp_allocator) : ""
        real_pr := pr != "" ? os_resolve_real_path(pr, context.temp_allocator) : ""
        // Check engine_root BEFORE active_project_root so an overlapping or nested
        // path inside the engine tree can never be treated as writable project space.
        if _is_inside_dir(abs_norm, er) || (real_norm != "" && real_er != "" && _is_inside_dir(real_norm, real_er)) {
            return true
        }
        if real_norm == "" {
            return true
        }
        if _is_inside_dir(abs_norm, pr) && real_pr != "" && _is_inside_dir(real_norm, real_pr) {
            return false
        }
    } else if er := engine_root(context.temp_allocator); er != "" {
        real_er := os_resolve_real_path(er, context.temp_allocator)
        for sub in ([14]string{
            "plugins", "core_components", "haati/packages", "haati/engine",
            "haati/editor", "haati/prebuild", "haati/engine_editor", "haati/hot_scripts",
            "haati/assets", "haati/mcp_shim", "haati/external", "haati/ProjectSettings",
            "haati/version", "tools",
        }) {
            if sub_dir, serr := filepath.join({er, sub}, context.temp_allocator); serr == nil && _is_inside_dir(abs_norm, sub_dir) {
                return true
            }
            if real_norm != "" && real_er != "" {
                if rsub, rserr := filepath.join({real_er, sub}, context.temp_allocator); rserr == nil && _is_inside_dir(real_norm, rsub) {
                    return true
                }
            }
        }
        // Protect `haati/tests` from accidental mutation; under `ODIN_TEST` only scratch dirs
        // under `haati/tests/fixtures` are permitted for self-contained fixture tests.
        if tests_dir, terr := filepath.join({er, "haati/tests"}, context.temp_allocator); terr == nil {
            in_tests := _is_inside_dir(abs_norm, tests_dir)
            if !in_tests && real_norm != "" && real_er != "" {
                if rtests, rterr := filepath.join({real_er, "haati/tests"}, context.temp_allocator); rterr == nil {
                    in_tests = _is_inside_dir(real_norm, rtests)
                }
            }
            if in_tests {
                when ODIN_TEST {
                    in_fix := false
                    if fix_dir, ferr := filepath.join({er, "haati/tests/fixtures"}, context.temp_allocator); ferr == nil {
                        in_fix = _is_inside_dir(abs_norm, fix_dir)
                    }
                    if in_fix && real_norm != "" && real_er != "" {
                        if rfix, rferr := filepath.join({real_er, "haati/tests/fixtures"}, context.temp_allocator); rferr == nil {
                            in_fix = _is_inside_dir(real_norm, rfix)
                        }
                    }
                    if !in_fix do return true
                } else {
                    return true
                }
            }
        }
    }
    // Never false-positive on legitimate user asset folders like `C:/MyGame/assets/plugins/hud.scene`.
    if strings.contains(low, "/assets/plugins/") || strings.contains(low, "/assets/core_components/") || strings.contains(low, "/assets/packages/") {
        return false
    }
    return strings.contains(low, "/haati/packages/") || strings.contains(low, "/haati_engine/core_components/") || strings.contains(low, "/haati_engine/plugins/")
}

// Strict active-project write/delete jail guard:
// When an external project is active, requires the REAL resolved target (and its parent directory)
// to reside strictly within `active_project_root()` and outside `engine_root()`, blocking both
// out-of-project paths (`../../Desktop/x`) and symlink/NTFS-junction escapes (`assets/ext_link/x`).
// Pass `allow_leaf_symlink = true` ONLY when unlinking a top-level symlink/junction itself via `os_remove_dir_link`.
// Checks whether `path` (including its real parent before any `symlink/..` collapse)
// resolves strictly inside `root_dir`, optionally denying writes inside `engine_root()`.
path_is_writable_within_root :: proc(path, root_dir: string, deny_engine_root := false, allow_leaf_symlink := false) -> bool {
    t := strings.trim_space(path)
    if t == "" || root_dir == "" do return false

    // Do NOT pre-clean/collapse `symlink/..` via `filepath.abs` before symlink walking!
    leaf_is_link := os_is_symlink_or_junction(t)
    if leaf_is_link && !allow_leaf_symlink {
        return false
    }

    lex_root := os_resolve_lexical_path(root_dir, context.temp_allocator)
    real_root := os_resolve_real_path(root_dir, context.temp_allocator)
    if real_root == "" || lex_root == "" do return false
    lex_er := ""
    real_er := ""
    if deny_engine_root {
        er := engine_root(context.temp_allocator)
        if er != "" {
            lex_er = os_resolve_lexical_path(er, context.temp_allocator)
            real_er = os_resolve_real_path(er, context.temp_allocator)
        }
    }

    // 1. Validate LEXICALLY collapsed path & parent (matching Win32 `CreateFileW` / `filepath.clean`
    //    `..` collapse before NTFS junction resolution, blocking `assets/intra_junc/../../../escape`
    //    AND root self-references like `"."` / `"assets/.."`).
    lex_p := os_resolve_lexical_path(t, context.temp_allocator)
    if lex_p == "" do return false
    if paths_equal(lex_p, lex_root) || paths_equal(lex_p, real_root) {
        return false
    }
    lex_in_root := os_path_within_dir(lex_p, lex_root) || os_path_within_dir(lex_p, real_root)
    if !lex_in_root do return false
    lex_parent := os_resolve_lexical_path(filepath.dir(lex_p), context.temp_allocator)
    if lex_parent == "" || (!os_path_within_dir(lex_parent, lex_root) && !os_path_within_dir(lex_parent, real_root)) {
        return false
    }
    if lex_er != "" && (os_path_within_dir(lex_p, lex_er) || os_path_within_dir(lex_parent, lex_er)) {
        return false
    }
    if real_er != "" && (os_path_within_dir(lex_p, real_er) || os_path_within_dir(lex_parent, real_er)) {
        return false
    }

    // 2. Compute raw lexical parent without collapsing `symlink/..` segments before `os_resolve_real_path`.
    t_fwd, _ := strings.replace_all(t, "\\", "/", context.temp_allocator)
    t_trim := strings.trim_right(t_fwd, "/")
    raw_parent := "."
    if sl := strings.last_index_byte(t_trim, '/'); sl >= 0 {
        last_seg := t_trim[sl + 1:]
        if last_seg == "." || last_seg == ".." {
            raw_parent = t_trim
        } else if sl == 0 {
            raw_parent = "/"
        } else {
            raw_parent = t_trim[:sl]
            when ODIN_OS == .Windows {
                if len(raw_parent) == 2 && raw_parent[1] == ':' {
                    raw_parent = strings.concatenate({raw_parent, "/"}, context.temp_allocator)
                }
            }
        }
    } else if t_trim == "." || t_trim == ".." {
        raw_parent = t_trim
    } else {
        when ODIN_OS == .Windows {
            if len(t_trim) >= 2 && ((t_trim[0] >= 'a' && t_trim[0] <= 'z') || (t_trim[0] >= 'A' && t_trim[0] <= 'Z')) && t_trim[1] == ':' {
                raw_parent = t_trim[:2]
            }
        }
    }

    real_parent := os_resolve_real_path(raw_parent, context.temp_allocator)
    if real_parent == "" || !os_path_within_dir(real_parent, real_root) {
        return false
    }
    if real_er != "" && os_path_within_dir(real_parent, real_er) {
        return false
    }

    if leaf_is_link {
        // Caller explicitly allows unlinking a direct symlink/junction whose REAL & lexical parent are inside the root.
        return true
    }

    real_p := os_resolve_real_path(t, context.temp_allocator)
    if real_p == "" || paths_equal(real_p, real_root) || !os_path_within_dir(real_p, real_root) {
        return false
    }
    if real_er != "" && os_path_within_dir(real_p, real_er) {
        return false
    }
    return true
}

// Allows writing inside EITHER the active Project root OR the Haati Engine root
// (engine/core_components scripts are unlocked for user editing with a UI warning badge),
// while strictly blocking escapes outside BOTH roots (e.g. Desktop / OS system paths).
path_is_writable_in_active_project :: proc(path: string, allow_leaf_symlink := false) -> bool {
    t := strings.trim_space(path)
    if t == "" do return false
    if is_project_hub_startup() do return false
    if has_active_project() {
        pr := active_project_root(context.temp_allocator)
        if pr != "" && path_is_writable_within_root(t, pr, deny_engine_root = false, allow_leaf_symlink = allow_leaf_symlink) {
            return true
        }
    }
    er := engine_root(context.temp_allocator)
    if er != "" && path_is_writable_within_root(t, er, deny_engine_root = false, allow_leaf_symlink = allow_leaf_symlink) {
        // Protect bundled Odin standard library (`tools/odin/{base,core,vendor}/`) as read-only
        // while keeping Haati Engine & Core Component scripts unlocked for user editing.
        norm_t, _ := strings.replace_all(t, "\\", "/", context.temp_allocator)
        lo_t := strings.to_lower(strings.trim_right(norm_t, "/"), context.temp_allocator)
        for std_sub in ([?]string{"/tools/odin/base/", "/tools/odin/core/", "/tools/odin/vendor/"}) {
            if strings.contains(lo_t, std_sub) || strings.has_prefix(lo_t, std_sub[1:]) {
                return false
            }
        }
        return true
    }
    return false
}

enter_project_hub_startup_mode :: proc() {
    sync.rw_mutex_lock(&_roots_mu)
    if _active_project_root != "" {
        delete(_active_project_root, runtime.default_allocator())
        _active_project_root = ""
    }
    if _active_project_name != "" {
        delete(_active_project_name, runtime.default_allocator())
        _active_project_name = ""
    }
    _project_hub_startup_mode = true
    sync.rw_mutex_unlock(&_roots_mu)

    haati_dir := engine_haati_dir(context.temp_allocator)
    if haati_dir != "" && os.is_dir(haati_dir) {
        _ = os.set_working_directory(haati_dir)
    }
}

project_roots_shutdown :: proc() {
    sync.rw_mutex_lock(&_roots_mu)
    if _cached_engine_root != "" {
        delete(_cached_engine_root, runtime.default_allocator())
        _cached_engine_root = ""
    }
    if _active_project_root != "" {
        delete(_active_project_root, runtime.default_allocator())
        _active_project_root = ""
    }
    if _active_project_name != "" {
        delete(_active_project_name, runtime.default_allocator())
        _active_project_name = ""
    }
    if _runtime_app_org != "" {
        delete(_runtime_app_org, runtime.default_allocator())
        _runtime_app_org = ""
    }
    if _runtime_app_slug != "" {
        delete(_runtime_app_slug, runtime.default_allocator())
        _runtime_app_slug = ""
    }
    _project_hub_startup_mode = false
    sync.rw_mutex_unlock(&_roots_mu)

    sync.rw_mutex_lock(&_odin_tc_mu)
    if _odin_tc_custom_path != "" {
        delete(_odin_tc_custom_path, runtime.default_allocator())
        _odin_tc_custom_path = ""
    }
    _odin_tc_mode = .Auto_Bundled_First
    _odin_tc_setup_done = false
    sync.rw_mutex_unlock(&_odin_tc_mu)
}

// --- Safe Directory Link Helpers (NTFS Junction on Windows) -----------------

os_create_dir_link :: proc(link_path, target_dir: string) -> bool {
    abs_target := target_dir
    if resolved, aerr := filepath.abs(target_dir, context.temp_allocator); aerr == nil {
        abs_target = resolved
    }
    parent := filepath.dir(link_path)
    if parent != "" && parent != "." {
        _ = os.make_directory_all(parent)
    }
    if linfo, lerr := os.lstat(link_path, context.temp_allocator); lerr == nil && linfo.type == .Symlink {
        _ = os_remove_dir_link(link_path)
    }
    when ODIN_OS == .Windows {
        win_link, _ := strings.replace_all(link_path, "/", "\\", context.temp_allocator)
        win_target, _ := strings.replace_all(abs_target, "/", "\\", context.temp_allocator)
        return bg_process_create_ntfs_junction(win_link, win_target)
    } else {
        return os.symlink(abs_target, link_path) == nil
    }
}

// os_remove_dir_link removes a junction/symlink WITHOUT traversing into its target.
os_remove_dir_link :: proc(link_path: string) -> bool {
    when ODIN_OS == .Windows {
        win_link, _ := strings.replace_all(link_path, "/", "\\", context.temp_allocator)
        if bg_process_remove_ntfs_junction(win_link) do return true
        // File symlinks cannot be removed with RemoveDirectoryW; unlink safely via DeleteFileW only for non-dir symlinks.
        if linfo, lerr := os.lstat(link_path, context.temp_allocator); lerr == nil && linfo.type == .Symlink && !os.is_dir(link_path) {
            return os.remove(link_path) == nil
        }
        return false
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
    Blank_Project       = 0,
    Engine_Test_Sandbox = 1,
}

Project_Manifest :: struct {
    name:           string,
    engine_version: string,
    main_scene:     string,
    template:       string,
    created_unix:   i64,
    // Optional per-project shipping & packaging metadata (`haati.project`)
    window_title:   string `json:"window_title,omitempty"`,
    version:        string `json:"version,omitempty"`,
    company:        string `json:"company,omitempty"`,
    bundle_id:      string `json:"bundle_id,omitempty"`,
    icon:           string `json:"icon,omitempty"`,
}

// Records standalone app identity (company + sanitized app slug) so saves and
// binary player input overrides resolve under the OS-sanctioned per-game AppData directory.
set_runtime_app_identity :: proc(org, app_slug: string) {
    sync.rw_mutex_lock(&_roots_mu)
    defer sync.rw_mutex_unlock(&_roots_mu)
    if _runtime_app_org != "" do delete(_runtime_app_org, runtime.default_allocator())
    if _runtime_app_slug != "" do delete(_runtime_app_slug, runtime.default_allocator())
    _runtime_app_org  = org != "" ? strings.clone(org, runtime.default_allocator()) : ""
    _runtime_app_slug = app_slug != "" ? strings.clone(app_slug, runtime.default_allocator()) : ""
}

// Resolves a writable per-game user data subdirectory:
// - In Editor (active external project): `<Project>/UserSettings/<sub_dir>`
// - In Standalone shipped builds: `SDL_GetPrefPath(company, app_slug)/<sub_dir>`
// Never falls back to shared `%TEMP%/HaatiSaves`.
runtime_user_data_dir :: proc(sub_dir: string, allocator := context.temp_allocator) -> string {
    if pr := active_project_root(context.temp_allocator); pr != "" {
        parts := sub_dir != "" ? []string{pr, "UserSettings", sub_dir} : []string{pr, "UserSettings"}
        d, _ := filepath.join(parts, allocator)
        return d
    }
    sync.rw_mutex_shared_lock(&_roots_mu)
    org  := strings.clone(_runtime_app_org, context.temp_allocator)
    slug := strings.clone(_runtime_app_slug, context.temp_allocator)
    sync.rw_mutex_shared_unlock(&_roots_mu)
    if org == "" do org = "Haati"
    if slug == "" {
        if m, ok := project_read_manifest_vfs(context.temp_allocator); ok && m.name != "" {
            slug = sanitize_odin_package_ident(m.name, context.temp_allocator)
            if m.company != "" do org = m.company
        }
    }
    if slug == "" do slug = "haati_app"
    if pref, ok := gfx.pref_dir(org, slug, context.temp_allocator); ok && pref != "" {
        if sub_dir != "" {
            d, _ := filepath.join({pref, sub_dir}, allocator)
            return d
        }
        r, _ := strings.clone(pref, allocator)
        return r
    }
    if sub_dir != "" {
        d, _ := filepath.join({"UserSettings", sub_dir}, allocator)
        return d
    }
    r, _ := strings.clone("UserSettings", allocator)
    return r
}

project_read_manifest_vfs :: proc(allocator := context.temp_allocator) -> (Project_Manifest, bool) {
    if pdata, perr := vfs_read_entire_file(PROJECT_MANIFEST_FILE, context.temp_allocator); perr == nil && len(pdata) > 0 {
        m: Project_Manifest
        if json.unmarshal(pdata, &m, allocator = allocator) == nil {
            return m, true
        }
    }
    return {}, false
}

project_read_manifest :: proc(dir: string, allocator := context.temp_allocator) -> (Project_Manifest, bool) {
    if dir == "" do return {}, false
    manifest_p, merr := filepath.join({dir, PROJECT_MANIFEST_FILE}, context.temp_allocator)
    if merr != nil do return {}, false
    if data, rerr := os.read_entire_file(manifest_p, context.temp_allocator); rerr == nil && len(data) > 0 {
        m: Project_Manifest
        if json.unmarshal(data, &m, allocator = allocator) == nil {
            return m, true
        }
    }
    return {}, false
}

project_write_manifest :: proc(dir: string, m: Project_Manifest) -> bool {
    if dir == "" do return false
    manifest_p, merr := filepath.join({dir, PROJECT_MANIFEST_FILE}, context.temp_allocator)
    if merr != nil do return false
    opts := json.Marshal_Options{pretty = true, use_spaces = true, spaces = 4}
    m_bytes, jerr := json.marshal(m, opts, context.temp_allocator)
    if jerr != nil do return false
    return os_write_file_atomic(manifest_p, m_bytes)
}

project_read_display_name_vfs :: proc(allocator := context.temp_allocator) -> string {
    if m, ok := project_read_manifest_vfs(context.temp_allocator); ok && m.name != "" {
        r, _ := strings.clone(m.name, allocator)
        return r
    }
    return ""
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
    base := filepath.base(dir)
    r, _ := strings.clone(base, allocator)
    return r
}

// Returns true if `dir` is equal to, inside, or an ancestor of `engine_root()`.
path_overlaps_engine_root :: proc(dir: string) -> bool {
    if strings.trim_space(dir) == "" do return false
    eng_r := engine_root(context.temp_allocator)
    if eng_r == "" do return false
    _abs_norm :: proc(p: string) -> string {
        ap, aerr := filepath.abs(p, context.temp_allocator)
        cp, cerr := filepath.clean((aerr == nil && ap != "") ? ap : p, context.temp_allocator)
        return strings.trim_right(_norm_slashes((cerr == nil && cp != "") ? cp : p, context.temp_allocator), "/")
    }
    _under_dir :: proc(child, root: string) -> bool {
        if child == "" || root == "" do return false
        if paths_equal(child, root) do return true
        pref := strings.concatenate({root, "/"}, context.temp_allocator)
        return len(child) > len(pref) && paths_equal(child[:len(pref)], pref)
    }
    abs_d := _abs_norm(dir)
    abs_e := _abs_norm(eng_r)
    if abs_d == "" || abs_e == "" do return false
    if _under_dir(abs_d, abs_e) || _under_dir(abs_e, abs_d) do return true
    // Also check real canonical paths so symlinks/NTFS junctions pointing into or above
    // `engine_root()` cannot bypass scaffolding/boot guards.
    real_d := os_resolve_real_path(dir, context.temp_allocator)
    if real_d == "" do return true // fail closed on cyclic/unresolvable/device paths
    real_e := os_resolve_real_path(eng_r, context.temp_allocator)
    if real_e != "" && (_under_dir(real_d, real_e) || _under_dir(real_e, real_d)) do return true
    return false
}

project_dir_has_odin_code :: proc(dir: string) -> bool {
    if dir == "" || !os.is_dir(dir) do return false
    visited := make(map[string]bool, 32, context.temp_allocator)
    _walk_odin :: proc(cur: string, depth: int, visited: ^map[string]bool) -> bool {
        if depth > 16 do return false
        target := cur
        if link, lerr := os.read_link(cur, context.temp_allocator); lerr == nil && link != "" {
            if !filepath.is_abs(link) {
                if joined, jerr := filepath.join({filepath.dir(cur), link}, context.temp_allocator); jerr == nil && joined != "" {
                    target = joined
                } else {
                    target = link
                }
            } else {
                target = link
            }
        }
        canon := target
        if ap, aerr := filepath.abs(target, context.temp_allocator); aerr == nil && ap != "" {
            if cp, cerr := filepath.clean(ap, context.temp_allocator); cerr == nil && cp != "" {
                canon = cp
            } else {
                canon = ap
            }
        }
        norm_key := strings.trim_right(_norm_slashes(canon, context.temp_allocator), "/")
        when ODIN_OS == .Windows {
            key := strings.to_lower(norm_key, context.temp_allocator)
        } else {
            key := norm_key
        }
        if key in visited^ do return false
        visited^[key] = true

        h, err := os.open(cur)
        if err != nil do return false
        defer os.close(h)
        entries, rerr := os.read_dir(h, -1, context.temp_allocator)
        if rerr != nil do return false
        defer os.file_info_slice_delete(entries, context.temp_allocator)
        for e in entries {
            if strings.has_prefix(e.name, ".") do continue
            if e.type == .Regular {
                if strings.has_suffix(e.name, ".odin") {
                    return true
                }
                continue
            }
            if e.type != .Directory && e.type != .Symlink do continue
            switch e.name {
            case "library", "UserSettings", "ProjectSettings", "builds", "logs",
                 "external", "samples", "cache", "Temp", "input_actions", "lib",
                 "tests", "run_configs", "gen":
                continue
            }
            sub, jerr := filepath.join({cur, e.name}, context.temp_allocator)
            if jerr != nil do continue
            if e.type == .Symlink && !os.is_dir(sub) do continue
            if _walk_odin(sub, depth + 1, visited) do return true
        }
        return false
    }
    return _walk_odin(dir, 0, &visited)
}

project_read_main_scene :: proc(project_dir := "", allocator := context.temp_allocator) -> string {
    dir := project_dir != "" ? project_dir : active_project_root(context.temp_allocator)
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
    if path_overlaps_engine_root(dir) do return false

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
    if trimmed == "." || trimmed == ".." || strings.has_suffix(trimmed, ".") {
        return "", "Project name cannot be '.' or '..' or end with a dot.", false
    }
    for c in trimmed {
        switch c {
        case '<', '>', ':', '"', '/', '\\', '|', '?', '*', '(', ')', '&', '%', '^', ';', '!':
            return "", "Project name cannot contain < > : \" / \\ | ? * ( ) & % ^ ; !", false
        }
        if c < 32 {
            return "", "Project name contains invalid control characters.", false
        }
    }
    upper := strings.to_upper(trimmed, context.temp_allocator)
    upper_stem := upper
    if dot := strings.index_byte(upper, '.'); dot >= 0 {
        upper_stem = upper[:dot]
    }
    for reserved in ([?]string{
        "CON", "PRN", "AUX", "NUL",
        "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
    }) {
        if upper == reserved || upper_stem == reserved {
            return "", "Project name uses a reserved system name.", false
        }
    }
    return trimmed, "", true
}

// env_with_bundled_odin_root returns an environment slice where `ODIN_ROOT` is pinned
// to `<engine_root>/tools/odin` (when bundled Odin exists), preventing an external machine
// `ODIN_ROOT` from hijacking stdlib/vendor resolution in editor-spawned child builds.
env_with_bundled_odin_root :: proc(base_env: []string = nil, allocator := context.temp_allocator) -> []string {
    eng_r := engine_root(context.temp_allocator)
    bundled_root := ""
    if eng_r != "" {
        if j, err := filepath.join({eng_r, "tools", "odin"}, context.temp_allocator); err == nil && os.is_dir(j) {
            bundled_root = j
        }
    }
    if bundled_root == "" {
        if abs_b, err := filepath.abs("tools/odin", context.temp_allocator); err == nil && os.is_dir(abs_b) {
            bundled_root = abs_b
        }
    }
    if bundled_root == "" do return base_env
    src := base_env
    if src == nil {
        cur, err := os.environ(allocator)
        if err != nil do return nil
        src = cur
    }
    out := make([dynamic]string, 0, len(src) + 1, allocator)
    for kv in src {
        if eq := strings.index_byte(kv, '='); eq > 0 && strings.equal_fold(kv[:eq], "ODIN_ROOT") {
            continue
        }
        append(&out, kv)
    }
    append(&out, fmt.aprintf("ODIN_ROOT=%s", bundled_root, allocator = allocator))
    return out[:]
}

// project_scaffold_new creates `<parent_dir>/<project_name>` with `haati.project`,
// starter `assets/scenes/main.scene` (+ `.meta` UUID), folders, optional template Odin code, and initial `editor_settings.json`.
project_scaffold_new :: proc(
    parent_dir: string,
    project_name: string,
    allocator := context.temp_allocator,
    template: Project_Template_Kind = .Blank_Project,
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
    // Reject creating a project equal to, inside, or an ancestor of `Haati_Engine/` —
    // `tools/haati` refuses to mount/compile any project overlapping the engine root.
    if path_overlaps_engine_root(target) {
        return "", "Project folder cannot be inside, equal to, or an ancestor of the Haati Engine folder.", false
    }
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
        "assets/materials",
        "assets/scripts",
        "assets/textures",
        "ProjectSettings",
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

    meta_kv := fmt.tprintf("guid = %q\n", scene_guid_str)
    meta_path, _ := filepath.join({target, "assets", "scenes", "main.scene.meta"}, context.temp_allocator)
    if os.write_entire_file(meta_path, transmute([]u8)meta_kv) != nil {
        return "", "Failed to write main.scene.meta", false
    }

    _Scaffold_CSG_Brush :: struct {
        id:              u32,
        name:            string,
        op:              u8,
        primitive:       u8,
        material_preset: u8,
        center:          [3]f32,
        size:            [3]f32,
        yaw_deg:         f32,
        uv_scale:        f32,
        color:           [4]u8,
        destructible:    bool,
        anchored:        bool,
    }
    _Scaffold_CSG_Volume :: struct {
        base:                 CompData,
        chunk_size:           f32,
        custom_material_guid: Asset_GUID,
        next_brush_id:        u32,
        brushes:              []_Scaffold_CSG_Brush,
    }
    _mk_tr :: proc(
        lid: Local_ID,
        name: string,
        pos: [3]f32,
        rot: [4]f32,
        parent_lid: Local_ID,
        child_lids: []Local_ID,
        comp_lids: []Local_ID,
    ) -> Transform {
        ch := make([dynamic]Ref, 0, len(child_lids), context.temp_allocator)
        for cid in child_lids do append(&ch, Ref{pptr = PPtr{local_id = cid}})
        comps := make([dynamic]Owned, 0, len(comp_lids), context.temp_allocator)
        for clid in comp_lids do append(&comps, Owned{local_id = clid})
        return Transform{
            local_id     = lid,
            name         = name,
            is_active    = true,
            position     = pos,
            rotation     = rot,
            scale        = {1, 1, 1},
            render_layer = 1,
            parent       = Ref{pptr = PPtr{local_id = parent_lid}},
            children     = ch,
            components   = comps,
        }
    }

    sf := SceneFile{
        schema_version = SCENE_SCHEMA_VERSION,
        root           = 1,
        transforms     = make([dynamic]Transform, 0, 5, context.temp_allocator),
        components     = make([dynamic]Scene_TLV, 0, 4, context.temp_allocator),
    }

    cam: Camera
    reset_Camera(&cam)
    cam.base = CompData{enabled = true, local_id = 3}
    cam.orthographic_size = 6.0

    sun: Light
    reset_Light(&sun)
    sun.base = CompData{enabled = true, local_id = 5}
    sun.color = {1.0, 0.98, 0.92, 1.0}
    sun.shadow_strength = 0.72
    sun.shadow_bias = 0.0015

    if template == .Engine_Test_Sandbox {
        floor_mat_uuid := uuid.generate_v4()
        block_mat_uuid := uuid.generate_v4()
        floor_mat_guid_str := uuid.to_string(floor_mat_uuid, context.temp_allocator)
        block_mat_guid_str := uuid.to_string(block_mat_uuid, context.temp_allocator)

        floor_mat: Material
        reset_Material(&floor_mat)
        floor_mat.color = {0.36, 0.39, 0.44, 1.0}
        floor_mat.roughness = 0.72
        floor_mat.metallic = 0.04
        floor_mat_p, _ := filepath.join({target, "assets", "materials", "Sandbox_Floor.mat"}, context.temp_allocator)
        floor_blob, floor_ok := material_encode_binary(floor_mat, context.temp_allocator)
        cleanup_Material(&floor_mat)
        if !floor_ok || len(floor_blob) == 0 || !os_write_file_atomic(floor_mat_p, floor_blob) {
            return "", "Failed to write starter assets/materials/Sandbox_Floor.mat", false
        }
        floor_meta_p, _ := filepath.join({target, "assets", "materials", "Sandbox_Floor.mat.meta"}, context.temp_allocator)
        floor_meta_kv := fmt.tprintf("guid = %q\n", floor_mat_guid_str)
        _ = os_write_file_atomic(floor_meta_p, transmute([]u8)floor_meta_kv)

        block_mat: Material
        reset_Material(&block_mat)
        block_mat.color = {0.82, 0.56, 0.28, 1.0}
        block_mat.roughness = 0.42
        block_mat.metallic = 0.12
        block_mat_p, _ := filepath.join({target, "assets", "materials", "Sandbox_Block.mat"}, context.temp_allocator)
        block_blob, block_ok := material_encode_binary(block_mat, context.temp_allocator)
        cleanup_Material(&block_mat)
        if !block_ok || len(block_blob) == 0 || !os_write_file_atomic(block_mat_p, block_blob) {
            return "", "Failed to write starter assets/materials/Sandbox_Block.mat", false
        }
        block_meta_p, _ := filepath.join({target, "assets", "materials", "Sandbox_Block.mat.meta"}, context.temp_allocator)
        block_meta_kv := fmt.tprintf("guid = %q\n", block_mat_guid_str)
        _ = os_write_file_atomic(block_meta_p, transmute([]u8)block_meta_kv)

        cam.clear_color = {0.12, 0.16, 0.24, 1.0}
        sun.intensity = 1.35
        sun.ambient = 0.18

        append(&sf.transforms, _mk_tr(1, "Root",          {0, 0, 0},     QUAT_IDENTITY,                        0, {2, 4, 6, 8}, {}))
        append(&sf.transforms, _mk_tr(2, "Main Camera",   {0, 3.2, 8.5}, {-0.14780942, 0, 0, 0.9890159},       1, {},           {3}))
        append(&sf.transforms, _mk_tr(4, "Sun Light",     {0, 8.0, 0},   {-0.35355338, 0.35355338, 0.1464466, 0.8535534}, 1, {}, {5}))
        append(&sf.transforms, _mk_tr(6, "Sandbox Floor", {0, 0, 0},     QUAT_IDENTITY,                        1, {},           {7}))
        append(&sf.transforms, _mk_tr(8, "Test Block",    {0, 1.0, 0},   QUAT_IDENTITY,                        1, {},           {9}))

        if ct, cok := tlv_encode_any(&cam, typeid_of(Camera), context.temp_allocator, EXT_TYPE_KEY, "7a3b9c1d-2e4f-5a6b-8c7d-9e0f1a2b3c4d"); cok do append(&sf.components, ct)
        if lt, lok := tlv_encode_any(&sun, typeid_of(Light),  context.temp_allocator, EXT_TYPE_KEY, "9f36ee91-34b6-4636-a360-ee872af0436b"); lok do append(&sf.components, lt)

        floor_brush := [1]_Scaffold_CSG_Brush{{
            id = 1, name = "Floor Slab", center = {0, -0.25, 0}, size = {24, 0.5, 24},
            uv_scale = 1.0, color = {255, 255, 255, 255}, destructible = false, anchored = true,
        }}
        floor_vol := _Scaffold_CSG_Volume{
            base = CompData{enabled = true, local_id = 7}, chunk_size = 8.0,
            custom_material_guid = Asset_GUID(floor_mat_uuid), next_brush_id = 2, brushes = floor_brush[:],
        }
        if ft, fok := tlv_encode_any(&floor_vol, typeid_of(_Scaffold_CSG_Volume), context.temp_allocator, EXT_TYPE_KEY, "a48c7e21-9b34-4d12-8f65-3c91a7b4e210"); fok do append(&sf.components, ft)

        block_brush := [1]_Scaffold_CSG_Brush{{
            id = 1, name = "Test Cube", center = {0, 0, 0}, size = {2, 2, 2},
            uv_scale = 1.0, color = {255, 255, 255, 255}, destructible = true, anchored = false,
        }}
        block_vol := _Scaffold_CSG_Volume{
            base = CompData{enabled = true, local_id = 9}, chunk_size = 8.0,
            custom_material_guid = Asset_GUID(block_mat_uuid), next_brush_id = 2, brushes = block_brush[:],
        }
        if bt, bok := tlv_encode_any(&block_vol, typeid_of(_Scaffold_CSG_Volume), context.temp_allocator, EXT_TYPE_KEY, "a48c7e21-9b34-4d12-8f65-3c91a7b4e210"); bok do append(&sf.components, bt)
    } else {
        cam.clear_color = {0.14, 0.20, 0.30, 1.0}
        sun.intensity = 1.2
        sun.ambient = 0.15

        append(&sf.transforms, _mk_tr(1, "Root",              {0, 0, 0},   QUAT_IDENTITY,                       0, {2, 4}, {}))
        append(&sf.transforms, _mk_tr(2, "Main Camera",       {0, 2.0, 8}, QUAT_IDENTITY,                       1, {},     {3}))
        append(&sf.transforms, _mk_tr(4, "Directional Light", {0, 6.0, 0}, {-0.38268343, 0, 0, 0.92387953},     1, {},     {5}))

        if ct, cok := tlv_encode_any(&cam, typeid_of(Camera), context.temp_allocator, EXT_TYPE_KEY, "7a3b9c1d-2e4f-5a6b-8c7d-9e0f1a2b3c4d"); cok do append(&sf.components, ct)
        if lt, lok := tlv_encode_any(&sun, typeid_of(Light),  context.temp_allocator, EXT_TYPE_KEY, "9f36ee91-34b6-4636-a360-ee872af0436b"); lok do append(&sf.components, lt)
    }
    scene_path, _ := filepath.join({target, "assets", "scenes", "main.scene"}, context.temp_allocator)
    bin_owned, bin_ok := scene_binary_encode(&sf)
    if !bin_ok || len(bin_owned) == 0 {
        return "", "Failed to encode binary starter assets/scenes/main.scene", false
    }
    defer delete(bin_owned)
    if !os_write_file_atomic(scene_path, bin_owned) {
        return "", "Failed to write starter assets/scenes/main.scene", false
    }

    init_ed_settings := strings.concatenate({
        "{\n  \"open_scene_guids\": [\"", scene_guid_str, "\"],\n",
        "  \"open_scene_paths\": [\"assets/scenes/main.scene\"],\n",
        "  \"has_view_state\": true,\n",
        "  \"show_scene\": true,\n",
        "  \"show_scene_2d\": false,\n",
        "  \"show_game\": false,\n",
        "  \"show_console\": true,\n",
        "  \"show_output\": true\n}\n",
    }, context.temp_allocator)
    ed_settings_path, _ := filepath.join({target, "UserSettings", "editor_settings.json"}, context.temp_allocator)
    _ = os.write_entire_file(ed_settings_path, transmute([]u8)init_ed_settings)

    // Minimal plugin manifest & starter script for the Engine Test Sandbox template
    if template == .Engine_Test_Sandbox {
        slug := project_slug_from_name(clean_name, context.temp_allocator)
        plug_guid := uuid.to_string(uuid.generate_v4(), context.temp_allocator)
        plug_manifest := catalog.kv_format_plugin_manifest(
            slug, plug_guid,
            fmt.tprintf("%s engine test sandbox", clean_name),
            {"cad_csg", "physics3d", "physics_sdf"},
            false, false, context.temp_allocator,
        )
        plug_p, _ := filepath.join({target, "haati.plugin"}, context.temp_allocator)
        _ = os.write_entire_file(plug_p, transmute([]u8)plug_manifest)

        starter_odin := fmt.tprintf(
            "package %s_assets_scripts\n\nimport \"haati:engine\"\n\n// Starter Haati component (Inspector -> Add Component -> Sandbox/TestMarker).\n// Field tags use Odin backticks (`...`) — type ` inside a struct field for autocomplete.\n@(component={{menu=\"Sandbox/TestMarker\"}})\nTestMarker :: struct {{\n\tusing base: engine.CompData,\n\tspeed:      f32 `range:\"0, 20\" tooltip:\"Movement speed (m/s)\"`,\n}}\n\nreset_TestMarker :: proc(c: ^TestMarker) {{\n\tif c == nil do return\n\tc.speed = 1.0\n}}\n",
            slug,
        )
        odin_p, _ := filepath.join({target, "assets", "scripts", "sandbox_test.odin"}, context.temp_allocator)
        _ = os.write_entire_file(odin_p, transmute([]u8)starter_odin)
    }

    tmpl_name := "blank_project"
    switch template {
    case .Blank_Project:       tmpl_name = "blank_project"
    case .Engine_Test_Sandbox: tmpl_name = "engine_test_sandbox"
    }

    now_unix := time.now()._nsec / 1_000_000_000
    manifest := Project_Manifest{
        name           = clean_name,
        engine_version = "0.1.0",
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
    headless_or_import := false
    has_cli_project := false
    cli_proj := ""
    for i := 0; i < len(args); i += 1 {
        arg := args[i]
        if arg == "--project-hub" || arg == "--no-project" {
            force_hub = true
        } else if arg == "--import-only" || arg == "--headless" {
            headless_or_import = true
        } else if strings.has_prefix(arg, "--project=") {
            has_cli_project = true
            cli_proj = strings.trim_space(arg[len("--project="):])
        } else if arg == "--project" {
            has_cli_project = true
            if i + 1 < len(args) {
                cli_proj = strings.trim_space(args[i + 1])
                i += 1
            } else {
                cli_proj = ""
            }
        }
    }
    if force_hub {
        enter_project_hub_startup_mode()
        return "", true
    }

    candidate := cli_proj
    if !has_cli_project {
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
    }

    if candidate != "" && os.is_dir(candidate) && !path_overlaps_engine_root(candidate) {
        abs_p := candidate
        if resolved, aerr := filepath.abs(candidate, context.temp_allocator); aerr == nil {
            abs_p = resolved
        }
        norm_p := _norm_slashes(abs_p, context.temp_allocator)
        if os.set_working_directory(norm_p) == nil {
            disp := project_read_display_name(norm_p, context.temp_allocator)
            sync.rw_mutex_lock(&_roots_mu)
            if _active_project_root != "" do delete(_active_project_root, runtime.default_allocator())
            if _active_project_name != "" do delete(_active_project_name, runtime.default_allocator())
            _active_project_root = strings.clone(norm_p, runtime.default_allocator())
            _active_project_name = strings.clone(disp, runtime.default_allocator())
            _project_hub_startup_mode = false
            sync.rw_mutex_unlock(&_roots_mu)
            if !headless_or_import {
                _ = launcher_record_open_project(norm_p, disp, custom_launcher_path)
            }
            input_actions_reload_for_active_project()
            return active_project_root(context.temp_allocator), false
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
        } else {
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
         "or_else", "or_return", "or_break", "or_continue", "nil", "true", "false",
         "matrix", "where", "asm":
        s = fmt.tprintf("pkg_%s", s)
    }
    res, _ := strings.clone(s, allocator)
    return res
}

// Extracts the `package <name>` identifier and its exact byte span `[ident_start, ident_end)` in `src`,
// properly handling UTF-8 BOM, nested/consecutive `/* ... */` block comments, `//` line comments, and `#+` build tags.
extract_odin_package_span :: proc(src: string, allocator := context.temp_allocator) -> (pkg_name: string, line_1based: int, ident_start: int, ident_end: int, found: bool) {
    if len(src) == 0 do return "", 0, 0, 0, false
    i := 0
    if len(src) >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF {
        i = 3
    }
    line_no := 1
    comment_depth := 0
    for i < len(src) {
        c := src[i]
        if comment_depth > 0 {
            if c == '\n' {
                line_no += 1
                i += 1
            } else if i + 1 < len(src) && c == '/' && src[i + 1] == '*' {
                comment_depth += 1
                i += 2
            } else if i + 1 < len(src) && c == '*' && src[i + 1] == '/' {
                comment_depth -= 1
                i += 2
            } else {
                i += 1
            }
            continue
        }
        if c == ' ' || c == '\t' || c == '\r' {
            i += 1
            continue
        }
        if c == '\n' {
            line_no += 1
            i += 1
            continue
        }
        if i + 1 < len(src) && c == '/' && src[i + 1] == '*' {
            comment_depth = 1
            i += 2
            continue
        }
        if (i + 1 < len(src) && c == '/' && src[i + 1] == '/') || (i + 1 < len(src) && c == '#' && src[i + 1] == '+') {
            for i < len(src) && src[i] != '\n' do i += 1
            continue
        }
        if i + 7 <= len(src) && src[i : i + 7] == "package" &&
           (i + 7 == len(src) || src[i + 7] == ' ' || src[i + 7] == '\t' || src[i + 7] == '\r' || src[i + 7] == '\n') {
            p := i + 7
            for p < len(src) && (src[p] == ' ' || src[p] == '\t') do p += 1
            start := p
            end := p
            for end < len(src) {
                ch := src[end]
                if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' {
                    end += 1
                } else {
                    break
                }
            }
            if end > start {
                res, _ := strings.clone(src[start:end], allocator)
                return res, line_no, start, end, true
            }
            return "", line_no, start, start, true
        }
        break
    }
    return "", 0, 0, 0, false
}

// Extracts the `package <name>` identifier from raw Odin source (ignoring leading comments & `#+` build tags).
extract_odin_package_name :: proc(src: string, allocator := context.temp_allocator) -> (pkg_name: string, line_1based: int, found: bool) {
    pkg, ln, _, _, ok := extract_odin_package_span(src, allocator)
    return pkg, ln, ok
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

    // Helper: format `<slug>` or `<slug>_<sub>` preserving sub-folder casing exactly like `prebuild/packages_gen`.
    // Project library packages (`<proj>/lib/<name>`) are standalone `-collection:project=` libraries
    // imported via `project:lib/<name>` and declare `package <name>` (never `<slug>_lib_<name>`).
    _format_pkg_with_sub :: proc(slug, sub_rel: string, alloc: runtime.Allocator) -> string {
        clean_slug := sanitize_odin_package_ident(slug, context.temp_allocator, preserve_case = false)
        if clean_slug == "" do return ""
        sub_t := strings.trim(sub_rel, "/")
        if sub_t == "" {
            r, _ := strings.clone(clean_slug, alloc)
            return r
        }
        low_sub := strings.to_lower(sub_t, context.temp_allocator)
        if strings.has_prefix(low_sub, "lib/") {
            leaf := filepath.base(sub_t)
            if lib_pkg := sanitize_odin_package_ident(leaf, alloc, preserve_case = false); lib_pkg != "" {
                return lib_pkg
            }
        }
        sb := strings.builder_make(0, len(sub_t), context.temp_allocator)
        prev_us := false
        for r in sub_t {
            if (r >= 'A' && r <= 'Z') || (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
                strings.write_byte(&sb, byte(r))
                prev_us = false
            } else if strings.builder_len(sb) > 0 && !prev_us {
                strings.write_byte(&sb, '_')
                prev_us = true
            }
        }
        flat_sub := strings.trim(strings.to_string(sb), "_")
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
            check_dir := norm_trim
            for strings.has_prefix(check_dir, "./") do check_dir = check_dir[2:]
            if check_dir == "." || check_dir == "" || paths_equal(check_dir, proj_root) {
                return _format_pkg_with_sub(slug, "", allocator), true
            }
            if !filepath.is_abs(check_dir) {
                lo_chk := strings.to_lower(check_dir, context.temp_allocator)
                is_engine_rel := false
                for ep in ([?]string{"packages", "plugins", "core_components", "haati"}) {
                    if lo_chk == ep || (len(lo_chk) > len(ep) && strings.has_prefix(lo_chk, ep) && lo_chk[len(ep)] == '/') {
                        is_engine_rel = true
                        break
                    }
                }
                if !is_engine_rel {
                    if joined, jerr := filepath.join({proj_root, check_dir}, context.temp_allocator); jerr == nil {
                        if jc, cerr := filepath.clean(joined, context.temp_allocator); cerr == nil && jc != "" {
                            check_dir = strings.trim_right(_norm_slashes(jc, context.temp_allocator), "/")
                        }
                    }
                }
            }
            if paths_equal(check_dir, proj_root) {
                return _format_pkg_with_sub(slug, "", allocator), true
            }
            proj_pref := strings.concatenate({proj_root, "/"}, context.temp_allocator)
            if len(check_dir) > len(proj_pref) && paths_equal(check_dir[:len(proj_pref)], proj_pref) {
                return _format_pkg_with_sub(slug, check_dir[len(proj_pref):], allocator), true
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
    low_eng := strings.to_lower(eng_r, context.temp_allocator)
    in_eng := low_eng != "" && (low_norm == low_eng || (len(low_norm) > len(low_eng) && strings.has_prefix(low_norm, low_eng) && low_norm[len(low_eng)] == '/'))
    if norm_trim != "" && norm_trim != "." && !in_eng {
        probe := norm_trim
        sub_acc := ""
        for step := 0; step < 8 && probe != "" && probe != "."; step += 1 {
            ps_dir, _ := filepath.join({probe, "ProjectSettings"}, context.temp_allocator)
            if os.is_dir(ps_dir) {
                proj_slug := project_slug_from_name(filepath.base(probe), context.temp_allocator)
                if pkg := _format_pkg_with_sub(proj_slug, sub_acc, allocator); pkg != "" {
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

// Extracts `@(component)` struct names from an `.odin` source file.
extract_all_component_struct_names :: proc(content: string, allocator := context.temp_allocator) -> [dynamic]string {
    names := make([dynamic]string, allocator)
    search_start := 0
    for {
        rel_idx := strings.index(content[search_start:], "@(component")
        if rel_idx < 0 do break
        comp_idx := search_start + rel_idx

        remaining := content[comp_idx:]
        struct_idx := strings.index(remaining, "::")
        if struct_idx < 0 {
            search_start = comp_idx + len("@(component")
            continue
        }

        prefix := strings.trim_space(remaining[:struct_idx])
        tokens := strings.fields(prefix, context.temp_allocator)
        if len(tokens) > 0 {
            last_token := tokens[len(tokens) - 1]
            clean_id := strings.trim(last_token, " \t\r\n():;,")
            if len(clean_id) > 0 {
                append(&names, strings.clone(clean_id, allocator))
            }
        }
        search_start = comp_idx + struct_idx + 2
    }
    return names
}
