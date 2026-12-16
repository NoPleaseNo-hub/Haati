package asset_pipeline

// The asset pipeline's WRITE half: scanning, importing, meta writing, import
// settings editing. Editor-side by construction — this package never links
// into a game binary, so shipped builds carry no importer code and the app
// consumes what the editor produced (artifacts, catalog). The engine keeps
// the READ half: the artifact index, meta/settings reading, catalog init
// (engine/asset_pipeline.odin).
//
// Hooked into the engine at ImportersInit (editor mode): the AssetDB's
// import-meta hook (new files get importer metas during refresh) and a
// path-changed hook that reimports edited shaders (hot reload).

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:encoding/uuid"
import xxh "core:hash/xxhash"
import "haati:engine"
import "haati:engine/catalog"
import "haati:editor/progress"

@(private = "file")
_Pending_Reimport_Commit :: struct {
	source_path: string,
	guid:        uuid.Identifier,
}

@(private = "file") _pending_reimports_mu: sync.Mutex
@(private = "file") _pending_reimports: [dynamic]_Pending_Reimport_Commit

@(private = "package")
_drain_pending_reimport_commits :: proc() -> bool {
	def_alloc := runtime.default_allocator()
	batch: [dynamic]_Pending_Reimport_Commit
	sync.mutex_lock(&_pending_reimports_mu)
	if len(_pending_reimports) > 0 {
		batch = _pending_reimports
		_pending_reimports = nil
	}
	sync.mutex_unlock(&_pending_reimports_mu)
	if len(batch) == 0 do return false
	defer {
		for item in batch do delete(item.source_path, def_alloc)
		delete(batch)
	}
	for item in batch {
		engine.asset_db_register_model_subs(item.source_path)
		engine._notify_reimported(item.guid)
	}
	engine._asset_catalog_auto_write()
	return true
}

@(private = "package")
_clear_pending_reimport_commits :: proc() {
	def_alloc := runtime.default_allocator()
	sync.mutex_lock(&_pending_reimports_mu)
	for item in _pending_reimports do delete(item.source_path, def_alloc)
	delete(_pending_reimports)
	_pending_reimports = nil
	sync.mutex_unlock(&_pending_reimports_mu)
}

// Bump to invalidate EVERY artifact (artifact container format changes).
// v2: settings hash covers plain settings payload.
// v3: settings hash covers canonical Zero-JSON Scene_TLV bytes.
_ARTIFACT_FORMAT_VERSION :: 3

_importer_version :: proc(importer: string) -> int {
	if desc, ok := _importers[importer]; ok do return desc.version
	return 0
}

is_importable_extension :: proc(ext: string) -> bool {
	return importer_for_extension(ext) != ""
}

// Fresh default-valued settings instance for an importer, allocated on
// `allocator`. Defaults come from the settings type's reset_<T>
// (docs/Components.md, "Lifecycle procs") — none = zeroed.
_settings_new :: proc(importer: string, allocator := context.allocator) -> (settings: any, ok: bool) {
	desc, has := _importers[importer]
	if !has || desc.settings_tid == nil do return {}, false
	key, kok := engine.get_type_key_by_typeid(desc.settings_tid)
	if !kok do return {}, false
	context.allocator = allocator
	return engine.create_instance_by_type_key(key), true
}

// Engine seams, all nil in a game binary: writes that need a rescan
// (scene_save) request one, edited .glsl files reimport (shader hot reload —
// the direct shader_path_changed call in refresh evicts, this hook rebuilds),
// and loaders self-heal missing/stale artifacts by importing.
@(phase={key=ImportersInit, order=0, mode=Editor})
import_pipeline_install :: proc() {
	engine.asset_db_set_refresh_proc(asset_db_refresh)
	engine.asset_pipeline_set_import_request(_import_requested)
}

@(private = "file")
_import_requested :: proc(source_path: string, force: bool) -> bool {
	if _import_asset(source_path, force) {
		engine._asset_catalog_auto_write()
		return true
	}
	return false
}

