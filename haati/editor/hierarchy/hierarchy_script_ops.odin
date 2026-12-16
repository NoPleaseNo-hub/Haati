package hierarchy

// Hierarchy Odin component/script creation, attachment, asset drop handling & New Component modal.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:mem"
import "core:path/filepath"
import im "haati:external/odin-imgui"
import engine "haati:engine"
import icons "haati:editor/icons"
import undo "haati:editor/undo"
import widgets "haati:editor/widgets"
import inspector "haati:editor/inspector"
import file_exp "haati:editor/file_explorer"
import vs "haati:editor/visual_script"
import hooks "haati:editor/plugin_hooks"

// New Odin Component Script Modal state
@(private = "file") _vh_show_new_comp_modal:            bool = false
@(private = "file") _vh_new_comp_modal_open_pending:    bool = false
@(private = "file") _vh_new_comp_name_buf:              [128]u8
@(private = "file") _vh_new_comp_folder_buf:            [256]u8
@(private = "package")
_vh_attach_component_to_node :: proc(tH: engine.Transform_Handle, key: engine.TypeKey) -> bool {
	return catalog_attach_component_with_companions(tH, key)
}

@(private = "package")
_vh_is_custom_script_path :: proc(src_path: string) -> bool {
	if len(src_path) == 0 do return false
	norm, _ := strings.replace_all(src_path, "\\", "/", context.temp_allocator)
	p_lower := strings.to_lower(norm, context.temp_allocator)
	if engine.has_active_project() {
		proj_root, _ := strings.replace_all(engine.active_project_root(), "\\", "/", context.temp_allocator)
		proj_lower := strings.to_lower(strings.trim_right(proj_root, "/"), context.temp_allocator)
		if len(proj_lower) > 0 && strings.contains(p_lower, proj_lower) do return true
		if slug := engine.active_project_slug(context.temp_allocator); len(slug) > 0 {
			slug_lower := strings.to_lower(slug, context.temp_allocator)
			if strings.contains(p_lower, slug_lower) do return true
		}
	}
	return strings.contains(p_lower, "custom_scripts") || strings.contains(p_lower, "/projects/")
}

@(private = "package")
_vh_classify_component_key :: proc(key: engine.TypeKey, src_path: string) -> (category: string, icon: cstring, col: im.Vec4) {
	cat, ic, c := catalog_classify_component(key, src_path)
	lbl, _, _ := catalog_category_meta(cat)
	return lbl, ic, c
}

_vh_sanitize_odin_identifier :: proc(raw: string) -> string {
	trimmed := strings.trim_space(raw)
	if strings.has_suffix(strings.to_lower(trimmed, context.temp_allocator), ".odin") {
		trimmed = trimmed[:len(trimmed) - 5]
	}
	clean_b := strings.builder_make(context.temp_allocator)
	for r, idx in trimmed {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || r == '_' || (idx > 0 && r >= '0' && r <= '9') {
			strings.write_rune(&clean_b, r)
		}
	}
	return strings.to_string(clean_b)
}

@(private = "package")
_vh_sanitize_odin_subfolder :: proc(raw_folder: string) -> string {
	norm, _ := strings.replace_all(strings.trim_space(raw_folder), "\\", "/", context.temp_allocator)
	norm = strings.trim(norm, "/")
	if engine.has_active_project() {
		proj_root, _ := strings.replace_all(engine.active_project_root(), "\\", "/", context.temp_allocator)
		proj_root = strings.trim_right(proj_root, "/")
		if len(norm) == len(proj_root) && strings.equal_fold(norm, proj_root) do return ""
		proj_prefix := strings.concatenate({proj_root, "/"}, context.temp_allocator)
		if len(norm) > len(proj_prefix) && strings.equal_fold(norm[:len(proj_prefix)], proj_prefix) {
			norm = strings.trim(norm[len(proj_prefix):], "/")
		}
		if slug := engine.active_project_slug(context.temp_allocator); slug != "" {
			if norm == slug do return ""
			slug_prefix := strings.concatenate({slug, "/"}, context.temp_allocator)
			if strings.has_prefix(norm, slug_prefix) {
				norm = strings.trim(norm[len(slug_prefix):], "/")
			}
		}
	}
	if !engine.has_active_project() {
		for prefix in ([?]string{"assets/scripts/", "custom_scripts/", "haati/packages/", "packages/"}) {
			if strings.has_prefix(norm, prefix) {
				norm = strings.trim(norm[len(prefix):], "/")
				break
			}
		}
		if norm == "assets/scripts" || norm == "custom_scripts" || norm == "." {
			return ""
		}
	} else {
		for prefix in ([?]string{"custom_scripts/", "haati/packages/", "packages/"}) {
			if strings.has_prefix(norm, prefix) {
				norm = strings.trim(norm[len(prefix):], "/")
				break
			}
		}
		if norm == "custom_scripts" || norm == "." {
			return ""
		}
	}
	if len(norm) == 0 do return ""

	parts := strings.split(norm, "/", context.temp_allocator)
	clean_b := strings.builder_make(context.temp_allocator)
	first := true
	for part in parts {
		p := strings.trim_space(part)
		if len(p) == 0 || p == "." || p == ".." do continue
		seg := _vh_sanitize_odin_identifier(p)
		if len(seg) == 0 do continue
		if !first do strings.write_byte(&clean_b, '/')
		strings.write_string(&clean_b, seg)
		first = false
	}
	return strings.to_string(clean_b)
}

