package motion

import "base:runtime"
import "core:encoding/uuid"
import "core:sync"
import "haati:engine"

@(private = "file") _clip_cache_mu: sync.RW_Mutex
@(private = "file") _clip_cache: map[engine.Asset_GUID]^Motion_Clip
@(private = "file") _clip_failed: map[engine.Asset_GUID]bool

@(private = "file")
_motion_clip_evict_hook :: proc(keep: map[engine.Asset_GUID]bool) {
	_ = motion_clip_cache_evict_unused(keep)
}

@(init)
_clip_cache_register_hooks :: proc "contextless" () {
	context = runtime.default_context()
	engine.scene_register_asset_evict_hook(_motion_clip_evict_hook)
}

_clip_cache_ensure_init :: proc() {
	if _clip_cache == nil {
		_clip_cache = make(map[engine.Asset_GUID]^Motion_Clip, 32, runtime.default_allocator())
	}
	if _clip_failed == nil {
		_clip_failed = make(map[engine.Asset_GUID]bool, 16, runtime.default_allocator())
	}
}

// Evicts cached Motion_Clips not referenced in `keep` during scene transitions.
motion_clip_cache_evict_unused :: proc(keep: map[engine.Asset_GUID]bool) -> int {
	sync.rw_mutex_lock(&_clip_cache_mu)
	defer sync.rw_mutex_unlock(&_clip_cache_mu)
	if len(_clip_cache) == 0 do return 0
	alloc := runtime.default_allocator()
	to_evict := make([dynamic]engine.Asset_GUID, 0, 16, context.temp_allocator)
	for guid in _clip_cache {
		if !(guid in keep) {
			append(&to_evict, guid)
		}
	}
	for guid in to_evict {
		if old, ok := _clip_cache[guid]; ok {
			if old != nil {
				motion_clip_destroy(old)
				free(old, alloc)
			}
			delete_key(&_clip_cache, guid)
		}
	}
	return len(to_evict)
}

@(phase={key=engine.Phase.Shutdown, order=20})
motion_clip_cache_clear :: proc() {
	sync.rw_mutex_lock(&_clip_cache_mu)
	defer sync.rw_mutex_unlock(&_clip_cache_mu)
	if _clip_cache == nil do return
	alloc := runtime.default_allocator()
	for _, clip_ptr in _clip_cache {
		if clip_ptr != nil {
			motion_clip_destroy(clip_ptr)
			free(clip_ptr, alloc)
		}
	}
	delete(_clip_cache)
	_clip_cache = nil
	if _clip_failed != nil {
		delete(_clip_failed)
		_clip_failed = nil
	}
}

// Registers or replaces an in-memory HTMOT001 clip blob under `guid` (used for
// procedurally inverted Control Rig Sequences and tests).
motion_clip_register_memory :: proc(guid: engine.Asset_GUID, raw_htmot: []u8) -> (^Motion_Clip, bool) {
	if engine.asset_guid_is_empty(guid) || len(raw_htmot) == 0 do return nil, false
	alloc := runtime.default_allocator()
	decoded, ok := motion_clip_decode(raw_htmot, alloc)
	if !ok do return nil, false

	ptr := new(Motion_Clip, alloc)
	ptr^ = decoded

	replaced := false
	{
		sync.rw_mutex_lock(&_clip_cache_mu)
		defer sync.rw_mutex_unlock(&_clip_cache_mu)
		_clip_cache_ensure_init()
		delete_key(&_clip_failed, guid)
		if old, existed := _clip_cache[guid]; existed && old != nil {
			motion_clip_destroy(old)
			free(old, alloc)
			replaced = true
		}
		_clip_cache[guid] = ptr
	}
	if replaced {
		_mp_invalidate_reimported_guid(guid)
	}
	return ptr, true
}