@(private = "file")
_engine_packages_prefix_lower :: proc(allocator := context.temp_allocator) -> string {
	ep := engine.engine_packages_dir(context.temp_allocator)
	if ep == "" do return ""
	norm_ep, _ := strings.replace_all(ep, "\\", "/", context.temp_allocator)
	norm_ep = strings.trim_right(norm_ep, "/")
	low_ep := strings.to_lower(norm_ep, context.temp_allocator)
	return strings.concatenate({low_ep, "/"}, allocator)
}

is_engine_package_asset_path :: proc(path: string, eng_pkgs_prefix_lower := "") -> bool {
	prefix := eng_pkgs_prefix_lower
	if prefix == "" do prefix = _engine_packages_prefix_lower(context.temp_allocator)
	if prefix == "" do return false
	norm_p, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	low_p := strings.to_lower(norm_p, context.temp_allocator)
	return strings.has_prefix(low_p, prefix)
}

asset_pipeline_init :: proc() {
	os.make_directory(engine.LIBRARY_DIR)
	os.make_directory(engine.ARTIFACTS_DIR)
	engine._artifact_index_ensure()
}

asset_pipeline_import_all :: proc() -> (all_ok: bool) {
	all_ok = true
	skip_engine_pkgs := engine.has_active_project()
	eng_pkgs_prefix := skip_engine_pkgs ? _engine_packages_prefix_lower(context.temp_allocator) : ""

	engine._artifact_index_batch_set(true) // one index write for the whole pass
	if len(engine.asset_db.file_state) > 0 {
		paths := make([dynamic]string, 0, len(engine.asset_db.file_state), context.temp_allocator)
		for path in engine.asset_db.file_state {
			append(&paths, path)
		}
		slice.sort(paths[:])

		_Import_Check_Slot :: struct {
			path:       string,
			need_import: bool,
		}
		checks := make([dynamic]_Import_Check_Slot, 0, len(paths), context.temp_allocator)
		for path in paths {
			if skip_engine_pkgs && is_engine_package_asset_path(path, eng_pkgs_prefix) && !catalog.is_implicit_runtime_asset(path) do continue
			stamp := engine.asset_db.file_state[path]
			if stamp.mtime == {} && stamp.size == 0 do continue // folder entry
			ext := strings.to_lower(filepath.ext(path), context.temp_allocator)
			if !is_importable_extension(ext) do continue
			if ext == ".glsl" && _is_shader_include_lib_path(path) do continue

			// Zero-IO warm-boot fast path: check persisted artifact index stamps before hitting disk.
			// Never bypass `.glsl` shaders here because their recursive `#include` header mtimes must be checked.
			imp_name := importer_for_extension(ext)
			expected_ver := fmt.tprintf("|v%d|f%d", _importer_version(imp_name), _ARTIFACT_FORMAT_VERSION)
			if ext != ".glsl" {
				if guid, gok := engine.asset_db.path_to_guid[path]; gok {
					if e, has := engine._artifact_index_lookup(guid); has &&
					   e.mtime == stamp.mtime._nsec &&
					   e.size == stamp.size &&
					   e.meta_mtime != 0 &&
					   e.meta_mtime == stamp.meta_mtime._nsec &&
					   e.meta_size == stamp.meta_size &&
					   strings.has_suffix(e.settings, expected_ver) {
						append(&checks, _Import_Check_Slot{path = path, need_import = false})
						continue
					}
				}
			}
			append(&checks, _Import_Check_Slot{path = path, need_import = true})
		}

		// Verify artifact file existence across all CPU cores in parallel for fast-path hits.
		if len(checks) >= 16 {
			_Ex_Ctx :: struct {
				slots: []_Import_Check_Slot,
				paths: []string,
			}
			art_paths := make([]string, len(checks), context.temp_allocator)
			for ch, i in checks {
				if !ch.need_import {
					guid, _ := engine.asset_db.path_to_guid[ch.path]
					if e, has := engine._artifact_index_lookup(guid); has {
						art_paths[i] = engine._artifact_key_path(e.artifact, context.temp_allocator)
					}
				}
			}
			ex_ctx := _Ex_Ctx{slots = checks[:], paths = art_paths}
			engine.job_parallel_for(len(checks), 16, proc(start_idx, end_idx: int, ud: rawptr) {
				c := (^_Ex_Ctx)(ud)
				for i in start_idx ..< end_idx {
					if !c.slots[i].need_import && c.paths[i] != "" {
						if !os.exists(c.paths[i]) {
							c.slots[i].need_import = true
						}
					}
				}
			}, &ex_ctx, lane = .Background)
		} else {
			for &ch in checks {
				if !ch.need_import {
					guid, _ := engine.asset_db.path_to_guid[ch.path]
					if e, has := engine._artifact_index_lookup(guid); has {
						if !os.exists(engine._artifact_key_path(e.artifact, context.temp_allocator)) {
							ch.need_import = true
						}
					}
				}
			}
		}

		for ch in checks {
			if !ch.need_import do continue
			progress.report(ch.path)
			if _import_asset_status(ch.path, force = false) == .Failed {
				all_ok = false
			}
		}
	} else {
		if !_import_directory(engine.asset_db.root_path) do all_ok = false
		if !skip_engine_pkgs {
			for root in engine.asset_db_package_roots() {
				if !_import_directory(root.assets_path) do all_ok = false
			}
		}
	}
	engine._artifact_index_batch_set(false)
	engine._artifact_index_prune()
	engine._cleanup_stale_artifacts()
	engine._artifact_index_save()
	engine._asset_catalog_auto_write() // keep library/catalog.bin current
	fmt.printf("[Pipeline] Import pass complete\n")
	return all_ok
}