_vh_default_odin_component_folder :: proc() -> string {
	if scene := engine.sm_scene_get_active(); scene != nil && len(scene.path) > 0 {
		norm_path, _ := strings.replace_all(scene.path, "\\", "/", context.temp_allocator)
		dir_norm, _ := strings.replace_all(filepath.dir(norm_path), "\\", "/", context.temp_allocator)
		for marker in ([?]string{"assets/scripts", "custom_scripts", "scripts"}) {
			if idx := strings.index(dir_norm, marker); idx >= 0 {
				sub := strings.trim(dir_norm[idx + len(marker):], "/")
				san := _vh_sanitize_odin_subfolder(sub)
				if engine.has_active_project() {
					return san != "" ? fmt.tprintf("assets/scripts/%s", san) : "assets/scripts"
				}
				return san
			}
		}
	}
	if engine.has_active_project() {
		return "assets/scripts"
	}
	return ""
}

@(private = "package")
_vh_compute_odin_package_name :: proc(rel_sub_folder: string) -> string {
	clean_sub := _vh_sanitize_odin_subfolder(rel_sub_folder)
	if !engine.has_active_project() {
		return ""
	}
	target_dir := engine.active_project_root()
	if len(clean_sub) > 0 {
		target_dir, _ = filepath.join({target_dir, clean_sub}, context.temp_allocator)
	}
	pkg, _ := engine.expected_odin_package_for_dir(target_dir, "", context.temp_allocator)
	return pkg
}

_vh_default_odin_component_name :: proc(node_name: string = "") -> string {
	candidate := _vh_sanitize_odin_identifier(node_name)
	if len(candidate) > 0 && candidate != "Root" && candidate != "GameObject" && candidate != "Node" {
		return candidate
	}
	if scene := engine.sm_scene_get_active(); scene != nil {
		if len(scene.path) > 0 {
			stem := _vh_sanitize_odin_identifier(filepath.stem(scene.path))
			if len(stem) > 0 && stem != "New_Level" && stem != "Root" {
				return stem
			}
		}
	}
	return "NewComponent"
}

_vh_create_and_open_odin_component :: proc(struct_name: string, rel_sub_folder: string = "") -> (norm_file: string, ok: bool) {
	if len(struct_name) == 0 || !engine.has_active_project() do return "", false
	clean_sub := _vh_sanitize_odin_subfolder(rel_sub_folder)
	base_dir := engine.active_project_root()
	target_dir := base_dir
	if len(clean_sub) > 0 {
		target_dir, _ = filepath.join({base_dir, clean_sub}, context.temp_allocator)
	}
	full_file, _ := filepath.join({target_dir, fmt.tprintf("component_%s.odin", struct_name)}, context.temp_allocator)
	norm_path, _ := strings.replace_all(full_file, "\\", "/", context.temp_allocator)
	if !engine.path_is_writable_in_active_project(target_dir) || !engine.path_is_writable_in_active_project(norm_path) {
		return "", false
	}
	if err := os.make_directory_all(target_dir); err != nil && !os.is_dir(target_dir) {
		return "", false
	}
	pkg_name, _ := engine.expected_odin_package_for_dir(target_dir, norm_path, context.temp_allocator)
	if len(pkg_name) == 0 do return "", false

	if !os.exists(norm_path) {
		code_txt := file_exp.format_new_component_scaffold(pkg_name, struct_name)
		if !engine.os_write_file_atomic(norm_path, transmute([]u8)code_txt) {
			return "", false
		}
	}
	file_exp.request_refresh()
	engine.asset_db_request_refresh()
	file_exp.open_script_in_ide(norm_path, 6)
	return norm_path, true
}

