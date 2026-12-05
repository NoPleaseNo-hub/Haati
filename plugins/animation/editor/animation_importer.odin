package animation_editor

// The .anim importer (docs/AnimationComponent.md).
//
// A clip needs no format conversion — the source is already the runtime shape —
// so this exists for its SETTINGS. Making the clip importer-backed is what puts
// wrap, frame rate, cycle offset and the trim range in the .meta instead of the
// file, which is what lets extraction rewrite a clip without losing them.
//
// The artifact is the source with the settings baked in, so the runtime reads
// one file and never opens a meta.

import "core:encoding/json"
import "core:os"
import "haati:engine"
import "haati:engine/serialization"
import "haati:engine_editor/asset_pipeline"
import "haati:engine/log"
import anim "haati:packages/animation"
import cgltf "vendor:cgltf"

@(private = "file")
_ANIM_IMPORTER_EXTS := [1]string{".anim"}

@(phase={key=ImportersInit, order=1, mode=Editor})
animation_importers_init :: proc() {
	asset_pipeline.importer_register({
		name         = "animation",
		version      = 1,
		extensions   = _ANIM_IMPORTER_EXTS[:],
		settings_tid = typeid_of(anim.Animation_Clip_Settings),
		run          = _import_animation,
	})
	engine.asset_pipeline_add_reimport_hook(anim.animation_clip_reimported)
	// The mesh importer hands every glTF animation here, so a model's clips
	// bake to its own artifacts and need no extraction to be played.
	asset_pipeline.gltf_clip_baker = bake_gltf_clip
	asset_pipeline.gltf_clip_extractor = {write = _extract_gltf_clip, decorate = _play_extracted_clip}
}

// One glTF animation as a standalone .anim, for extraction: the curves only.
// Its settings live in the .meta beside it, like any .anim.
@(private = "file")
_extract_gltf_clip :: proc(data: ^cgltf.data, an: ^cgltf.animation, out_path: string) -> bool {
	clip, ok := anim.animation_clip_from_gltf(data, an)
	if !ok do return false
	return serialization.write_asset_to_path(out_path, engine.get_guid_by_type_key(engine.TypeKey.AnimationClip), clip)
}

// An Animation component playing `clip` on the root of the extracted scene.
@(private = "file")
_play_extracted_clip :: proc(root: engine.Transform_Handle, clip: engine.Asset_GUID) {
	_, a_raw := engine.transform_add_comp(root, .Animation)
	(cast(^anim.Animation)a_raw).clip = clip
}

// One glTF animation to one clip artifact, the same bytes _import_animation
// writes for a standalone .anim, so the runtime loader reads both alike.
// `settings` is the clip's entry in the model's meta (engine.Mesh_Clip), a
// JSON value because the type is this package's. Zeroed, the entry on top,
// then on_validate: a field the entry lacks is zero, and zero means default.
bake_gltf_clip :: proc(data: ^cgltf.data, an: ^cgltf.animation, settings: json.Value, out_path: string) -> bool {
	clip, ok := anim.animation_clip_from_gltf(data, an)
	if !ok do return false
	s: anim.Animation_Clip_Settings
	engine.unmarshal_value_over_reset(settings, &s, typeid_of(anim.Animation_Clip_Settings))
	anim.animation_clip_apply_settings(&clip, s)
	return serialization.write_asset_to_path(
		out_path, engine.get_guid_by_type_key(engine.TypeKey.AnimationClip), clip)
}

@(private = "file")
_import_animation :: proc(source_path, artifact_path: string, settings: rawptr) -> bool {
	data, read_err := os.read_entire_file(source_path, context.temp_allocator)
	if read_err != nil {
		log.errorf("[Pipeline] Failed to read clip: %s", source_path)
		return false
	}

	clip: anim.AnimationClip
	if json.unmarshal(data, &clip, .JSON, context.allocator) != nil {
		log.errorf("[Pipeline] Failed to parse clip: %s", source_path)
		return false
	}
	defer anim.cleanup_AnimationClip(&clip)

	// Settings are absent for a clip whose meta predates them: the defaults
	// then apply, which is the clip as authored.
	s := anim.Animation_Clip_Settings{frame_rate = anim.ANIMATION_FRAME_RATE_DEFAULT}
	if settings != nil do s = (cast(^anim.Animation_Clip_Settings)settings)^
	anim.animation_clip_apply_settings(&clip, s)

	return serialization.write_asset_to_path(
		artifact_path, engine.get_guid_by_type_key(engine.TypeKey.AnimationClip), clip)
}