@(private = "package")
_Import_Status :: enum u8 {
	Imported,
	Up_To_Date,
	Failed,
}

// Imports when needed: a source whose stamp AND settings match its index entry
// (with the artifact file present) is fresh and costs one stat + one meta
// read. Anything else computes the content key — a key whose artifact already
// exists (a setting toggled back) just re-points the index, no importer runs.
asset_pipeline_import_asset :: proc(source_path: string) -> bool {
	return _import_asset_status(source_path, force = false) == .Imported
}

// Forced: always re-runs the importer into the current key's artifact.
asset_pipeline_reimport :: proc(source_path: string) -> bool {
	if _import_asset_status(source_path, force = true) == .Imported {
		engine._asset_catalog_auto_write()
		return true
	}
	return false
}

@(private = "package")
_import_asset :: proc(source_path: string, force: bool, on_worker := false) -> bool {
	return _import_asset_status(source_path, force, on_worker) == .Imported
}

@(private = "package")
_import_asset_status :: proc(source_path: string, force: bool, on_worker := false) -> _Import_Status {
	// Under the catalog pipeline content is fixed: a missing artifact is an
	// error to surface, never something to repair by importing.
	if engine.asset_db.pipeline == .Catalog {
		fmt.eprintf("[Pipeline] import of %s refused: the catalog pipeline has no importers\n", source_path)
		return .Failed
	}
	ext := strings.to_lower(filepath.ext(source_path), context.temp_allocator)
	if !is_importable_extension(ext) do return .Up_To_Date

	meta_path := strings.concatenate({source_path, ".meta"}, context.temp_allocator)
	import_meta := engine._read_import_meta(meta_path)
	if import_meta.guid == "" do return .Failed

	guid, parse_err := uuid.read(import_meta.guid)
	if parse_err != nil do return .Failed

	info, stat_err := os.stat(source_path, context.temp_allocator)
	if stat_err != nil do return .Failed
	mtime := info.modification_time._nsec
	size := info.size

	meta_mtime, meta_size: i64
	if minfo, merr := os.stat(meta_path, context.temp_allocator); merr == nil {
		meta_mtime = minfo.modification_time._nsec
		meta_size = minfo.size
	}

	// For `.glsl` shaders, include the freshness stamp + content hash of all recursively `#include`d files
	// so edits to shared headers (`pbr_surface.glsl`, `mat_lib/*.glsl`) invalidate cached shader artifacts.
	glsl_inc_paths: [dynamic]string
	glsl_inc_stamp := ""
	if ext == ".glsl" {
		glsl_inc_paths = make([dynamic]string, 0, 8, context.temp_allocator)
		inc_seen := make(map[string]bool, 8, context.temp_allocator)
		_collect_glsl_includes(source_path, &glsl_inc_paths, &inc_seen)
		if len(glsl_inc_paths) > 0 {
			sb := strings.builder_make(context.temp_allocator)
			for ip in glsl_inc_paths {
				if ii, ierr := os.stat(ip, context.temp_allocator); ierr == nil {
					fmt.sbprintf(&sb, "|%s:%d:%d", ip, ii.modification_time._nsec, ii.size)
				}
			}
			glsl_inc_stamp = fmt.tprintf("|inc%016x", xxh.XXH3_64(transmute([]u8)strings.to_string(sb)))
		}
	}

	base_settings_hex := _freshness_hex(import_meta.settings, importer_for_extension(ext))
	settings_hex := strings.concatenate({base_settings_hex, glsl_inc_stamp}, context.temp_allocator)
	if !force {
		if e, has := engine._artifact_index_lookup(guid); has &&
		   e.mtime == mtime && e.size == size && e.settings == settings_hex {
			if os.exists(engine._artifact_key_path(e.artifact, context.temp_allocator)) {
				if e.meta_mtime != meta_mtime || e.meta_size != meta_size {
					engine._artifact_index_set(guid, e.artifact, mtime, size, settings_hex, meta_mtime, meta_size)
					engine._artifact_index_save()
				}
				return .Up_To_Date
			}
		}
	}

	data, read_err := os.read_entire_file(source_path, context.temp_allocator)
	if read_err != nil do return .Failed
	hash_payload := data
	if len(glsl_inc_paths) > 0 {
		comb := make([dynamic]u8, 0, len(data) + 4096, context.temp_allocator)
		append(&comb, ..data)
		for ip in glsl_inc_paths {
			if idata, ierr := os.read_entire_file(ip, context.temp_allocator); ierr == nil {
				append(&comb, 0)
				append(&comb, ..idata)
			}
		}
		hash_payload = comb[:]
	}
	key := _artifact_key(hash_payload, import_meta.settings, importer_for_extension(ext))
	artifact_path := engine._artifact_key_path(key, context.temp_allocator)

	if force || !os.exists(artifact_path) {
		engine._ensure_artifact_dir(artifact_path)
		if !_run_import(source_path, artifact_path, import_meta.settings) do return .Failed

		// An importer may REFINE its settings during the run (the mesh
		// importer maintains its part id table — Unity's
		// internalIDToNameTable). Persist the refinement and move the
		// artifacts under the refined content key, so the next refresh sees
		// a fresh entry instead of importing a second time.
		if refined_base := _freshness_hex(import_meta.settings, importer_for_extension(ext)); refined_base != base_settings_hex {
			if !engine.path_is_writable_in_active_project(meta_path) {
				// Engine assets are read-only when an external project is open: keep the freshly
				// built unrefined artifact indexed under its original key instead of failing.
			} else {
				refined_key := _artifact_key(hash_payload, import_meta.settings, importer_for_extension(ext))
				refined_path := engine._artifact_key_path(refined_key, context.temp_allocator)
				// Move main artifact + every fan-out file BEFORE persisting refined `.meta`,
				// so a failed rename never leaves `.meta` pointing at a missing refined artifact.
				engine._ensure_artifact_dir(refined_path)
				if os.rename(artifact_path, refined_path) != nil {
					fmt.printf("[Pipeline] cannot move %s to its refined key %s\n", artifact_path, refined_path)
					return .Failed
				}
				src_dir := filepath.dir(artifact_path)
				dst_dir := filepath.dir(refined_path)
				old_stem := strings.trim_suffix(filepath.base(artifact_path), ".bin")
				new_stem := strings.trim_suffix(filepath.base(refined_path), ".bin")
				if fdh, ferr := os.open(src_dir); ferr == nil {
					defer os.close(fdh)
					if fentries, frerr := os.read_dir(fdh, -1, context.temp_allocator); frerr == nil {
						for fe in fentries {
							if fe.type == .Directory do continue
							if !strings.has_prefix(fe.name, old_stem) || !strings.has_suffix(fe.name, ".bin") do continue
							mid := fe.name[len(old_stem) : len(fe.name) - 4]
							if len(mid) < 3 || (!strings.has_prefix(mid, "_m") && !strings.has_prefix(mid, "_a")) do continue
							all_digits := true
							for bi in 2 ..< len(mid) {
								if mid[bi] < '0' || mid[bi] > '9' {
									all_digits = false
									break
								}
							}
							if !all_digits do continue
							old_fan := strings.concatenate({src_dir, "/", fe.name}, context.temp_allocator)
							new_fan := strings.concatenate({dst_dir, "/", new_stem, mid, ".bin"}, context.temp_allocator)
							if os.rename(old_fan, new_fan) != nil {
								fmt.printf("[Pipeline] cannot move fan-out %s to %s\n", old_fan, new_fan)
								return .Failed
							}
						}
					}
				}
				if !_write_import_meta(meta_path, import_meta) {
					fmt.printf("[Pipeline] cannot persist refined meta %s\n", meta_path)
					return .Failed
				}
				if minfo, merr := os.stat(meta_path, context.temp_allocator); merr == nil {
					meta_mtime = minfo.modification_time._nsec
					meta_size = minfo.size
				}
				key = refined_key
				settings_hex = strings.concatenate({refined_base, glsl_inc_stamp}, context.temp_allocator)
			}
		}
	}

	engine._artifact_index_set(guid, key, mtime, size, settings_hex, meta_mtime, meta_size)
	engine._artifact_index_save()
	// Worker threads must never touch main-thread GPU/reimport callbacks directly:
	// queue the commit for main-thread drain in `asset_db_refresh_tick` / `asset_db_refresh`.
	if on_worker {
		def_alloc := runtime.default_allocator()
		prev_a := context.allocator
		context.allocator = def_alloc
		defer context.allocator = prev_a
		sync.mutex_lock(&_pending_reimports_mu)
		append(&_pending_reimports, _Pending_Reimport_Commit{
			source_path = strings.clone(source_path, def_alloc),
			guid        = guid,
		})
		sync.mutex_unlock(&_pending_reimports_mu)
	} else {
		// The settings may now list clips that did not exist before this import.
		engine.asset_db_register_model_subs(source_path)
		engine._notify_reimported(guid)
	}
	return .Imported
}

