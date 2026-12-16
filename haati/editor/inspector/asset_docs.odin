package inspector

// Asset document registry: the in-memory copy of every serialized asset
// (.mat/.asset) the project inspector has opened this session, keyed by
// asset GUID and document kind. The second kind, an asset's import settings,
// has its own procs in import_settings_docs.odin. Docs OUTLIVE the inspector's current selection — that is what
// lets asset edits participate in undo: a Value_Command with an .Asset
// target re-finds its document by GUID no matter what the inspector shows,
// and clicking around the project no longer invalidates (or clears) history.
//
// Undo/redo applies to the document, not the disk — same model as material
// live preview: Save persists, unsaved values revert next editor run.
//
// A document lives as long as its asset. Save writes to the asset's CURRENT
// path (looked up by guid), and deleting the asset drops the document and its
// undo steps (_asset_doc_gone), so no save or undo writes a deleted file back.
// Documents outlive frames, so every proc here pins the default allocator.

import "base:runtime"
import "core:encoding/uuid"
import "core:fmt"
import "core:os"
import strings "core:strings"
import engine "../../engine"
import ser "../../engine/serialization"
import "../../engine/log"
import "../undo"

Asset_Doc :: struct {
    guid:  engine.Asset_GUID,
    kind:  undo.Doc_Kind,
    path:  string, // owned
    data:  any,
    dirty: bool,   // .File: edited since last save. .Import_Settings: differs from the .meta

    // .Import_Settings only (import_settings_docs.odin), default allocator.
    baseline: []byte, // JSON as of the last undo step
    applied:  []byte, // JSON as of the last load or Apply (the .meta)
    touched:  bool,   // shown or edited this frame
}

Doc_Key :: struct {
    guid: engine.Asset_GUID,
    kind: undo.Doc_Kind,
}

@(private)
_docs: map[Doc_Key]^Asset_Doc

// Deferred old `doc.data` instances kept alive until end-of-frame so outer
// inspector drawers / asset funnels never dangle after revert/reimport/undo.
@(private)
_deferred_doc_releases: [dynamic]any

@(private)
_doc_data_defer_release :: proc(data: any) {
    if data.data == nil do return
    prev := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev
    append(&_deferred_doc_releases, data)
}

asset_docs_flush_deferred_releases :: proc() {
    if len(_deferred_doc_releases) == 0 do return
    prev := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev
    for d in _deferred_doc_releases {
        doc_data_release(d)
    }
    clear(&_deferred_doc_releases)
}

// Pushes an asset document's values into the runtime cache its asset is
// sampled from (engine.material_preview for materials), so an undone or redone
// document shows before it is saved. Materials are built in, a package
// registers one for its asset type at EditorInit. `doc` is the document's
// typed value, the registered typeid.
Doc_Preview :: proc(guid: engine.Asset_GUID, doc: any)

@(private)
_doc_previews: map[typeid]Doc_Preview

// Process-global registry: never borrows the caller's allocator.
doc_preview_register :: proc(tid: typeid, p: Doc_Preview) {
    context.allocator = runtime.default_allocator()
    if _doc_previews == nil do _doc_previews = make(map[typeid]Doc_Preview)
    _doc_previews[tid] = p
}

// The open document for a path — reused if already loaded (unsaved edits
// survive clicking away and back), loaded from disk otherwise. nil on load
// failure or when the file isn't in the asset db.
asset_doc_get :: proc(path: string) -> ^Asset_Doc {
    context.allocator = runtime.default_allocator()
    raw_guid, ok := engine.asset_db_get_guid(path)
    if !ok do return nil
    guid := engine.Asset_GUID(raw_guid)

    if doc, found := _docs[Doc_Key{guid, .File}]; found {
        // Follow renames: guid is stable, path may have changed.
        if doc.path != path {
            delete(doc.path)
            doc.path = strings.clone(path)
        }
        return doc
    }

    file_data, load_ok := ser.load_from_file(path)
    if !load_ok do return nil

    doc := new(Asset_Doc)
    doc.guid = guid
    doc.path = strings.clone(path)
    doc.data = file_data
    if _docs == nil do _docs = make(map[Doc_Key]^Asset_Doc)
    _docs[Doc_Key{guid, .File}] = doc
    return doc
}

