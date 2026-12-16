package asset_pipeline

// The AssetDB's scan/refresh machinery — editor-side, like the import
// drivers: a game binary runs the catalog pipeline only (app.odin boots from
// library/catalog.json or an export) and never scans assets/ or mints metas.
// Storage and lookups (guid<->path maps, root-info index, meta primitives)
// stay in the engine; this file is the driver that fills them from the tree.

import "base:runtime"
import "core:encoding/uuid"
import "core:os"
import "core:path/filepath"
import "core:path/slashpath"
import "core:slice"
import "core:strings"
import "haati:engine"
import "haati:engine/catalog"
import "haati:engine/log"

@(private = "file")
_refresh_fence: engine.Job_Fence
@(private = "file")
_reimport_fence: engine.Job_Fence
@(private = "file")
_refresh_active: bool
@(private = "file")
_async_walk: ^_Async_Walk

@(private = "file")
_Async_Import_Job :: struct {
	paths: []string,
}

@(private = "file")
_async_import_worker :: proc(data: rawptr) {
	job := cast(^_Async_Import_Job)data
	if job == nil do return
	def_alloc := runtime.default_allocator()
	defer {
		for p in job.paths do delete(p, def_alloc)
		delete(job.paths, def_alloc)
		free(job, def_alloc)
	}
	prev_a := context.allocator
	context.allocator = def_alloc
	defer context.allocator = prev_a
	for p in job.paths {
		_ = _import_asset(p, force = false, on_worker = true)
		free_all(context.temp_allocator)
	}
	engine._artifact_index_save()
}

_Walk_Bucket :: struct {
	root_dir: string,
	files:    map[string]engine.Asset_File_Stamp,
	metas:    [dynamic]string,
}

_Async_Walk :: struct {
	buckets:   []_Walk_Bucket,
	files:     map[string]engine.Asset_File_Stamp,
	metas:     [dynamic]string,
	root_path: string,
}

@(private = "file")
_free_bucket :: proc(b: ^_Walk_Bucket) {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	for k, _ in b.files do delete(k)
	delete(b.files)
	for m in b.metas do delete(m)
	delete(b.metas)
	if b.root_dir != "" do delete(b.root_dir)
}

@(private = "file")
_free_async_walk :: proc(w: ^_Async_Walk) {
	if w == nil do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	for &b in w.buckets {
		_free_bucket(&b)
	}
	delete(w.buckets)
	for k, _ in w.files do delete(k)
	delete(w.files)
	for m in w.metas do delete(m)
	delete(w.metas)
	delete(w.root_path)
}

@(private = "file")
_is_top_scene_or_level_root :: proc(root_dir: string) -> bool {
	trimmed := strings.trim_right(root_dir, "/\\")
	base := slashpath.base(trimmed)
	if idx := strings.last_index_byte(base, '\\'); idx >= 0 {
		base = base[idx + 1:]
	}
	return strings.equal_fold(base, "scenes") || strings.equal_fold(base, "levels")
}

@(private = "file")
_is_scene_tree_asset :: proc(name: string) -> bool {
	lo := strings.to_lower(name, context.temp_allocator)
	if lo == "" || strings.has_prefix(lo, ".") || strings.has_suffix(lo, ".meta") do return false
	for bad in ([?]string{
		".odin", ".bodin", ".c", ".h", ".cpp", ".hpp",
		".md", ".bat", ".sh", ".ps1", ".cmd",
		".exe", ".dll", ".pdb", ".lib", ".a", ".tmp", ".bak", ".lock",
	}) {
		if strings.has_suffix(lo, bad) do return false
	}
	return true
}