_import_directory :: proc(dir_path: string) -> (all_ok: bool) {
	all_ok = true
	handle, err := os.open(dir_path)
	if err != nil do return true
	defer os.close(handle)

	entries, read_err := os.read_dir(handle, -1, context.temp_allocator)
	if read_err != nil do return true
	defer os.file_info_slice_delete(entries, context.temp_allocator)

	for entry in entries {
		if strings.has_prefix(entry.name, ".") do continue

		full_path, _ := filepath.join({dir_path, entry.name}, context.temp_allocator)

		if entry.type == .Directory {
			if !_import_directory(full_path) do all_ok = false
		} else {
			if engine.path_has_meta_suffix(entry.name) do continue
			progress.report(full_path)
			ext := filepath.ext(entry.name)
			if is_importable_extension(ext) {
				if strings.equal_fold(ext, ".glsl") && _is_shader_include_lib_path(full_path) do continue
				if _import_asset_status(full_path, force = false) == .Failed do all_ok = false
			}
		}
	}
	return all_ok
}

asset_pipeline_save_settings :: proc(source_path: string, settings: any) -> bool {
	meta_path := strings.concatenate({source_path, ".meta"}, context.temp_allocator)

	import_meta := engine._read_import_meta(meta_path)
	if import_meta.guid == "" do return false

	// The value must be the meta's own settings type — the importer string
	// in the meta decides the type, not the caller.
	desc, ok := _importers[import_meta.importer]
	if !ok || desc.settings_tid != settings.id do return false

	import_meta.settings = settings
	return _write_import_meta(meta_path, import_meta)
}