@(private = "package")
_vh_open_new_odin_component_modal :: proc(preferred_node_name: string = "") {
	mem.zero(&_vh_new_comp_name_buf, len(_vh_new_comp_name_buf))
	mem.zero(&_vh_new_comp_folder_buf, len(_vh_new_comp_folder_buf))
	node_name := preferred_node_name
	if len(node_name) == 0 && _vh_selected_tH != {} {
		if w := engine.ctx_world(); w != nil && engine.pool_valid(&w.transforms, engine.Handle(_vh_selected_tH)) {
			if sel_t := engine.pool_get(&w.transforms, engine.Handle(_vh_selected_tH)); sel_t != nil {
				node_name = sel_t.name
			}
		}
	}
	def_name := _vh_default_odin_component_name(node_name)
	copy(_vh_new_comp_name_buf[:len(_vh_new_comp_name_buf) - 1], def_name)
	def_folder := _vh_default_odin_component_folder()
	if len(def_folder) > 0 {
		copy(_vh_new_comp_folder_buf[:len(_vh_new_comp_folder_buf) - 1], def_folder)
	}
	_vh_show_new_comp_modal = true
	_vh_new_comp_modal_open_pending = true
}
@(private = "package")
_vh_to_asset_db_path :: proc(path: string, alloc := context.temp_allocator) -> string {
	clean_p, _ := filepath.clean(path, context.temp_allocator)
	norm_p, _  := strings.replace_all(clean_p, "\\", "/", context.temp_allocator)
	if engine.has_active_project() {
		proj_r, _ := strings.replace_all(engine.active_project_root(), "\\", "/", context.temp_allocator)
		proj_r = strings.trim_right(proj_r, "/")
		if proj_r != "" && len(norm_p) > len(proj_r) + 1 &&
		   strings.equal_fold(norm_p[:len(proj_r)], proj_r) && norm_p[len(proj_r)] == '/' {
			return strings.clone(norm_p[len(proj_r) + 1:], alloc)
		}
	}
	rel_p      := strings.trim_prefix(norm_p, "../")
	rel_p       = strings.trim_prefix(rel_p, "./")
	if strings.has_prefix(rel_p, "plugins/") {
		return fmt.aprintf("packages/%s", strings.trim_prefix(rel_p, "plugins/"), allocator = alloc)
	} else if strings.has_prefix(rel_p, "haati/") {
		return strings.clone(strings.trim_prefix(rel_p, "haati/"), alloc)
	}
	return strings.clone(rel_p, alloc)
}

// Returns true when `asset_path` is a supported script file (`.bodin`, `.mhgraph`, or `.odin`)
// that can be dropped onto the Inspector or Hierarchy to attach as a component.
inspector_can_accept_script_drop :: proc(asset_path: string) -> bool {
	trimmed := strings.trim_space(asset_path)
	if trimmed == "" do return false
	if os.is_dir(trimmed) do return false
	lo := strings.to_lower(trimmed, context.temp_allocator)
	return strings.has_suffix(lo, ".bodin") || strings.has_suffix(lo, ".odin")
}