// Writes the document to its file and clears the dirty flag. The one save
// path, whether the Project Inspector's Save button or an expanded row's.
// The path comes from the guid at write time, so a renamed or moved asset
// saves where it is now. An asset whose file is gone is not written: that
// would bring it back without its .meta, as a different asset.
asset_doc_save :: proc(doc: ^Asset_Doc) -> bool {
    context.allocator = runtime.default_allocator()
    if doc == nil || doc.data.data == nil do return false
    // An import settings document written here would land on the asset file
    // itself: those commit through import_settings_apply.
    assert(doc.kind == .File, "asset_doc_save: import settings commit through import_settings_apply")
    path, known := engine.asset_db_get_path(uuid.Identifier(doc.guid))
    if !known || !os.exists(path) {
        log.error(fmt.tprintf("asset_docs: %s is no longer in the project, not saved", doc.path))
        return false
    }
    if engine.path_is_readonly_engine_asset(path) {
        log.warning(fmt.tprintf("asset_docs: refusing to overwrite read-only engine asset '%s' (clone into project assets/ first)", path))
        return false
    }
    if path != doc.path {
        delete(doc.path)
        doc.path = strings.clone(path)
    }
    if !ser.save_to_file(doc.path, doc.data) do return false
    doc.dirty = false
    return true
}

// Writes every document edited since its last save, wherever it was edited:
// the Project Inspector or an `expand` foldout under a component. This is
// what File/Save does, so one shortcut saves all pending asset edits. Import
// settings are not among them: those commit through Apply.
asset_docs_has_dirty :: proc() -> bool {
    for _, doc in _docs {
        if doc != nil && doc.dirty && doc.kind == .File do return true
    }
    return false
}

asset_docs_save_dirty :: proc() -> (saved, failed: int) {
    for _, doc in _docs {
        if !doc.dirty || doc.kind != .File do continue
        if asset_doc_save(doc) {
            saved += 1
        } else {
            failed += 1
        }
    }
    return
}

// Undo hook: replace the document's payload with the given JSON (a full
// capture_json of the document struct). Zero → JSON → on_validate into a
// fresh instance, so dynamic arrays never merge with stale contents. The old
// instance goes through its cleanup_T.
asset_doc_apply_json :: proc(guid: engine.Asset_GUID, kind: undo.Doc_Kind, json_bytes: []byte) -> bool {
    if kind == .Import_Settings do return _import_settings_apply_json(guid, json_bytes)
    context.allocator = runtime.default_allocator()
    doc, found := _docs[Doc_Key{guid, .File}]
    if !found {
        path, path_ok := engine.asset_db_get_path(uuid.Identifier(guid))
        if !path_ok do return false
        doc = asset_doc_get(path)
        if doc == nil do return false
    }

    tid := doc.data.id
    type_guid := engine.get_guid_by_typeid(tid)
    fresh := engine.create_zero_instance_by_guid(type_guid)
    if fresh.data == nil {
        log.error(fmt.tprintf("asset_docs: cannot instantiate %v", tid))
        return false
    }
    applied := false
    defer if !applied do doc_data_release(fresh)

    if !engine.binary_snapshot_is_tagged(json_bytes) ||
       !engine.binary_snapshot_decode_tagged(json_bytes, fresh.data, tid, false, context.allocator) {
        log.error(fmt.tprintf("asset_docs: binary snapshot decode failed for %s", doc.path))
        return false
    }
    engine.type_on_validate_by_typeid(tid, fresh.data)

    _doc_data_defer_release(doc.data)
    doc.data = fresh
    applied = true
    doc.dirty = true
    // The inspector may be showing this doc — repoint its view.
    if inspectorData.doc == doc {
        inspectorData.fileData = doc.data
    }
    // Live preview only syncs the DISPLAYED doc each frame; a material undone
    // while another asset is shown must still reach the engine cache.
    if tid == typeid_of(engine.Material) {
        mat := cast(^engine.Material)doc.data.data
        _ = engine.material_sync_properties(mat)
        engine.material_preview(doc.guid, mat^)
    }
    // Same live-preview contract for package asset types (clips: the cache
    // the scrub preview and runtime sample from).
    if preview, has := _doc_previews[tid]; has do preview(doc.guid, doc.data)
    return true
}