asset_pipeline_ensure_import_meta :: proc(asset_path: string) {
	ext := filepath.ext(asset_path)
	if !is_importable_extension(ext) do return

	meta_path := strings.concatenate({asset_path, ".meta"})
	defer delete(meta_path)

	existing := engine._read_import_meta(meta_path)
	if existing.guid != "" && existing.importer != "" {
		return
	}

	guid_id: uuid.Identifier
	if existing.guid != "" {
		parsed, parse_err := uuid.read(existing.guid)
		if parse_err == nil {
			guid_id = parsed
		}
	}

	if guid_id == {} {
		if g, ok := engine._read_meta(meta_path); ok {
			guid_id = g
		} else if os.exists(meta_path) {
			fmt.eprintfln("[Pipeline] Refusing to overwrite unparseable meta %s — fix syntax or run `haati migrate-meta`", meta_path)
			return
		} else {
			guid_id = engine._generate_guid()
		}
	}

	guid_str := uuid.to_string(guid_id)
	defer delete(guid_str)

	importer_name := importer_for_extension(ext)
	settings, _ := _settings_new(importer_name, context.temp_allocator)

	new_meta := engine.ImportMeta{
		guid     = guid_str,
		importer = importer_name,
		settings = settings,
	}

	_write_import_meta(meta_path, new_meta)
}

