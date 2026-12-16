package editor

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:encoding/uuid"
import engine "../engine"
import "haati:engine_editor/asset_pipeline"
import "inspector"
import mat_studio "material_studio"
import "subassets"
import wnd "haati:editor/window"
import file_exp "haati:editor/file_explorer"

ProjectViewData :: struct {
	currentPath:  string,
	selectedFile: string,
	rootPath:     string,
}

projectViewData: ProjectViewData

@(private = "file") _last_fe_selected: string
@(private = "file") _last_fe_epoch: u64
@(private = "file") _was_asset_locked: bool

init_project_view :: proc() {
	context.allocator = runtime.default_allocator()
	projectViewData.rootPath = strings.clone("assets")
	projectViewData.currentPath = strings.clone("assets")
	file_exp.fe_thumbnail_get = thumbnail_get
	inspector.inspector_thumbnail_get = thumbnail_get
	inspector.inspector_thumbnail_get_ex = thumbnail_get_ex
	inspector.inspector_open_material_fn = proc(mat_path: string) {
		mat_studio.connect_material_editor_to_path(mat_path)
		wnd.open("material_editor")
	}
}

shutdown_project_view :: proc() {
	file_exp.fe_thumbnail_get = nil
	inspector.inspector_thumbnail_get = nil
	inspector.inspector_thumbnail_get_ex = nil
	inspector.inspector_open_material_fn = nil
	project_file_ops_shutdown()
	project_package_samples_shutdown()
	project_dir_cache_shutdown()
	delete(projectViewData.rootPath, runtime.default_allocator())
	delete(projectViewData.currentPath, runtime.default_allocator())
	if projectViewData.selectedFile != "" {
		delete(projectViewData.selectedFile, runtime.default_allocator())
	}
	if _last_fe_selected != "" {
		delete(_last_fe_selected, runtime.default_allocator())
	}
	projectViewData = {}
	_last_fe_selected = ""
}

_project_set_current :: proc(path: string) {
	context.allocator = runtime.default_allocator()
	new_path := strings.clone(path)
	delete(projectViewData.currentPath)
	projectViewData.currentPath = new_path
}

_project_set_active :: proc(path: string) {
	context.allocator = runtime.default_allocator()
	new_path := strings.clone(path)
	delete(projectViewData.selectedFile)
	projectViewData.selectedFile = new_path
}

_project_set_selected :: proc(path: string) {
	_project_set_active(path)
	sel_proj_only(path)
}

_is_inspector_asset :: proc(path: string) -> bool {
	return strings.has_suffix(strings.to_lower(path, context.temp_allocator), ".asset")
}

_is_material_file :: proc(path: string) -> bool {
	return strings.has_suffix(strings.to_lower(path, context.temp_allocator), ".mat")
}

_project_inspect_path :: proc(full_path: string) {
	if inspector.is_locked() do return
	if _is_material_file(full_path) do return
	if project_path_is_package_root(full_path) {
		inspector.load_package(project_package_root_name(full_path), full_path, _project_package_asset_count(full_path))
		return
	}
	if _is_inspector_asset(full_path) {
		inspector.load_from_file(full_path)
		return
	}
	if strings.has_suffix(full_path, ".scene") {
		inspector.load_file_only(full_path)
		return
	}
	if asset_pipeline.is_importable_extension(filepath.ext(full_path)) {
		inspector.load_import_settings(full_path)
	}
}

_project_activate_file :: proc(full_path: string) {
	_project_inspect_path(full_path)
	if strings.has_suffix(full_path, ".scene") {
		_ = _request_open_scene_impl(full_path, true)
		return
	}
	if strings.has_suffix(strings.to_lower(full_path, context.temp_allocator), ".motion") && subassets.clip_open != nil {
		if guid, ok := engine.asset_db_get_guid(full_path); ok {
			subassets.clip_open(engine.Asset_GUID(guid))
		}
	}
}

_project_begin_rename :: proc(full_path: string, in_tree: bool) {
	_ = in_tree
	if full_path == "" || project_path_is_protected(full_path) do return
	file_exp.fe_reveal_asset_path(full_path, true)
	file_exp.fe_begin_rename_selected()
}

_project_begin_rename_selected :: proc() {
	sel := projectViewData.selectedFile
	if sel == "" do return
	_project_begin_rename(sel, false)
}