@(private = "file")
_walk_dir_into_bucket :: proc(dir_path: string, b: ^_Walk_Bucket) {
	handle, err := os.open(dir_path)
	if err != nil do return
	defer os.close(handle)

	entries, read_err := os.read_dir(handle, -1, context.allocator)
	if read_err != nil do return
	defer os.file_info_slice_delete(entries, context.allocator)

	scene_tree := _is_top_scene_or_level_root(b.root_dir)
	metas_by_name := make(map[string]os.File_Info, context.allocator)
	defer {
		when ODIN_OS == .Windows {
			for k in metas_by_name do delete(k)
		}
		delete(metas_by_name)
	}
	for entry in entries {
		if strings.has_suffix(strings.to_lower(entry.name, context.temp_allocator), ".meta") {
			when ODIN_OS == .Windows {
				k := strings.to_lower(entry.name, context.allocator)
				if prev_k, exists := metas_by_name[k]; exists {
					_ = prev_k
					delete(k)
				} else {
					metas_by_name[k] = entry
				}
			} else {
				metas_by_name[entry.name] = entry
			}
		}
	}
	for entry in entries {
		if strings.has_prefix(entry.name, ".") do continue
		full_path := slashpath.join({dir_path, entry.name}, context.allocator)
		if entry.type == .Directory {
			if scene_tree {
				_walk_dir_into_bucket(full_path, b)
				delete(full_path)
			} else {
				b.files[full_path] = {}
				_walk_dir_into_bucket(full_path, b)
			}
		} else if strings.has_suffix(strings.to_lower(entry.name, context.temp_allocator), ".meta") {
			if scene_tree && !_is_scene_tree_asset(entry.name[:len(entry.name) - 5]) {
				delete(full_path)
				continue
			}
			append(&b.metas, full_path)
		} else {
			if scene_tree && !_is_scene_tree_asset(entry.name) {
				delete(full_path)
				continue
			}
			stamp := engine.Asset_File_Stamp{mtime = entry.modification_time, size = entry.size}
			when ODIN_OS == .Windows {
				raw_meta_key := strings.concatenate({entry.name, ".meta"}, context.allocator)
				meta_key := strings.to_lower(raw_meta_key, context.allocator)
				delete(raw_meta_key)
			} else {
				meta_key := strings.concatenate({entry.name, ".meta"}, context.allocator)
			}
			if m, has := metas_by_name[meta_key]; has {
				stamp.meta_mtime, stamp.meta_size = m.modification_time, m.size
			}
			delete(meta_key)
			b.files[full_path] = stamp
		}
	}
}

@(private = "file")
_async_bucket_worker_proc :: proc(data: rawptr) {
	context.allocator = runtime.default_allocator()
	b := cast(^_Walk_Bucket)data
	if b == nil || b.root_dir == "" do return
	_walk_dir_into_bucket(b.root_dir, b)
}

// Asynchronously refreshes the asset database across all CPU cores on `.Background`.
// Used both on warm editor boot and when the window regains focus.
asset_db_refresh_async :: proc() {
	if engine.asset_db.pipeline == .Catalog do return
	if _refresh_active do return // already running

	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	pkg_roots := engine.asset_db_package_roots()
	n_roots := 1 + len(pkg_roots)

	w := new(_Async_Walk, runtime.default_allocator())
	w.files = make(map[string]engine.Asset_File_Stamp, runtime.default_allocator())
	w.metas = make([dynamic]string, runtime.default_allocator())
	w.root_path = strings.clone(engine.asset_db.root_path, runtime.default_allocator())
	w.buckets = make([]_Walk_Bucket, n_roots, runtime.default_allocator())

	w.buckets[0] = _Walk_Bucket{
		root_dir = strings.clone(w.root_path, runtime.default_allocator()),
		files    = make(map[string]engine.Asset_File_Stamp, runtime.default_allocator()),
		metas    = make([dynamic]string, runtime.default_allocator()),
	}
	for root, idx in pkg_roots {
		w.buckets[idx + 1] = _Walk_Bucket{
			root_dir = strings.clone(root.assets_path, runtime.default_allocator()),
			files    = make(map[string]engine.Asset_File_Stamp, runtime.default_allocator()),
			metas    = make([dynamic]string, runtime.default_allocator()),
		}
	}

	_async_walk = w
	_refresh_active = true
	for i in 0 ..< len(w.buckets) {
		engine.job_dispatch(_async_bucket_worker_proc, &w.buckets[i], &_refresh_fence, lane = .Background)
	}
}

@(private = "file")
_merge_walk_buckets :: proc(buckets: []_Walk_Bucket, out_files: ^map[string]engine.Asset_File_Stamp, out_metas: ^[dynamic]string, map_alloc := context.allocator) {
	for &b in buckets {
		for k, v in b.files {
			if prev, exists := out_files[k]; exists {
				_ = prev
				continue
			}
			out_files[strings.clone(k, map_alloc)] = v
		}
		for m in b.metas {
			append(out_metas, strings.clone(m, map_alloc))
		}
	}
}

