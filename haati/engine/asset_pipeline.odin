package engine

import "core:os"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:path/filepath"
import "core:encoding/uuid"
import "base:runtime"
import catalog "catalog"

// The asset pipeline's READ half: the artifact index, meta/settings reading,
// artifact path resolution. The WRITE half — scanning, importing, meta
// writing — lives in moonhug:engine_editor/asset_pipeline and never links
// into a game binary: the app consumes what the editor produced.
//
// Unity's Library model: everything under library/ is derived data — safe to
// delete, rebuilt from assets + metas on the next run, never a source of
// truth. Import artifacts are CONTENT-ADDRESSED: the artifact key hashes every
// input that shapes the output (source bytes, import settings, importer
// version, artifact format version), so invalidation is automatic — changing
// any input is a different key, and toggling a setting back is a cache HIT on
// the old artifact, not a re-import. ArtifactDB.json maps guid -> current
// artifact key plus the file stamp and settings hash that make the per-scan
// freshness check cheap (no rehash of unchanged files).
LIBRARY_DIR          :: "library"
ARTIFACTS_DIR        :: "library/artifacts" // Artifacts/<first 2 hex>/<32-hex key>.bin
ARTIFACT_DB_BIN_PATH :: "library/artifact_db.bin"

_ARTIFACT_IDX_MAGIC  :: "HTIDX001"
_ARTIFACT_IDX_VER    :: u32(1)

// A meta file's identity + import half. Settings materialize from the
// settings object's own __type_guid (every written meta carries one), so
// reading needs no importer registry — the game binary has none.
ImportMeta :: struct {
    guid:     string,
    importer: string,
    settings: any, // typed settings instance (nil = none)
}

// A typed settings instance directly from binary TLV carrying `"__type_guid"`:
// zero JSON parse/marshal.
_settings_from_tlv :: proc(tlv: Scene_TLV, allocator := context.allocator) -> any {
    tg, tok := tlv_obj_get_string(tlv, "__type_guid")
    if !tok do return {}
    guid, gerr := uuid.read(tg)
    if gerr != nil do return {}
    if _, known := get_typeid_by_guid_ok(guid); !known do return {}
    prev_alloc := context.allocator
    context.allocator = allocator
    defer context.allocator = prev_alloc
    settings := create_zero_instance_by_guid(guid)
    if !tlv_decode_over_reset(tlv, settings.data, settings.id, allocator) {
        type_cleanup_by_typeid(settings.id, settings.data)
        free(settings.data, allocator)
        return {}
    }
    type_on_validate_by_typeid(settings.id, settings.data)
    return settings
}

_Meta_Settings_Cache_Entry :: struct {
    mtime:        i64,
    size:         i64,
    has_settings: bool,
    tlv:          []u8,
}

@(private = "file") _meta_cache_mu: sync.RW_Mutex
@(private = "file") _meta_cache: map[string]_Meta_Settings_Cache_Entry

@(private = "file")
_meta_cache_clear :: proc() {
    sync.rw_mutex_lock(&_meta_cache_mu)
    defer sync.rw_mutex_unlock(&_meta_cache_mu)
    def := runtime.default_allocator()
    for k, entry in _meta_cache {
        if len(entry.tlv) > 0 do delete(entry.tlv, def)
        delete(k, def)
    }
    delete(_meta_cache)
    _meta_cache = nil
}

asset_pipeline_meta_cache_evict :: proc(source_path: string) {
    if len(source_path) == 0 do return
    meta_path := strings.concatenate({source_path, ".meta"}, context.temp_allocator)
    sync.rw_mutex_lock(&_meta_cache_mu)
    defer sync.rw_mutex_unlock(&_meta_cache_mu)
    if _meta_cache == nil do return
    if meta_path in _meta_cache {
        k, entry := delete_key(&_meta_cache, meta_path)
        def := runtime.default_allocator()
        if len(entry.tlv) > 0 do delete(entry.tlv, def)
        delete(k, def)
    }
}

