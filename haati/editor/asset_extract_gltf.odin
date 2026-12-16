package editor

// "Assets/Extract Assets" — turns a downloaded .glb/.gltf into ready-to-use
// assets (docs/Materials.md). Embedded images are written as PLAIN FILES next
// to the model, one .mat per glTF material is created with its slots wired
// (albedo → texture; metal-rough/normal/ao/emissive → pbr.glsl rows when that
// shader asset exists, built-in Lit otherwise), one clip per glTF animation
// (with the animation package installed: asset_pipeline.gltf_clip_extractor),
// and one .scene mirroring the node hierarchy with all of the above
// referenced — the Unity model-prefab analog. Deliberately NOT Unity's read-only sub-assets:
// everything extracted is an ordinary editable asset, and existing files are
// SKIPPED — re-running never overwrites user edits. Acts on
// projectViewData.selectedFile, like Create/Scene Variant.

import cgltf "vendor:cgltf"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import engine "../engine"
import "haati:engine_editor/asset_pipeline"
import "../engine/serialization"

@(menu_item={path="Tools/Extract glTF Assets...", order=21, shortcut=""})
extract_gltf_menu :: proc() {
	path := projectViewData.selectedFile
	lower_p := strings.to_lower(path, context.temp_allocator)
	if !strings.has_suffix(lower_p, ".glb") && !strings.has_suffix(lower_p, ".gltf") {
		fmt.println("[Editor] Extract Assets: select a .glb/.gltf asset first")
		return
	}
	extract_gltf_assets(path)
}

// The pbr sample shader's contract: material rows are matched by SAMPLER NAME,
// so these must stay in sync with the shader.
_PBR_SHADER_PATHS :: [?]string{
	"packages/essentials/assets/shaders/pbr.glsl",
	"assets/shaders/pbr.glsl",
}