create_scene_variant :: proc(base_path: string) {
	if sim_is_active() {
		fmt.printf("[Editor] Stop Play Mode before creating a scene variant.\n")
		return
	}
	dir := filepath.dir(base_path)
	if !engine.path_is_writable_in_active_project(dir) {
		if !engine.has_active_project() {
			fmt.printf("[Editor] Refusing to create scene variant in read-only engine path without an active project: %s\n", base_path)
			return
		}
		dir = "assets/scenes"
		if !engine.path_is_writable_in_active_project(dir) do return
		_ = os.make_directory("assets")
		_ = os.make_directory(dir)
	}
	stem := filepath.stem(base_path)
	variant_name := strings.concatenate({stem, "_Variant.scene"}, context.temp_allocator)
	variant_path, _ := filepath.join({dir, variant_name}, context.temp_allocator)
	for n := 2; os.exists(variant_path) && n < 1000; n += 1 {
		variant_path, _ = filepath.join({dir, fmt.tprintf("%s_Variant_%d.scene", stem, n)}, context.temp_allocator)
	}
	if os.exists(variant_path) {
		fmt.printf("[Editor] Could not allocate unique scene variant path for %s\n", base_path)
		return
	}

	if !engine.scene_create_variant_file(base_path, variant_path) {
		fmt.printf("[Editor] Failed to create scene variant from %s\n", base_path)
		return
	}
	asset_pipeline.asset_db_refresh_async()
	_ = _request_open_scene_impl(variant_path, true)
}

_project_reveal_keep_selection :: proc(path: string) {
	parent := filepath.dir(path)
	if parent == "" do parent = projectViewData.rootPath
	_project_set_current(parent)
	file_exp.fe_reveal_asset_path(path, false)
}

_project_reveal_path :: proc(path: string, select: bool) {
	parent := filepath.dir(path)
	if parent == "" do parent = projectViewData.rootPath
	if project_path_is_package_root(path) do parent = project_packages_path()
	_project_set_current(parent)
	if select {
		_project_set_selected(path)
		_project_inspect_path(path)
	}
	file_exp.fe_reveal_asset_path(path, select)
}

// Keeps projectViewData synced with Void File Explorer and drains inspector
// asset ping/select/open requests every frame.
project_selection_frame_sync :: proc() {
	if fe_dir := file_exp.fe_active_asset_dir(); fe_dir != "" && fe_dir != projectViewData.currentPath {
		_project_set_current(fe_dir)
	}
	fe_sel := file_exp.fe_selected_asset_path()
	fe_epoch := file_exp.fe_selection_epoch()
	if fe_sel != _last_fe_selected || fe_epoch != _last_fe_epoch {
		delete(_last_fe_selected, runtime.default_allocator())
		_last_fe_selected = strings.clone(fe_sel, runtime.default_allocator())
		_last_fe_epoch = fe_epoch
		if fe_sel != "" {
			if _is_material_file(fe_sel) {
				// Selecting a .mat connects Material Shader Graph without clearing/overriding the active Scene Object Inspector.
				_project_set_active(fe_sel)
			} else {
				_project_set_selected(fe_sel)
				_project_inspect_path(fe_sel)
			}
		}
	}

	asset_locked := inspector.is_locked()
	if _was_asset_locked && !asset_locked && sel_in_project() && fe_sel != "" {
		_project_inspect_path(fe_sel)
	}
	_was_asset_locked = asset_locked

	if !asset_locked && !sel_in_project() && len(_sel_scene) > 0 && inspector.has_selected_asset() {
		inspector.unload()
	}

	if ping_guid, ok := engine.inspector_take_pending_ping_asset(); ok {
		if path, pok := engine.asset_db_get_path(uuid.Identifier(ping_guid)); pok {
			_project_reveal_path(path, select = false)
		}
	}
	if sel_guid, ok := engine.inspector_take_pending_select_asset(); ok {
		if path, pok := engine.asset_db_get_path(uuid.Identifier(sel_guid)); pok {
			_project_reveal_path(path, select = true)
		}
	}
	if open_guid, ok := engine.inspector_take_pending_open_asset(); ok {
		if sub, is_sub := engine.asset_db_get_sub(open_guid); is_sub && sub.kind == "motion" && subassets.clip_open != nil {
			subassets.clip_open(open_guid)
		} else if path, pok := engine.asset_db_get_path(uuid.Identifier(open_guid)); pok {
			if _is_material_file(path) {
				_project_set_active(path)
				mat_studio.connect_material_editor_to_path(path)
				wnd.open("material_editor")
				file_exp.fe_reveal_asset_path(path, false)
			} else {
				_project_reveal_path(path, select = true)
				_project_activate_file(path)
			}
		}
	}
}