// Polled once per frame on the main thread. When all parallel walk jobs finish,
// diffs the file tree in-memory and applies changes incrementally.
asset_db_refresh_tick :: proc() -> bool {
	reimported := _drain_pending_reimport_commits()
	if !_refresh_active do return reimported
	if !engine.job_fence_is_done(&_refresh_fence) do return reimported

	engine.job_wait(&_refresh_fence, assist_bg = true)
	_refresh_active = false

	any_changes := reimported
	if _async_walk != nil {
		_merge_walk_buckets(_async_walk.buckets, &_async_walk.files, &_async_walk.metas, runtime.default_allocator())
		if _apply_walk_diff(_async_walk.files, _async_walk.metas[:], async_shaders = true) {
			any_changes = true
		}
		_free_async_walk(_async_walk)
		free(_async_walk, runtime.default_allocator())
		_async_walk = nil
	}
	return any_changes
}

asset_db_refresh_shutdown :: proc() {
	if _refresh_active {
		engine.job_wait(&_refresh_fence, assist_bg = true)
		_refresh_active = false
	}
	engine.job_wait(&_reimport_fence, assist_bg = true)
	_clear_pending_reimport_commits()
	if _async_walk != nil {
		_free_async_walk(_async_walk)
		free(_async_walk, runtime.default_allocator())
		_async_walk = nil
	}
}

@(private = "file")
_Sync_Walk_Ctx :: struct {
	buckets: []_Walk_Bucket,
}

@(private = "file")
_sync_walk_worker :: proc(start_idx, end_idx: int, user_data: rawptr) {
	ctx := (^_Sync_Walk_Ctx)(user_data)
	context.allocator = runtime.default_allocator()
	for i in start_idx ..< end_idx {
		_walk_dir_into_bucket(ctx.buckets[i].root_dir, &ctx.buckets[i])
	}
}

// Incremental refresh (Unity model): walks `assets/` + all package roots in parallel across
// all CPU cores, diffs against file_state, and processes only the deltas.
asset_db_refresh :: proc() {
	if engine.asset_db.pipeline == .Catalog do return
	if _refresh_active {
		engine.job_wait(&_refresh_fence, assist_bg = true)
		_ = asset_db_refresh_tick()
	}
	engine.job_wait(&_reimport_fence, assist_bg = true)
	_ = _drain_pending_reimport_commits()

	pkg_roots := engine.asset_db_package_roots()
	n_roots := 1 + len(pkg_roots)

	def_alloc := runtime.default_allocator()
	buckets := make([]_Walk_Bucket, n_roots, def_alloc)
	defer {
		for &b in buckets do _free_bucket(&b)
		delete(buckets, def_alloc)
	}
	buckets[0] = _Walk_Bucket{
		root_dir = strings.clone(engine.asset_db.root_path, def_alloc),
		files    = make(map[string]engine.Asset_File_Stamp, def_alloc),
		metas    = make([dynamic]string, def_alloc),
	}
	for root, idx in pkg_roots {
		buckets[idx + 1] = _Walk_Bucket{
			root_dir = strings.clone(root.assets_path, def_alloc),
			files    = make(map[string]engine.Asset_File_Stamp, def_alloc),
			metas    = make([dynamic]string, def_alloc),
		}
	}

	sync_ctx := _Sync_Walk_Ctx{buckets = buckets}
	engine.job_parallel_for(len(buckets), 1, _sync_walk_worker, &sync_ctx, lane = .Background)

	files := make(map[string]engine.Asset_File_Stamp, context.temp_allocator)
	metas := make([dynamic]string, context.temp_allocator)
	_merge_walk_buckets(buckets, &files, &metas, context.temp_allocator)

	_apply_walk_diff(files, metas[:])
}

// O(1) single-file registration: mints `.meta` if absent and updates `asset_db` + `file_state`
// immediately without crawling the full disk tree on the UI thread.
asset_db_register_file :: proc(path: string) -> (engine.Asset_GUID, bool) {
	if len(path) == 0 || !os.exists(path) do return {}, false
	norm := engine.asset_db_normalize_key(path, context.temp_allocator)
	if len(norm) == 0 do return {}, false
	_ = _ensure_meta(norm)
	if info, err := os.stat(norm, context.temp_allocator); err == nil {
		stamp := _with_meta_stamp(norm, engine.Asset_File_Stamp{mtime = info.modification_time, size = info.size})
		if _, exists := engine.asset_db.file_state[norm]; exists {
			engine.asset_db.file_state[norm] = stamp
		} else {
			engine.asset_db.file_state[strings.clone(norm, runtime.default_allocator())] = stamp
		}
	}
	if g, ok := engine.asset_db_get_guid(norm); ok {
		return engine.Asset_GUID(g), true
	}
	return {}, false
}