// Checks whether a `.odin` script is a Blueprint (either has a sibling `.bodin` visual layout
// or contains Blueprint `@(event` / lifecycle hooks without being a compiled `@(component)`).
@(private = "file")
_vh_resolve_blueprint_odin_attach_path :: proc(norm_p: string, allocator := context.temp_allocator) -> (attach_path: string, is_bp: bool) {
	resolved_abs := ""
	if os.exists(norm_p) && !os.is_dir(norm_p) {
		resolved_abs = norm_p
	} else if rp, rok := file_exp.resolve_source_file_path(norm_p, context.temp_allocator); rok && os.exists(rp) && !os.is_dir(rp) {
		resolved_abs = rp
	}

	// 1. Check sibling `.bodin` pair first (preserves visual layout + `.odin` code!)
	sib_abs := resolved_abs != "" ? engine.vg_odin_sibling_bodin_path(resolved_abs, context.temp_allocator) : ""
	sib_rel := engine.vg_odin_sibling_bodin_path(norm_p, context.temp_allocator)
	if (sib_abs != "" && os.exists(sib_abs)) || (sib_rel != "" && os.exists(sib_rel)) {
		return strings.clone(sib_rel != "" ? sib_rel : sib_abs, allocator), true
	}

	// 2. Inspect `.odin` source for standalone pure-`.odin` Blueprint markers
	//    (Require actual `@(event` or Blueprint lifecycle hooks — NEVER treat plain library files
	//     that merely `import "haati:engine/hot_api"` as attachable Blueprints!)
	if resolved_abs != "" {
		if raw, err := os.read_entire_file(resolved_abs, context.temp_allocator); err == nil {
			txt := string(raw)
			has_bp_marker := strings.contains(txt, "@(event") ||
			                 strings.contains(txt, "on_init :: proc") ||
			                 strings.contains(txt, "on_tick :: proc") ||
			                 strings.contains(txt, "on_destroy :: proc") ||
			                 strings.contains(txt, "on_trigger :: proc")
			has_comp_attr := strings.contains(txt, "@(component")
			if has_bp_marker && !has_comp_attr {
				return strings.clone(norm_p, allocator), true
			}
		}
	}
	return "", false
}

@(private = "file")
_vh_attach_visual_script_to_entity :: proc(
	tH:             engine.Transform_Handle,
	attach_path:    string,
	spawn_if_empty: bool,
	spawn_pos:      [3]f32,
) -> (out_tH: engine.Transform_Handle, ok: bool) {
	sc := engine.sm_scene_get_active()
	root_tH := sc != nil ? engine.Transform_Handle(sc.root.handle) : {}
	rel_p := _vh_to_asset_db_path(attach_path, context.temp_allocator)
	if rel_p == "" do rel_p = attach_path
	base := filepath.base(rel_p)
	stem := filepath.stem(base)
	if stem == "" do stem = "Blueprint"

	w := engine.ctx_world()
	if w == nil do return {}, false
	dest := tH
	created := false
	g := undo.group_begin("Attach Blueprint Script")
	defer undo.group_end(&g)
	undo.record_selection_snapshot()

	if dest == {} || (spawn_if_empty && root_tH != {} && dest == root_tH) {
		if !spawn_if_empty do return {}, false
		parent := root_tH != {} ? root_tH : dest
		dest = engine.transform_new(stem, parent)
		if dest == {} do return {}, false
		engine.transform_ensure_unique_name(dest)
		created = true
		if spawn_pos != {} {
			engine.transform_set_world_position(dest, spawn_pos)
		}
		undo.record_create(dest, parent)
	}
	if !engine.pool_valid(&w.transforms, engine.Handle(dest)) do return {}, false

	comp_owned, r := engine.transform_get_comp(dest, engine.VisualScriptRunner)
	comp_h := comp_owned.handle
	added_new := false
	added_idx := -1
	if r == nil {
		owned, raw := engine.transform_add_comp(dest, .VisualScriptRunner)
		if raw == nil do return {}, false
		r = cast(^engine.VisualScriptRunner)raw
		comp_h = owned.handle
		added_new = true
		if tc := engine.pool_get(&w.transforms, engine.Handle(dest)); tc != nil {
			added_idx = len(tc.components) - 1
		}
	}

	edit_scope: undo.Edit_Scope
	if !added_new && comp_h != {} {
		engine.visual_script_unbind_all_for_entity(dest)
		edit_scope = undo.edit_component_base(comp_h, typeid_of(engine.VisualScriptRunner), "Swap Blueprint Script")
	}

	if r.graph_path != "" do delete(r.graph_path)
	if r.compiled_proc_name != "" do delete(r.compiled_proc_name)
	r.graph_path = strings.clone(rel_p)
	r.compiled_proc_name = strings.clone(fmt.tprintf("mhgraph_%s", vs.sanitize_odin_ident(stem, context.temp_allocator)))
	r.init_fired = false

	if !added_new && comp_h != {} {
		undo.edit_end(&edit_scope)
	} else if added_new && added_idx >= 0 {
		// Record AFTER populating `graph_path` & `compiled_proc_name` so Undo -> Redo restores the full runner!
		undo.record_add_component(dest, comp_h, added_idx)
	}

	engine.visual_script_invalidate_cached_graph(r.graph_path)
	_ = engine.visual_script_get_cached_graph(r.graph_path)
	if sc != nil do sc.dirty = true
	undo.group_commit(&g)
	_vh_select_node(dest, ping = created)
	return dest, true
}

