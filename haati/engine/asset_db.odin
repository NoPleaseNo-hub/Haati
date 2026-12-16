package engine

import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "core:path/filepath"
import "core:encoding/uuid"
import catalog "catalog"
import "log"

ASSET_DB_BIN_PATH    :: "library/asset_db.bin"
_ASSET_DB_BIN_MAGIC  :: "HTADB001"
_ASSET_DB_BIN_VER    :: u32(1)

// Which pipeline feeds the AssetDB (docs/AssetPipeline.md "Asset catalog and
// builds"). Both end at the same loaders — they differ in where content
// comes from.
Asset_Pipeline_Kind :: enum {
    // Dev, the zero value: scan assets/, read metas, import lazily.
    Import,
    // Everything resolves from a catalog file (asset_db_init_from_catalog):
    // refresh no-ops and runtime imports are refused — the catalog is
    // authoritative, a miss is an error, never repair work.
    Catalog,
}

// A sub-asset that carries its OWN guid (a clip inside a model): the asset
// that owns it, its id in that asset's sub-asset id space, and the picker
// kind it answers to (the extension a field's `ext:` tag would name, "anim").
// The sub guid is also in guid_to_path, mapped to the OWNER's path, so path
// lookups, the catalog and the export's guid harvest treat it as an asset
// without knowing it is nested. path_to_guid stays one-to-one.
Sub_Asset_Ref :: struct {
    owner: Asset_GUID,
    id:    Local_ID,
    kind:  string, // static literal, never freed
}

AssetDB :: struct {
    guid_to_path: map[uuid.Identifier]string,
    path_to_guid: map[string]uuid.Identifier,
    subs:         map[uuid.Identifier]Sub_Asset_Ref,
    root_path:    string,
    pipeline:     Asset_Pipeline_Kind,
    // The catalog's pinned boot scene ({} = none) — what the app loads under
    // the catalog pipeline when no scene argument is given.
    boot_scene:   Asset_GUID,

    // Root-info index for the object picker (docs/ObjectPicker.md): per scene
    // asset, its root transform; assets_by_type answers "scene assets whose
    // ROOT has component X" without parsing files. TypeKey keys are safe here
    // because the index is runtime-only, rebuilt from type GUIDs on change.
    root_info:      map[Asset_GUID]Asset_Root_Info,
    // Values are complete persistent pointers into the asset (guid + the root
    // component's local_id — the root transform's own lid for .Transform), so
    // a picker assignment IS the PPtr, same as Unity's guid+fileID.
    assets_by_type: map[TypeKey][dynamic]PPtr,

    // Refresh snapshot (Unity's SourceAssetDB idea): per path, the stamp seen
    // at the last refresh. asset_db_refresh diffs the tree against this and
    // touches ONLY what changed — no polling, no OS watcher; the caller
    // decides when to refresh (editor: on window focus + own file operations).
    // Keys are owned clones. Directories get a zero stamp: tracked for
    // create/delete only (their mtimes churn with every child change).
    file_state: map[string]Asset_File_Stamp,
    lazy_scene_dirs_scanned: bool,
    missing_guids: map[uuid.Identifier]bool,
}

Asset_Root_Info :: struct {
    root_local_id: Local_ID,
    root_name:     string, // owned
    is_variant:    bool,   // file inherits a base (root NS with transform_parent == 0)
    base_prefab:   Asset_GUID, // is_variant only: the Base Prefab it inherits from
}

// A source file's stamp, its .meta's included: a meta changed outside the
// editor (a git checkout, a pull, an external edit) is a change to the asset,
// since the meta holds its import settings.
Asset_File_Stamp :: struct {
    mtime:      time.Time,
    size:       i64,
    meta_mtime: time.Time,
    meta_size:  i64,
}

asset_db: AssetDB
@(private = "package") _asset_db_mu: sync.RW_Mutex

// Installed packages (docs/Plugins.md): every folder in packages/ (a cwd
// sibling of the assets root) is an installed package, and its assets/
// subtree is an additional asset-db root. The assets/ folder is ENSURED
// (created if missing) so package roots always resolve.
ASSET_DB_PACKAGES_DIR :: "packages"

Asset_Package_Root :: struct {
    name:        string, // package folder name
    assets_path: string, // "packages/<name>/assets"
}

// Temp-allocated, sorted by name. Empty when packages/ doesn't exist (tests,
// bare projects).
@(private = "file")
_collect_scene_level_child_dirs :: proc(parent_dir: string, allocator := context.temp_allocator) -> []string {
    out := make([dynamic]string, 0, 2, allocator)
    h, err := os.open(parent_dir)
    if err != nil do return out[:]
    defer os.close(h)
    entries, rerr := os.read_dir(h, -1, context.temp_allocator)
    if rerr != nil do return out[:]
    defer os.file_info_slice_delete(entries, context.temp_allocator)
    for e in entries {
        if !strings.equal_fold(e.name, "scenes") && !strings.equal_fold(e.name, "levels") do continue
        cand, _ := filepath.join({parent_dir, e.name}, context.temp_allocator)
        if e.type == .Directory || (e.type == .Symlink && os.is_dir(cand)) {
            append(&out, strings.clone(e.name, allocator))
        }
    }
    slice.sort(out[:])
    return out[:]
}