@(private = "file")
_apply_walk_diff :: proc(files: map[string]engine.Asset_File_Stamp, metas: []string, async_shaders := false) -> bool {
	created, modified, deleted: int
	before := make(map[string]engine.Asset_File_Stamp, len(engine.asset_db.file_state), context.temp_allocator)
	for path, stamp in engine.asset_db.file_state do before[path] = stamp

	// Deletions. Collect first — removing while iterating is unsafe.
	removed := make([dynamic]string, context.temp_allocator)
	for path in engine.asset_db.file_state {
		if path not_in files {
			append(&removed, path)
		}
	}
	// A rename arrives as a removal plus a creation under the same guid, so
	// whether an asset is really gone is only known after the creations below.
	Removed :: struct {
		guid: engine.Asset_GUID,
		path: string,
	}
	gone := make([dynamic]Removed, context.temp_allocator)
	for path in removed {
		if guid, ok := engine.asset_db.path_to_guid[path]; ok {
			append(&gone, Removed{engine.Asset_GUID(guid), strings.clone(path, context.temp_allocator)})
		}
		engine._asset_removed(path)
		old_key, _ := delete_key(&engine.asset_db.file_state, path)
		delete(old_key, runtime.default_allocator())
		deleted += 1
	}

	// Parallel `.meta` I/O + GUID pre-parse across all CPU cores before main-thread registration.
	_Meta_Prefetch :: struct {
		path:         string,
		meta_path:    string,
		guid_ok:      bool,
		guid:         uuid.Identifier,
		has_importer: bool,
	}
	delta_paths := make([dynamic]string, 0, len(files), context.temp_allocator)
	for path, stamp in files {
		old, existed := engine.asset_db.file_state[path]
		if !existed || old != stamp {
			append(&delta_paths, path)
		}
	}
	prefetched := make(map[string]_Meta_Prefetch, len(delta_paths), context.temp_allocator)
	if len(delta_paths) >= 16 {
		_Prefetch_Ctx :: struct {
			items: []_Meta_Prefetch,
		}
		items := make([]_Meta_Prefetch, len(delta_paths), context.temp_allocator)
		for dp, idx in delta_paths {
			items[idx].path = dp
			items[idx].meta_path = strings.concatenate({dp, ".meta"}, context.temp_allocator)
		}
		pctx := _Prefetch_Ctx{items = items}
		engine.job_parallel_for(len(items), 8, proc(start_idx, end_idx: int, ud: rawptr) {
			c := (^_Prefetch_Ctx)(ud)
			def_alloc := runtime.default_allocator()
			defer free_all(context.temp_allocator)
			for i in start_idx ..< end_idx {
				it := &c.items[i]
				data, err := os.read_entire_file(it.meta_path, def_alloc)
				if err != nil do continue
				guid_s, _, has_imp, hdr_ok := catalog.kv_scan_meta_header(data)
				it.has_importer = has_imp
				if hdr_ok && guid_s != "" {
					if g, perr := uuid.read(guid_s); perr == nil {
						it.guid = g
						it.guid_ok = true
					}
				}
				delete(data, def_alloc)
			}
		}, &pctx, lane = .Background)
		for it in items {
			prefetched[it.path] = it
		}
	}

	// Creations and modifications: REGISTER first, INDEX second. Indexing a
	// variant flattens it, which resolves its BASE by guid->path — if the base
	// hasn't been registered yet (map iteration order is random), the flatten
	// fails and the variant silently drops from the index for that run.
	changed := make([dynamic]string, context.temp_allocator)
	for path, stamp in files {
		old, existed := engine.asset_db.file_state[path]
		if !existed {
			pf, has_pf := prefetched[path]
			wrote_meta := false
			if has_pf && pf.guid_ok {
				ext := strings.to_lower(filepath.ext(path), context.temp_allocator)
				is_mesh := ext == ".glb" || ext == ".gltf"
				if is_mesh || (is_importable_extension(ext) && !pf.has_importer) {
					wrote_meta = _ensure_meta(path)
				} else {
					engine._register_asset(path, pf.guid)
				}
			} else {
				wrote_meta = _ensure_meta(path)
			}
			final_stamp := (wrote_meta || (stamp.meta_mtime == {} && stamp.meta_size == 0)) ? _with_meta_stamp(path, stamp) : stamp
			engine.asset_db.file_state[strings.clone(path, runtime.default_allocator())] = final_stamp
			append(&changed, path)
			created += 1
		} else if old != stamp {
			wrote_meta := _ensure_meta(path) // re-reads the meta; guid stays stable
			final_stamp := (wrote_meta || (stamp.meta_mtime == {} && stamp.meta_size == 0)) ? _with_meta_stamp(path, stamp) : stamp
			engine.asset_db.file_state[path] = final_stamp // key exists; stored key is reused
			append(&changed, path)
			modified += 1
		}
	}
	// Expand changed `.glsl` headers/includes to all AssetDB `.glsl` shaders that `#include` them
	// so editing shared library headers hot-reloads dependent shaders live without restarting the editor.
	changed_glsl_set := make(map[string]bool, 8, context.temp_allocator)
	for path in changed {
		if strings.has_suffix(strings.to_lower(path, context.temp_allocator), ".glsl") {
			changed_glsl_set[_glsl_norm_key(path, context.temp_allocator)] = true
		}
	}
	if len(changed_glsl_set) > 0 && len(before) > 0 {
		dep_shaders := make([dynamic]string, 0, 8, context.temp_allocator)
		for cand in engine.asset_db.file_state {
			low_c := strings.to_lower(cand, context.temp_allocator)
			if !strings.has_suffix(low_c, ".glsl") do continue
			nc := _glsl_norm_key(cand, context.temp_allocator)
			if nc in changed_glsl_set do continue
			incs := make([dynamic]string, 0, 8, context.temp_allocator)
			inc_seen := make(map[string]bool, 8, context.temp_allocator)
			_collect_glsl_includes(cand, &incs, &inc_seen)
			depends := false
			for ip in incs {
				if _glsl_norm_key(ip, context.temp_allocator) in changed_glsl_set {
					depends = true
					break
				}
			}
			if depends {
				append(&dep_shaders, cand)
				changed_glsl_set[nc] = true
			}
		}
		for dp in dep_shaders {
			append(&changed, dp)
			modified += 1
		}
	}
	slice.sort(changed[:])
	for path in changed {
		engine._reindex_if_scene(path)
		engine.material_path_changed(path) // externally edited .mat: drop the cache entry
		engine.shader_path_changed(path)   // edited .glsl: evict (the hook below reimports)
		for hook in engine._path_changed_hooks do hook(path)
	}
	if len(changed) > 0 {
		engine.asset_db_clear_missing_cache()
	}
	async_shader_paths := make([dynamic]string, 0, 4, context.temp_allocator)
	if modified > 0 || created > 0 {
		engine._artifact_index_batch_set(true)
		for path in changed {
			ext := filepath.ext(path)
			low_p := strings.to_lower(path, context.temp_allocator)
			is_glsl := strings.has_suffix(low_p, ".glsl")
			if is_glsl {
				if engine.has_active_project() && is_engine_package_asset_path(path) && !catalog.is_implicit_runtime_asset(path) do continue
				// Skip standalone fragment compilation for include-only shader library headers.
				if _is_shader_include_lib_path(path) {
					continue
				}
				if async_shaders {
					append(&async_shader_paths, path)
				} else {
					_ = asset_pipeline_import_asset(path)
				}
				continue
			}
			// Initial `asset_db_init` scan (`len(before) == 0`) leaves bulk import to
			// `asset_pipeline_import_all()` (or explicit caller import); live refreshes
			// (`len(before) > 0`) import both newly added and modified assets immediately.
			if len(before) == 0 do continue
			if old, existed := before[path]; existed && old == engine.asset_db.file_state[path] do continue
			if engine.has_active_project() && is_engine_package_asset_path(path) && !catalog.is_implicit_runtime_asset(path) do continue
			if is_importable_extension(ext) do _ = asset_pipeline_import_asset(path)
		}
		engine._artifact_index_batch_set(false)
		engine._artifact_index_save()
	}
	if len(async_shader_paths) > 0 {
		def_alloc := runtime.default_allocator()
		job := new(_Async_Import_Job, def_alloc)
		job.paths = make([]string, len(async_shader_paths), def_alloc)
		for p, i in async_shader_paths {
			job.paths[i] = strings.clone(p, def_alloc)
		}
		engine.job_dispatch(_async_import_worker, job, &_reimport_fence, .Background)
	}
	for r in gone {
		if uuid.Identifier(r.guid) in engine.asset_db.guid_to_path do continue // renamed or moved
		for hook in engine._asset_gone_hooks do hook(r.guid, r.path)
	}

	// Orphaned metas: a .meta whose asset (file or folder) is gone.
	// On Windows, match case-insensitively so case-only renames or `.META` files are never destroyed.
	when ODIN_OS == .Windows {
		files_lower := make(map[string]bool, len(files), context.temp_allocator)
		for fpath in files {
			files_lower[strings.to_lower(fpath, context.temp_allocator)] = true
		}
	}
	for meta in metas {
		if !engine.path_is_writable_in_active_project(meta) do continue
		if len(meta) < 5 || !strings.equal_fold(meta[len(meta) - 5:], ".meta") do continue
		asset_path := meta[:len(meta) - 5]
		when ODIN_OS == .Windows {
			has_asset := strings.to_lower(asset_path, context.temp_allocator) in files_lower
		} else {
			has_asset := asset_path in files
		}
		if !has_asset {
			os.remove(meta)
			log.infof("[AssetDB] Removed orphaned meta: %s", meta)
		}
	}

	if created + modified + deleted > 0 {
		// Through the log package: visible in the editor console/status bar,
		// not just the terminal.
		log.infof("[AssetDB] Refreshed: +%d ~%d -%d (%d assets)", created, modified, deleted, len(engine.asset_db.path_to_guid))
		// Keep the in-place catalog current (asset_catalog_auto): every app
		// run and every run config stages from it.
		engine._asset_catalog_auto_write()
		if engine.asset_db.root_path == "assets" {
			_ = engine.asset_db_save_binary_cache()
		}
		return true
	}
	return false
}