// Removes `guid` and any embedded model sub-clips owned by `guid` on reimport.
motion_clip_reimported :: proc(guid: engine.Asset_GUID) {
	if engine.asset_guid_is_empty(guid) do return
	sync.rw_mutex_lock(&_clip_cache_mu)
	defer sync.rw_mutex_unlock(&_clip_cache_mu)
	if _clip_cache == nil do return

	alloc := runtime.default_allocator()
	to_remove := make([dynamic]engine.Asset_GUID, context.temp_allocator)
	for k in _clip_cache {
		if k == guid {
			append(&to_remove, k)
			continue
		}
		if sub, is_sub := engine.asset_db_get_sub(k); is_sub && sub.owner == guid {
			append(&to_remove, k)
		}
	}
	for k in to_remove {
		if old, ok := _clip_cache[k]; ok {
			if old != nil {
				motion_clip_destroy(old)
				free(old, alloc)
			}
			delete_key(&_clip_cache, k)
		}
	}
	if _clip_failed != nil {
		delete_key(&_clip_failed, guid)
		failed_subs := make([dynamic]engine.Asset_GUID, context.temp_allocator)
		for fk in _clip_failed {
			if sub, is_sub := engine.asset_db_get_sub(fk); is_sub && sub.owner == guid {
				append(&failed_subs, fk)
			}
		}
		for fk in failed_subs do delete_key(&_clip_failed, fk)
	}
	_mp_invalidate_reimported_guid(guid)
}

@(private = "file")
_resolve_clip_artifact_path :: proc(guid: engine.Asset_GUID) -> (path: string, ok: bool) {
	if sub, is_sub := engine.asset_db_get_sub(guid); is_sub {
		whole, wok := engine.asset_pipeline_artifact_path(sub.owner)
		if !wok {
			src, src_ok := engine.asset_db_get_path(uuid.Identifier(sub.owner))
			if !src_ok do return "", false
			_ = engine.asset_pipeline_request_import(src, force = false)
			whole, wok = engine.asset_pipeline_artifact_path(sub.owner)
			if !wok do return "", false
		}
		idx, iok := engine.mesh_clip_index(sub.owner, sub.id)
		if !iok do return "", false
		return engine.mesh_clip_artifact_path(whole, int(idx), context.temp_allocator), true
	}

	art_path, pok := engine.asset_pipeline_artifact_path(guid)
	if !pok {
		if src, src_ok := engine.asset_db_get_path(uuid.Identifier(guid)); src_ok {
			_ = engine.asset_pipeline_request_import(src, force = false)
			art_path, pok = engine.asset_pipeline_artifact_path(guid)
			if !pok {
				return src, true
			}
		}
	}
	return art_path, pok
}

// Loads a Motion_Clip by Asset_GUID (standalone `.motion` or embedded glTF model sub-clip).
// Safe to call concurrently after cache warmup; missing artifacts import cleanly in editor mode.
motion_clip_load :: proc(guid: engine.Asset_GUID) -> (^Motion_Clip, bool) {
	if engine.asset_guid_is_empty(guid) do return nil, false

	sync.rw_mutex_shared_lock(&_clip_cache_mu)
	if _clip_cache != nil {
		if cached, ok := _clip_cache[guid]; ok && cached != nil {
			sync.rw_mutex_shared_unlock(&_clip_cache_mu)
			return cached, true
		}
	}
	if _clip_failed != nil && _clip_failed[guid] {
		sync.rw_mutex_shared_unlock(&_clip_cache_mu)
		return nil, false
	}
	sync.rw_mutex_shared_unlock(&_clip_cache_mu)

	path, path_ok := _resolve_clip_artifact_path(guid)
	if !path_ok || path == "" {
		sync.rw_mutex_lock(&_clip_cache_mu)
		_clip_cache_ensure_init()
		_clip_failed[guid] = true
		sync.rw_mutex_unlock(&_clip_cache_mu)
		return nil, false
	}

	raw, read_err := engine.vfs_read_entire_file(path, context.temp_allocator)
	if read_err != nil || len(raw) == 0 {
		sync.rw_mutex_lock(&_clip_cache_mu)
		_clip_cache_ensure_init()
		_clip_failed[guid] = true
		sync.rw_mutex_unlock(&_clip_cache_mu)
		return nil, false
	}

	alloc := runtime.default_allocator()
	decoded, dec_ok := motion_clip_decode(raw, alloc)
	if !dec_ok {
		sync.rw_mutex_lock(&_clip_cache_mu)
		_clip_cache_ensure_init()
		_clip_failed[guid] = true
		sync.rw_mutex_unlock(&_clip_cache_mu)
		return nil, false
	}

	ptr := new(Motion_Clip, alloc)
	ptr^ = decoded

	sync.rw_mutex_lock(&_clip_cache_mu)
	defer sync.rw_mutex_unlock(&_clip_cache_mu)
	_clip_cache_ensure_init()
	if existing, already := _clip_cache[guid]; already && existing != nil {
		motion_clip_destroy(ptr)
		free(ptr, alloc)
		return existing, true
	}
	_clip_cache[guid] = ptr
	return ptr, true
}