asset_db_package_roots :: proc() -> []Asset_Package_Root {
    roots := make([dynamic]Asset_Package_Root, context.temp_allocator)
    pkgs_dir := ASSET_DB_PACKAGES_DIR
    use_active := has_active_project() && (asset_db.root_path == "" || asset_db.root_path == "assets")
    if use_active {
        if ep := engine_packages_dir(context.temp_allocator); ep != "" {
            pkgs_dir = ep
        }
    }
    if handle, err := os.open(pkgs_dir); err == nil {
        defer os.close(handle)
        if entries, rerr := os.read_dir(handle, -1, context.temp_allocator); rerr == nil {
            defer os.file_info_slice_delete(entries, context.temp_allocator)
            for entry in entries {
                if strings.has_prefix(entry.name, ".") do continue
                // A symlinked package (samples installed via symlink) reads as
                // .Symlink here — follow it, everything below resolves normally.
                // Skip any compile-mount junction pointing back to `active_project_root()`.
                if entry.type != .Directory {
                    full, _ := filepath.join({pkgs_dir, entry.name}, context.temp_allocator)
                    if entry.type != .Symlink || !os.is_dir(full) do continue
                    if use_active {
                        if link_target, lerr := os.read_link(full, context.temp_allocator); lerr == nil && link_target != "" {
                            resolved := link_target
                            if !filepath.is_abs(link_target) {
                                if j, jerr := filepath.join({pkgs_dir, link_target}, context.temp_allocator); jerr == nil && j != "" {
                                    resolved = j
                                }
                            }
                            if abs_t, aerr := filepath.abs(resolved, context.temp_allocator); aerr == nil && abs_t != "" {
                                resolved = abs_t
                            }
                            if clean_t, cerr := filepath.clean(resolved, context.temp_allocator); cerr == nil && clean_t != "" {
                                resolved = clean_t
                            }
                            if paths_equal(resolved, active_project_root(context.temp_allocator)) do continue
                        }
                    }
                }
                raw_assets_path, _ := filepath.join({pkgs_dir, entry.name, "assets"}, context.temp_allocator)
                has_assets_dir := os.is_dir(raw_assets_path)
                if !use_active && !has_assets_dir {
                    os.make_directory(raw_assets_path) // ensure — no-op when it exists
                    has_assets_dir = os.is_dir(raw_assets_path)
                }
                if has_assets_dir {
                    assets_path, _ := strings.replace_all(raw_assets_path, "\\", "/", context.temp_allocator)
                    append(&roots, Asset_Package_Root{name = strings.clone(entry.name, context.temp_allocator), assets_path = assets_path})
                }
                pkg_root_dir, _ := filepath.join({pkgs_dir, entry.name}, context.temp_allocator)
                for extra_sub in _collect_scene_level_child_dirs(pkg_root_dir, context.temp_allocator) {
                    raw_extra_path, _ := filepath.join({pkg_root_dir, extra_sub}, context.temp_allocator)
                    if os.is_dir(raw_extra_path) {
                        extra_path, _ := strings.replace_all(raw_extra_path, "\\", "/", context.temp_allocator)
                        append(&roots, Asset_Package_Root{name = strings.clone(entry.name, context.temp_allocator), assets_path = extra_path})
                    }
                }
            }
        }
    }
    if use_active {
        slug := active_project_slug(context.temp_allocator)
        for extra_sub in _collect_scene_level_child_dirs(".", context.temp_allocator) {
            if os.is_dir(extra_sub) {
                append(&roots, Asset_Package_Root{name = strings.clone(slug, context.temp_allocator), assets_path = extra_sub})
            }
        }
    }
    slice.sort_by(roots[:], proc(a, b: Asset_Package_Root) -> bool {
        if a.name != b.name do return a.name < b.name
        return a.assets_path < b.assets_path
    })
    return roots[:]
}

// Storage init + a scan request through the refresh seam. The scan itself is
// editor-side (engine_editor/pipeline) — with no refresh proc installed (a
// binary without the pipeline) the maps just start empty.
asset_db_init :: proc(root: string) {
    _asset_db_init_storage(root)
    asset_db_request_refresh()
}

// Fast cached editor boot: hydrates `asset_db` directly from `library/asset_db.bin`
// (`HTADB001`) with zero blocking disk scan or JSON parse when available. Falls back
// to a full parallel scan on cold boot and saves `library/asset_db.bin` for next launch.
asset_db_init_cached :: proc(root: string, bin_path: string = ASSET_DB_BIN_PATH) -> (warm_hit: bool) {
    _asset_db_init_storage(root)
    if asset_db_load_binary_cache(root, bin_path) {
        return true
    }
    asset_db_request_refresh()
    _ = asset_db_save_binary_cache(bin_path)
    return false
}

@(private = "file")
_asset_db_init_storage :: proc(root: string) {
    asset_db_shutdown()
    asset_db.pipeline = .Import
    alloc := runtime.default_allocator()
    asset_db.root_path = strings.clone(root, alloc)
    asset_db.guid_to_path = make(map[uuid.Identifier]string, alloc)
    asset_db.path_to_guid = make(map[string]uuid.Identifier, alloc)
    asset_db.subs = make(map[uuid.Identifier]Sub_Asset_Ref, alloc)
    asset_db.root_info = make(map[Asset_GUID]Asset_Root_Info, alloc)
    asset_db.assets_by_type = make(map[TypeKey][dynamic]PPtr, alloc)
    asset_db.file_state = make(map[string]Asset_File_Stamp, alloc)
    asset_db.missing_guids = make(map[uuid.Identifier]bool, alloc)
}

@(private = "file")
_asset_db_reset_loaded_entries :: proc() {
    saved_root := asset_db.root_path
    saved_pipe := asset_db.pipeline
    saved_boot := asset_db.boot_scene
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc

    _free_maps()
    _free_root_index()
    for _, p in _headless_scene_cache {
        delete(p)
    }
    delete(_headless_scene_cache)
    _headless_scene_cache = nil
    _headless_scene_scanned = false
    for path in asset_db.file_state {
        delete(path)
    }
    delete(asset_db.file_state)

    asset_db = {}
    asset_db.root_path = saved_root
    asset_db.pipeline = saved_pipe
    asset_db.boot_scene = saved_boot
    asset_db.guid_to_path = make(map[uuid.Identifier]string)
    asset_db.path_to_guid = make(map[string]uuid.Identifier)
    asset_db.subs = make(map[uuid.Identifier]Sub_Asset_Ref)
    asset_db.root_info = make(map[Asset_GUID]Asset_Root_Info)
    asset_db.assets_by_type = make(map[TypeKey][dynamic]PPtr)
    asset_db.file_state = make(map[string]Asset_File_Stamp)
    asset_db.missing_guids = make(map[uuid.Identifier]bool)
}

asset_db_save_binary_cache :: proc(bin_path: string = ASSET_DB_BIN_PATH) -> bool {
    sync.rw_mutex_shared_lock(&_asset_db_mu)
    defer sync.rw_mutex_shared_unlock(&_asset_db_mu)
    if asset_db.pipeline != .Import || len(asset_db.root_path) == 0 {
        return false
    }
    alloc := context.temp_allocator
    w := _Bin_Writer{buf = make([dynamic]u8, 0, max(1024, len(asset_db.file_state) * 96), alloc)}
    append(&w.buf, ..transmute([]u8)string(_ASSET_DB_BIN_MAGIC))
    _bw_u32(&w, _ASSET_DB_BIN_VER)
    _bw_str(&w, asset_db.root_path)

    // 1. file_state + associated path<->guid mappings
    _bw_u32(&w, u32(len(asset_db.file_state)))
    for path, stamp in asset_db.file_state {
        _bw_str(&w, path)
        _bw_i64(&w, stamp.mtime._nsec)
        _bw_i64(&w, stamp.size)
        _bw_i64(&w, stamp.meta_mtime._nsec)
        _bw_i64(&w, stamp.meta_size)
        if g, has_g := asset_db.path_to_guid[path]; has_g {
            _bw_u8(&w, 1)
            _bw_guid(&w, Asset_GUID(g))
        } else {
            _bw_u8(&w, 0)
        }
    }

    // 2. Any extra path_to_guid entries not in file_state (e.g. lazy scene dir scans)
    extra_paths := make([dynamic]string, 0, 16, alloc)
    for path in asset_db.path_to_guid {
        if path not_in asset_db.file_state {
            append(&extra_paths, path)
        }
    }
    _bw_u32(&w, u32(len(extra_paths)))
    for path in extra_paths {
        _bw_str(&w, path)
        _bw_guid(&w, Asset_GUID(asset_db.path_to_guid[path]))
    }

    // 3. Sub-assets
    _bw_u32(&w, u32(len(asset_db.subs)))
    for sub_id, ref in asset_db.subs {
        _bw_guid(&w, Asset_GUID(sub_id))
        _bw_guid(&w, ref.owner)
        _bw_i64(&w, i64(ref.id))
        _bw_str(&w, ref.kind)
        owner_path := asset_db.guid_to_path[sub_id]
        _bw_str(&w, owner_path)
    }

    // 4. Scene root_info
    _bw_u32(&w, u32(len(asset_db.root_info)))
    for guid, info in asset_db.root_info {
        _bw_guid(&w, guid)
        _bw_i64(&w, i64(info.root_local_id))
        _bw_str(&w, info.root_name)
        _bw_u8(&w, info.is_variant ? 1 : 0)
        _bw_guid(&w, info.base_prefab)
    }

    // 5. assets_by_type keyed by stable component TypeGUID
    type_buckets := 0
    for _, arr in asset_db.assets_by_type {
        if len(arr) > 0 do type_buckets += 1
    }
    _bw_u32(&w, u32(type_buckets))
    for tk, arr in asset_db.assets_by_type {
        if len(arr) == 0 do continue
        tguid := Asset_GUID(get_guid_by_type_key(tk))
        _bw_guid(&w, tguid)
        _bw_u32(&w, u32(len(arr)))
        for p in arr {
            _bw_pptr(&w, p)
        }
    }

    if bin_path == ASSET_DB_BIN_PATH {
        os.make_directory(LIBRARY_DIR)
    } else if dir := filepath.dir(bin_path); dir != "" && dir != "." {
        _ = os.make_directory_all(dir)
    }
    return os_write_file_atomic(bin_path, w.buf[:])
}