// Attaches a `.bodin`/`.mhgraph` Blueprint, pure-`.odin` Blueprint, or compiled `.odin` `@(component)`
// to `tH`, or spawns a named scene node when `spawn_if_empty` is true and dropped on empty space / scene root.
vh_attach_script_asset :: proc(
	tH:             engine.Transform_Handle,
	asset_path:     string,
	spawn_if_empty: bool = true,
	spawn_pos:      [3]f32 = {},
) -> (out_tH: engine.Transform_Handle, ok: bool) {
	if asset_path == "" do return {}, false
	clean_p, _ := filepath.clean(asset_path, context.temp_allocator)
	norm_p, _ := strings.replace_all(clean_p, "\\", "/", context.temp_allocator)
	lower_p := strings.to_lower(norm_p, context.temp_allocator)
	sc := engine.sm_scene_get_active()
	root_tH := sc != nil ? engine.Transform_Handle(sc.root.handle) : {}

	if strings.has_suffix(lower_p, ".bodin") {
		exists := (os.exists(norm_p) && !os.is_dir(norm_p)) || engine.vfs_exists(norm_p)
		if !exists {
			if rp, rok := file_exp.resolve_source_file_path(norm_p, context.temp_allocator); rok && os.exists(rp) && !os.is_dir(rp) {
				exists = true
			} else if db_p := _vh_to_asset_db_path(norm_p, context.temp_allocator); db_p != "" && engine.vfs_exists(db_p) {
				exists = true
			}
		}
		if !exists do return {}, false
		return _vh_attach_visual_script_to_entity(tH, norm_p, spawn_if_empty, spawn_pos)
	}

	if strings.has_suffix(lower_p, ".odin") {
		drop_base := filepath.base(norm_p)
		drop_stem := filepath.stem(drop_base)
		matched_key := engine.INVALID_TYPE_KEY
		for key in engine.TypeKey {
			if key == engine.INVALID_TYPE_KEY do continue
			src_p, _, is_comp := inspector.component_source_location(key)
			if !is_comp do continue
			if strings.equal_fold(filepath.base(src_p), drop_base) || strings.equal_fold(fmt.tprintf("%v", key), drop_stem) {
				matched_key = key
				break
			}
		}
		if matched_key != engine.INVALID_TYPE_KEY {
			if tH == {} || (spawn_if_empty && root_tH != {} && tH == root_tH) {
				if !spawn_if_empty do return {}, false
				comp_nm := fmt.tprintf("%v", matched_key)
				parent := root_tH != {} ? root_tH : tH
				g := undo.group_begin("Spawn Component Script Node")
				defer undo.group_end(&g)
				undo.record_selection_snapshot()
				dest := engine.transform_new(comp_nm, parent)
				if dest == {} do return {}, false
				engine.transform_ensure_unique_name(dest)
				if spawn_pos != {} do engine.transform_set_world_position(dest, spawn_pos)
				undo.record_create(dest, parent)
				owned, ptr := engine.transform_add_comp(dest, matched_key)
				if ptr != nil {
					if w := engine.ctx_world(); w != nil {
						if tc := engine.pool_get(&w.transforms, engine.Handle(dest)); tc != nil {
							undo.record_add_component(dest, owned.handle, len(tc.components) - 1)
						}
					}
				}
				if sc != nil do sc.dirty = true
				undo.group_commit(&g)
				_vh_select_node(dest, ping = true)
				return dest, true
			}
			return tH, _vh_attach_component_to_node(tH, matched_key)
		}

		// Not a compiled `@(component)` -> check sibling `.bodin` or standalone pure-`.odin` Blueprint!
		if bp_attach_p, is_bp := _vh_resolve_blueprint_odin_attach_path(norm_p, context.temp_allocator); is_bp {
			return _vh_attach_visual_script_to_entity(tH, bp_attach_p, spawn_if_empty, spawn_pos)
		}
	}
	return {}, false
}

