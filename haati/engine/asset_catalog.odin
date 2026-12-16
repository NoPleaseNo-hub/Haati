package engine

// The engine's live halves of the asset catalog (format + export live in
// moonhug:engine/catalog, a leaf package run configs can import):
//
// - the editor maintains library/catalog.bin AUTOMATICALLY: with
//   asset_catalog_auto set (editor init), every import pass and refresh
//   rewrites it. Nothing user-facing — it is a byproduct like
//   artifact_db.bin. Run configs stage build data from it
//   (catalog.export_from) without a live AssetDB.
// - the catalog pipeline (the app run with --catalog=<path>) loads a catalog
//   INSTEAD of scanning assets/: the guid<->path maps, the artifact index
//   and baked import settings come from the file, refresh no-ops, runtime
//   imports are refused, and the exported boot scene is the default scene.

import "base:runtime"
import "core:encoding/uuid"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "catalog"
import "log"

ASSET_CATALOG_PATH        :: "library/catalog.bin"
CATALOG_SETTINGS_BIN_MAGIC :: "HTSET001"

// Set by the editor: import passes and refreshes rewrite the in-place
// catalog so it is always current. The app never sets it (a lazily-imported
// dev run would overwrite the editor's complete catalog with a partial one).
asset_catalog_auto:         bool
asset_catalog_defer_writes: bool

@(private = "file")
_asset_catalog_dirty: bool

_asset_catalog_auto_write :: proc() {
	if asset_catalog_auto && asset_db.pipeline == .Import {
		if asset_catalog_defer_writes {
			_asset_catalog_dirty = true
			return
		}
		asset_catalog_write()
	}
}

asset_catalog_flush_deferred :: proc() {
	asset_catalog_defer_writes = false
	if _asset_catalog_dirty && asset_catalog_auto && asset_db.pipeline == .Import {
		_asset_catalog_dirty = false
		asset_catalog_write()
	}
}

// Snapshot the live AssetDB + artifact index into `path`: per asset its
// source path, artifact key, and import settings baked as `HTSET001` binary TLV
// (typed instance reflected directly — an exported data dir ships no .meta files).
asset_catalog_write :: proc(path: string = ASSET_CATALOG_PATH) -> bool {
	cf := catalog.File{version = catalog.VERSION}
	if asset_db.boot_scene != {} {
		cf.boot_scene = uuid.to_string(uuid.Identifier(asset_db.boot_scene), context.temp_allocator)
	} else if main_sc := project_read_main_scene("", context.temp_allocator); main_sc != "" {
		if g, gok := asset_db_get_guid(main_sc); gok && g != {} {
			cf.boot_scene = uuid.to_string(g, context.temp_allocator)
		}
	}
	sync.rw_mutex_shared_lock(&_asset_db_mu)
	cf.assets = make(map[string]catalog.Entry, len(asset_db.guid_to_path), context.temp_allocator)
	for guid, asset_path in asset_db.guid_to_path {
		entry := catalog.Entry{path = asset_path}
		// A sub-asset guid: identity only. Its artifact and settings are the
		// owner's, looked up by path, and must not be written under it.
		if ref, is_sub := asset_db.subs[guid]; is_sub {
			entry.sub = i64(ref.id)
			cf.assets[uuid.to_string(guid, context.temp_allocator)] = entry
			continue
		}
		if key, has := asset_pipeline_artifact_key(Asset_GUID(guid)); has {
			entry.artifact = key
		}
		is_dir_entry := false
		if st, has_st := asset_db.file_state[asset_path]; has_st && st == {} {
			is_dir_entry = true
		}
		ext := strings.to_lower(filepath.ext(asset_path), context.temp_allocator)
		may_have_import_settings := !is_dir_entry && (entry.artifact != "" || ext == ".png" || ext == ".jpg" || ext == ".jpeg" || ext == ".bmp" || ext == ".dds" || ext == ".glb" || ext == ".gltf" || ext == ".glsl")
		if may_have_import_settings {
			if settings, sok := asset_pipeline_get_settings(asset_path, context.temp_allocator); sok {
				// Direct binary TLV reflection (`HTSET001` + `"__type_guid"`-tagged TLV) —
				// zero JSON marshal/parse round-trip on catalog write or game boot.
				guid_str := uuid.to_string(get_guid_by_typeid(settings.id), context.temp_allocator)
				if tlv, tok := tlv_encode_any(settings.data, settings.id, context.temp_allocator, "__type_guid", guid_str); tok {
					buf := make([]u8, len(CATALOG_SETTINGS_BIN_MAGIC) + len(tlv), context.temp_allocator)
					copy(buf[:len(CATALOG_SETTINGS_BIN_MAGIC)], CATALOG_SETTINGS_BIN_MAGIC)
					copy(buf[len(CATALOG_SETTINGS_BIN_MAGIC):], tlv)
					entry.settings = string(buf)
				}
			}
		}
		cf.assets[uuid.to_string(guid, context.temp_allocator)] = entry
	}
	sync.rw_mutex_shared_unlock(&_asset_db_mu)
	if !catalog.save(&cf, path) do return false
	log.infof("[Catalog] wrote %s (%d assets)", path, len(cf.assets))
	return true
}