// The typed settings instance for an asset, allocated on `allocator` (the
// caller owns it — `free(result.data)` when done). Type-assert the result:
// `ts := settings.(TextureSettings)`.
asset_pipeline_get_settings :: proc(source_path: string, allocator := context.allocator) -> (any, bool) {
    // Catalog pipeline: settings are baked into the catalog — no .meta exists
    // in an exported data dir.
    if asset_db.pipeline == .Catalog {
        guid, gok := asset_db_get_guid(source_path)
        if !gok do return {}, false
        blob, has := _catalog_settings[guid]
        if !has do return {}, false
        if !strings.has_prefix(blob, CATALOG_SETTINGS_BIN_MAGIC) {
            return {}, false
        }
        raw_tlv := transmute([]u8)blob[len(CATALOG_SETTINGS_BIN_MAGIC):]
        settings := _settings_from_tlv(raw_tlv, allocator)
        return settings, settings.data != nil
    }

    meta_path := strings.concatenate({source_path, ".meta"}, context.temp_allocator)
    fi, serr := os.stat(meta_path, context.temp_allocator)
    if serr != nil do return {}, false
    mtime := fi.modification_time._nsec
    fsize := fi.size

    // Fast path: mtime+size-validated RAM TLV cache (zero file read, zero JSON parse).
    cached_hit := false
    cached_has := false
    cached_tlv: []u8 = nil
    {
        sync.rw_mutex_shared_lock(&_meta_cache_mu)
        if ce, ok := _meta_cache[meta_path]; ok && ce.mtime == mtime && ce.size == fsize {
            cached_hit = true
            cached_has = ce.has_settings
            if ce.has_settings && len(ce.tlv) > 0 {
                cached_tlv = make([]u8, len(ce.tlv), context.temp_allocator)
                copy(cached_tlv, ce.tlv)
            }
        }
        sync.rw_mutex_shared_unlock(&_meta_cache_mu)
    }
    if cached_hit {
        if !cached_has || len(cached_tlv) == 0 do return {}, false
        settings := _settings_from_tlv(cached_tlv, allocator)
        return settings, settings.data != nil
    }

    import_meta := _read_import_meta(meta_path, allocator)
    if import_meta.guid == "" {
        if import_meta.importer != "" do delete(import_meta.importer, allocator)
        return {}, false
    }
    delete(import_meta.guid, allocator)
    if import_meta.importer != "" do delete(import_meta.importer, allocator)

    // Populate RAM TLV cache on default_allocator (freed cleanly in `_catalog_pipeline_reset`).
    def := runtime.default_allocator()
    new_entry := _Meta_Settings_Cache_Entry{
        mtime        = mtime,
        size         = fsize,
        has_settings = import_meta.settings.data != nil,
    }
    cache_ok := !new_entry.has_settings
    if new_entry.has_settings {
        guid_str := uuid.to_string(get_guid_by_typeid(import_meta.settings.id), context.temp_allocator)
        if enc, eok := tlv_encode_any(import_meta.settings.data, import_meta.settings.id, def, "__type_guid", guid_str); eok {
            new_entry.tlv = enc
            cache_ok = true
        }
    }
    if cache_ok {
        sync.rw_mutex_lock(&_meta_cache_mu)
        if _meta_cache == nil do _meta_cache = make(map[string]_Meta_Settings_Cache_Entry, 64, def)
        if meta_path in _meta_cache {
            old_k, old_e := delete_key(&_meta_cache, meta_path)
            if len(old_e.tlv) > 0 do delete(old_e.tlv, def)
            delete(old_k, def)
        }
        _meta_cache[strings.clone(meta_path, def)] = new_entry
        sync.rw_mutex_unlock(&_meta_cache_mu)
    }

    return import_meta.settings, import_meta.settings.data != nil
}

// Per-guid settings JSON under the catalog pipeline (asset_db_init_from_catalog seeds it).
_catalog_settings: map[uuid.Identifier]string