// Headless-testable Inspector script drop handler: attaches a `.bodin`/`.mhgraph`/`.odin` script
// directly onto `tH` (NEVER spawning a child node) and returns a clear user-facing error if rejected.
inspector_attach_dropped_script :: proc(
	tH:         engine.Transform_Handle,
	asset_path: string,
	allocator := context.temp_allocator,
) -> (attached: bool, err_msg: string) {
	w := engine.ctx_world()
	if w == nil || tH == {} || !engine.pool_valid(&w.transforms, engine.Handle(tH)) {
		return false, strings.clone("Select a valid scene node in the Inspector before dropping a script.", allocator)
	}
	trimmed := strings.trim_space(asset_path)
	if !inspector_can_accept_script_drop(trimmed) {
		base := filepath.base(trimmed)
		if base == "" do base = trimmed
		return false, fmt.aprintf("'%s' is not a script file (.bodin or .odin).", base, allocator = allocator)
	}

	_, ok := vh_attach_script_asset(tH, trimmed, spawn_if_empty = false)
	if ok {
		return true, ""
	}

	base := filepath.base(trimmed)
	resolved := trimmed
	if !os.exists(resolved) {
		if rp, rok := file_exp.resolve_source_file_path(trimmed, context.temp_allocator); rok {
			resolved = rp
		}
	}
	if !os.exists(resolved) || os.is_dir(resolved) {
		return false, fmt.aprintf("Script '%s' could not be found on disk.", base, allocator = allocator)
	}
	if raw, rerr := os.read_entire_file(resolved, context.temp_allocator); rerr == nil {
		if strings.contains(string(raw), "@(component") {
			return false, fmt.aprintf("'%s' is a compiled @(component) that isn't registered yet — rebuild to attach it.", base, allocator = allocator)
		}
	}
	return false, fmt.aprintf("'%s' is a plain Odin library/module (no @(event) Blueprint or registered @(component)). Import it from a script instead.", base, allocator = allocator)
}