@(private = "file")
_Write_Meta_Envelope :: struct {
	guid:     string,
	importer: string,
	settings: engine.Opaque_TLV,
}

@(private = "file")
_Write_Meta_Header_Only :: struct {
	guid:     string,
	importer: string,
}

@(private = "file")
_write_import_meta :: proc(meta_path: string, meta: engine.ImportMeta) -> bool {
	if !engine.path_is_writable_in_active_project(meta_path) {
		return false
	}
	prev := context.allocator
	context.allocator = context.temp_allocator
	defer context.allocator = prev

	root_tlv: engine.Scene_TLV
	root_ok: bool
	if meta.settings.data != nil {
		guid_str := uuid.to_string(engine.get_guid_by_typeid(meta.settings.id), context.temp_allocator)
		s_tlv, s_ok := engine.tlv_encode_any(meta.settings.data, meta.settings.id, context.temp_allocator, "__type_guid", guid_str)
		if !s_ok do return false
		env := _Write_Meta_Envelope{
			guid     = meta.guid,
			importer = meta.importer,
			settings = engine.Opaque_TLV(s_tlv),
		}
		root_tlv, root_ok = engine.tlv_encode_any(&env, typeid_of(_Write_Meta_Envelope), context.temp_allocator)
	} else {
		hdr := _Write_Meta_Header_Only{
			guid     = meta.guid,
			importer = meta.importer,
		}
		root_tlv, root_ok = engine.tlv_encode_any(&hdr, typeid_of(_Write_Meta_Header_Only), context.temp_allocator)
	}
	if !root_ok do return false

	kv_text, kv_ok := catalog.tlv_to_kv(root_tlv, context.temp_allocator)
	if !kv_ok do return false

	if !engine.os_write_file_atomic(meta_path, transmute([]u8)kv_text) do return false
	engine.asset_pipeline_meta_cache_evict(strings.trim_suffix(meta_path, ".meta"))
	return true
}

// --- Content keys -------------------------------------------------------------

@(private = "file")
_settings_hash_hex :: proc(settings: any) -> string {
	if settings.data == nil do return "0000000000000000"
	data, tok := engine.tlv_encode_any(settings.data, settings.id, context.temp_allocator)
	if !tok do return "0000000000000000"
	return fmt.tprintf("%016x", xxh.XXH3_64(data))
}

// What the index remembers about the inputs of an asset's last import, other
// than the source's mtime and size: its settings and the importer version and
// artifact format they were imported under.
@(private = "file")
_freshness_hex :: proc(settings: any, importer: string) -> string {
	return fmt.tprintf("%s|v%d|f%d", _settings_hash_hex(settings), _importer_version(importer), _ARTIFACT_FORMAT_VERSION)
}

// The artifact key: 128-bit hash of the source bytes, seeded by everything
// else that shapes the importer's output. Same inputs -> same key, on any
// machine.
@(private = "file")
_artifact_key :: proc(content: []byte, settings: any, importer: string) -> string {
	header := fmt.tprintf("haati-artifact|%s|v%d|f%d|s%s",
		importer, _importer_version(importer), _ARTIFACT_FORMAT_VERSION,
		_settings_hash_hex(settings))
	seed := xxh.XXH3_64(transmute([]u8)header)
	return fmt.tprintf("%032x", xxh.XXH3_128_with_seed(content, seed))
}

@(private = "package")
_is_shader_include_lib_path :: proc(path: string) -> bool {
	norm, _ := strings.replace_all(strings.to_lower(path, context.temp_allocator), "\\", "/", context.temp_allocator)
	return strings.contains(norm, "/shaders/lib/") || strings.contains(norm, "/mat_lib/")
}