_catalog_settings_set :: proc(guid: uuid.Identifier, blob: string) {
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    if _catalog_settings == nil do _catalog_settings = make(map[uuid.Identifier]string)
    if old, has := _catalog_settings[guid]; has do delete(old)
    _catalog_settings[guid] = strings.clone(blob)
}

// --- Artifact index (library/artifact_db.json) --------------------------------

_Artifact_Entry :: struct {
    artifact:   string, // 32-hex content key (owned)
    mtime:      i64,    // source stamp at import
    size:       i64,
    meta_mtime: i64,    // .meta stamp at import (zero-IO warm-boot fast path)
    meta_size:  i64,
    settings:   string, // 16-hex settings hash (owned)
}

@(private = "file") _artifact_index_mu: sync.RW_Mutex
@(private = "file") _artifact_index: map[uuid.Identifier]_Artifact_Entry
@(private = "file") _artifact_index_loaded: bool
@(private = "file") _artifact_index_dirty: bool
@(private = "file") _artifact_index_batch: bool

// Binary `HTIDX001` reader/writer for `library/artifact_db.bin`.
artifact_index_load_binary :: proc(path: string = ARTIFACT_DB_BIN_PATH) -> bool {
    _artifact_index_ensure()
    data, err := os.read_entire_file(path, context.temp_allocator)
    if err != nil do return false
    sync.rw_mutex_lock(&_artifact_index_mu)
    defer sync.rw_mutex_unlock(&_artifact_index_mu)
    return _artifact_index_load_bin_bytes(data)
}

artifact_index_save_binary :: proc(path: string = ARTIFACT_DB_BIN_PATH) -> bool {
    _artifact_index_ensure()
    sync.rw_mutex_shared_lock(&_artifact_index_mu)
    defer sync.rw_mutex_shared_unlock(&_artifact_index_mu)
    return _artifact_index_save_bin(path)
}

@(private)
_artifact_index_load_bin_bytes :: proc(data: []u8) -> bool {
    if len(data) < 16 || string(data[:8]) != _ARTIFACT_IDX_MAGIC do return false
    r := _Bin_Reader{buf = data, pos = 8}
    ver, ok_v := _br_u32(&r)
    cnt, ok_c := _br_u32(&r)
    // Minimum per-entry bytes: 16B guid + 4*8B stamps + 2*4B string lens = 56B.
    max_possible := u64(len(data) - r.pos) / 56
    if !ok_v || !ok_c || ver != _ARTIFACT_IDX_VER || u64(cnt) > max_possible do return false

    def_alloc := runtime.default_allocator()
    prev_alloc := context.allocator
    context.allocator = def_alloc
    defer context.allocator = prev_alloc

    // Decode into a staged local map first so a truncated/corrupt file never leaves
    // half-populated entries inside `_artifact_index`.
    staged := make(map[uuid.Identifier]_Artifact_Entry, int(cnt), def_alloc)
    committed := false
    defer if !committed {
        for _, se in staged {
            delete(se.artifact, def_alloc)
            delete(se.settings, def_alloc)
        }
        delete(staged)
    }

    for _ in 0 ..< cnt {
        guid_g, ok_g := _br_guid(&r)
        mtime, ok_mt := _br_i64(&r)
        size, ok_sz := _br_i64(&r)
        meta_mtime, ok_mmt := _br_i64(&r)
        meta_size, ok_msz := _br_i64(&r)
        art, ok_art := _br_str(&r, def_alloc)
        if !ok_g || !ok_mt || !ok_sz || !ok_mmt || !ok_msz || !ok_art {
            if ok_art do delete(art, def_alloc)
            return false
        }
        settings, ok_set := _br_str(&r, def_alloc)
        if !ok_set {
            delete(art, def_alloc)
            return false
        }
        art_valid := len(art) >= 2 && len(art) <= 64
        if art_valid {
            for b in transmute([]u8)art {
                if !((b >= '0' && b <= '9') || (b >= 'a' && b <= 'f') || (b >= 'A' && b <= 'F')) {
                    art_valid = false
                    break
                }
            }
        }
        if !art_valid {
            delete(art, def_alloc)
            delete(settings, def_alloc)
            continue
        }
        gid := uuid.Identifier(guid_g)
        if old, has := staged[gid]; has {
            delete(old.artifact, def_alloc)
            delete(old.settings, def_alloc)
        }
        staged[gid] = _Artifact_Entry{
            artifact   = art,
            mtime      = mtime,
            size       = size,
            meta_mtime = meta_mtime,
            meta_size  = meta_size,
            settings   = settings,
        }
    }

    for gid, se in staged {
        if old, has := _artifact_index[gid]; has {
            delete(old.artifact, def_alloc)
            delete(old.settings, def_alloc)
        }
        _artifact_index[gid] = se
    }
    delete(staged)
    committed = true
    return true
}