@(private = "package")
_vh_handle_asset_drop_on_node :: proc(tH: engine.Transform_Handle, sc: ^engine.Scene, asset_path: string) {
	lower_path := strings.to_lower(asset_path, context.temp_allocator)
	db_path    := _vh_to_asset_db_path(asset_path, context.temp_allocator)
	if strings.has_suffix(lower_path, ".bodin") || strings.has_suffix(lower_path, ".odin") {
		_, _ = vh_attach_script_asset(tH, asset_path, true)
		return
	}
	if strings.has_suffix(lower_path, ".scene") {
		guid_id, ok := engine.asset_db_get_guid(db_path)
		if !ok do guid_id, ok = engine.asset_db_get_guid(asset_path)
		if ok {
			g := undo.group_begin("Instantiate Nested Scene")
			defer undo.group_end(&g)
			undo.record_selection_snapshot()
			inst_h := engine.scene_instantiate_guid_nested(engine.Asset_GUID(guid_id), tH)
			if inst_h != {} {
				engine.transform_ensure_unique_name(inst_h)
				undo.record_create(inst_h, tH)
				if sc != nil do sc.dirty = true
				undo.group_commit(&g)
				_vh_select_node(inst_h, ping = true)
			}
		}
	} else if strings.has_suffix(lower_path, ".mat") ||
	          strings.has_suffix(lower_path, ".png") ||
	          strings.has_suffix(lower_path, ".jpg") ||
	          strings.has_suffix(lower_path, ".jpeg") ||
	          strings.has_suffix(lower_path, ".tga") ||
	          strings.has_suffix(lower_path, ".bmp") {
		if hooks.cad.apply_dropped_material_or_texture != nil && hooks.cad.apply_dropped_material_or_texture(asset_path, tH, {}, false) {
			_vh_select_node(tH, ping = false)
		}
	} else if strings.has_suffix(lower_path, ".fmesh") {
		g := undo.group_begin("Spawn Faker Mesh")
		defer undo.group_end(&g)
		undo.record_selection_snapshot()
		new_tH := hooks.cad.spawn_faker_mesh_from_binary({0, 0, 0}, asset_path) if hooks.cad.spawn_faker_mesh_from_binary != nil else engine.Transform_Handle{}
		if new_tH != {} {
			if tH != {} {
				engine.transform_set_parent(new_tH, tH, -1, keep_world = false)
			}
			undo.record_create(new_tH, tH)
			if sc != nil do sc.dirty = true
			undo.group_commit(&g)
			_vh_select_node(new_tH, ping = true)
		}
	} else if strings.has_suffix(lower_path, ".glb") || strings.has_suffix(lower_path, ".gltf") {
		w := engine.ctx_world()
		if w != nil && engine.pool_valid(&w.transforms, engine.Handle(tH)) {
			guid_id, ok := engine.asset_db_get_guid(db_path)
			if !ok do guid_id, ok = engine.asset_db_get_guid(asset_path)
			if ok {
				mesh_guid := engine.Asset_GUID(guid_id)
				applied := hooks.cad.set_faker_mesh_guid != nil && hooks.cad.set_faker_mesh_guid(tH, mesh_guid)
				if !applied {
					if owned_mf, mf := engine.transform_get_comp(tH, engine.MeshFilter); mf != nil {
						e := undo.edit_begin(owned_mf.handle, &mf.mesh, typeid_of(engine.PPtr), "Assign Mesh")
						mf.mesh = engine.PPtr{guid = mesh_guid}
						undo.edit_end(&e)
						applied = true
					}
				}
				if applied {
					if sc != nil do sc.dirty = true
					_vh_select_node(tH, ping = false)
				} else {
					stem := filepath.stem(filepath.base(asset_path))
					g := undo.group_begin("Instantiate glTF Model")
					defer undo.group_end(&g)
					undo.record_selection_snapshot()
					new_tH: engine.Transform_Handle
					if hooks.rig.instantiate_gltf_model_auto != nil {
						new_tH, _ = hooks.rig.instantiate_gltf_model_auto(mesh_guid, stem, tH, {}, false)
					}
					if new_tH != {} {
						undo.record_create(new_tH, tH)
						if sc != nil do sc.dirty = true
						undo.group_commit(&g)
						_vh_select_node(new_tH, ping = true)
					}
				}
			}
		}
	}
}
_vh_draw_odin_folder_selector_and_preview :: proc(
	id_suffix: string,
	folder_buf: ^[256]u8,
	struct_name: string,
	input_width: f32 = -1,
) -> (clean_sub: string) {
	scene_folder := _vh_default_odin_component_folder()
	raw_folder := strings.trim_space(string(cstring(raw_data(folder_buf[:]))))
	clean_sub = _vh_sanitize_odin_subfolder(raw_folder)

	root_label := engine.has_active_project() ? engine.active_project_name() : "assets/scripts"
	im.TextDisabled("%s", fmt.ctprintf("Target Folder inside %s/ (leave empty for root):", root_label))
	if len(scene_folder) > 0 {
		is_scene_sel := clean_sub == scene_folder
		if is_scene_sel {
			im.PushStyleColorImVec4(.Button, {0.16, 0.44, 0.30, 0.95})
		}
		if im.SmallButton(fmt.ctprintf("%s Scene Folder (%s)##SceneDir_%s", icons.ICON_MD_FOLDER, scene_folder, id_suffix)) {
			mem.zero(folder_buf, len(folder_buf^))
			copy(folder_buf[:len(folder_buf^) - 1], scene_folder)
			clean_sub = scene_folder
		}
		if is_scene_sel do im.PopStyleColor(1)
		widgets.tooltip("Place this script alongside the active scene in its folder")
		im.SameLine(0, 6)
	}

	is_root_sel := len(clean_sub) == 0
	if is_root_sel {
		im.PushStyleColorImVec4(.Button, {0.20, 0.36, 0.56, 0.95})
	}
	if im.SmallButton(fmt.ctprintf("%s Root (%s)##RootDir_%s", icons.ICON_MD_FOLDER, root_label, id_suffix)) {
		mem.zero(folder_buf, len(folder_buf^))
		clean_sub = ""
	}
	if is_root_sel do im.PopStyleColor(1)
	widgets.tooltip(fmt.ctprintf("Place this script in the root %s/ folder", root_label))

	im.SetNextItemWidth(input_width)
	_ = im.InputTextWithHint(
		fmt.ctprintf("##VHCompFolder_%s", id_suffix),
		fmt.ctprintf("Subfolder inside %s (empty = root)...", root_label),
		cstring(raw_data(folder_buf[:])),
		len(folder_buf^),
		{},
	)

	raw_folder = strings.trim_space(string(cstring(raw_data(folder_buf[:]))))
	clean_sub = _vh_sanitize_odin_subfolder(raw_folder)
	pkg_name := _vh_compute_odin_package_name(clean_sub)

	if !engine.has_active_project() {
		im.TextColoredUnformatted({1.0, 0.72, 0.35, 1.0}, "Open or create a game project to add custom Odin components.")
	} else if len(struct_name) > 0 {
		file_rel := len(clean_sub) > 0 \
			? fmt.tprintf("%s/%s/component_%s.odin", root_label, clean_sub, struct_name) \
			: fmt.tprintf("%s/component_%s.odin", root_label, struct_name)
		im.TextColoredUnformatted({0.65, 0.82, 1.0, 1.0}, fmt.ctprintf("Target File:  %s", file_rel))
		im.TextColoredUnformatted({0.55, 0.90, 0.70, 1.0}, fmt.ctprintf("Odin Package: package %s   |   Menu: Custom/%s", pkg_name, struct_name))
	} else {
		im.TextDisabled("Enter a valid Odin struct identifier.")
	}
	return clean_sub
}