// The asset left the project (engine asset-gone hook, fired by a refresh
// after a delete, never for a rename). Its undo steps go first, then the
// document. The inspector lets go of the file if it shows it.
@(private="file")
_asset_doc_gone :: proc(guid: engine.Asset_GUID, path: string) {
    // Before the pin: undo entries free with the allocator that made them, the
    // caller's, like every purge.
    undo.purge_asset(undo.get(), guid)
    context.allocator = runtime.default_allocator()
    if inspectorData.filePath == path do unload()
    for kind in undo.Doc_Kind {
        doc, found := _docs[Doc_Key{guid, kind}]
        if !found do continue
        if inspectorData.doc == doc || inspectorData.settingsDoc == doc do unload()
        delete_key(&_docs, Doc_Key{guid, kind})
        _asset_doc_free(doc)
    }
}

// A document's typed instance: what it owns through its cleanup_T, then
// the instance. Documents live on the default allocator.
doc_data_release :: proc(data: any) {
    if data.data == nil do return
    context.allocator = runtime.default_allocator()
    engine.type_cleanup_by_typeid(data.id, data.data)
    free(data.data)
}

@(private="file")
_asset_doc_free :: proc(doc: ^Asset_Doc) {
    context.allocator = runtime.default_allocator()
    delete(doc.path)
    delete(doc.baseline)
    delete(doc.applied)
    doc_data_release(doc.data)
    free(doc)
}

@(private="file")
_asset_doc_path_changed :: proc(path: string) {
    raw_guid, ok := engine.asset_db_get_guid(path)
    if !ok do return
    guid := engine.Asset_GUID(raw_guid)
    doc, found := _docs[Doc_Key{guid, .File}]
    if !found || doc == nil || doc.dirty do return
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    fresh, load_ok := ser.load_from_file(path)
    if !load_ok do return
    _doc_data_defer_release(doc.data)
    doc.data = fresh
    if inspectorData.doc == doc {
        inspectorData.fileData = doc.data
    }
}

// Syncs an in-memory material edit (Material Shader Graph or File Explorer Live Editor)
// into the cached inspector Asset_Doc so _material_live_preview never overwrites
// engine.material_cache with stale data on subsequent frames.
asset_doc_sync_material :: proc(guid: engine.Asset_GUID, mat: engine.Material, clear_dirty := false) {
    if _docs == nil || guid == {} do return
    doc, found := _docs[Doc_Key{guid, .File}]
    if !found || doc == nil || doc.data.data == nil || doc.data.id != typeid_of(engine.Material) do return
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    dst := cast(^engine.Material)doc.data.data
    cloned := engine.material_clone(mat, runtime.default_allocator())
    engine.cleanup_Material(dst)
    dst^ = cloned
    if clear_dirty do doc.dirty = false
    if inspectorData.doc == doc {
        inspectorData.fileData = doc.data
    }
}

@(init)
_asset_docs_register :: proc "contextless" () {
    context = runtime.default_context()
    engine.asset_db_add_asset_gone_hook(_asset_doc_gone)
    engine.asset_db_add_path_changed_hook(_asset_doc_path_changed)
}

asset_docs_shutdown :: proc() {
    context.allocator = runtime.default_allocator()
    asset_docs_flush_deferred_releases()
    delete(_deferred_doc_releases)
    _deferred_doc_releases = nil
    for _, doc in _docs do _asset_doc_free(doc)
    delete(_docs)
    _docs = nil
    delete(_doc_previews)
    _doc_previews = nil
}

// The live document payload for a guid, for undo's asset targets. The undo
// package cannot import this one, so it is installed as a hook at init.
asset_doc_payload_ptr :: proc(guid: engine.Asset_GUID, kind: undo.Doc_Kind) -> rawptr {
    doc, found := _docs[Doc_Key{guid, kind}]
    if !found || doc == nil do return nil
    return doc.data.data
}