@(private = "file")
_with_meta_stamp :: proc(path: string, stamp: engine.Asset_File_Stamp) -> engine.Asset_File_Stamp {
	out := stamp
	if info, err := os.stat(strings.concatenate({path, ".meta"}, context.temp_allocator), context.temp_allocator); err == nil {
		out.meta_mtime, out.meta_size = info.modification_time, info.size
	}
	return out
}

@(private = "file")
_ensure_meta :: proc(asset_path: string) -> (wrote_meta: bool) {
	ext := strings.to_lower(filepath.ext(asset_path), context.temp_allocator)
	meta_path := strings.concatenate({asset_path, ".meta"}, context.temp_allocator)
	is_mesh_ext := (ext == ".glb" || ext == ".gltf")
	is_ro_engine := !engine.path_is_writable_in_active_project(meta_path)

	if is_importable_extension(ext) || is_mesh_ext {
		existing := engine._read_import_meta(meta_path, context.temp_allocator)
		if existing.guid != "" {
			guid, perr := uuid.read(existing.guid)
			if perr == nil {
				engine._register_asset(asset_path, guid)
				if existing.importer == "" && is_importable_extension(ext) && !is_ro_engine {
					asset_pipeline_ensure_import_meta(asset_path)
					wrote_meta = true
				} else if ms, is_mesh := existing.settings.(engine.MeshSettings); is_mesh {
					// Register model clip guids straight from the already-parsed meta
					// without opening/parsing the .meta file a second time.
					engine._register_model_subs_from_mesh_settings(asset_path, engine.Asset_GUID(guid), ms)
				}
				return wrote_meta
			}
		}

		if os.exists(meta_path) {
			log.errorf("[AssetDB] Refusing to overwrite unparseable meta %s — fix syntax or run `haati migrate-meta`", meta_path)
			return false
		}
		if is_ro_engine do return false
		guid := engine._generate_guid()
		engine._write_meta(meta_path, guid)
		engine._register_asset(asset_path, guid)
		asset_pipeline_ensure_import_meta(asset_path)
		return true
	}

	if guid, ok := engine._read_meta(meta_path); ok {
		engine._register_asset(asset_path, guid)
	} else if os.exists(meta_path) {
		log.errorf("[AssetDB] Refusing to overwrite unparseable meta %s — fix syntax or run `haati migrate-meta`", meta_path)
		return false
	} else if !is_ro_engine {
		guid := engine._generate_guid()
		engine._write_meta(meta_path, guid)
		engine._register_asset(asset_path, guid)
		wrote_meta = true
	}
	return wrote_meta
}