@(private)
_artifact_index_save_bin :: proc(path: string = ARTIFACT_DB_BIN_PATH) -> bool {
    w := _Bin_Writer{buf = make([dynamic]u8, 0, max(256, len(_artifact_index) * 80), context.temp_allocator)}
    append(&w.buf, ..transmute([]u8)string(_ARTIFACT_IDX_MAGIC))
    _bw_u32(&w, _ARTIFACT_IDX_VER)
    _bw_u32(&w, u32(len(_artifact_index)))
    for guid, e in _artifact_index {
        _bw_guid(&w, Asset_GUID(guid))
        _bw_i64(&w, e.mtime)
        _bw_i64(&w, e.size)
        _bw_i64(&w, e.meta_mtime)
        _bw_i64(&w, e.meta_size)
        _bw_str(&w, e.artifact)
        _bw_str(&w, e.settings)
    }
    if path == ARTIFACT_DB_BIN_PATH {
        os.make_directory(LIBRARY_DIR)
    } else {
        catalog.ensure_parent_dirs(path)
    }
    return os_write_file_atomic(path, w.buf[:])
}

// Lazy so every consumer works with no init wiring — the game binary loads
// artifacts through the same index the editor wrote.
_artifact_index_ensure :: proc() {
    sync.rw_mutex_shared_lock(&_artifact_index_mu)
    loaded := _artifact_index_loaded
    sync.rw_mutex_shared_unlock(&_artifact_index_mu)
    if loaded do return

    sync.rw_mutex_lock(&_artifact_index_mu)
    defer sync.rw_mutex_unlock(&_artifact_index_mu)
    if _artifact_index_loaded do return
    _artifact_index_loaded = true
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    if _artifact_index == nil {
        _artifact_index = make(map[uuid.Identifier]_Artifact_Entry)
    }

    if bdata, berr := os.read_entire_file(ARTIFACT_DB_BIN_PATH, context.temp_allocator); berr == nil {
        _ = _artifact_index_load_bin_bytes(bdata)
    }
}

// The current entry for a guid — strings are temp-allocated copies safe across concurrent updates.
_artifact_index_lookup :: proc(guid: uuid.Identifier) -> (entry: _Artifact_Entry, ok: bool) {
    _artifact_index_ensure()
    sync.rw_mutex_shared_lock(&_artifact_index_mu)
    defer sync.rw_mutex_shared_unlock(&_artifact_index_mu)
    e, has := _artifact_index[guid]
    if !has do return {}, false
    e.artifact = strings.clone(e.artifact, context.temp_allocator)
    e.settings = strings.clone(e.settings, context.temp_allocator)
    return e, true
}

_artifact_index_batch_set :: proc(on: bool) {
    sync.rw_mutex_lock(&_artifact_index_mu)
    _artifact_index_batch = on
    sync.rw_mutex_unlock(&_artifact_index_mu)
}

