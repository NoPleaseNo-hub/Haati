package engine

// GUID-keyed user-shader cache (docs/Materials.md): artifact blobs →
// gfx.shader_register_fragment, keyed in gfx by the guid string, plus the
// reflected material property layout (name → UBO offset). Materials
// reference a shader asset via Material.custom_shader; resolution happens in
// _resolve_material, which packs Material.properties into the shader's UBO
// layout per draw. Editing the .glsl hot-reloads: the AssetDB refresh
// reimports the changed source and drops the cache entry + gfx pipelines,
// so the next draw re-registers from the fresh artifact.

import gfx "gfx"
import "base:runtime"
import "core:encoding/uuid"
import "core:strings"

Shader_Runtime :: struct {
	name:          string, // registered gfx shader-set name (owned guid string)
	block_size:    u32,    // material UBO byte size; 0 = no property block
	num_samplers:  u32,    // fragment sampler slots (max binding + 1)
	writes_albedo: bool,   // true when fragment shader outputs MRT `location = 1` (`out_albedo`)
	properties:    []Shader_Property, // owned (names too)
	textures:      []Shader_Texture,  // owned (names too); bindings 1+ are material rows
}

shader_cache: map[Asset_GUID]Shader_Runtime
_shader_cache_ready: bool

// Guids whose last load attempt failed (compile error, missing toolchain,
// bad artifact). A failed load is NOT retried per call — the retry runs the
// shader toolchain as subprocesses, and shader_load is called per draw, so
// retrying would spawn glslc every frame. The memo clears when the source
// changes (shader_path_changed), giving one retry per edit.
@(private = "file") _shader_failed: map[Asset_GUID]bool

shader_cache_init :: proc() {
	alloc := runtime.default_allocator()
	shader_cache = make(map[Asset_GUID]Shader_Runtime, alloc)
	_shader_failed = make(map[Asset_GUID]bool, alloc)
	_shader_cache_ready = true
	@(static) hooked := false
	if !hooked {
		hooked = true
		asset_pipeline_add_reimport_hook(shader_unload)
	}
}

shader_cache_shutdown :: proc() {
	has_dev := gfx.device() != nil
	for _, &sr in shader_cache {
		if has_dev && sr.name != "" {
			gfx.shader_unregister(sr.name)
		}
		_shader_runtime_destroy(&sr)
	}
	delete(shader_cache)
	shader_cache = nil
	delete(_shader_failed)
	_shader_failed = nil
	_shader_cache_ready = false
}

_shader_runtime_destroy :: proc(sr: ^Shader_Runtime) {
	alloc := runtime.default_allocator()
	delete(sr.name, alloc)
	for prop in sr.properties {
		delete(prop.name, alloc)
	}
	delete(sr.properties, alloc)
	for tex in sr.textures {
		delete(tex.name, alloc)
	}
	delete(sr.textures, alloc)
	sr^ = {}
}

shader_load :: proc(guid: Asset_GUID) -> (^Shader_Runtime, bool) {
	if cached, hit := &shader_cache[guid]; hit {
		return cached, true
	}
	if !_shader_cache_ready do return nil, false
	if guid in _shader_failed do return nil, false
	// Headless contexts (tests, scene tooling) have no GPU device.
	if gfx.device() == nil do return nil, false

	artifact := _artifact_path(uuid.Identifier(guid))
	defer delete(artifact)

	alloc := runtime.default_allocator()
	header: Shader_Artifact_Header
	spv, msl: []u8
	properties: []Shader_Property
	textures: []Shader_Texture
	parse_ok := false
	blob, read_err := vfs_read_entire_file(artifact, context.temp_allocator)
	if read_err == nil {
		header, spv, msl, properties, textures, parse_ok = _shader_artifact_parse(blob, alloc)
	}
	if !parse_ok {
		// Artifact missing (fresh clone, cleaned library/, lazy package) or stale (format
		// bump): import from source and retry once (needs the toolchain).
		source_path, path_ok := asset_db_get_path(uuid.Identifier(guid))
		if !path_ok {
			_shader_failed[guid] = true
			return nil, false
		}
		if !asset_pipeline_request_import(source_path, force = artifact != "") {
			_shader_failed[guid] = true
			return nil, false
		}
		delete(artifact)
		artifact = _artifact_path(uuid.Identifier(guid))
		blob, read_err = vfs_read_entire_file(artifact, context.temp_allocator)
		if read_err != nil {
			_shader_failed[guid] = true
			return nil, false
		}
		header, spv, msl, properties, textures, parse_ok = _shader_artifact_parse(blob, alloc)
		if !parse_ok {
			_shader_failed[guid] = true
			return nil, false
		}
	}

	writes_albedo := (header.flags & SHADER_ARTIFACT_FLAG_WRITES_ALBEDO) != 0
	guid_str := uuid.to_string(uuid.Identifier(guid), context.temp_allocator)
	// A leftover registration (cache cleared without unregister) is reused.
	if !gfx.shader_exists(guid_str) {
		if !gfx.shader_register_fragment(guid_str, spv, msl, header.num_samplers, header.num_uniform_buffers, writes_albedo) {
			for prop in properties do delete(prop.name, alloc)
			delete(properties, alloc)
			for tex in textures do delete(tex.name, alloc)
			delete(textures, alloc)
			_shader_failed[guid] = true
			return nil, false
		}
	}
	shader_cache[guid] = Shader_Runtime{
		name          = strings.clone(guid_str, alloc),
		block_size    = header.block_size,
		num_samplers  = header.num_samplers,
		writes_albedo = writes_albedo,
		properties    = properties,
		textures      = textures,
	}
	return &shader_cache[guid], true
}

shader_unload :: proc(guid: Asset_GUID) {
	delete_key(&_shader_failed, guid)
	material_resolve_cache_invalidate()
	if sr, hit := &shader_cache[guid]; hit {
		gfx.shader_unregister(sr.name)
		_shader_runtime_destroy(sr)
		delete_key(&shader_cache, guid)
	}
}

// AssetDB hook (change + delete). Reimport is mtime-guarded, so refresh
// passes that didn't touch the source are free. A changed source clears the
// failed memo — the edit earns one fresh compile attempt. When the compile
// fails, the index keeps pointing at the last GOOD artifact (it only
// re-points on success), so the next shader_load re-registers the previous
// working pipelines instead of dropping the draw.
shader_path_changed :: proc(path: string) {
	if !strings.has_suffix(strings.to_lower(path, context.temp_allocator), ".glsl") do return
	guid, ok := asset_db_get_guid(path)
	if !ok do return
	delete_key(&_shader_failed, Asset_GUID(guid))
	// The REIMPORT is editor-side (engine_editor's path-changed hook runs
	// after this proc) — here only the eviction, so the next load re-registers
	// from whatever artifact the index points at.
	shader_unload(Asset_GUID(guid))
}