@(private = "package")
_glsl_norm_key :: proc(path: string, alloc := context.temp_allocator) -> string {
	abs_p, aerr := filepath.abs(path, context.temp_allocator)
	clean_p, cerr := filepath.clean((aerr == nil && abs_p != "") ? abs_p : path, context.temp_allocator)
	norm, _ := strings.replace_all((cerr == nil && clean_p != "") ? clean_p : path, "\\", "/", context.temp_allocator)
	return strings.to_lower(norm, alloc)
}

@(private = "package")
_collect_glsl_includes :: proc(src_path: string, out: ^[dynamic]string, seen: ^map[string]bool, depth := 0) {
	if depth > 8 do return
	raw, err := os.read_entire_file(src_path, context.temp_allocator)
	if err != nil do return
	src_dir := filepath.dir(src_path)
	shader_root := engine.engine_file_path("haati/engine/gfx/shaders", context.temp_allocator)
	adb_lib := ""
	if engine.asset_db.root_path != "" {
		if j, jerr := filepath.join({engine.asset_db.root_path, "shaders", "lib"}, context.temp_allocator); jerr == nil {
			adb_lib = j
		}
	}

	txt := string(raw)
	for raw_ln in strings.split_lines_iterator(&txt) {
		ln := strings.trim_space(raw_ln)
		if !strings.has_prefix(ln, "#include") do continue
		rest := strings.trim_space(ln[len("#include"):])
		if len(rest) < 3 do continue
		close_ch: u8 = 0
		if rest[0] == '"' {
			close_ch = '"'
		} else if rest[0] == '<' {
			close_ch = '>'
		} else {
			continue
		}
		end_q := strings.index_byte(rest[1:], close_ch)
		if end_q <= 0 do continue
		inc_rel := strings.trim_space(rest[1 : 1 + end_q])
		if inc_rel == "" do continue

		cand := ""
		if p1, jerr := filepath.join({src_dir, inc_rel}, context.temp_allocator); jerr == nil {
			if c1, cerr := filepath.clean(p1, context.temp_allocator); cerr == nil && os.exists(c1) {
				cand = c1
			}
		}
		if cand == "" {
			if p2, jerr2 := filepath.join({shader_root, inc_rel}, context.temp_allocator); jerr2 == nil {
				if c2, cerr2 := filepath.clean(p2, context.temp_allocator); cerr2 == nil && os.exists(c2) {
					cand = c2
				}
			}
		}
		if cand == "" {
			if p3, jerr3 := filepath.join({shader_root, "mat_lib", inc_rel}, context.temp_allocator); jerr3 == nil {
				if c3, cerr3 := filepath.clean(p3, context.temp_allocator); cerr3 == nil && os.exists(c3) {
					cand = c3
				}
			}
		}
		if cand == "" && adb_lib != "" {
			if p4, jerr4 := filepath.join({adb_lib, inc_rel}, context.temp_allocator); jerr4 == nil {
				if c4, cerr4 := filepath.clean(p4, context.temp_allocator); cerr4 == nil && os.exists(c4) {
					cand = c4
				}
			}
		}
		if cand == "" {
			if p5, jerr5 := filepath.join({"assets/shaders/lib", inc_rel}, context.temp_allocator); jerr5 == nil {
				if c5, cerr5 := filepath.clean(p5, context.temp_allocator); cerr5 == nil && os.exists(c5) {
					cand = c5
				}
			}
		}
		if cand == "" do continue
		ck := _glsl_norm_key(cand, context.temp_allocator)
		if ck in seen^ do continue
		seen^[ck] = true
		append(out, cand)
		_collect_glsl_includes(cand, out, seen, depth + 1)
	}
}

@(private = "file")
_run_import :: proc(source_path: string, artifact_path: string, settings: any) -> bool {
	ext := filepath.ext(source_path)
	name := importer_for_extension(ext)
	if desc, ok := _importers[name]; ok && desc.run != nil {
		// Hand over the typed instance only when it IS the desc's type (a
		// stale meta importer string can disagree with the extension).
		ptr := settings.id == desc.settings_tid ? settings.data : nil
		return desc.run(source_path, artifact_path, ptr)
	}
	return false
}