extract_gltf_assets :: proc(model_path: string) {
	src_dir := filepath.dir(model_path) // slice into model_path — not owned
	stem := filepath.stem(model_path)
	dir := src_dir
	// Project save jail: if extracting a read-only engine/package or out-of-project model while an external project is open,
	// redirect extracted textures, materials, clips, and scene into the active project's assets/.
	if !engine.path_is_writable_in_active_project(model_path) {
		if !engine.has_active_project() do return
		safe_stem := engine.sanitize_filename_segment(stem, "model", context.temp_allocator)
		proj_root := engine.active_project_root(context.temp_allocator)
		if proj_root == "" do return
		out_d, derr := filepath.join({proj_root, "assets", "extracted", safe_stem}, context.temp_allocator)
		if derr != nil || out_d == "" || !engine.path_is_writable_in_active_project(out_d) do return
		dir = out_d
		_ = os.make_directory_all(dir)
	} else if !engine.path_is_writable_in_active_project(dir) {
		return
	}

	path_c := strings.clone_to_cstring(model_path, context.temp_allocator)
	opts := cgltf.options{}
	data, parse_res := cgltf.parse_file(opts, path_c)
	if parse_res != .success {
		fmt.printf("[Editor] Extract: failed to parse %s (%v)\n", model_path, parse_res)
		return
	}
	defer cgltf.free(data)
	if load_res := cgltf.load_buffers(opts, data, path_c); load_res != .success {
		fmt.printf("[Editor] Extract: failed to load buffers for %s (%v)\n", model_path, load_res)
		return
	}

	// 1) Every image becomes a file path: embedded ones are written out
	// (named <model>_<image-or-index>.<ext>), external uris are already
	// files next to the model.
	img_paths := make(map[^cgltf.image]string, context.temp_allocator)
	used_imgs := make(map[string]bool, len(data.images) + 4, context.temp_allocator)
	written, skipped := 0, 0
	for &img, i in data.images {
		if img.uri != nil {
			uri := string(img.uri)
			if !strings.has_prefix(strings.to_lower(uri, context.temp_allocator), "data:") {
				img_paths[&img], _ = filepath.join({src_dir, uri}, context.temp_allocator)
				continue
			}
		}
		if img.buffer_view == nil do continue
		ext := ".png"
		if img.mime_type != nil && string(img.mime_type) == "image/jpeg" do ext = ".jpg"
		name := fmt.tprintf("%d", i)
		if img.name != nil && len(string(img.name)) > 0 {
			name = engine.sanitize_filename_segment(string(img.name), name, context.temp_allocator)
		}
		out := _unique_extract_path(dir, stem, name, ext, &used_imgs)
		img_paths[&img] = out
		if os.exists(out) {
			skipped += 1
			continue
		}
		bytes := cgltf.buffer_view_data(img.buffer_view)
		if bytes == nil do continue
		if !engine.os_write_file_atomic(out, bytes[:img.buffer_view.size]) {
			fmt.printf("[Editor] Extract: failed to write %s\n", out)
			continue
		}
		written += 1
	}
	// Mint .meta files + guids only if new image files were actually written.
	if written > 0 {
		asset_pipeline.asset_db_refresh()
	}

	tex_guid := proc(view: cgltf.texture_view, img_paths: ^map[^cgltf.image]string) -> engine.Asset_GUID {
		if view.texture == nil || view.texture.image_ == nil do return {}
		path, has := img_paths[view.texture.image_]
		if !has do return {}
		guid, ok := engine.asset_db_get_guid(path)
		if !ok do return {}
		return engine.Asset_GUID(guid)
	}

	pbr_shader: engine.Asset_GUID
	for sp in _PBR_SHADER_PATHS {
		if guid, ok := engine.asset_db_get_guid(sp); ok {
			pbr_shader = engine.Asset_GUID(guid)
			break
		}
	}

	// 2) One .mat per glTF material — the mesh importer orders submeshes by
	// material first-appearance, so these assign to MeshRenderer.materials
	// in file order.
	mat_out_paths := make([]string, len(data.materials), context.temp_allocator)
	used_mats := make(map[string]bool, len(data.materials) + 4, context.temp_allocator)
	mats_written := 0
	for &m, mi in data.materials {
		out := _gltf_mat_out_path(dir, stem, &m, mi, &used_mats)
		mat_out_paths[mi] = out
		if os.exists(out) {
			fmt.printf("[Editor] Extract: %s exists, skipped (delete it to re-extract)\n", out)
			continue
		}

		mat: engine.Material
		engine.reset_Material(&mat)
		mat.properties = make([dynamic]engine.Material_Property, context.temp_allocator)
		mat.textures = make([dynamic]engine.Material_Texture, context.temp_allocator)

		metal_rough, normal, ao, emissive: engine.Asset_GUID
		metallic, roughness: f32 = 1, 1
		if m.has_pbr_metallic_roughness {
			pmr := m.pbr_metallic_roughness
			mat.color = pmr.base_color_factor
			mat.texture = tex_guid(pmr.base_color_texture, &img_paths)
			metal_rough = tex_guid(pmr.metallic_roughness_texture, &img_paths)
			metallic = pmr.metallic_factor
			roughness = pmr.roughness_factor
		}
		normal = tex_guid(m.normal_texture, &img_paths)
		ao = tex_guid(m.occlusion_texture, &img_paths)
		emissive = tex_guid(m.emissive_texture, &img_paths)

		needs_pbr := metal_rough != {} || normal != {} || ao != {} || emissive != {}
		if needs_pbr && pbr_shader != {} {
			mat.custom_shader = pbr_shader
			append(&mat.textures, engine.Material_Texture{name = "metal_rough_tex", texture = metal_rough})
			append(&mat.textures, engine.Material_Texture{name = "normal_tex", texture = normal})
			append(&mat.textures, engine.Material_Texture{name = "ao_tex", texture = ao})
			append(&mat.textures, engine.Material_Texture{name = "emissive_tex", texture = emissive})
			// pbr.glsl treats 0 as "unset, fall back to 1" for factors —
			// nudge a real 0 to near-zero so it survives.
			factor := proc(f: f32) -> f32 { return f <= 0 ? 0.001 : f }
			ef := m.emissive_factor
			has_emissive := emissive != {} || ef != {0, 0, 0}
			append(&mat.properties, engine.Material_Property{name = "emissive_color", value = {ef.r, ef.g, ef.b, has_emissive ? 1 : 0}})
			append(&mat.properties, engine.Material_Property{name = "metallic", value = {factor(metallic), 0, 0, 0}})
			append(&mat.properties, engine.Material_Property{name = "roughness", value = {factor(roughness), 0, 0, 0}})
			append(&mat.properties, engine.Material_Property{name = "normal_strength", value = {normal != {} ? 1 : 0, 0, 0, 0}})
		} else {
			mat.shader = .Lit
			mat.metallic = clamp(metallic, f32(0), f32(1))
			mat.roughness = clamp(roughness, f32(0.04), f32(1))
			mat.normal_map = normal
			mat.orm_map = metal_rough != {} ? metal_rough : ao
			mat.emissive_map = emissive
			ef := m.emissive_factor
			if emissive != {} || ef != {0, 0, 0} {
				mat.emission_color = {ef.r, ef.g, ef.b}
				mat.emission_intensity = 1.0
			}
		}

		if !serialization.write_asset_to_path(out, engine.get_guid_by_type_key(engine.TypeKey.Material), mat) {
			fmt.printf("[Editor] Extract: failed to write %s\n", out)
			continue
		}
		mats_written += 1
	}
	// 3) One .anim clip per glTF animation, from the animation package.
	// Channel targets are the glTF node-name paths ("Root/Bone"), matching
	// child transforms under the object that plays the clip (Unity's curve
	// bindings).
	import_scale := f32(1.0)
	if cfg, cfg_ok := engine.asset_pipeline_get_settings(model_path, context.temp_allocator); cfg_ok {
		if ms, is_ms := cfg.(engine.MeshSettings); is_ms && ms.scale > 0 {
			import_scale = ms.scale
		}
	}
	anim_out_paths := make([]string, len(data.animations), context.temp_allocator)
	used_anims := make(map[string]bool, len(data.animations) + 4, context.temp_allocator)
	for &an, ai in data.animations {
		anim_out_paths[ai] = _gltf_anim_out_path(dir, stem, &an, ai, &used_anims)
	}
	anims_written := 0
	clips := asset_pipeline.gltf_clip_extractor
	if clips.write != nil {
		for &an, ai in data.animations {
			out := anim_out_paths[ai]
			if os.exists(out) {
				fmt.printf("[Editor] Extract: %s exists, skipped (delete it to re-extract)\n", out)
				continue
			}
			if !clips.write(data, &an, out, import_scale) {
				fmt.printf("[Editor] Extract: %s not written (no usable channels, or the write failed)\n", out)
				continue
			}
			anims_written += 1
		}
	}
	if mats_written > 0 || anims_written > 0 {
		asset_pipeline.asset_db_refresh()
	}

	// 4) <stem>.scene mirroring the glTF node hierarchy (the Unity
	// model-prefab analog): mesh nodes wired to their part of the .glb and
	// the extracted materials, an Animation component with the first clip on
	// the root, so clips move real geometry. References resolve by the
	// extract paths above, so re-running after a partial extract (or with
	// pre-existing assets) still wires everything available.
	scenes_written := 0
	scene_out, _ := filepath.join({dir, fmt.tprintf("%s.scene", stem)}, context.temp_allocator)
	if os.exists(scene_out) {
		fmt.printf("[Editor] Extract: %s exists, skipped (delete it to re-extract)\n", scene_out)
	} else {
		path_guid := proc(path: string) -> (g: engine.Asset_GUID) {
			if id, ok := engine.asset_db_get_guid(path); ok do g = engine.Asset_GUID(id)
			return
		}
		mesh_guid := path_guid(model_path)

		// Indexed by glTF material index (scene_from_gltf's contract).
		mats := make([dynamic]engine.Asset_GUID, context.temp_allocator)
		for _, mi in data.materials {
			append(&mats, path_guid(mat_out_paths[mi]))
		}

		// The engine authors the scene. The component that plays the first
		// clip comes from the animation package, wired onto the root here
		// (scene_from_gltf's decorate_root seam).
		clip_guid: engine.Asset_GUID
		if len(data.animations) > 0 && clips.decorate != nil {
			clip_guid = path_guid(anim_out_paths[0])
		}
		play_first_clip := proc(root: engine.Transform_Handle, user: rawptr) {
			clip := (cast(^engine.Asset_GUID)user)^
			if clip == {} do return
			asset_pipeline.gltf_clip_extractor.decorate(root, clip)
		}

		if engine.scene_from_gltf(data, stem, mesh_guid, mats[:], scene_out, play_first_clip, &clip_guid, import_scale) {
			scenes_written += 1
		} else {
			fmt.printf("[Editor] Extract: failed to write %s\n", scene_out)
		}
	}
	asset_pipeline.asset_db_refresh_async()

	fmt.printf("[Editor] Extract %s: %d texture(s) written, %d already existed, %d material(s), %d animation clip(s), %d scene(s) created\n",
		model_path, written, skipped, mats_written, anims_written, scenes_written)
}