_artifact_index_set :: proc(guid: uuid.Identifier, key: string, mtime, size: i64, settings_hex: string, meta_mtime: i64 = 0, meta_size: i64 = 0) {
    sync.rw_mutex_lock(&_artifact_index_mu)
    defer sync.rw_mutex_unlock(&_artifact_index_mu)
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    if _artifact_index == nil {
        _artifact_index = make(map[uuid.Identifier]_Artifact_Entry)
    }
    // Clone BEFORE freeing old entry so callers passing a view of old.artifact never UAF.
    new_art := strings.clone(key)
    new_set := strings.clone(settings_hex)
    if old, has := _artifact_index[guid]; has {
        delete(old.artifact)
        delete(old.settings)
    }
    _artifact_index[guid] = _Artifact_Entry{
        artifact   = new_art,
        mtime      = mtime,
        size       = size,
        meta_mtime = meta_mtime,
        meta_size  = meta_size,
        settings   = new_set,
    }
    _artifact_index_dirty = true
}

_artifact_index_save :: proc() {
    sync.rw_mutex_lock(&_artifact_index_mu)
    defer sync.rw_mutex_unlock(&_artifact_index_mu)
    if !_artifact_index_dirty || _artifact_index_batch do return
    _artifact_index_dirty = false
    _ = _artifact_index_save_bin(ARTIFACT_DB_BIN_PATH)
}

// Drops entries whose asset no longer exists, so the artifact sweep below can
// collect their files. Editor-only in practice (the game has no full db walk).
_artifact_index_prune :: proc() {
    sync.rw_mutex_lock(&_artifact_index_mu)
    defer sync.rw_mutex_unlock(&_artifact_index_mu)
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator() // index strings live there
    defer context.allocator = prev_alloc
    to_drop := make([dynamic]uuid.Identifier, context.temp_allocator)
    for guid in _artifact_index {
        if _, has := asset_db.guid_to_path[guid]; !has {
            append(&to_drop, guid)
        }
    }
    for guid in to_drop {
        e := _artifact_index[guid]
        delete(e.artifact)
        delete(e.settings)
        delete_key(&_artifact_index, guid)
        _artifact_index_dirty = true
    }
}

@(private = "file")
// Where artifact files live. The default is the working tree's library — a
// relocatable-catalog boot retargets it at the export's artifacts dir
// (asset_db_init_from_catalog), and every resolve below follows.
// asset_db_shutdown resets it via _catalog_pipeline_reset.
_artifact_dir := ARTIFACTS_DIR
@(private = "file") _artifact_dir_owned: bool

_artifact_dir_set :: proc(dir: string) {
    sync.rw_mutex_lock(&_artifact_index_mu)
    defer sync.rw_mutex_unlock(&_artifact_index_mu)
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    if _artifact_dir_owned do delete(_artifact_dir)
    _artifact_dir = strings.clone(dir)
    _artifact_dir_owned = true
}

// Drop every catalog-pipeline override: artifact resolution back to the working
// tree, baked settings gone. Called from asset_db_shutdown so a later live
// init (tests, editor after a catalog-pipeline tool run) starts clean.
_catalog_pipeline_reset :: proc() {
    sync.rw_mutex_lock(&_artifact_index_mu)
    defer sync.rw_mutex_unlock(&_artifact_index_mu)
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    if _artifact_dir_owned {
        delete(_artifact_dir)
        _artifact_dir = ARTIFACTS_DIR
        _artifact_dir_owned = false
    }
    for _, e in _artifact_index {
        delete(e.artifact)
        delete(e.settings)
    }
    delete(_artifact_index)
    _artifact_index = nil
    _artifact_index_loaded = false
    _artifact_index_dirty = false
    _artifact_index_batch = false
    for _, blob in _catalog_settings do delete(blob)
    delete(_catalog_settings)
    _catalog_settings = nil
    _meta_cache_clear()
}

@(private = "file")
_artifact_key_path_locked :: proc(key: string, allocator := context.allocator) -> string {
    if len(key) < 2 {
        return strings.clone("", allocator)
    }
    return fmt.aprintf("%s/%s/%s.bin", _artifact_dir, key[:2], key, allocator = allocator)
}