asset_db_load_binary_cache :: proc(expected_root: string, bin_path: string = ASSET_DB_BIN_PATH) -> bool {
    if len(asset_db.root_path) == 0 || !type_keys_registered() do return false
    data, rerr := os.read_entire_file(bin_path, context.temp_allocator)
    if rerr != nil || len(data) < 16 || string(data[:8]) != _ASSET_DB_BIN_MAGIC do return false

    r := _Bin_Reader{buf = data, pos = 8}
    ver, ok_v := _br_u32(&r)
    if !ok_v || ver != _ASSET_DB_BIN_VER do return false
    saved_root, ok_root := _br_str(&r, context.temp_allocator)
    if !ok_root || saved_root != expected_root do return false

    file_cnt, ok_fc := _br_u32(&r)
    if !ok_fc || u64(file_cnt) > u64(len(data) - r.pos) / 37 do return false

    sync.rw_mutex_lock(&_asset_db_mu)
    defer sync.rw_mutex_unlock(&_asset_db_mu)

    prev_alloc := context.allocator
    map_alloc := runtime.default_allocator()
    context.allocator = map_alloc
    defer context.allocator = prev_alloc

    loaded_ok := false
    defer if !loaded_ok {
        _asset_db_reset_loaded_entries()
    }

    for _ in 0 ..< file_cnt {
        path_tmp, ok_p := _br_str(&r, context.temp_allocator)
        mt, ok_mt := _br_i64(&r)
        sz, ok_sz := _br_i64(&r)
        mmt, ok_mmt := _br_i64(&r)
        msz, ok_msz := _br_i64(&r)
        has_g, ok_hg := _br_u8(&r)
        if !ok_p || !ok_mt || !ok_sz || !ok_mmt || !ok_msz || !ok_hg do return false

        stamp := Asset_File_Stamp{
            mtime      = time.Time{_nsec = mt},
            size       = sz,
            meta_mtime = time.Time{_nsec = mmt},
            meta_size  = msz,
        }
        if has_g != 0 {
            g, ok_g := _br_guid(&r)
            if !ok_g do return false
            _register_asset_unlocked(path_tmp, uuid.Identifier(g))
        }
        if path_tmp not_in asset_db.file_state {
            asset_db.file_state[strings.clone(path_tmp, map_alloc)] = stamp
        } else {
            asset_db.file_state[path_tmp] = stamp
        }
    }

    extra_cnt, ok_ec := _br_u32(&r)
    if !ok_ec || u64(extra_cnt) > u64(len(data) - r.pos) / 20 do return false
    for _ in 0 ..< extra_cnt {
        epath, ok_ep := _br_str(&r, context.temp_allocator)
        eg, ok_eg := _br_guid(&r)
        if !ok_ep || !ok_eg do return false
        _register_asset_unlocked(epath, uuid.Identifier(eg))
    }

    sub_cnt, ok_sc := _br_u32(&r)
    if !ok_sc || u64(sub_cnt) > u64(len(data) - r.pos) / 48 do return false
    for _ in 0 ..< sub_cnt {
        sub_g, ok_sg := _br_guid(&r)
        own_g, ok_og := _br_guid(&r)
        lid, ok_lid := _br_i64(&r)
        kind_tmp, ok_kt := _br_str(&r, context.temp_allocator)
        opath_tmp, ok_op := _br_str(&r, context.temp_allocator)
        if !ok_sg || !ok_og || !ok_lid || !ok_kt || !ok_op do return false
        kind_lit := kind_tmp
        switch kind_tmp {
        case "":         kind_lit = ""
        case "anim":     kind_lit = "motion"
        case "motion":   kind_lit = "motion"
        case "mesh":     kind_lit = "mesh"
        case "material": kind_lit = "material"
        case "texture":  kind_lit = "texture"
        case:            kind_lit = strings.clone(kind_tmp, map_alloc)
        }
        _register_sub(opath_tmp, own_g, sub_g, Local_ID(lid), kind_lit)
    }

    root_cnt, ok_rc := _br_u32(&r)
    if !ok_rc || u64(root_cnt) > u64(len(data) - r.pos) / 45 do return false
    for _ in 0 ..< root_cnt {
        rg, ok_rg := _br_guid(&r)
        rlid, ok_rlid := _br_i64(&r)
        rname, ok_rn := _br_str(&r, map_alloc)
        is_v, ok_iv := _br_u8(&r)
        base_p, ok_bp := _br_guid(&r)
        if !ok_rg || !ok_rlid || !ok_rn || !ok_iv || !ok_bp {
            if ok_rn do delete(rname, map_alloc)
            return false
        }
        if prev_info, had := asset_db.root_info[rg]; had {
            delete(prev_info.root_name, map_alloc)
        }
        asset_db.root_info[rg] = Asset_Root_Info{
            root_local_id = Local_ID(rlid),
            root_name     = rname,
            is_variant    = is_v != 0,
            base_prefab   = base_p,
        }
    }

    tb_cnt, ok_tc := _br_u32(&r)
    if !ok_tc || u64(tb_cnt) > u64(len(data) - r.pos) / 20 do return false
    for _ in 0 ..< tb_cnt {
        tguid, ok_tg := _br_guid(&r)
        pcnt, ok_pc := _br_u32(&r)
        if !ok_tg || !ok_pc || u64(pcnt) > u64(len(data) - r.pos) / 24 do return false
        tk := INVALID_TYPE_KEY
        if tid, has_tid := get_typeid_by_guid_ok(uuid.Identifier(tguid)); has_tid {
            if k, has_k := get_type_key_by_typeid(tid); has_k {
                tk = k
            }
        }
        for _ in 0 ..< pcnt {
            pp, ok_pp := _br_pptr(&r)
            if !ok_pp do return false
            if tk != INVALID_TYPE_KEY {
                _index_add(tk, pp.guid, pp.local_id)
            }
        }
    }
    loaded_ok = true
    return true
}