// Disambiguates colliding sanitized glTF names within one extraction pass (case-insensitive for Windows).
@(private = "file")
_unique_extract_path :: proc(dir, stem, base_name, ext: string, used: ^map[string]bool) -> string {
	cand, _ := filepath.join({dir, fmt.tprintf("%s_%s%s", stem, base_name, ext)}, context.temp_allocator)
	key := strings.to_lower(cand, context.temp_allocator)
	if !used[key] {
		used[key] = true
		return cand
	}
	for n := 1; n < 10000; n += 1 {
		cand, _ = filepath.join({dir, fmt.tprintf("%s_%s_%d%s", stem, base_name, n, ext)}, context.temp_allocator)
		key = strings.to_lower(cand, context.temp_allocator)
		if !used[key] {
			used[key] = true
			return cand
		}
	}
	return cand
}

// Extraction output paths, shared by the writers and the scene reference
// wiring: "<model>_<name-or-index>.mat" / ".motion" next to the model
// (temp-allocated).
_gltf_mat_out_path :: proc(dir, stem: string, m: ^cgltf.material, index: int, used: ^map[string]bool) -> string {
	name := fmt.tprintf("%d", index)
	if m.name != nil && len(string(m.name)) > 0 {
		name = engine.sanitize_filename_segment(string(m.name), name, context.temp_allocator)
	}
	return _unique_extract_path(dir, stem, name, ".mat", used)
}

_gltf_anim_out_path :: proc(dir, stem: string, an: ^cgltf.animation, index: int, used: ^map[string]bool) -> string {
	name := fmt.tprintf("%d", index)
	if an.name != nil && len(string(an.name)) > 0 {
		name = engine.sanitize_filename_segment(string(an.name), name, context.temp_allocator)
	}
	return _unique_extract_path(dir, stem, name, ".motion", used)
}