// "library/artifacts/<first 2 hex>/<key>.bin" — Unity's fan-out layout.
_artifact_key_path :: proc(key: string, allocator := context.allocator) -> string {
    if len(key) < 2 {
        return strings.clone("", allocator)
    }
    sync.rw_mutex_shared_lock(&_artifact_index_mu)
    defer sync.rw_mutex_shared_unlock(&_artifact_index_mu)
    return _artifact_key_path_locked(key, allocator)
}

_ensure_artifact_dir :: proc(artifact_path: string) {
    catalog.ensure_parent_dirs(artifact_path)
}

// Garbage collection: an artifact file no index entry references is dead —
// delete it. Files sitting directly in Artifacts/ predate the fan-out layout
// and are never referenced, so they collect the same way. Fan-out files
// ("<key>_m<i>.bin" mesh parts, "<key>_a<i>.bin" baked clips) live and die
// with their primary key.
_cleanup_stale_artifacts :: proc() {
    referenced: map[string]bool
    {
        sync.rw_mutex_shared_lock(&_artifact_index_mu)
        referenced = make(map[string]bool, len(_artifact_index), context.temp_allocator)
        for _, e in _artifact_index {
            referenced[strings.clone(e.artifact, context.temp_allocator)] = true
        }
        sync.rw_mutex_shared_unlock(&_artifact_index_mu)
    }

    removed := 0
    sweep_dir :: proc(dir: string, referenced: ^map[string]bool, removed: ^int, top: bool) {
        handle, err := os.open(dir)
        if err != nil do return
        defer os.close(handle)
        entries, read_err := os.read_dir(handle, -1, context.temp_allocator)
        if read_err != nil do return
        defer os.file_info_slice_delete(entries, context.temp_allocator)

        for entry in entries {
            full_path, _ := filepath.join({dir, entry.name}, context.temp_allocator)
            if entry.type == .Directory {
                if top do sweep_dir(full_path, referenced, removed, false)
                continue
            }
            if !strings.has_suffix(entry.name, ".bin") do continue
            key := strings.trim_suffix(entry.name, ".bin")
            // Keys are hex digests and never contain '_', so anything after
            // one is a fan-out suffix, whichever kind. Matching a named suffix
            // instead is what deleted every baked clip at startup, since only
            // "_m" was known.
            if i := strings.index_byte(key, '_'); i >= 0 {
                key = key[:i]
            }
            if top || !referenced[key] {
                os.remove(full_path)
                removed^ += 1
            }
        }
    }
    sweep_dir(ARTIFACTS_DIR, &referenced, &removed, true)

    if removed > 0 {
        fmt.printf("[Pipeline] Removed %d stale artifact(s)\n", removed)
    }
}

// The asset's CURRENT artifact file, resolved through the index. Returns an
// owned string — empty (still owned) when the asset has no artifact.
_artifact_path :: proc(guid: uuid.Identifier) -> string {
    _artifact_index_ensure()
    sync.rw_mutex_shared_lock(&_artifact_index_mu)
    defer sync.rw_mutex_shared_unlock(&_artifact_index_mu)
    if e, has := _artifact_index[guid]; has {
        return _artifact_key_path_locked(e.artifact)
    }
    return strings.clone("")
}

// The raw content-address key for a guid (the catalog writer snapshots these).
// Temp-allocated.
asset_pipeline_artifact_key :: proc(guid: Asset_GUID) -> (key: string, ok: bool) {
    _artifact_index_ensure()
    sync.rw_mutex_shared_lock(&_artifact_index_mu)
    defer sync.rw_mutex_shared_unlock(&_artifact_index_mu)
    if e, has := _artifact_index[uuid.Identifier(guid)]; has {
        return strings.clone(e.artifact, context.temp_allocator), true
    }
    return "", false
}