asset_db_shutdown :: proc() {
    sync.rw_mutex_lock(&_asset_db_mu)
    defer sync.rw_mutex_unlock(&_asset_db_mu)
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    _catalog_pipeline_reset()
    _free_maps()
    _free_root_index()
    for _, p in _headless_scene_cache {
        delete(p)
    }
    delete(_headless_scene_cache)
    _headless_scene_cache = nil
    _headless_scene_scanned = false
    for path in asset_db.file_state {
        delete(path)
    }
    delete(asset_db.file_state)
    delete(asset_db.root_path)
    // Zero everything: scene_save's refresh trigger tests root_path != "" —
    // a dangling freed string here would send refreshes walking garbage in
    // any later db-less context (test pollution).
    asset_db = {}
}

_free_maps :: proc() {
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    // Sub-asset entries own their own clone of the owner path, freed here
    // with everything else in guid_to_path.
    for _, v in asset_db.guid_to_path {
        delete(v)
    }
    delete(asset_db.guid_to_path)
    delete(asset_db.path_to_guid)
    delete(asset_db.subs)
    delete(asset_db.missing_guids)
}

_free_root_index :: proc() {
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    for _, info in asset_db.root_info {
        delete(info.root_name)
    }
    delete(asset_db.root_info)
    for _, arr in asset_db.assets_by_type {
        delete(arr)
    }
    delete(asset_db.assets_by_type)
    asset_db.root_info = nil
    asset_db.assets_by_type = nil
}

// Incremental refresh (Unity model): enumerate the tree (stat only), diff
// against file_state, and process only the deltas — new assets get metas +
// registration, changed scene assets re-index, deleted assets unregister and
// their orphaned metas are removed. Renames arrive as delete+create; the meta
// travels with the file (project view moves it), so the guid stays stable.
// Fired by asset_db_refresh for every created or modified source path.
// Packages register cache invalidation for their asset extensions here
// (the animation package drops edited .anim clips), the way built-in
// material/shader caches are called directly above.
// The scan/refresh machinery is editor-side (engine_editor/asset_scan.odin):
// game binaries run the catalog pipeline only and never scan. Engine code
// that needs a refresh after writing an asset (scene_save) requests one
// through this seam — installed by the editor, nil in the app.
_refresh_proc: proc()

asset_db_set_refresh_proc :: proc(p: proc()) {
    _refresh_proc = p
}

asset_db_request_refresh :: proc() {
    if _refresh_proc != nil do _refresh_proc()
}

Path_Changed_Hook :: proc(path: string)

_path_changed_hooks: [dynamic]Path_Changed_Hook

asset_db_add_path_changed_hook :: proc(hook: Path_Changed_Hook) {
    for h in _path_changed_hooks {
        if h == hook do return
    }
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    append(&_path_changed_hooks, hook)
}

// Runs once per asset that left the project in a refresh: deleted, not
// renamed or moved (a rename keeps its guid under a new path, so it never
// fires). `path` is where the asset was. Editor state keyed by the guid,
// such as an open asset document and its undo steps, drops here.
Asset_Gone_Hook :: proc(guid: Asset_GUID, path: string)

_asset_gone_hooks: [dynamic]Asset_Gone_Hook

asset_db_add_asset_gone_hook :: proc(hook: Asset_Gone_Hook) {
    for h in _asset_gone_hooks {
        if h == hook do return
    }
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    append(&_asset_gone_hooks, hook)
}

@(private = "file")
_asset_removed_unlocked :: proc(path: string) -> (removed_guid: uuid.Identifier, ok: bool) {
    guid, found := asset_db.path_to_guid[path]
    if !found do return {}, false
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    stored := asset_db.guid_to_path[guid] // the one owned clone (used as key AND value)
    _unregister_subs_of(Asset_GUID(guid))
    delete_key(&asset_db.path_to_guid, path)
    delete_key(&asset_db.guid_to_path, guid)
    _index_remove(Asset_GUID(guid))
    delete(stored)
    return guid, true
}

_asset_removed :: proc(path: string) {
    sync.rw_mutex_lock(&_asset_db_mu)
    guid, ok := _asset_removed_unlocked(path)
    sync.rw_mutex_unlock(&_asset_db_mu)
    if !ok do return
    material_path_changed(path)
    if strings.has_suffix(strings.to_lower(path, context.temp_allocator), ".glsl") {
        shader_unload(Asset_GUID(guid))
    }
}

// --- Sub-asset guids -----------------------------------------------------------

asset_db_get_sub :: proc(guid: Asset_GUID) -> (Sub_Asset_Ref, bool) {
    sync.rw_mutex_shared_lock(&_asset_db_mu)
    defer sync.rw_mutex_shared_unlock(&_asset_db_mu)
    ref, ok := asset_db.subs[uuid.Identifier(guid)]
    return ref, ok
}

// The guid of `owner`'s sub-asset `id`, for a drop from the project view,
// which carries (owner, id). Linear: a model has tens of clips, not thousands.
asset_db_sub_guid :: proc(owner: Asset_GUID, id: Local_ID) -> (Asset_GUID, bool) {
    sync.rw_mutex_shared_lock(&_asset_db_mu)
    defer sync.rw_mutex_shared_unlock(&_asset_db_mu)
    for guid, ref in asset_db.subs {
        if ref.owner == owner && ref.id == id do return Asset_GUID(guid), true
    }
    return {}, false
}

// A fresh guid for an importer minting sub-asset identities.
asset_db_new_guid :: proc() -> Asset_GUID {
    return Asset_GUID(_generate_guid())
}

// Idempotent: re-registering the same sub is a no-op, a sub that moved to a
// different owner is re-pointed.
_register_sub :: proc(owner_path: string, owner: Asset_GUID, sub: Asset_GUID, id: Local_ID, kind: string) {
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    key := uuid.Identifier(sub)
    if ref, has := asset_db.subs[key]; has && ref.owner == owner && ref.id == id do return
    if stored, has := asset_db.guid_to_path[key]; has {
        if _, is_asset := asset_db.path_to_guid[stored]; is_asset && asset_db.path_to_guid[stored] == key {
            // A real asset already holds this guid. Never let a nested one shadow it.
            log.errorf("[AssetDB] sub-asset guid %s collides with asset %s — not registered", uuid.to_string(key, context.temp_allocator), stored)
            return
        }
        delete(stored)
    }
    asset_db.guid_to_path[key] = strings.clone(owner_path)
    asset_db.subs[key] = Sub_Asset_Ref{owner = owner, id = id, kind = kind}
    if asset_db.missing_guids != nil {
        delete_key(&asset_db.missing_guids, key)
    }
}