// Catalog pipeline init: fill the AssetDB, the artifact index and the baked settings
// from the catalog — no scan, no meta reads. The picker indexes (root_info,
// assets_by_type) stay empty, they serve editor UI only.
asset_db_init_from_catalog :: proc(catalog_path: string = ASSET_CATALOG_PATH) -> bool {
	data, read_err := vfs_read_entire_file(catalog_path, context.temp_allocator)
	if read_err != nil {
		log.errorf("[Catalog] cannot read %s", catalog_path)
		return false
	}
	cf, pok := catalog.parse(data)
	if !pok {
		log.errorf("[Catalog] cannot parse %s", catalog_path)
		return false
	}
	if cf.version != catalog.VERSION {
		log.errorf("[Catalog] %s is version %d, this build reads %d — re-export it",
			catalog_path, cf.version, catalog.VERSION)
		return false
	}

	asset_db_shutdown()

	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	asset_db.pipeline = .Catalog
	asset_db.guid_to_path = make(map[uuid.Identifier]string)
	asset_db.path_to_guid = make(map[string]uuid.Identifier)
	asset_db.subs = make(map[uuid.Identifier]Sub_Asset_Ref)
	asset_db.root_info = make(map[Asset_GUID]Asset_Root_Info)
	asset_db.assets_by_type = make(map[TypeKey][dynamic]PPtr)
	asset_db.file_state = make(map[string]Asset_File_Stamp)
	asset_db.missing_guids = make(map[uuid.Identifier]bool)

	// A relocatable catalog (an export) resolves everything relative to its
	// own directory: entry paths get the prefix, artifacts come from its
	// artifacts/ fan-out instead of the working tree's library.
	base := ""
	if cf.relocatable {
		raw_base, _ := strings.replace_all(filepath.dir(catalog_path), "\\", "/", context.temp_allocator)
		base = strings.trim_right(raw_base, "/")
		if base == "." do base = ""
		_artifact_dir_set(base == "" ? "artifacts" : strings.concatenate({base, "/artifacts"}, context.temp_allocator))
	}

	if cf.boot_scene != "" {
		if guid, perr := uuid.read(cf.boot_scene); perr == nil {
			asset_db.boot_scene = Asset_GUID(guid)
		}
	}

	for guid_str, entry in cf.assets {
		if entry.sub != 0 do continue // second pass, once every owner is in
		guid, perr := uuid.read(guid_str)
		if perr != nil {
			log.errorf("[Catalog] bad guid %q — skipped", guid_str)
			continue
		}
		ep, _ := strings.replace_all(entry.path, "\\", "/", context.temp_allocator)
		p := base == "" ? strings.clone(ep) : strings.concatenate({base, "/", ep})
		if old_p, existed := asset_db.guid_to_path[guid]; existed {
			delete_key(&asset_db.path_to_guid, old_p)
			delete(old_p)
		}
		asset_db.guid_to_path[guid] = p
		asset_db.path_to_guid[p] = guid
		if len(entry.artifact) >= 2 {
			_artifact_index_seed(guid, entry.artifact)
		} else if entry.artifact != "" {
			log.errorf("[Catalog] bad artifact key %q for %s — ignored", entry.artifact, guid_str)
		}
		if entry.settings != "" {
			_catalog_settings_set(guid, entry.settings)
		}
	}
	for guid_str, entry in cf.assets {
		if entry.sub == 0 do continue
		guid, perr := uuid.read(guid_str)
		if perr != nil do continue
		ep, _ := strings.replace_all(entry.path, "\\", "/", context.temp_allocator)
		p := base == "" ? ep : strings.concatenate({base, "/", ep}, context.temp_allocator)
		owner, has := asset_db.path_to_guid[p]
		if !has {
			log.errorf("[Catalog] sub-asset %s names owner %q, which is not in the catalog — skipped", guid_str, entry.path)
			continue
		}
		// `kind` serves the editor's picker only, and a game has no picker.
		_register_sub(p, Asset_GUID(owner), Asset_GUID(guid), Local_ID(entry.sub), "")
	}
	log.infof("[Catalog] catalog pipeline from %s (%d assets)", catalog_path, len(cf.assets))
	return true
}

// The exported boot scene ({} outside a catalog pipeline or when none was pinned).
asset_db_boot_scene :: proc() -> Asset_GUID {
	return asset_db.boot_scene
}