// Catalog pipeline: the catalog is the artifact index — mark it loaded and fill it
// directly, so _artifact_index_ensure never reads artifact_db.json over it.
// Stamps stay zero: they only feed the import freshness check, and imports
// are refused under the catalog pipeline.
_artifact_index_seed :: proc(guid: uuid.Identifier, key: string) {
    sync.rw_mutex_lock(&_artifact_index_mu)
    defer sync.rw_mutex_unlock(&_artifact_index_mu)
    _artifact_index_loaded = true
    def_alloc := runtime.default_allocator()
    if _artifact_index == nil {
        _artifact_index = make(map[uuid.Identifier]_Artifact_Entry, def_alloc)
    }
    new_art := strings.clone(key, def_alloc)
    if old, has := _artifact_index[guid]; has {
        delete(old.artifact, def_alloc)
        delete(old.settings, def_alloc)
    }
    _artifact_index[guid] = _Artifact_Entry{
        artifact = new_art,
    }
    // Seeded entries never mark `_artifact_index_dirty` and never clear a real dirty bit.
}

// Public resolve for tooling (thumbnail/preview caches). Temp-allocated path.
asset_pipeline_artifact_path :: proc(guid: Asset_GUID) -> (path: string, ok: bool) {
    _artifact_index_ensure()
    sync.rw_mutex_shared_lock(&_artifact_index_mu)
    defer sync.rw_mutex_shared_unlock(&_artifact_index_mu)
    if e, has := _artifact_index[uuid.Identifier(guid)]; has && len(e.artifact) >= 2 {
        return _artifact_key_path_locked(e.artifact, context.temp_allocator), true
    }
    return "", false
}

// Reimport hooks: guid-keyed caches (textures, package-owned asset caches)
// register to evict their entry when an asset's artifact changes. Fired on
// every import that did work (importer ran or the index re-pointed).
Reimport_Hook :: proc(guid: Asset_GUID)

_reimport_hooks: [dynamic]Reimport_Hook

asset_pipeline_add_reimport_hook :: proc(hook: Reimport_Hook) {
    // Registry state never borrows the caller's allocator (same rule as
    // component_register — tests hand out scoped tracking allocators).
    if hook == nil do return
    for existing in _reimport_hooks {
        if existing == hook do return
    }
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    append(&_reimport_hooks, hook)
}

_notify_reimported :: proc(guid: uuid.Identifier) {
    if p, ok := asset_db_get_path(guid); ok {
        asset_pipeline_meta_cache_evict(p)
    }
    for hook in _reimport_hooks do hook(Asset_GUID(guid))
}

// Loader self-heal seam: a loader that finds its artifact missing or
// unparseable (fresh clone, cleaned library/, artifact format bump — stamps
// alone never catch a format bump) asks for an import through this. The
// import driver installs it (engine_editor); nil in a game binary, where a
// bad artifact is a load error, never repair work.
_import_request: proc(source_path: string, force: bool) -> bool

asset_pipeline_set_import_request :: proc(p: proc(source_path: string, force: bool) -> bool) {
    _import_request = p
}

asset_pipeline_request_import :: proc(source_path: string, force: bool) -> bool {
    if _import_request == nil do return false
    return _import_request(source_path, force)
}

// All fields (`guid`, `importer`, `settings`) live uniformly on `allocator`.
_read_import_meta :: proc(meta_path: string, allocator := context.temp_allocator) -> ImportMeta {
    data, read_err := os.read_entire_file(meta_path, context.temp_allocator)
    if read_err != nil do return {}

    root_tlv, kv_ok := catalog.kv_to_tlv(data, context.temp_allocator)
    if !kv_ok do return {}

    guid_s, g_ok := tlv_obj_get_string(root_tlv, "guid")
    if !g_ok || guid_s == "" do return {}
    importer := ""
    if imp_s, i_ok := tlv_obj_get_string(root_tlv, "importer"); i_ok && imp_s != "" {
        importer = strings.clone(imp_s, allocator)
    }

    meta := ImportMeta{
        guid     = strings.clone(guid_s, allocator),
        importer = importer,
    }
    if s_tlv, has := tlv_obj_get_field(root_tlv, "settings"); has && len(s_tlv) > 0 && _TLV_Tag(s_tlv[0]) != .Null {
        meta.settings = _settings_from_tlv(s_tlv, allocator)
    }
    return meta
}