_unregister_subs_of :: proc(owner: Asset_GUID) {
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    gone := make([dynamic]uuid.Identifier, context.temp_allocator)
    for guid, ref in asset_db.subs do if ref.owner == owner do append(&gone, guid)
    for guid in gone {
        if stored, has := asset_db.guid_to_path[guid]; has {
            delete(stored)
            delete_key(&asset_db.guid_to_path, guid)
        }
        delete_key(&asset_db.subs, guid)
    }
}

_register_model_subs_from_mesh_settings :: proc(path: string, owner: Asset_GUID, ms: MeshSettings) {
    // Drop first, so a clip removed from the model stops resolving.
    _unregister_subs_of(owner)
    for c in ms.clips {
        if c.guid == {} || c.id == 0 do continue
        _register_sub(path, owner, c.guid, c.id, "motion")
    }
}

// Registers every clip guid a model's settings list, and drops the ones no
// longer there. Called after the model imports (the importer refines the
// list) and when the scan first sees the model, so a fresh clone resolves
// clip references before any import has run.
asset_db_register_model_subs :: proc(path: string) {
    sync.rw_mutex_shared_lock(&_asset_db_mu)
    raw, gok := asset_db.path_to_guid[path]
    sync.rw_mutex_shared_unlock(&_asset_db_mu)
    if !gok do return
    owner := Asset_GUID(raw)
    settings, sok := asset_pipeline_get_settings(path, context.temp_allocator)
    if !sok do return
    ms, is_mesh := settings.(MeshSettings)
    if !is_mesh do return
    sync.rw_mutex_lock(&_asset_db_mu)
    defer sync.rw_mutex_unlock(&_asset_db_mu)
    _register_model_subs_from_mesh_settings(path, owner, ms)
}

_reindex_if_scene :: proc(path: string) {
    if !strings.has_suffix(path, ".scene") do return
    sync.rw_mutex_shared_lock(&_asset_db_mu)
    guid, ok := asset_db.path_to_guid[path]
    sync.rw_mutex_shared_unlock(&_asset_db_mu)
    if !ok do return
    sync.rw_mutex_lock(&_asset_db_mu)
    _index_remove(Asset_GUID(guid))
    sync.rw_mutex_unlock(&_asset_db_mu)
    _index_scene_asset(Asset_GUID(guid), path)
}

// Scene assets whose root transform carries a component of `key`, as complete
// cross-asset PPtrs (guid + root component local_id). Empty when none.
asset_db_assets_with_root_type :: proc(key: TypeKey) -> []PPtr {
    arr, ok := asset_db.assets_by_type[key]
    if !ok do return nil
    return arr[:]
}

asset_db_get_root_info :: proc(guid: Asset_GUID) -> (Asset_Root_Info, bool) {
    sync.rw_mutex_shared_lock(&_asset_db_mu)
    defer sync.rw_mutex_shared_unlock(&_asset_db_mu)
    info, ok := asset_db.root_info[guid]
    return info, ok
}

// The refresh-tracked file stamp (mtime + size) — a cheap freshness key for
// caches derived from asset contents (the editor's thumbnails).
asset_db_get_stamp :: proc(path: string) -> (Asset_File_Stamp, bool) {
    sync.rw_mutex_shared_lock(&_asset_db_mu)
    defer sync.rw_mutex_shared_unlock(&_asset_db_mu)
    stamp, ok := asset_db.file_state[path]
    return stamp, ok
}

_index_add :: proc(key: TypeKey, guid: Asset_GUID, local_id: Local_ID) {
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    arr := asset_db.assets_by_type[key]
    append(&arr, PPtr{local_id = local_id, guid = guid})
    asset_db.assets_by_type[key] = arr
}

_index_remove :: proc(guid: Asset_GUID) {
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    if info, ok := asset_db.root_info[guid]; ok {
        delete(info.root_name)
        delete_key(&asset_db.root_info, guid)
    }
    // Collect keys first — mutating values while iterating a map is unsafe.
    keys := make([dynamic]TypeKey, context.temp_allocator)
    for key in asset_db.assets_by_type {
        append(&keys, key)
    }
    for key in keys {
        arr := asset_db.assets_by_type[key]
        for i := 0; i < len(arr); {
            if arr[i].guid == guid {
                unordered_remove(&arr, i)
            } else {
                i += 1
            }
        }
        asset_db.assets_by_type[key] = arr
    }
}

_index_scene_asset :: proc(guid: Asset_GUID, path: string) {
    data, read_err := vfs_read_entire_file(path, context.temp_allocator)
    if read_err != nil do return

    // Externally changed bytes (git checkout, other tools): refresh the
    // scene_lib cache and re-propagate to loaded scenes, exactly like an
    // editor save would. The save path itself already committed identical
    // bytes, so the equality check keeps it from re-propagating twice.
    if cached, has := scene_lib[guid]; has {
        if string(cached) != string(data) {
            _prefab_bytes_committed(guid, data)
        }
    }

    sf: SceneFile
    if scene_file_unmarshal(data, &sf) != nil do return

    is_variant := false
    base_prefab := Asset_GUID{}
    for &ns in sf.nested_scenes {
        if ns.transform_parent == 0 {
            is_variant = true
            base_prefab = ns.source_prefab
            break
        }
    }
    if is_variant {
        // A variant file has no root transform record of its own (sf.root
        // names the BASE root; only added content is stored). Index the
        // FLATTENED form instead, so variants get root info and inherited
        // root components like any other scene asset.
        scene_file_destroy(&sf)
        flat, flat_owned := _prefab_resolved_bytes(guid)
        if flat == nil do return
        cpy := make([]byte, len(flat), context.temp_allocator)
        copy(cpy, flat)
        if flat_owned do delete(flat)
        sf = {}
        if scene_file_unmarshal(cpy, &sf) != nil do return
    }
    defer scene_file_destroy(&sf)

    root: ^Transform
    for &t in sf.transforms {
        if t.local_id == sf.root {
            root = &t
            break
        }
    }
    if root == nil do return

    root_lids := make(map[Local_ID]bool, context.temp_allocator)
    for c in root.components {
        root_lids[c.local_id] = true
    }

    sync.rw_mutex_lock(&_asset_db_mu)
    defer sync.rw_mutex_unlock(&_asset_db_mu)
    if prev_info, had := asset_db.root_info[guid]; had {
        delete(prev_info.root_name, runtime.default_allocator())
    }
    asset_db.root_info[guid] = {
        root_local_id = sf.root,
        root_name     = strings.clone(root.name, runtime.default_allocator()),
        is_variant    = is_variant,
        base_prefab   = base_prefab,
    }
    // Every scene asset's root IS a transform.
    _index_add(.Transform, guid, sf.root)

    if len(root_lids) == 0 do return

    // All scene components live in sf.components as binary TLV records with "__type" guid.
    for v in sf.components {
        desc, dok := _ext_desc_for_tlv(v)
        if !dok do continue
        lid, lok := tlv_obj_get_lid(v)
        if lok && root_lids[lid] {
            _index_add(desc.type_key, guid, lid)
        }
    }
}