@(private = "package")
_draw_new_odin_component_modal :: proc() {
	if !_vh_show_new_comp_modal do return
	if _vh_new_comp_modal_open_pending || !im.IsPopupOpen("Create New Odin Component (.odin)", {}) {
		im.OpenPopup("Create New Odin Component (.odin)", {})
		_vh_new_comp_modal_open_pending = false
	}

	widgets.center_next_window_on_active_monitor(.Appearing)
	im.SetNextWindowSize({500, 340}, .Appearing)

	if im.BeginPopupModal("Create New Odin Component (.odin)", &_vh_show_new_comp_modal, {}) {
		root_label := engine.has_active_project() ? engine.active_project_name() : "assets/scripts"
		im.TextColoredUnformatted({0.25, 0.95, 0.58, 1.0}, fmt.ctprintf("%s  Create New Odin Gameplay Component", icons.ICON_MD_CODE))
		im.TextDisabled("%s", fmt.ctprintf("Creates a new @(component) struct in %s/ and opens it in your IDE.", root_label))
		im.Separator()
		im.Spacing()

		im.Text("Component Struct Name (PascalCase):")
		if im.IsWindowAppearing() {
			im.SetKeyboardFocusHere()
		}
		im.SetNextItemWidth(460)
		enter_pressed := im.InputTextWithHint(
			"##VHNewCompNameInput",
			"Enter component struct name...",
			cstring(raw_data(_vh_new_comp_name_buf[:])),
			len(_vh_new_comp_name_buf),
			{.EnterReturnsTrue},
		)

		raw_name := strings.trim_space(string(cstring(raw_data(_vh_new_comp_name_buf[:]))))
		struct_name := _vh_sanitize_odin_identifier(raw_name)

		im.Spacing()
		clean_sub := _vh_draw_odin_folder_selector_and_preview("VHModal", &_vh_new_comp_folder_buf, struct_name, 460)

		im.Spacing()
		im.Separator()
		im.Spacing()

		can_create := engine.has_active_project() && len(struct_name) > 0
		if !can_create do im.BeginDisabled()
		im.PushStyleColorImVec4(.Button, {0.16, 0.46, 0.32, 0.95})
		im.PushStyleColorImVec4(.ButtonHovered, {0.22, 0.58, 0.40, 1.0})
		if im.Button(fmt.ctprintf("%s  Create & Open in IDE", icons.ICON_MD_CHECK), {190, 32}) || (enter_pressed && can_create) {
			_, _ = _vh_create_and_open_odin_component(struct_name, clean_sub)
			_vh_show_new_comp_modal = false
			im.CloseCurrentPopup()
		}
		im.PopStyleColor(2)
		if !can_create do im.EndDisabled()

		im.SameLine(0, 12)
		if im.Button(fmt.ctprintf("%s  Cancel", icons.ICON_MD_CLOSE), {110, 32}) || im.IsKeyPressed(.Escape, false) {
			_vh_show_new_comp_modal = false
			im.CloseCurrentPopup()
		}

		im.EndPopup()
	}
}
