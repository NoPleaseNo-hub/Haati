package asset_pipeline

// Importer registry: the asset pipeline dispatches through these descs, so a
// package can ship an importer without the engine knowing it. Engine's
// built-in importers register on the ImportersInit phase like any package
// importer (packages subscribe with order >= 1).
//
// Rules:
// - `name` is the stable importer id. It is stored in .meta files and seeds
//   artifact keys — renaming it re-imports every asset the importer owns.
// - Bump `version` when the importer's OUTPUT changes. Its artifacts
//   re-import on the next run, nothing else does, and no one hand-deletes
//   library/.
// - `extensions` are ".png"-style, lowercase. Desc strings and slices need
//   process lifetime (package-level variables or literals).
// - `settings_tid` is the importer's settings struct, declared in the
//   importer's own package with @(typ_guid) and a reset_X next to it. That
//   provides the defaults: the pipeline creates instances through
//   create_instance_by_type_key and overlays the meta's settings object, so
//   fields absent from old metas keep their defaults. `run` receives a
//   pointer to that instance (nil when the meta's importer mismatches).

import "base:runtime"
import "core:strings"
import cgltf "vendor:cgltf"
import "haati:engine"

Importer_Desc :: struct {
	name:         string,
	version:      int,
	extensions:   []string,
	settings_tid: typeid,
	run:          proc(source_path, artifact_path: string, settings: rawptr) -> bool,
}

// Bakes one glTF animation of `data` to `out_path`, the model's _a<i>.bin
// fan-out. Installed by the animation package's editor half at
// ImportersInit: the clip format is that package's, and this one stays
// plugin-agnostic. nil = the mesh importer lists clips but bakes none.
Gltf_Clip_Baker :: proc(data: ^cgltf.data, an: ^cgltf.animation, settings: engine.Opaque_TLV, out_path: string, import_scale: f32 = 1.0) -> bool
gltf_clip_baker: Gltf_Clip_Baker

// What the editor's glTF extraction ("Assets/Extract Assets") writes for
// animations. Installed with the baker, by the animation package. nil procs =
// extraction writes no clips.
// - `write`: one glTF animation of `data` as a clip asset at `out_path`.
//   false when the animation has no usable channels or the write failed.
// - `decorate`: puts the component that plays `clip` on `root`, the root of
//   the scene extraction writes.
Gltf_Clip_Extractor :: struct {
	write:    proc(data: ^cgltf.data, an: ^cgltf.animation, out_path: string, import_scale: f32 = 1.0) -> bool,
	decorate: proc(root: engine.Transform_Handle, clip: engine.Asset_GUID),
}
gltf_clip_extractor: Gltf_Clip_Extractor

Phase_Extra :: enum {
	ImportersInit,
}

_importers:       map[string]Importer_Desc // by name
_importer_by_ext: map[string]string        // extension -> importer name

// The importer name owning an extension ("" when none). The inspector's
// asset funnel keys wrappers by it.
importer_for_extension :: proc(ext: string) -> string {
	if ext == "" do return ""
	low := strings.to_lower(ext, context.temp_allocator)
	return _importer_by_ext[low] or_else ""
}

@(init)
_importer_registry_maps_init :: proc "contextless" () {
	context = runtime.default_context()
	alloc := runtime.default_allocator()
	_importers       = make(map[string]Importer_Desc, alloc)
	_importer_by_ext = make(map[string]string, alloc)
}

importer_register :: proc(desc: Importer_Desc) {
	// Process-global registry: never borrow the caller's allocator (tests hand
	// out scoped tracking allocators that tear down afterwards).
	if existing, ok := _importers[desc.name]; ok && existing.version == desc.version {
		return
	}
	context.allocator = runtime.default_allocator()
	_importers[desc.name] = desc
	for ext in desc.extensions {
		_importer_by_ext[ext] = desc.name
	}
}

_TEXTURE_EXTS := []string{".png", ".jpg", ".jpeg", ".bmp", ".dds"}
_MESH_EXTS    := []string{".glb", ".gltf"}
_SHADER_EXTS  := []string{".glsl"}

@(phase={key=ImportersInit, order=0, mode=Editor})
register_builtin_importers :: proc() {
	@(static) done := false
	if done do return
	done = true

	importer_register({
		name         = "texture",
		version      = 1,
		extensions   = _TEXTURE_EXTS,
		settings_tid = typeid_of(engine.TextureSettings),
		run          = _import_texture,
	})
	importer_register({
		name         = "mesh",
		version      = 5, // 2: skin. 3: _a<i> clips. 4: sweep recovery. 5: RIGMESH3 magic + embedded Skeleton_Data
		extensions   = _MESH_EXTS,
		settings_tid = typeid_of(engine.MeshSettings),
		run          = _import_mesh,
	})
	importer_register({
		name         = "shader",
		version      = 1,
		extensions   = _SHADER_EXTS,
		settings_tid = typeid_of(engine.ShaderSettings),
		run          = _import_shader,
	})
}