@(private = "file") _headless_scene_cache:   map[uuid.Identifier]string
@(private = "file") _headless_scene_scanned: bool

asset_db_clear_missing_cache :: proc() {
    sync.rw_mutex_lock(&_asset_db_mu)
    defer sync.rw_mutex_unlock(&_asset_db_mu)
    if asset_db.missing_guids != nil {
        clear(&asset_db.missing_guids)
    }
}

asset_db_get_path :: proc(guid: uuid.Identifier) -> (string, bool) {
    // Fast shared-lock lookup path (zero disk I/O, zero map mutations).
    sync.rw_mutex_shared_lock(&_asset_db_mu)
    if path, ok := asset_db.guid_to_path[guid]; ok {
        sync.rw_mutex_shared_unlock(&_asset_db_mu)
        return path, true
    }
    if asset_db.guid_to_path != nil && asset_db.missing_guids != nil {
        if _, known_missing := asset_db.missing_guids[guid]; known_missing {
            sync.rw_mutex_shared_unlock(&_asset_db_mu)
            return "", false
        }
    }
    if asset_db.guid_to_path == nil && _headless_scene_scanned {
        if path, ok := _headless_scene_cache[guid]; ok {
            sync.rw_mutex_shared_unlock(&_asset_db_mu)
            return path, true
        }
        sync.rw_mutex_shared_unlock(&_asset_db_mu)
        return "", false
    }
    sync.rw_mutex_shared_unlock(&_asset_db_mu)

    // Slow path: acquire exclusive lock before mutating `missing_guids` or lazy scene scan state.
    // Newly discovered `.scene` paths are collected and indexed AFTER releasing `_asset_db_mu`
    // so variant flattening (`_prefab_resolved_bytes` -> `asset_db_get_path`) never self-deadlocks.
    lazy_scenes := make([dynamic]string, 0, 8, context.temp_allocator)
    found_path := ""
    found_ok := false

    {
        sync.rw_mutex_lock(&_asset_db_mu)
        defer sync.rw_mutex_unlock(&_asset_db_mu)
        if path, ok := asset_db.guid_to_path[guid]; ok {
            return path, true
        }
        if asset_db.guid_to_path != nil && asset_db.missing_guids != nil {
            if _, known_missing := asset_db.missing_guids[guid]; known_missing {
                return "", false
            }
        }
        if asset_db.guid_to_path == nil && _headless_scene_scanned {
            if path, ok := _headless_scene_cache[guid]; ok {
                return path, true
            }
            return "", false
        }
        if guid != {} && asset_db.pipeline != .Catalog {
            db_active := asset_db.guid_to_path != nil
            if db_active && asset_db.lazy_scene_dirs_scanned {
                if asset_db.missing_guids != nil {
                    asset_db.missing_guids[guid] = true
                }
                return "", false
            }
            if !db_active && _headless_scene_scanned {
                return "", false
            }
            if db_active {
                asset_db.lazy_scene_dirs_scanned = true
            } else {
                _headless_scene_scanned = true
                if _headless_scene_cache == nil {
                    _headless_scene_cache = make(map[uuid.Identifier]string, runtime.default_allocator())
                }
            }

            _lazy_scan_scene_dirs :: proc(dir_path: string, db_active: bool, out_scenes: ^[dynamic]string) {
                handle, err := os.open(dir_path)
                if err != nil do return
                defer os.close(handle)
                entries, rerr := os.read_dir(handle, -1, context.temp_allocator)
                if rerr != nil do return
                defer os.file_info_slice_delete(entries, context.temp_allocator)
                for entry in entries {
                    if strings.has_prefix(entry.name, ".") do continue
                    full_raw, _ := filepath.join({dir_path, entry.name}, context.temp_allocator)
                    full_norm, _ := strings.replace_all(full_raw, "\\", "/", context.temp_allocator)
                    if entry.type == .Directory {
                        _lazy_scan_scene_dirs(full_norm, db_active, out_scenes)
                    } else if strings.has_suffix(strings.to_lower(entry.name, context.temp_allocator), ".meta") {
                        asset_low := strings.to_lower(entry.name[:len(entry.name) - 5], context.temp_allocator)
                        if strings.has_suffix(asset_low, ".odin") || strings.has_suffix(asset_low, ".bodin") do continue
                        if g, ok := _read_meta(full_norm); ok {
                            asset_path := full_norm[:len(full_norm) - 5]
                            if strings.has_prefix(asset_path, "plugins/") {
                                pkg_cand := strings.concatenate({"packages/", strings.trim_prefix(asset_path, "plugins/")}, context.temp_allocator)
                                if os.exists(pkg_cand) {
                                    asset_path = pkg_cand
                                }
                            }
                            if db_active {
                                if g not_in asset_db.guid_to_path {
                                    _register_asset_unlocked(asset_path, g)
                                    if strings.has_suffix(asset_low, ".scene") {
                                        append(out_scenes, strings.clone(asset_path, context.temp_allocator))
                                    }
                                }
                            } else if g not_in _headless_scene_cache {
                                _headless_scene_cache[g] = strings.clone(asset_path, runtime.default_allocator())
                            }
                        }
                    }
                }
            }
            for root in asset_db_package_roots() {
                if !strings.has_suffix(root.assets_path, "/assets") && root.assets_path != "assets" {
                    _lazy_scan_scene_dirs(root.assets_path, db_active, &lazy_scenes)
                }
            }
            if has_active_project() {
                for sub in _collect_scene_level_child_dirs(".", context.temp_allocator) {
                    if os.is_dir(sub) {
                        _lazy_scan_scene_dirs(sub, db_active, &lazy_scenes)
                    }
                }
            }
            // Installed package `Scenes/`/`Levels/` were already scanned above via `asset_db_package_roots()`
            // (which skips compile-mount junctions targeting `active_project_root()`). Only scan core_components
            // here so raw uninstalled `plugins/` and active-project compile junctions are never crawled.
            for parent_root in ([?]string{
                engine_core_components_dir(context.temp_allocator),
                "core_components",
            }) {
                if h, oerr := os.open(parent_root); oerr == nil {
                    entries, _ := os.read_dir(h, -1, context.temp_allocator)
                    os.close(h)
                    for e in entries {
                        if e.type != .Directory && e.type != .Symlink do continue
                        mod_dir := strings.concatenate({parent_root, "/", e.name}, context.temp_allocator)
                        for sub in _collect_scene_level_child_dirs(mod_dir, context.temp_allocator) {
                            cand := strings.concatenate({mod_dir, "/", sub}, context.temp_allocator)
                            if os.is_dir(cand) {
                                _lazy_scan_scene_dirs(cand, db_active, &lazy_scenes)
                            }
                        }
                    }
                }
            }
            if db_active {
                if path, ok := asset_db.guid_to_path[guid]; ok {
                    found_path, found_ok = path, true
                }
            } else {
                if path, ok := _headless_scene_cache[guid]; ok {
                    found_path, found_ok = path, true
                }
            }
        }
        if !found_ok && asset_db.guid_to_path != nil && asset_db.missing_guids != nil && guid != {} {
            asset_db.missing_guids[guid] = true
        }
    }

    for sp in lazy_scenes {
        _reindex_if_scene(sp)
    }
    return found_path, found_ok
}

// Normalizes an asset path into AssetDB's canonical relative key (`assets/...` or `packages/...`,
// or `<engine_packages_dir>/...` when running against an external active project).
asset_db_normalize_key :: proc(disk_or_rel_path: string, allocator := context.temp_allocator) -> string {
    if len(disk_or_rel_path) == 0 do return ""
    norm, _ := strings.replace_all(disk_or_rel_path, "\\", "/", context.temp_allocator)
    for strings.has_prefix(norm, "../") || strings.has_prefix(norm, "./") {
        if strings.has_prefix(norm, "../") do norm = norm[3:]
        else if strings.has_prefix(norm, "./") do norm = norm[2:]
    }
    if has_active_project() {
        proj_root := active_project_root()
        if proj_root != "" {
            pr_slash, _ := strings.replace_all(proj_root, "\\", "/", context.temp_allocator)
            pr_prefix := strings.concatenate({strings.trim_right(pr_slash, "/"), "/"}, context.temp_allocator)
            if len(norm) >= len(pr_prefix) && strings.equal_fold(norm[:len(pr_prefix)], pr_prefix) {
                norm = norm[len(pr_prefix):]
            }
        }
    }
    eng_pkgs := engine_packages_dir(context.temp_allocator)
    eng_pkgs_slash := ""
    if eng_pkgs != "" {
        eng_pkgs_slash, _ = strings.replace_all(eng_pkgs, "\\", "/", context.temp_allocator)
        eng_pkgs_slash = strings.trim_right(eng_pkgs_slash, "/")
    }
    for mod_root in ([?]string{
        engine_core_components_dir(context.temp_allocator),
        engine_plugins_dir(context.temp_allocator),
    }) {
        if mod_root == "" do continue
        ep_slash, _ := strings.replace_all(mod_root, "\\", "/", context.temp_allocator)
        ep_prefix := strings.concatenate({strings.trim_right(ep_slash, "/"), "/"}, context.temp_allocator)
        if len(norm) >= len(ep_prefix) && strings.equal_fold(norm[:len(ep_prefix)], ep_prefix) {
            rest := norm[len(ep_prefix):]
            if eng_pkgs_slash != "" {
                cand := strings.concatenate({eng_pkgs_slash, "/", rest}, context.temp_allocator)
                if (asset_db.path_to_guid != nil && cand in asset_db.path_to_guid) || os.exists(cand) {
                    norm = cand
                } else {
                    norm = strings.concatenate({"packages/", rest}, context.temp_allocator)
                }
            } else {
                norm = strings.concatenate({"packages/", rest}, context.temp_allocator)
            }
            break
        }
    }
    if eng_pkgs_slash != "" {
        ep_prefix := strings.concatenate({eng_pkgs_slash, "/"}, context.temp_allocator)
        if len(norm) >= len(ep_prefix) && strings.equal_fold(norm[:len(ep_prefix)], ep_prefix) {
            if !has_active_project() {
                norm = strings.concatenate({"packages/", norm[len(ep_prefix):]}, context.temp_allocator)
            } else {
                norm = strings.concatenate({eng_pkgs_slash, "/", norm[len(ep_prefix):]}, context.temp_allocator)
            }
        }
    }
    if !has_active_project() {
        if eng_haati := engine_haati_dir(context.temp_allocator); eng_haati != "" {
            eh_slash, _ := strings.replace_all(eng_haati, "\\", "/", context.temp_allocator)
            eh_prefix := strings.concatenate({strings.trim_right(eh_slash, "/"), "/"}, context.temp_allocator)
            if len(norm) >= len(eh_prefix) && strings.equal_fold(norm[:len(eh_prefix)], eh_prefix) {
                norm = norm[len(eh_prefix):]
            }
        }
    }
    if strings.has_prefix(norm, "plugins/") {
        norm = strings.concatenate({"packages/", strings.trim_prefix(norm, "plugins/")}, context.temp_allocator)
    } else if strings.has_prefix(norm, "haati/") {
        norm = strings.trim_prefix(norm, "haati/")
    }
    // Sample packages inside `plugins/<pkg>/samples/<sample_pkg>/...` are mounted at `packages/<sample_pkg>/...`
    if strings.has_prefix(norm, "packages/") {
        if samples_idx := strings.index(norm, "/samples/"); samples_idx > 0 {
            after_samples := norm[samples_idx + len("/samples/"):]
            sample_norm := strings.concatenate({"packages/", after_samples}, context.temp_allocator)
            eng_sample_disk := ""
            if eng_pkgs_slash != "" {
                eng_sample_disk = strings.concatenate({eng_pkgs_slash, "/", after_samples}, context.temp_allocator)
            }
            if (asset_db.path_to_guid != nil && sample_norm in asset_db.path_to_guid) ||
               os.exists(sample_norm) ||
               (eng_sample_disk != "" && ((asset_db.path_to_guid != nil && eng_sample_disk in asset_db.path_to_guid) || os.exists(eng_sample_disk))) {
                norm = sample_norm
            }
        }
        if has_active_project() {
            slug := active_project_slug(context.temp_allocator)
            if slug != "" {
                active_prefix := strings.concatenate({"packages/", slug, "/"}, context.temp_allocator)
                if len(norm) >= len(active_prefix) && strings.equal_fold(norm[:len(active_prefix)], active_prefix) {
                    stripped := norm[len(active_prefix):]
                    if (asset_db.path_to_guid != nil && stripped in asset_db.path_to_guid) || os.exists(stripped) {
                        norm = stripped
                    }
                }
            }
            if strings.has_prefix(norm, "packages/") && eng_pkgs_slash != "" {
                rest := strings.trim_prefix(norm, "packages/")
                cand := strings.concatenate({eng_pkgs_slash, "/", rest}, context.temp_allocator)
                if (asset_db.path_to_guid != nil && cand in asset_db.path_to_guid) || os.exists(cand) {
                    norm = cand
                }
            }
        }
    }
    out, _ := strings.clone(norm, allocator)
    return out
}

// Resolves a 36-char GUID string OR any raw/normalized asset path into an Asset_GUID.
asset_db_lookup_guid_any :: proc(guid_or_any_path: string) -> (Asset_GUID, bool) {
    s := strings.trim_space(guid_or_any_path)
    if len(s) >= 2 && ((s[0] == '"' && s[len(s) - 1] == '"') || (s[0] == '\'' && s[len(s) - 1] == '\'')) {
        s = s[1:len(s) - 1]
    }
    if len(s) == 0 do return {}, false
    if parsed, err := uuid.read(s); err == nil {
        return Asset_GUID(parsed), true
    }
    if found, ok := asset_db_get_guid(s); ok {
        return Asset_GUID(found), true
    }
    norm := asset_db_normalize_key(s, context.temp_allocator)
    if norm != "" && norm != s {
        if found, ok := asset_db_get_guid(norm); ok {
            return Asset_GUID(found), true
        }
    }
    return {}, false
}

// Collects all indexed AssetDB paths matching any extension in `exts` (e.g. ".mat", "png"), sorted lexicographically.
asset_db_collect_paths_by_ext :: proc(exts: []string, alloc := context.allocator) -> []string {
    sync.rw_mutex_shared_lock(&_asset_db_mu)
    defer sync.rw_mutex_shared_unlock(&_asset_db_mu)
    if asset_db.path_to_guid == nil || len(exts) == 0 do return nil
    norm_exts := make([]string, len(exts), context.temp_allocator)
    for ext, i in exts {
        lo := strings.to_lower(strings.trim_space(ext), context.temp_allocator)
        if len(lo) > 0 && lo[0] != '.' {
            lo = strings.concatenate({".", lo}, context.temp_allocator)
        }
        norm_exts[i] = lo
    }
    out := make([dynamic]string, 0, 32, alloc)
    for path_key in asset_db.path_to_guid {
        lo_p := strings.to_lower(path_key, context.temp_allocator)
        matched := false
        for ext in norm_exts {
            if len(ext) > 0 && strings.has_suffix(lo_p, ext) {
                matched = true
                break
            }
        }
        if matched {
            cloned, _ := strings.clone(path_key, alloc)
            append(&out, cloned)
        }
    }
    if len(out) > 1 {
        slice.sort(out[:])
    }
    return out[:]
}

asset_db_get_guid :: proc(path: string) -> (uuid.Identifier, bool) {
    sync.rw_mutex_shared_lock(&_asset_db_mu)
    if guid, ok := asset_db.path_to_guid[path]; ok {
        sync.rw_mutex_shared_unlock(&_asset_db_mu)
        return guid, true
    }
    if len(path) == 0 || asset_db.path_to_guid == nil {
        sync.rw_mutex_shared_unlock(&_asset_db_mu)
        return {}, false
    }
    sync.rw_mutex_shared_unlock(&_asset_db_mu)

    sync.rw_mutex_shared_lock(&_asset_db_mu)
    norm := asset_db_normalize_key(path, context.temp_allocator)
    if guid, ok := asset_db.path_to_guid[norm]; ok {
        sync.rw_mutex_shared_unlock(&_asset_db_mu)
        return guid, true
    }
    when ODIN_OS == .Windows {
        for k, g in asset_db.path_to_guid {
            if strings.equal_fold(k, norm) {
                sync.rw_mutex_shared_unlock(&_asset_db_mu)
                return g, true
            }
        }
    }
    is_catalog := asset_db.pipeline == .Catalog
    sync.rw_mutex_shared_unlock(&_asset_db_mu)

    if !is_catalog && !path_has_meta_suffix(norm) && os.exists(norm) && !os.is_dir(norm) {
        sync.rw_mutex_lock(&_asset_db_mu)
        defer sync.rw_mutex_unlock(&_asset_db_mu)
        if guid, ok := asset_db.path_to_guid[norm]; ok {
            return guid, true
        }
        when ODIN_OS == .Windows {
            for k, g in asset_db.path_to_guid {
                if strings.equal_fold(k, norm) {
                    return g, true
                }
            }
        }
        prev_a := context.allocator
        context.allocator = asset_db.path_to_guid.allocator if asset_db.path_to_guid.allocator.procedure != nil else runtime.default_allocator()
        defer context.allocator = prev_a
        meta_p := strings.concatenate({norm, ".meta"}, context.temp_allocator)
        id, m_ok := _read_meta(meta_p)
        if !m_ok {
            if os.exists(meta_p) {
                log.errorf("[AssetDB] Refusing to overwrite unparseable meta %s — fix syntax or run `haati migrate-meta`", meta_p)
                return {}, false
            }
            if !path_is_writable_in_active_project(meta_p) {
                return {}, false
            }
            id = _generate_guid()
            _write_meta(meta_p, id)
            if !os.exists(meta_p) do return {}, false
        } else if _, already := asset_db.guid_to_path[id]; already {
            // Already registered under its canonical package path (e.g. via sample junction)
            return id, true
        }
        _register_asset_unlocked(norm, id)
        return id, true
    }
    return {}, false
}

@(private = "file")
_register_asset_unlocked :: proc(path: string, guid: uuid.Identifier) {
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    // Idempotent: modified assets re-register on every refresh; blindly
    // re-cloning would desync the single owned clone shared by both maps.
    if existing, ok := asset_db.path_to_guid[path]; ok {
        if existing == guid do return
        // guid changed (meta edited externally) — drop the old registration.
        _asset_removed_unlocked(path)
    }
    // Same guid at two paths (a copied package/asset WITH its metas): keep the
    // first registration and complain loudly — references would silently
    // resolve to whichever won otherwise.
    if other, taken := asset_db.guid_to_path[guid]; taken && !paths_equal(other, path) {
        guid_str := uuid.to_string(guid, context.temp_allocator)
        log.errorf("[AssetDB] duplicate guid %s: %s and %s — second one NOT registered (delete one .meta to mint a fresh guid)", guid_str, other, path)
        return
    } else if taken && other != path {
        // Same file with different casing on Windows — replace old key cleanly to stay in sync with filesystem scan.
        _asset_removed_unlocked(other)
    }
    p := strings.clone(path)
    asset_db.guid_to_path[guid] = p
    asset_db.path_to_guid[p] = guid
    if asset_db.missing_guids != nil {
        delete_key(&asset_db.missing_guids, guid)
    }
}

_register_asset :: proc(path: string, guid: uuid.Identifier) {
    sync.rw_mutex_lock(&_asset_db_mu)
    defer sync.rw_mutex_unlock(&_asset_db_mu)
    _register_asset_unlocked(path, guid)
}

_read_meta :: proc(meta_path: string) -> (uuid.Identifier, bool) {
    data, read_err := os.read_entire_file(meta_path, context.temp_allocator)
    if read_err != nil do return {}, false

    guid_str, _, _, ok := catalog.kv_scan_meta_header(data)
    if !ok || guid_str == "" {
        return {}, false
    }

    id, parse_err := uuid.read(guid_str)
    if parse_err != nil {
        return {}, false
    }

    return id, true
}

_write_meta :: proc(meta_path: string, guid: uuid.Identifier) {
    if !path_is_writable_in_active_project(meta_path) {
        return
    }
    guid_str := uuid.to_string(guid, context.temp_allocator)
    text := fmt.tprintf("guid = %q\n", guid_str)
    _ = os_write_file_atomic(meta_path, transmute([]u8)text)
}

_generate_guid :: proc() -> uuid.Identifier {
    // uuid.generate_v4 asserts unless the context random generator is
    // cryptographic — supply one instead of depending on the caller's context
    // (the test runner installs a seeded, non-crypto generator).
    context.random_generator = crypto.random_generator()
    return uuid.generate_v4()
}
