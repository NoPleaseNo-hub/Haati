package hierarchy

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:strings"
import "core:path/filepath"
import "core:encoding/uuid"
import im "haati:external/odin-imgui"
import engine "haati:engine"
import gfx "haati:engine/gfx"
import wnd "haati:editor/window"
import icons "haati:editor/icons"
import thm "haati:editor/theme"
import undo "haati:editor/undo"
import clip "haati:editor/clipboard"
import editor_visuals "haati:editor/editor_visuals"
import widgets "haati:editor/widgets"
import inspector "haati:editor/inspector"
import file_exp "haati:editor/file_explorer"
import hooks "haati:editor/plugin_hooks"

// ─────────────────────────────────────────────────────────────
// HIERARCHY — SCENE TREE DOCK
// ─────────────────────────────────────────────────────────────
// High-performance, zero-garbage, cache-friendly scene hierarchy.
// Features:
// 1. One-click Godot Visibility Eye Toggle on each row
// 2. Component/Type Badges (Camera, Light, Mesh, Script, Physics, Audio, Rig)
// 3. Full keyboard shortcuts: Delete, F2, Ctrl+C, Ctrl+V, Ctrl+D, Type-Ahead (A-Z)
// 4. Unreal-style folder & node color coding
// 5. Drag & Drop reparenting + dropping assets from File Explorer
// ─────────────────────────────────────────────────────────────

@(private = "file") _vh_filter_buf:          [128]u8
@(private = "package") _vh_selected_tH:         engine.Transform_Handle = {}
@(private = "file") _vh_rename_target_tH:    engine.Transform_Handle = {}
@(private = "file") _vh_ping_flash_tH:       engine.Transform_Handle = {}
@(private = "file") _vh_ping_flash_timer:    f32 = 0.0
@(private = "file") _vh_scroll_to_ping_tH:   engine.Transform_Handle = {}
@(private = "file") _vh_window_hovered:      bool = false
@(private = "file") _vh_window_focused:      bool = false
@(private = "file") _vh_hover_frame:         u64  = 0

hierarchy_is_hovered_now :: proc() -> bool {
	return _vh_hover_frame > 0 && _vh_hover_frame >= gfx.frame_index && _vh_window_hovered
}

hierarchy_is_focused_now :: proc() -> bool {
	return _vh_hover_frame > 0 && _vh_hover_frame >= gfx.frame_index && _vh_window_focused
}
@(private = "package") _vh_scroll_to_selected: bool = false

// Navigation and multi-selection lists (dynamic, unbounded entity count)
@(private = "file") _vh_nav_list:            [dynamic]engine.Transform_Handle
@(private = "package") _vh_anchor_tH:           engine.Transform_Handle = {}
@(private = "file") _vh_range_pending:       engine.Transform_Handle = {}
// Custom node tag colors (Unreal style) keyed by Transform local_id
@(private = "file") _vh_node_colors:         map[engine.Local_ID][4]f32

// Scene tree state & selection persistence across editor sessions
Hierarchy_Scene_State :: struct {
	scene_path:          string,
	active_local_id:     i64,
	active_name:         string,
	expanded_local_ids:  [dynamic]i64,
	collapsed_local_ids: [dynamic]i64,
}

Hierarchy_Prefs :: struct {
	last_scene_path: string,
	scenes:          [dynamic]Hierarchy_Scene_State,
}

@(user_settings={name="Hierarchy"})
hierarchy_prefs: Hierarchy_Prefs

@(private = "file") _vh_open_nodes:            map[engine.Local_ID]bool
@(private = "file") _vh_pending_open_nodes:    map[engine.Transform_Handle]bool
@(private = "file") _vh_pending_close_nodes: map[engine.Transform_Handle]bool
@(private = "file") _vh_ctx_open_tH:           engine.Transform_Handle = {}

_VH_Flat_Row :: struct {
	tH:           engine.Transform_Handle,
	sc:           ^engine.Scene,
	depth:        int,
	has_children: bool,
	is_open:      bool,
	matches_self: bool,
}
@(private = "file") _vh_flat_rows: [dynamic]_VH_Flat_Row
// Recursively marks `tH` and all of its descendants to collapse:
@(private = "file")
_vh_collapse_node_recursive :: proc(tH: engine.Transform_Handle, sc: ^engine.Scene) {
	w := engine.ctx_world()
	if w == nil || tH == {} || !engine.pool_valid(&w.transforms, engine.Handle(tH)) do return
	t := engine.pool_get(&w.transforms, engine.Handle(tH))
	if t == nil do return
	if _vh_open_nodes == nil {
		_vh_open_nodes = make(map[engine.Local_ID]bool)
	}
	if _vh_pending_close_nodes == nil {
		_vh_pending_close_nodes = make(map[engine.Transform_Handle]bool)
	}
	// Mark this node closed in saved prefs AND in ImGui's pending queue
	_vh_open_nodes[t.local_id] = false
	_vh_pending_close_nodes[tH] = true
	delete_key(&_vh_pending_open_nodes, tH)
	// Recurse into every child transform in the scene
	curr_sc := t.scene if t.scene != nil else sc
	for child in t.children {
		if ch, ok := engine.scene_ref_resolve_transform(curr_sc, child, tH); ok {
			_vh_collapse_node_recursive(ch, curr_sc)
		} else if engine.pool_valid(&w.transforms, child.handle) {
			_vh_collapse_node_recursive(engine.Transform_Handle(child.handle), curr_sc)
		}
	}
}
@(private = "file") _vh_restored_scene_path:   string = ""
@(private = "file") _vh_restored_scene_session_id: u32 = 0
@(private = "file") _vh_dirty_prefs:           bool = false
@(private = "file") _vh_save_cooldown:         f32 = 0.0

// Deferred click handling for already-selected items (preserves multi-selection drag & drop)
@(private = "file") _vh_deferred_toggle_tH: engine.Transform_Handle = {}
@(private = "file") _vh_deferred_select_tH: engine.Transform_Handle = {}
@(private = "file") _vh_is_dragging:        bool = false
@(private = "file") _vh_node_right_clicked_or_hovered: bool = false
// Multi-selection drag & drop payload
VH_Drag_Payload :: struct {
	count:   int,
	handles: [64]engine.Transform_Handle,
}

is_ancestor :: proc(potential_ancestor: engine.Transform_Handle, node: engine.Transform_Handle) -> bool {
	if potential_ancestor == {} || node == {} do return false
	w := engine.ctx_world()
	cur := node
	for engine.pool_valid(&w.transforms, engine.Handle(cur)) {
		t := engine.pool_get(&w.transforms, engine.Handle(cur))
		if t == nil do break
		if !engine.pool_valid(&w.transforms, t.parent.handle) do break
		parent := engine.Transform_Handle(t.parent.handle)
		if parent == potential_ancestor do return true
		cur = parent
	}
	return false
}

handle_is_root :: proc(tH: engine.Transform_Handle) -> bool {
	w := engine.ctx_world()
	if w == nil do return false
	t := engine.pool_get(&w.transforms, engine.Handle(tH))
	if t == nil do return false
	return !engine.pool_valid(&w.transforms, t.parent.handle)
}

handle_is_nested :: proc(tH: engine.Transform_Handle) -> bool {
	w := engine.ctx_world()
	if w == nil do return false
	cur := tH
	for engine.pool_valid(&w.transforms, engine.Handle(cur)) {
		t := engine.pool_get(&w.transforms, engine.Handle(cur))
		if t == nil do break
		if t.nested_owned do return true
		cur = engine.Transform_Handle(t.parent.handle)
	}
	return false
}

_vh_is_ancestor :: is_ancestor

// Node Badge representation (Godot style)
Node_Badge :: struct {
	icon:      cstring,
	color:     [4]f32,
	type_name: string,
}

resolve_hierarchy_code_jump_target :: proc(t: ^engine.Transform) -> (
	is_blueprint: bool,
	bp_path:      string,
	comp_key:     engine.TypeKey,
	display_name: string,
	ok:           bool,
) {
	if t == nil do return false, "", {}, "", false
	if w := engine.ctx_world(); w != nil {
		for c in t.components {
			if c.handle.type_key == .VisualScriptRunner {
				if vsr := cast(^engine.VisualScriptRunner)engine.world_pool_get(w, c.handle); vsr != nil && vsr.graph_path != "" {
					base := vsr.graph_path
					if sl := strings.last_index_any(base, "/\\"); sl >= 0 && sl + 1 < len(base) {
						base = base[sl + 1:]
					}
					return true, vsr.graph_path, .VisualScriptRunner, base, true
				}
			}
		}
	}
	if ck, ct, has := _vh_node_find_code_key(t); has {
		return false, "", ck, ct, true
	}
	return false, "", {}, "", false
}

@(private = "file")
_vh_node_find_code_key :: proc(t: ^engine.Transform) -> (key: engine.TypeKey, type_name: string, ok: bool) {
	if t == nil do return {}, "", false
	for c in t.components {
		if c.handle.type_key == engine.INVALID_TYPE_KEY do continue
		path, _, has_loc := inspector.component_source_location(c.handle.type_key)
		if has_loc && len(path) > 0 {
			tid := engine.get_typeid_by_type_key(c.handle.type_key)
			name := tid != nil ? fmt.tprintf("%v", tid) : "Script"
			return c.handle.type_key, name, true
		}
	}
	return {}, "", false
}

@(private = "file")
_vh_node_find_ancestor_armature_code_key :: proc(tH: engine.Transform_Handle) -> (key: engine.TypeKey, type_name: string, ok: bool) {
	w := engine.ctx_world()
	cur := tH
	for engine.pool_valid(&w.transforms, engine.Handle(cur)) {
		t := engine.pool_get(&w.transforms, engine.Handle(cur))
		if t == nil do break
		for c in t.components {
			if c.handle.type_key == engine.INVALID_TYPE_KEY do continue
			if c.handle.type_key == .ControlRig || c.handle.type_key == .ArmatureDeformedMesh {
				path, _, has_loc := inspector.component_source_location(c.handle.type_key)
				if has_loc && len(path) > 0 {
					tid := engine.get_typeid_by_type_key(c.handle.type_key)
					name := tid != nil ? fmt.tprintf("%v", tid) : "Armature Code"
					return c.handle.type_key, name, true
				}
			}
		}
		if !engine.pool_valid(&w.transforms, t.parent.handle) do break
		cur = engine.Transform_Handle(t.parent.handle)
	}
	return {}, "", false
}

@(private = "package")
_vh_get_badge :: proc(t: ^engine.Transform, tH: engine.Transform_Handle = {}, sc: ^engine.Scene = nil) -> Node_Badge {
	if sc != nil && tH != {} && engine.scene_hierarchy_transform_is_nested_scene_host(sc, tH) {
		return {icons.ICON_MD_PLAY_CIRCLE, {0.30, 0.75, 1.0, 1.0}, "Scene"}
	}
	if t.nested_owned {
		return {icons.ICON_MD_STACKS, {0.35, 0.70, 1.0, 1.0}, "Prefab"}
	}
	if len(t.components) == 0 {
		return {icons.ICON_MD_ACCOUNT_TREE, {0.75, 0.78, 0.85, 1.0}, "GameObject"}
	}

	// First pass: high-priority specialized components (CSGVolume / Faker CSG / ControlRig / Armature)
	// When a Mesh entity is converted to CSG or Faker CSG in-place, `.CSGVolume` is appended after
	// `.MeshFilter` in `t.components`; scanning for `.CSGVolume` first ensures converted meshes
	// immediately display "CSG" / "Faker CSG" instead of staying stuck on "Mesh"!
	for c in t.components {
		if c.handle.type_key == engine.INVALID_TYPE_KEY do continue
		if c.handle.type_key == .CSGVolume {
			if hooks.cad.is_faker_mesh_comp_handle != nil && hooks.cad.is_faker_mesh_comp_handle(c.handle) {
				return {icons.ICON_MD_LAYERS, {0.18, 0.92, 0.85, 1.0}, "Faker CSG"}
			}
			return {icons.ICON_MD_WIDGETS, {1.0, 0.65, 0.18, 1.0}, "CSG"}
		}
		if c.handle.type_key == .ControlRig || c.handle.type_key == .ArmatureDeformedMesh {
			return {icons.ICON_MD_ANIMATION, {0.75, 0.45, 0.95, 1.0}, "Rig"}
		}
	}

	for c in t.components {
		if c.handle.type_key == engine.INVALID_TYPE_KEY do continue
		tid := engine.get_typeid_by_type_key(c.handle.type_key)
		if tid == nil do continue
		name := fmt.tprintf("%v", tid)
		name_lower := strings.to_lower(name, context.temp_allocator)

		if strings.contains(name_lower, "springarm") {
			return {icons.ICON_MD_OPEN_WITH, {1.0, 0.72, 0.18, 1.0}, "SpringArm3D"}
		}
		if strings.contains(name_lower, "camera") {
			return {icons.ICON_MD_VISIBILITY, {0.20, 0.85, 0.95, 1.0}, "Camera"}
		}
		if strings.contains(name_lower, "light") {
			return {icons.ICON_MD_RECORD, {1.0, 0.82, 0.20, 1.0}, "Light"}
		}
		if strings.contains(name_lower, "mesh") || strings.contains(name_lower, "renderer") {
			return {icons.ICON_MD_DEPLOYED_CODE, {0.30, 0.65, 0.95, 1.0}, "Mesh"}
		}
		if strings.contains(name_lower, "audio") {
			return {icons.ICON_MD_VOLUME_UP, {0.95, 0.40, 0.70, 1.0}, "Audio"}
		}
		if strings.contains(name_lower, "collider") || strings.contains(name_lower, "rigid") || strings.contains(name_lower, "physics") {
			return {icons.ICON_MD_WIDGETS, {0.95, 0.55, 0.15, 1.0}, "Physics"}
		}
		if strings.contains(name_lower, "sprite") {
			return {icons.ICON_MD_IMAGE, {0.25, 0.85, 0.55, 1.0}, "Sprite"}
		}
		if strings.contains(name_lower, "anim") || strings.contains(name_lower, "tween") || strings.contains(name_lower, "sequencer") {
			return {icons.ICON_MD_ANIMATION, {0.75, 0.45, 0.95, 1.0}, "Animation"}
		}
		if strings.contains(name_lower, "text") {
			return {icons.ICON_MD_DESCRIPTION, {0.85, 0.85, 0.90, 1.0}, "Text"}
		}
		if strings.contains(name_lower, "player") || strings.contains(name_lower, "script") || strings.contains(name_lower, "void") {
			return {icons.ICON_MD_CODE, {0.20, 0.95, 0.50, 1.0}, "Script"}
		}
	}

	return {icons.ICON_MD_CODE, {0.45, 0.85, 0.55, 1.0}, "Component"}
}

// ─────────────────────────────────────────────────────────────
// STATE PERSISTENCE & RESTORATION
// ─────────────────────────────────────────────────────────────

@(private = "file")
_vh_mark_prefs_dirty :: proc() {
	_vh_dirty_prefs = true
	_vh_save_cooldown = 0.0
}

@(private = "file")
_vh_scene_key :: proc(scene: ^engine.Scene) -> string {
	if scene == nil do return "default"
	if len(scene.path) > 0 do return scene.path
	if scene.asset_guid != (engine.Asset_GUID{}) {
		if p, ok := engine.asset_db_get_path(uuid.Identifier(scene.asset_guid)); ok {
			return p
		}
	}
	return "default"
}

@(private = "file")
_vh_find_transform_by_name :: proc(scene: ^engine.Scene, name: string) -> engine.Transform_Handle {
	if scene == nil || len(name) == 0 do return {}
	w := engine.ctx_world()
	if w == nil do return {}

	find_recursive :: proc(tH: engine.Transform_Handle, sc: ^engine.Scene, name: string, w: ^engine.World) -> engine.Transform_Handle {
		t := engine.pool_get(&w.transforms, engine.Handle(tH))
		if t == nil do return {}
		if t.name == name do return tH
		for child in t.children {
			ch, ok := engine.scene_ref_resolve_transform(sc, child, tH)
			if !ok && engine.pool_valid(&w.transforms, child.handle) {
				ch = engine.Transform_Handle(child.handle)
				ok = true
			}
			if ok {
				if found := find_recursive(ch, sc, name, w); found != {} do return found
			}
		}
		return {}
	}

	return find_recursive(engine.Transform_Handle(scene.root.handle), scene, name, w)
}

@(private = "file")
_vh_reveal_ancestors :: proc(target_h: engine.Transform_Handle) {
	if target_h == {} do return
	w := engine.ctx_world()
	if w == nil do return

	if _vh_open_nodes == nil {
		_vh_open_nodes = make(map[engine.Local_ID]bool)
	}
	if _vh_pending_open_nodes == nil {
		_vh_pending_open_nodes = make(map[engine.Transform_Handle]bool)
	}

	cur := target_h
	for engine.pool_valid(&w.transforms, engine.Handle(cur)) {
		t := engine.pool_get(&w.transforms, engine.Handle(cur))
		if t == nil do break
		if !engine.pool_valid(&w.transforms, t.parent.handle) do break
		parent_h := engine.Transform_Handle(t.parent.handle)
		parent_t := engine.pool_get(&w.transforms, engine.Handle(parent_h))
		if parent_t != nil {
			_vh_open_nodes[parent_t.local_id] = true
			_vh_pending_open_nodes[parent_h] = true
		}
		cur = parent_h
	}
}

@(private = "file")
_vh_flush_open_nodes_for_path :: proc(path_key: string) {
	if path_key == "" do return
	entry_idx := -1
	for s, i in hierarchy_prefs.scenes {
		if s.scene_path == path_key {
			entry_idx = i
			break
		}
	}
	if entry_idx == -1 {
		append(&hierarchy_prefs.scenes, Hierarchy_Scene_State{scene_path = strings.clone(path_key)})
		entry_idx = len(hierarchy_prefs.scenes) - 1
	}
	st := &hierarchy_prefs.scenes[entry_idx]
	clear(&st.expanded_local_ids)
	clear(&st.collapsed_local_ids)
	for lid, is_open in _vh_open_nodes {
		if is_open do append(&st.expanded_local_ids, i64(lid))
		else       do append(&st.collapsed_local_ids, i64(lid))
	}
	engine.user_settings_save("Hierarchy", &hierarchy_prefs, typeid_of(Hierarchy_Prefs))
}

@(private = "file")
_vh_restore_scene_state :: proc(scene: ^engine.Scene) {
	if scene == nil do return
	path_key := _vh_scene_key(scene)
	if _vh_restored_scene_session_id == scene.session_id && scene.session_id != 0 {
		// Active scene was renamed/moved in place: preserve live tree expansion and migrate saved key.
		if _vh_restored_scene_path != path_key {
			old_key := _vh_restored_scene_path
			for &s in hierarchy_prefs.scenes {
				if s.scene_path == old_key {
					delete(s.scene_path)
					s.scene_path = strings.clone(path_key)
					break
				}
			}
			if len(_vh_restored_scene_path) > 0 do delete(_vh_restored_scene_path)
			_vh_restored_scene_path = strings.clone(path_key)
			_vh_dirty_prefs = true
		}
		return
	}
	// Flush pending debounced prefs for the outgoing scene before wiping its tree state.
	if _vh_dirty_prefs && _vh_restored_scene_path != "" {
		_vh_flush_open_nodes_for_path(_vh_restored_scene_path)
	}
	_vh_dirty_prefs = false
	_vh_save_cooldown = 0.0

	if len(_vh_restored_scene_path) > 0 do delete(_vh_restored_scene_path)
	_vh_restored_scene_path = strings.clone(path_key)
	_vh_restored_scene_session_id = scene.session_id

	if _vh_open_nodes == nil {
		_vh_open_nodes = make(map[engine.Local_ID]bool)
	} else {
		clear(&_vh_open_nodes)
	}
	if _vh_pending_open_nodes == nil {
		_vh_pending_open_nodes = make(map[engine.Transform_Handle]bool)
	} else {
		clear(&_vh_pending_open_nodes)
	}
	if _vh_pending_close_nodes != nil do clear(&_vh_pending_close_nodes)
	if _vh_node_colors != nil do clear(&_vh_node_colors)
	_vh_rename_target_tH   = {}
	_vh_ping_flash_tH      = {}
	_vh_ping_flash_timer   = 0.0
	_vh_scroll_to_ping_tH  = {}
	_vh_ctx_open_tH        = {}
	_vh_deferred_toggle_tH = {}
	_vh_deferred_select_tH = {}
	_vh_range_pending      = {}
	_vh_selected_tH        = {}
	_vh_anchor_tH          = {}
	clear(&_vh_nav_list)

	// Always ensure scene root is open
	w := engine.ctx_world()
	if w != nil && engine.pool_valid(&w.transforms, scene.root.handle) {
		root_h := engine.Transform_Handle(scene.root.handle)
		if root_t := engine.pool_get(&w.transforms, scene.root.handle); root_t != nil {
			_vh_open_nodes[root_t.local_id] = true
			_vh_pending_open_nodes[root_h] = true
		}
	}

	// Find saved state entry
	entry_idx := -1
	for s, i in hierarchy_prefs.scenes {
		if s.scene_path == path_key || (len(hierarchy_prefs.scenes) == 1 && (s.scene_path == "" || path_key == "default")) {
			entry_idx = i
			break
		}
	}
	if entry_idx == -1 do return

	st := &hierarchy_prefs.scenes[entry_idx]

	// Restore expansion states
	for lid in st.expanded_local_ids {
		_vh_open_nodes[engine.Local_ID(lid)] = true
	}
	for lid in st.collapsed_local_ids {
		_vh_open_nodes[engine.Local_ID(lid)] = false
	}

	// Find target active handle
	target_h: engine.Transform_Handle = {}
	if st.active_local_id != 0 {
		if h, ok := engine.bimap_get(&scene.local_ids, engine.Local_ID(st.active_local_id)); ok {
			if h.type_key == .Transform && engine.pool_valid(&w.transforms, h) {
				target_h = engine.Transform_Handle(h)
			}
		}
	}

	if target_h == {} && len(st.active_name) > 0 {
		target_h = _vh_find_transform_by_name(scene, st.active_name)
	}

	if target_h != {} {
		_vh_reveal_ancestors(target_h)
		_vh_select_node(target_h)
		_vh_scroll_to_selected = true
		fmt.printfln("[Hierarchy] Restored scene state for '%s': selected '%s' (local_id: %d)", path_key, st.active_name, st.active_local_id)
	}
}

@(private = "file")
_vh_sync_scene_state :: proc(scene: ^engine.Scene) {
	if scene == nil do return
	path_key := _vh_scene_key(scene)

	entry_idx := -1
	for s, i in hierarchy_prefs.scenes {
		if s.scene_path == path_key {
			entry_idx = i
			break
		}
	}
	if entry_idx == -1 {
		new_state := Hierarchy_Scene_State{
			scene_path = strings.clone(path_key),
		}
		append(&hierarchy_prefs.scenes, new_state)
		entry_idx = len(hierarchy_prefs.scenes) - 1
	}

	st := &hierarchy_prefs.scenes[entry_idx]
	if hierarchy_prefs.last_scene_path != path_key {
		if len(hierarchy_prefs.last_scene_path) > 0 do delete(hierarchy_prefs.last_scene_path)
		hierarchy_prefs.last_scene_path = strings.clone(path_key)
	}

	// Update active selection
	w := engine.ctx_world()
	active_h := _vh_selected_tH
	if active_h == {} do active_h = engine.inspector_active_selection()
	if active_h != {} && w != nil && engine.pool_valid(&w.transforms, engine.Handle(active_h)) {
		t := engine.pool_get(&w.transforms, engine.Handle(active_h))
		if t != nil {
			st.active_local_id = i64(t.local_id)
			if len(st.active_name) > 0 do delete(st.active_name)
			st.active_name = strings.clone(t.name)
		}
	}

	// Update expanded / collapsed lists
	clear(&st.expanded_local_ids)
	clear(&st.collapsed_local_ids)
	for lid, is_open in _vh_open_nodes {
		if is_open {
			append(&st.expanded_local_ids, i64(lid))
		} else {
			append(&st.collapsed_local_ids, i64(lid))
		}
	}
}

@(private = "file")
_vh_save_prefs :: proc(scene: ^engine.Scene) {
	if scene != nil {
		_vh_sync_scene_state(scene)
	}
	engine.user_settings_save("Hierarchy", &hierarchy_prefs, typeid_of(Hierarchy_Prefs))
}

@(private = "file")
_vh_tick_save :: proc(scene: ^engine.Scene, dt: f32) {
	if !_vh_dirty_prefs do return
	_vh_save_cooldown += dt
	if _vh_save_cooldown >= 0.5 {
		_vh_save_prefs(scene)
		_vh_dirty_prefs = false
		_vh_save_cooldown = 0.0
	}
}

// ─────────────────────────────────────────────────────────────
// OPERATIONS & KEYBOARD SHORTCUTS
// ─────────────────────────────────────────────────────────────

_vh_select_node :: proc(tH: engine.Transform_Handle, ping: bool = false) {
	_vh_selected_tH = tH
	_vh_anchor_tH = tH
	_vh_deferred_toggle_tH = {}
	_vh_deferred_select_tH = {}
	engine.inspector_request_selection_op(tH, .Set)
	engine.inspector_set_active_selection(tH)
	engine.inspector_set_inspected_selection(tH)
	one := [1]engine.Transform_Handle{tH}
	engine.inspector_set_selection_all(one[:])
	if ping {
		engine.inspector_request_ping(tH)
	}
	_vh_mark_prefs_dirty()
}

@(private = "file")
_vh_toggle_select_node :: proc(tH: engine.Transform_Handle) {
	// Sync local and engine selection immediately for zero-latency UI response
	all := engine.inspector_selection_all()
	new_all := make([dynamic]engine.Transform_Handle, context.temp_allocator)
	found := false
	for h in all {
		if h == tH {
			found = true
		} else {
			append(&new_all, h)
		}
	}
	if !found {
		append(&new_all, tH)
	}

	engine.inspector_request_selection_batch(new_all[:])
	engine.inspector_set_selection_all(new_all[:])

	if !found {
		engine.inspector_set_active_selection(tH)
		engine.inspector_set_inspected_selection(tH)
		_vh_selected_tH = tH
		_vh_anchor_tH = tH
	} else if len(new_all) > 0 {
		last := new_all[len(new_all) - 1]
		engine.inspector_set_active_selection(last)
		engine.inspector_set_inspected_selection(last)
		_vh_selected_tH = last
		_vh_anchor_tH = last
	} else {
		engine.inspector_set_active_selection({})
		engine.inspector_set_inspected_selection({})
		_vh_selected_tH = {}
		_vh_anchor_tH = {}
	}
	_vh_mark_prefs_dirty()
}

@(private = "file")
_vh_range_select_node :: proc(target: engine.Transform_Handle) {
	anchor := _vh_anchor_tH
	if anchor == {} {
		anchor = _vh_selected_tH
	}
	if anchor == {} {
		anchor = engine.inspector_active_selection()
	}
	if anchor == {} {
		_vh_select_node(target)
		return
	}

	a_idx := -1
	t_idx := -1
	for i in 0 ..< len(_vh_nav_list) {
		h := _vh_nav_list[i]
		if h == anchor do a_idx = i
		if h == target do t_idx = i
	}

	if a_idx == -1 || t_idx == -1 {
		_vh_select_node(target)
		return
	}

	range_handles := make([dynamic]engine.Transform_Handle, context.temp_allocator)
	step := 1 if a_idx <= t_idx else -1
	for i := a_idx; ; i += step {
		append(&range_handles, _vh_nav_list[i])
		if i == t_idx do break
	}

	engine.inspector_request_selection_batch(range_handles[:])
	engine.inspector_set_selection_all(range_handles[:])
	engine.inspector_set_active_selection(target)
	engine.inspector_set_inspected_selection(target)
	_vh_selected_tH = target
	_vh_mark_prefs_dirty()
	// Anchor stays unchanged to allow extending the range with subsequent Shift+clicks
}

nested_removal_target :: proc(tH: engine.Transform_Handle) -> (host: engine.Transform_Handle, obj_lid: engine.Local_ID, scene: ^engine.Scene, ok: bool) {
	w := engine.ctx_world()
	if w == nil do return {}, 0, nil, false
	t := engine.pool_get(&w.transforms, engine.Handle(tH))
	if t == nil do return {}, 0, nil, false
	parent_nested := false
	if pt := engine.pool_get(&w.transforms, t.parent.handle); pt != nil {
		parent_nested = pt.nested_owned || engine.scene_find_nested_scene_for_host(pt.scene, engine.Transform_Handle(t.parent.handle)) != nil
	}
	if !t.nested_owned && !parent_nested do return {}, 0, nil, false
	h := engine.transform_immediate_nested_host(tH)
	if h == {} do return {}, 0, nil, false
	return h, t.local_id, t.scene, true
}

// Canonical multi-entity scene deletion with ancestor deduplication, prefab removal
// recording, and single grouped undo step. Shared by Hierarchy window and Edit menu.
delete_handles :: proc(raw_targets: []engine.Transform_Handle) -> int {
	w := engine.ctx_world()
	if w == nil || len(raw_targets) == 0 do return 0

	valid_raw := make([dynamic]engine.Transform_Handle, context.temp_allocator)
	for h in raw_targets {
		if h == {} || !engine.pool_valid(&w.transforms, engine.Handle(h)) do continue
		if handle_is_root(h) do continue
		append(&valid_raw, h)
	}
	if len(valid_raw) == 0 do return 0

	targets := make([dynamic]engine.Transform_Handle, context.temp_allocator)
	for h in valid_raw {
		has_sel_ancestor := false
		for other in valid_raw {
			if other != h && is_ancestor(other, h) {
				has_sel_ancestor = true
				break
			}
		}
		if !has_sel_ancestor do append(&targets, h)
	}
	if len(targets) == 0 do return 0

	g := undo.group_begin("Delete Selected")
	defer undo.group_end(&g)
	undo.record_selection_snapshot()

	deleted := 0
	for h in targets {
		if !engine.pool_valid(&w.transforms, engine.Handle(h)) do continue
		nested_host, obj_lid, scene, is_prefab_content := nested_removal_target(h)
		undo.record_delete(h)
		if is_prefab_content {
			if _, ok := engine.nested_scene_record_object_removed(scene, nested_host, obj_lid); ok {
				undo.record_object_removed_on_instance(scene, nested_host, obj_lid)
			}
		}
		deleted += 1
	}
	if deleted > 0 do undo.group_commit(&g)

	_vh_selected_tH = {}
	_vh_anchor_tH = {}
	engine.inspector_request_selection_op({}, .Clear)
	engine.inspector_set_active_selection({})
	engine.inspector_set_inspected_selection({})
	_vh_mark_prefs_dirty()
	return deleted
}

_vh_delete_handles :: proc(raw_targets: []engine.Transform_Handle) {
	_ = delete_handles(raw_targets)
}

@(private = "file")
_vh_delete_selected :: proc() {
	all_sel := engine.inspector_selection_all()
	targets := make([dynamic]engine.Transform_Handle, context.temp_allocator)
	if len(all_sel) > 0 {
		for h in all_sel do append(&targets, h)
	} else if _vh_selected_tH != {} {
		append(&targets, _vh_selected_tH)
	}
	_ = delete_handles(targets[:])
}

@(private = "file")
_vh_begin_rename :: proc(tH: engine.Transform_Handle) {
	if tH == {} do return
	w := engine.ctx_world()
	if w == nil do return
	t := engine.pool_get(&w.transforms, engine.Handle(tH))
	if t == nil do return

	_vh_rename_target_tH = tH
	wnd.show_rename_dialog("Rename Entity", t.name, proc(new_name: string) {
		target := _vh_rename_target_tH
		_vh_rename_target_tH = {}
		trimmed := strings.trim_space(new_name)
		if len(trimmed) == 0 || target == {} do return
		w := engine.ctx_world()
		if w == nil || !engine.pool_valid(&w.transforms, engine.Handle(target)) do return
		t := engine.pool_get(&w.transforms, engine.Handle(target))
		if t != nil && trimmed != t.name {
			e := undo.edit_begin(target, &t.name, typeid_of(string), "Rename GameObject")
			delete(t.name)
			t.name = strings.clone(trimmed)
			engine.transform_ensure_unique_name(target)
			undo.edit_end(&e)
			if t.scene != nil do t.scene.dirty = true
		}
	})
}

@(private = "file")
_vh_copy_selected :: proc() {
	if _vh_selected_tH == {} do return
	w := engine.ctx_world()
	if !engine.pool_valid(&w.transforms, engine.Handle(_vh_selected_tH)) do return
	clip.copy_hierarchy(engine.scene_copy_subtree(_vh_selected_tH))
}

// Canonical paste-with-undo shared by Hierarchy window and Edit menu.
paste_subtree :: proc(data: []byte, parent: engine.Transform_Handle, name_suffix := "") -> engine.Transform_Handle {
	tH := engine.scene_paste_subtree(data, parent)
	if tH != {} {
		if name_suffix != "" {
			engine._transform_append_name_suffix(tH, name_suffix)
		}
		engine.transform_ensure_unique_name(tH)
		undo.record_create(tH, parent)
	}
	return tH
}

@(private = "file")
_vh_paste_under_selected :: proc() {
	if !clip.has_hierarchy() do return
	target := _vh_selected_tH
	w := engine.ctx_world()
	if target == {} || !engine.pool_valid(&w.transforms, engine.Handle(target)) {
		scene := engine.sm_scene_get_active()
		if scene == nil do return
		target = engine.Transform_Handle(scene.root.handle)
	}
	if result := paste_subtree(clip.paste_hierarchy(), target); result != {} {
		_vh_select_node(result, ping = true)
		_vh_scroll_to_selected = true
	}
}

// Canonical multi-entity duplication with ancestor deduplication, root/nested guards,
// and grouped undo step. Shared by Hierarchy window and Edit menu.
duplicate_handles :: proc(raw_targets: []engine.Transform_Handle, name_suffix := "", allocator := context.temp_allocator) -> []engine.Transform_Handle {
	w := engine.ctx_world()
	if w == nil || len(raw_targets) == 0 do return nil

	valid := make([dynamic]engine.Transform_Handle, 0, len(raw_targets), context.temp_allocator)
	for h in raw_targets {
		if h == {} || !engine.pool_valid(&w.transforms, engine.Handle(h)) do continue
		if handle_is_root(h) || handle_is_nested(h) do continue
		dup_in := false
		for ex in valid do if ex == h { dup_in = true; break }
		if !dup_in do append(&valid, h)
	}
	if len(valid) == 0 do return nil

	top := make([dynamic]engine.Transform_Handle, 0, len(valid), context.temp_allocator)
	for h in valid {
		has_anc := false
		for other in valid {
			if other != h && is_ancestor(other, h) { has_anc = true; break }
		}
		if !has_anc do append(&top, h)
	}

	results := make([dynamic]engine.Transform_Handle, 0, len(top), allocator)
	g := undo.group_begin("Duplicate Selected")
	defer undo.group_end(&g)
	undo.record_selection_snapshot()

	for h in top {
		if !engine.pool_valid(&w.transforms, engine.Handle(h)) do continue
		result := engine.scene_duplicate_subtree(h)
		if result == {} do continue
		if name_suffix != "" {
			engine._transform_append_name_suffix(result, name_suffix)
		}
		engine.transform_ensure_unique_name(result)
		if rt := engine.pool_get(&w.transforms, engine.Handle(result)); rt != nil {
			undo.record_create(result, engine.Transform_Handle(rt.parent.handle))
		}
		append(&results, result)
	}
	if len(results) > 0 {
		undo.group_commit(&g)
		last := results[len(results) - 1]
		engine.inspector_request_selection_batch(results[:])
		engine.inspector_set_selection_all(results[:])
		engine.inspector_set_active_selection(last)
		engine.inspector_set_inspected_selection(last)
		_vh_selected_tH = last
		_vh_scroll_to_selected = true
		if s := engine.sm_scene_get_active(); s != nil {
			s.dirty = true
		}
	}
	return results[:]
}

@(private = "file")
_vh_duplicate_selected :: proc() {
	all_sel := engine.inspector_selection_all()
	if len(all_sel) > 0 {
		_ = duplicate_handles(all_sel)
	} else if _vh_selected_tH != {} {
		one := [1]engine.Transform_Handle{_vh_selected_tH}
		_ = duplicate_handles(one[:])
	}
}
@(private = "file")
_vh_jump_to_by_char :: proc(ch: rune) {
	if len(_vh_nav_list) == 0 do return
	prefix := fmt.tprintf("%c", ch)
	prefix_lower := strings.to_lower(prefix, context.temp_allocator)

	w := engine.ctx_world()
	curr_idx := -1
	for i in 0 ..< len(_vh_nav_list) {
		if _vh_nav_list[i] == _vh_selected_tH {
			curr_idx = i
			break
		}
	}

	nav_count := len(_vh_nav_list)
	start := (curr_idx + 1) % nav_count
	for count := 0; count < nav_count; count += 1 {
		idx := (start + count) % nav_count
		tH := _vh_nav_list[idx]
		t := engine.pool_get(&w.transforms, engine.Handle(tH))
		if t == nil do continue

		name_lower := strings.to_lower(t.name, context.temp_allocator)
		if strings.has_prefix(name_lower, prefix_lower) {
			_vh_select_node(tH, ping = true)
			_vh_scroll_to_selected = true
			return
		}
	}
}

@(private = "file")
_vh_handle_keyboard_shortcuts :: proc() {
	io := im.GetIO()
	if io.WantTextInput do return

	ctrl_down := io.KeyCtrl

	// Note: Delete, F2, Ctrl+C, Ctrl+V, Ctrl+D are routed canonically through Edit menu shortcuts
	// (`hierarchy_menu.odin`) so every shortcut fires once with unified studio/focus guards.

	// 1. Ctrl+Shift+D Separate / Move Selected to New Scene
	if ctrl_down && io.KeyShift && im.IsKeyPressed(.D, false) {
		_vh_open_separate_to_new_scene_modal()
		return
	}

	// 4. Ctrl+A Select All (all visible tree nodes)
	if ctrl_down && im.IsKeyPressed(.A, false) {
		if len(_vh_nav_list) > 0 {
			engine.inspector_request_selection_batch(_vh_nav_list[:])
			engine.inspector_set_selection_all(_vh_nav_list[:])
		}
		return
	}

	// 7. F -> Frame in scene
	if !ctrl_down && im.IsKeyPressed(.F, false) {
		if _vh_selected_tH != {} {
			engine.inspector_request_ping(_vh_selected_tH)
			return
		}
	}

	// 8. Type-Ahead Navigation (A-Z, 0-9)
	if !ctrl_down && !io.KeyAlt {
		for k in im.Key.A ..= im.Key.Z {
			if im.IsKeyPressed(k, false) {
				ch := rune('a' + (int(k) - int(im.Key.A)))
				_vh_jump_to_by_char(ch)
				return
			}
		}
		for k in im.Key._0 ..= im.Key._9 {
			if im.IsKeyPressed(k, false) {
				ch := rune('0' + (int(k) - int(im.Key._0)))
				_vh_jump_to_by_char(ch)
				return
			}
		}
	}

	// 9. Up/Down Arrow Navigation
	if !ctrl_down && !io.KeyAlt && len(_vh_nav_list) > 0 {
		nav_count := len(_vh_nav_list)
		curr_idx := -1
		for i in 0 ..< nav_count {
			if _vh_nav_list[i] == _vh_selected_tH {
				curr_idx = i
				break
			}
		}

		if im.IsKeyPressed(.DownArrow, false) {
			next_idx := (curr_idx + 1) % nav_count if curr_idx != -1 else 0
			_vh_select_node(_vh_nav_list[next_idx], ping = true)
			_vh_scroll_to_selected = true
			return
		}
		if im.IsKeyPressed(.UpArrow, false) {
			prev_idx := (curr_idx - 1 + nav_count) % nav_count if curr_idx != -1 else 0
			_vh_select_node(_vh_nav_list[prev_idx], ping = true)
			_vh_scroll_to_selected = true
			return
		}
	}
}

// ─────────────────────────────────────────────────────────────
// CONTEXT MENU
// ─────────────────────────────────────────────────────────────

@(private = "file")
_vh_draw_context_menu :: proc(tH: engine.Transform_Handle, t: ^engine.Transform, sc: ^engine.Scene = nil) {
	curr_sc := t.scene if t.scene != nil else sc
	badge := _vh_get_badge(t, tH, curr_sc)
	im.TextColoredUnformatted(badge.color, fmt.ctprintf("%s  %s  (%s)", badge.icon, t.name, badge.type_name))
	im.Separator()

	// 0. Jump to Code (Blueprint Studio for `.bodin`, or Odin source / ancestor armature code)
	if is_bp, bp_path, code_key, code_type, has_code := resolve_hierarchy_code_jump_target(t); has_code {
		if is_bp {
			if im.MenuItem(fmt.ctprintf("%s  Open Blueprint Studio (%s)...", icons.ICON_MD_ACCOUNT_TREE, code_type)) {
				file_exp.open_script_in_ide(bp_path, 1)
			}
		} else {
			if im.MenuItem(fmt.ctprintf("%s  Jump to Script Code (%s)...", icons.ICON_MD_CODE, code_type)) {
				inspector.open_component_source(code_key)
			}
		}
		im.Separator()
	} else if arm_key, arm_type, has_arm := _vh_node_find_ancestor_armature_code_key(tH); has_arm {
		if im.MenuItem(fmt.ctprintf("%s  Jump to Armature Code (%s)...", icons.ICON_MD_CODE, arm_type)) {
			inspector.open_component_source(arm_key)
		}
		im.Separator()
	}

	// Nested Scene action (Open Subscene Asset)
	if curr_sc != nil {
		if ns := engine.scene_find_nested_scene_for_host(curr_sc, tH); ns != nil && ns.source_prefab != (engine.Asset_GUID{}) {
			if src_path, ok := engine.asset_db_get_path(uuid.Identifier(ns.source_prefab)); ok {
				if im.MenuItem(fmt.ctprintf("%s  Open Scene Asset (%s)...", icons.ICON_MD_OPEN_IN_NEW, filepath.base(src_path))) {
					_vh_switch_to_scene_path(src_path)
					return
				}
				im.Separator()
			}
		}
	}

	// 1. Godot Visibility Toggle with Undo
	vis_label := "Hide in Scene" if t.is_active else "Show in Scene"
	vis_icon := icons.ICON_MD_VISIBILITY_OFF if t.is_active else icons.ICON_MD_VISIBILITY
	if im.MenuItem(fmt.ctprintf("%s  %s", vis_icon, vis_label)) {
		e := undo.edit_begin(tH, &t.is_active, typeid_of(bool), t.is_active ? "Hide Object" : "Show Object")
		t.is_active = !t.is_active
		undo.edit_end(&e)
		if t.scene != nil do t.scene.dirty = true
	}

	// 2. Lock Toggle
	is_locked := engine.node_is_locked(tH)
	lock_label := "Unlock Object" if is_locked else "Lock Object (Freeze)"
	lock_icon := icons.ICON_MD_LOCK_OPEN if is_locked else icons.ICON_MD_LOCK
	if im.MenuItem(fmt.ctprintf("%s  %s", lock_icon, lock_label)) {
		engine.node_set_locked(tH, !is_locked)
	}

	im.Separator()

	// 3. Add Child Node & Attach Component
	if im.MenuItem(fmt.ctprintf("%s  Add Child Node...", icons.ICON_MD_ADD)) {
		unified_catalog_open_add_node(tH, force_root = false)
		im.CloseCurrentPopup()
	}
	if im.MenuItem(fmt.ctprintf("%s  Add Component to '%s'...", icons.ICON_MD_WIDGETS, t.name)) {
		unified_catalog_open_attach(tH)
		im.CloseCurrentPopup()
	}
	if im.MenuItem(fmt.ctprintf("%s  Instantiate Child Scene...", icons.ICON_MD_PLAY_CIRCLE)) {
		_vh_open_instantiate_modal(force_root = false)
	}

	im.Separator()

	// 4. Duplicate & Separate to New Scene
	if im.MenuItem(fmt.ctprintf("%s  Duplicate (Ctrl+D)", icons.ICON_MD_CONTENT_COPY)) {
		_vh_duplicate_selected()
	}
	if t.parent.handle != {} {
		if im.MenuItem(fmt.ctprintf("%s  Separate / Move Selected to New Scene... (Ctrl+Shift+D)", icons.ICON_MD_OPEN_IN_NEW)) {
			_vh_open_separate_to_new_scene_modal()
		}
	}

	// 5. Copy & Paste
	if im.MenuItem(fmt.ctprintf("%s  Copy (Ctrl+C)", icons.ICON_MD_CONTENT_COPY)) {
		_vh_copy_selected()
	}
	if im.MenuItem(fmt.ctprintf("%s  Paste as Child (Ctrl+V)", icons.ICON_MD_CONTENT_PASTE), nil, false, clip.has_hierarchy()) {
		_vh_paste_under_selected()
	}

	im.Separator()

	// 6. Unreal / Godot Tag Colors
	if im.BeginMenu(fmt.ctprintf("%s  Set Color Tag", icons.ICON_MD_PALETTE)) {
		presets := []struct { name: string, col: [4]f32 }{
			{"Red",          {0.92, 0.25, 0.25, 1.0}},
			{"Orange",       {0.95, 0.55, 0.15, 1.0}},
			{"Amber / Gold", {0.95, 0.78, 0.12, 1.0}},
			{"Green",        {0.18, 0.80, 0.44, 1.0}},
			{"Teal",         {0.12, 0.75, 0.82, 1.0}},
			{"Cyan",         {0.20, 0.85, 0.95, 1.0}},
			{"Blue",         {0.25, 0.55, 0.95, 1.0}},
			{"Purple",       {0.72, 0.40, 0.95, 1.0}},
			{"Pink",         {0.95, 0.35, 0.65, 1.0}},
			{"Slate",        {0.55, 0.65, 0.75, 1.0}},
		}
		for p in presets {
			im.PushStyleColorImVec4(.Text, p.col)
			if im.MenuItem(fmt.ctprintf("%s  %s", icons.ICON_MD_RECORD, p.name)) {
				_vh_node_colors[t.local_id] = p.col
			}
			im.PopStyleColor()
		}
		im.Separator()
		if im.MenuItem(fmt.ctprintf("%s  Reset Color Tag", icons.ICON_MD_REFRESH)) {
			delete_key(&_vh_node_colors, t.local_id)
		}
		im.EndMenu()
	}

	im.Separator()

	// 7. Focus
	if im.MenuItem(fmt.ctprintf("%s  Focus in Scene View (F)", icons.ICON_MD_CENTER_FOCUS)) {
		engine.inspector_request_ping(tH)
	}

	// 8. Rename
	if im.MenuItem(fmt.ctprintf("%s  Rename... (F2)", icons.ICON_MD_EDIT)) {
		_vh_begin_rename(tH)
	}

	// 9. Delete
	if im.MenuItem(fmt.ctprintf("%s  Delete... (Del)", icons.ICON_MD_DELETE)) {
		_vh_delete_selected()
	}
}

// ─────────────────────────────────────────────────────────────
// FILTER MATCHING (DEEP SUBTREE & FUZZY DELIMITER SUPPORT)
// ─────────────────────────────────────────────────────────────

@(private = "package")
_vh_matches_filter :: proc(name: string, query: string) -> bool {
	q := strings.trim_space(query)
	if len(q) == 0 do return true
	pq := engine.prepare_search_query(q)
	name_lower, name_norm := engine.normalize_search_key(name)
	return engine.search_match_cached(name_lower, name_norm, &pq, require_primary_hit = true)
}

@(private = "file")
_vh_has_matching_descendant :: proc(tH: engine.Transform_Handle, sc: ^engine.Scene, query: string) -> bool {
	w := engine.ctx_world()
	t := engine.pool_get(&w.transforms, engine.Handle(tH))
	if t == nil do return false

	curr_sc := t.scene if t.scene != nil else sc

	for child in t.children {
		ch, ok := engine.scene_ref_resolve_transform(curr_sc, child, tH)
		if !ok && engine.pool_valid(&w.transforms, child.handle) {
			ch = engine.Transform_Handle(child.handle)
			ok = true
		}
		if !ok do continue
		ct := engine.pool_get(&w.transforms, engine.Handle(ch))
		if ct == nil do continue

		if _vh_matches_filter(ct.name, query) do return true
		if _vh_has_matching_descendant(ch, curr_sc, query) do return true
	}
	return false
}

// ─────────────────────────────────────────────────────────────
// TREE NODE RECURSIVE DRAW
// ─────────────────────────────────────────────────────────────
@(private = "file")
_vh_draw_root_empty_space_menu :: proc(root_tH: engine.Transform_Handle, root_t: ^engine.Transform, scene: ^engine.Scene) {
	if root_tH != {} && _vh_selected_tH != root_tH {
		_vh_select_node(root_tH)
	}
	root_name := root_t != nil ? root_t.name : "Scene Root"
	im.TextColoredUnformatted({0.35, 0.85, 1.0, 1.0}, fmt.ctprintf("%s  Scene Root (%s)", icons.ICON_MD_ACCOUNT_TREE, root_name))
	im.Separator()

	if im.MenuItem(fmt.ctprintf("%s  Add Node to Root...", icons.ICON_MD_ADD)) {
		unified_catalog_open_add_node(root_tH, force_root = true)
		im.CloseCurrentPopup()
	}

	im.Separator()
	if im.MenuItem(fmt.ctprintf("%s  Paste into Root (Ctrl+V)", icons.ICON_MD_CONTENT_PASTE), nil, false, clip.has_hierarchy()) {
		_vh_select_node(root_tH)
		_vh_paste_under_selected()
	}
	if im.MenuItem(fmt.ctprintf("%s  Collapse All Nodes", icons.ICON_MD_EXPAND_LESS)) {
		_vh_collapse_node_recursive(root_tH, scene)
		_vh_mark_prefs_dirty()
	}
}

@(private = "file")
_vh_collect_flat_rows :: proc(tH: engine.Transform_Handle, sc: ^engine.Scene, filter: string, depth: int = 0) {
	w := engine.ctx_world()
	t := engine.pool_get(&w.transforms, engine.Handle(tH))
	if t == nil do return

	curr_sc := t.scene if t.scene != nil else sc
	has_filter := len(filter) > 0
	matches_self := !has_filter || _vh_matches_filter(t.name, filter)
	has_matching_child := has_filter && _vh_has_matching_descendant(tH, curr_sc, filter)
	if has_filter && !matches_self && !has_matching_child {
		return
	}

	has_children := len(t.children) > 0
	append(&_vh_nav_list, tH)

	node_open := false
	if has_children {
		if _vh_open_nodes == nil {
			_vh_open_nodes = make(map[engine.Local_ID]bool)
		}
		if has_filter && has_matching_child {
			node_open = true
		} else if (tH in _vh_pending_close_nodes) && !has_filter {
			node_open = false
			delete_key(&_vh_pending_close_nodes, tH)
			_vh_open_nodes[t.local_id] = false
		} else if tH in _vh_pending_open_nodes {
			node_open = true
			delete_key(&_vh_pending_open_nodes, tH)
			_vh_open_nodes[t.local_id] = true
		} else if open_state, has_saved := _vh_open_nodes[t.local_id]; has_saved {
			node_open = open_state
		} else {
			node_open = (t.parent.handle == {})
			_vh_open_nodes[t.local_id] = node_open
		}
	}

	append(&_vh_flat_rows, _VH_Flat_Row{
		tH           = tH,
		sc           = curr_sc,
		depth        = depth,
		has_children = has_children,
		is_open      = node_open,
		matches_self = matches_self,
	})

	if node_open && has_children {
		children_copy := make([]engine.Ref, len(t.children), context.temp_allocator)
		copy(children_copy, t.children[:])
		for child in children_copy {
			ch, ok := engine.scene_ref_resolve_transform(curr_sc, child, tH)
			if !ok && engine.pool_valid(&w.transforms, child.handle) {
				ch = engine.Transform_Handle(child.handle)
				ok = true
			}
			if !ok do continue
			_vh_collect_flat_rows(ch, curr_sc, filter, depth + 1)
		}
	}
}

@(private = "file")
_vh_draw_flat_row :: proc(row: ^_VH_Flat_Row, filter: string, row_h: f32) -> (scene_invalidated: bool) {
	w := engine.ctx_world()
	if w == nil do return true
	tH := row.tH
	curr_sc := row.sc
	if curr_sc != nil && !engine.sm_scene_is_loaded(curr_sc) do return true
	t := engine.pool_get(&w.transforms, engine.Handle(tH))
	if t == nil do return false
	depth := row.depth
	has_children := row.has_children
	has_filter := len(filter) > 0
	matches_self := row.matches_self

	p := thm.palette()
	is_sel := engine.inspector_selection_contains(tH) || (tH == _vh_selected_tH) || (engine.inspector_active_selection() == tH)
	badge := _vh_get_badge(t, tH, curr_sc)

	// Custom tag color or adapted semantic badge color (plain GameObjects use clean primary text)
	raw_tag_col, has_tag_col := _vh_node_colors[t.local_id]
	tag_col: im.Vec4
	if has_tag_col {
		tag_col = thm.adapt_badge_color(raw_tag_col)
	} else if fcol, has_fcol := editor_visuals.get_folder_color(t.name); has_fcol {
		tag_col = thm.adapt_badge_color(fcol)
	} else if len(t.components) == 0 && !t.nested_owned && !(curr_sc != nil && tH != {} && engine.scene_hierarchy_transform_is_nested_scene_host(curr_sc, tH)) {
		tag_col = is_sel ? p.text_primary : p.text_secondary
	} else {
		tag_col = thm.adapt_badge_color(badge.color)
	}

	ui_s := max(im.GetFontSize() / 14.0, 0.6)

	im.PushIDInt(i32(engine.Handle(tH).index))
	im.TableNextRow({}, row_h)

	// ── COL 0: TREE NODE, BADGE, AND NAME (LEFT STRETCH COLUMN) ───
	im.TableNextColumn()

	indent_step := im.GetStyle().IndentSpacing
	indent_px := f32(depth) * indent_step
	if indent_px > 0 {
		im.Indent(indent_px)
	}

	row_cursor := im.GetCursorScreenPos()
	col0_max_x := row_cursor.x + im.GetContentRegionAvail().x
	dl := im.GetWindowDrawList()

	// Draw subtle vertical tree hierarchy guide lines for child levels
	if depth > 0 {
		base_x := row_cursor.x - indent_px + 8.0 * ui_s
		guide_col := im.GetColorU32ImVec4(thm.with_alpha(p.border_strong, p.is_light ? 0.55 : 0.42))
		mid_y := row_cursor.y + row_h * 0.48
		for d in 0 ..< depth {
			gx := base_x + f32(d) * indent_step
			im.DrawList_AddLine(dl, {gx, row_cursor.y - 2.0}, {gx, row_cursor.y + row_h - 1.0}, guide_col, 1.0)
		}
		elbow_x := base_x + f32(depth - 1) * indent_step
		im.DrawList_AddLine(dl, {elbow_x, mid_y}, {elbow_x + 7.0 * ui_s, mid_y}, guide_col, 1.0)
	}

	// Highlighted row accent bar on the left when selected
	if is_sel {
		im.DrawList_AddRectFilled(
			dl,
			{row_cursor.x - 2.0, row_cursor.y + 1.5},
			{row_cursor.x + 1.5, row_cursor.y + row_h - 2.5},
			im.GetColorU32ImVec4(p.accent),
			1.5,
		)
	}

	// Ping flash highlight (when Ping / Ref jump targets this transform)
	if _vh_ping_flash_timer > 0.0 && tH == _vh_ping_flash_tH {
		flash_alpha := 0.42 * clamp(_vh_ping_flash_timer / 1.4, 0.0, 1.0)
		im.DrawList_AddRectFilled(
			dl,
			{row_cursor.x - 2.0, row_cursor.y},
			{col0_max_x, row_cursor.y + row_h - 1.0},
			im.GetColorU32ImVec4(thm.with_alpha(p.status_warning, flash_alpha)),
			3.0,
		)
	}

	flags := im.TreeNodeFlags{.OpenOnArrow, .SpanAllColumns, .AllowOverlap, .FramePadding, .NoTreePushOnOpen}
	if !has_children do flags += {.Leaf}
	if is_sel do flags += {.Selected}
	if has_children {
		im.SetNextItemOpen(row.is_open)
	}

	// Dimmed appearance if inactive, warning hue if search match, or adapted tag color
	if !t.is_active {
		im.PushStyleColorImVec4(.Text, p.text_muted)
	} else if has_filter && matches_self {
		im.PushStyleColorImVec4(.Text, p.status_warning)
	} else {
		im.PushStyleColorImVec4(.Text, tag_col)
	}

	im.PushStyleVarImVec2(.FramePadding, {3.0 * ui_s, 2.0 * ui_s})
	node_label := fmt.ctprintf("%s  %s###TN_%d", badge.icon, t.name, engine.Handle(tH).index)
	_ = im.TreeNodeEx(node_label, flags)
	im.PopStyleVar()
	im.PopStyleColor()

	if im.IsItemHovered(im.HoveredFlags_AllowWhenBlockedByPopup) {
		_vh_node_right_clicked_or_hovered = true
	}

	node_toggled := has_children && im.IsItemToggledOpen()
	if node_toggled {
		if _vh_open_nodes == nil {
			_vh_open_nodes = make(map[engine.Local_ID]bool)
		}
		_vh_open_nodes[t.local_id] = !row.is_open
		_vh_mark_prefs_dirty()
	}

	if _vh_scroll_to_ping_tH == tH {
		im.SetScrollHereY(0.5)
		_vh_scroll_to_ping_tH = {}
	} else if _vh_scroll_to_selected && is_sel {
		im.SetScrollHereY()
		_vh_scroll_to_selected = false
	}

	// Click to select (Single, Ctrl+Toggle, Shift+Range, Drag-safe)
	io := im.GetIO()

	if !node_toggled {
		if im.IsItemClicked(.Left) {
			if io.KeyShift {
				_vh_range_pending = tH
				_vh_deferred_toggle_tH = {}
				_vh_deferred_select_tH = {}
			} else if io.KeyCtrl || io.KeySuper {
				if !is_sel {
					_vh_toggle_select_node(tH)
					_vh_deferred_toggle_tH = {}
					_vh_deferred_select_tH = {}
				} else {
					// Already selected: defer toggle-off to mouse release so dragging works
					_vh_deferred_toggle_tH = tH
					_vh_deferred_select_tH = {}
				}
			} else {
				if !is_sel {
					_vh_select_node(tH)
					_vh_deferred_toggle_tH = {}
					_vh_deferred_select_tH = {}
				} else {
					// Already selected: defer single-select collapse to mouse release so dragging works
					_vh_deferred_select_tH = tH
					_vh_deferred_toggle_tH = {}
				}
			}
		}

		if im.IsItemHovered() && im.IsMouseDoubleClicked(.Left) {
			_vh_select_node(tH, ping = true)
		}
	}

	// Right-click context menu (preserve multi-selection if right-clicking already selected item)
	if im.BeginPopupContextItem(fmt.ctprintf("##Ctx_%d", engine.Handle(tH).index)) {
		_vh_node_right_clicked_or_hovered = true
		_vh_ctx_open_tH = tH
		if !engine.inspector_selection_contains(tH) {
			_vh_select_node(tH)
		}
		_vh_draw_context_menu(tH, t, curr_sc)
		im.EndPopup()
		// Context menu actions (Delete, Open Scene Asset, Unload) may synchronously destroy `t` or free `curr_sc`!
		sc_gone := curr_sc != nil && !engine.sm_scene_is_loaded(curr_sc)
		if sc_gone || !engine.pool_valid(&w.transforms, engine.Handle(tH)) {
			if indent_px > 0 {
				im.Unindent(indent_px)
			}
			im.PopID()
			return sc_gone
		}
	}

	// Drag & Drop Source: Reparent node or multiple selected nodes
	if im.BeginDragDropSource({}) {
		_vh_is_dragging = true
		_vh_deferred_toggle_tH = {}
		_vh_deferred_select_tH = {}
		all_sel := engine.inspector_selection_all()
		is_multi := len(all_sel) > 1 && engine.inspector_selection_contains(tH)

		drag_payload: VH_Drag_Payload
		if is_multi {
			drag_payload.count = min(len(all_sel), 64)
			for i in 0 ..< drag_payload.count {
				drag_payload.handles[i] = all_sel[i]
			}
			im.SetDragDropPayload("HAATI_HIERARCHY_NODES", &drag_payload, size_of(VH_Drag_Payload))
			im.TextColoredUnformatted(tag_col, fmt.ctprintf("%s  %s (+%d selected)", badge.icon, t.name, drag_payload.count - 1))
			im.TextDisabled("-> Drop on another node to reparent all selected")
		} else {
			drag_payload.count = 1
			drag_payload.handles[0] = tH
			im.SetDragDropPayload("HAATI_HIERARCHY_NODES", &drag_payload, size_of(VH_Drag_Payload))
			im.TextColoredUnformatted(tag_col, fmt.ctprintf("%s  %s", badge.icon, t.name))
			im.TextDisabled("-> Drop on another node to reparent")
		}
		im.EndDragDropSource()
	}

	// Drag & Drop Target: Accept other nodes or assets from File Explorer
	if im.BeginDragDropTarget() {
		// 1. Reparenting (multi-node or single node, keeping world position)
		if p_nodes := im.AcceptDragDropPayload("HAATI_HIERARCHY_NODES", {}); p_nodes != nil && p_nodes.Data != nil {
			payload := (cast(^VH_Drag_Payload)p_nodes.Data)^
			g := undo.group_begin("Reparent Objects")
			defer undo.group_end(&g)
			undo.record_selection_snapshot()

			reparented := 0
			reparented_handles := make([dynamic]engine.Transform_Handle, context.temp_allocator)
			for i in 0 ..< payload.count {
				dragged_tH := payload.handles[i]
				if dragged_tH == tH || dragged_tH == {} || _vh_is_ancestor(dragged_tH, tH) do continue
				dt := engine.pool_get(&w.transforms, engine.Handle(dragged_tH))
				if dt == nil || dt.nested_owned || !engine.pool_valid(&w.transforms, dt.parent.handle) do continue
				undo.record_reparent_to(dragged_tH, tH)
				append(&reparented_handles, dragged_tH)
				reparented += 1
			}
			if reparented > 0 {
				if curr_sc != nil do curr_sc.dirty = true
				undo.group_commit(&g)
				engine.inspector_request_selection_batch(reparented_handles[:])
				_vh_selected_tH = reparented_handles[len(reparented_handles) - 1]
			}
		}

		// 2. Drop asset from File Explorer (.scene, .mat, .png/.jpg, .fmesh, .glb/.gltf)
		if p_asset := im.AcceptDragDropPayload("ASSET_PATH", {}); p_asset != nil && p_asset.Data != nil {
			asset_path := string(([^]byte)(p_asset.Data)[:p_asset.DataSize])
			_vh_handle_asset_drop_on_node(tH, curr_sc, asset_path)
		}
		im.EndDragDropTarget()
	}

	// Styled colored pill badge on the right of the node label (only drawn when it fits inside Col 0)
	if badge.type_name != "GameObject" || depth == 0 {
		pill_label_str := depth == 0 && badge.type_name == "GameObject" ? "ROOT" : badge.type_name
		pill_cstr := fmt.ctprintf("%s", pill_label_str)
		t_sz := im.CalcTextSize(pill_cstr)
		pill_w := t_sz.x + 10.0 * ui_s
		if im.GetItemRectMax().x + 8.0 * ui_s + pill_w <= col0_max_x - 2.0 {
			im.SameLine(0, 8.0 * ui_s)
			p_pos := im.GetCursorScreenPos()
			pill_min := im.Vec2{p_pos.x, p_pos.y + 1.0}
			pill_max := im.Vec2{p_pos.x + pill_w, p_pos.y + t_sz.y + 3.0 * ui_s}
			p_col := depth == 0 && badge.type_name == "GameObject" ? [4]f32{0.35, 0.78, 1.0, 1.0} : badge.color
			im.DrawList_AddRectFilled(dl, pill_min, pill_max, im.GetColorU32ImVec4({p_col.r, p_col.g, p_col.b, 0.16}), 4.0)
			im.DrawList_AddRect(dl, pill_min, pill_max, im.GetColorU32ImVec4({p_col.r, p_col.g, p_col.b, 0.45}), 4.0, 1.0)
			im.SetCursorScreenPos({p_pos.x + 5.0 * ui_s, p_pos.y + 1.0})
			im.TextColoredUnformatted({p_col.r, p_col.g, p_col.b, 0.92}, pill_cstr)
		}
	}

	if indent_px > 0 {
		im.Unindent(indent_px)
	}

	// ── COL 1: GODOT SCRIPT CODE BUTTON (</>) ─────────────────────
	im.TableNextColumn()
	if is_bp, bp_path, code_key, code_type, has_code := resolve_hierarchy_code_jump_target(t); has_code {
		btn_icon := icons.ICON_MD_ACCOUNT_TREE if is_bp else icons.ICON_MD_CODE
		btn_col  := im.Vec4{0.18, 0.88, 0.96, 1.0} if is_bp else im.Vec4{0.35, 0.85, 0.95, 1.0}
		im.PushStyleColorImVec4(.Button, {0, 0, 0, 0})
		im.PushStyleColorImVec4(.ButtonHovered, {0.20, 0.50, 0.85, 0.45})
		im.PushStyleColorImVec4(.ButtonActive, {0.30, 0.60, 0.95, 0.65})
		im.PushStyleColorImVec4(.Text, btn_col)

		if im.SmallButton(fmt.ctprintf("%s##Code_%d", btn_icon, engine.Handle(tH).index)) {
			if is_bp {
				file_exp.open_script_in_ide(bp_path, 1)
			} else {
				inspector.open_component_source(code_key)
			}
		}
		if im.IsItemHovered(im.HoveredFlags_AllowWhenBlockedByPopup) do _vh_node_right_clicked_or_hovered = true
		im.PopStyleColor(4)

		if im.IsItemHovered() {
			if is_bp {
				res_p, _ := file_exp.resolve_source_file_path(bp_path)
				disp_p := res_p if res_p != "" else bp_path
				widgets.tooltip(fmt.ctprintf("Open Blueprint Studio: %s\n%s", code_type, disp_p))
			} else {
				path, line, _ := inspector.component_source_location(code_key)
				res_p, _ := file_exp.resolve_source_file_path(path)
				disp_p := res_p if res_p != "" else path
				widgets.tooltip(fmt.ctprintf("Jump to Code: %s\n%s:%d", code_type, disp_p, line))
			}
		}
	} else if arm_key, arm_type, has_arm := _vh_node_find_ancestor_armature_code_key(tH); has_arm {
		im.PushStyleColorImVec4(.Button, {0, 0, 0, 0})
		im.PushStyleColorImVec4(.ButtonHovered, {0.20, 0.50, 0.85, 0.35})
		im.PushStyleColorImVec4(.ButtonActive, {0.30, 0.60, 0.95, 0.55})
		im.PushStyleColorImVec4(.Text, {0.45, 0.65, 0.85, 0.60})

		if im.SmallButton(fmt.ctprintf("%s##CodeArm_%d", icons.ICON_MD_CODE, engine.Handle(tH).index)) {
			inspector.open_component_source(arm_key)
		}
		if im.IsItemHovered(im.HoveredFlags_AllowWhenBlockedByPopup) do _vh_node_right_clicked_or_hovered = true
		im.PopStyleColor(4)

		if im.IsItemHovered() {
			path, line, _ := inspector.component_source_location(arm_key)
			res_p, _ := file_exp.resolve_source_file_path(path)
			disp_p := res_p if res_p != "" else path
			widgets.tooltip(fmt.ctprintf("Jump to Armature Code: %s\n%s:%d", arm_type, disp_p, line))
		}
	}

	// ── COL 2: GODOT LOCK TOGGLE (RIGHT-ALIGNED, NEVER INDENTS) ────
	im.TableNextColumn()
	is_locked := engine.node_is_locked(tH)
	is_parent_locked := !is_locked && engine.node_is_locked_in_hierarchy(tH)
	lock_icon := icons.ICON_MD_LOCK if (is_locked || is_parent_locked) else icons.ICON_MD_LOCK_OPEN
	lock_col := im.Vec4{1.0, 0.80, 0.20, 1.0} if is_locked else (im.Vec4{0.90, 0.65, 0.25, 0.70} if is_parent_locked else im.Vec4{0.60, 0.65, 0.75, 0.50})

	im.PushStyleColorImVec4(.Button, {0, 0, 0, 0})
	im.PushStyleColorImVec4(.ButtonHovered, {0.30, 0.35, 0.45, 0.45})
	im.PushStyleColorImVec4(.ButtonActive, {0.40, 0.50, 0.70, 0.65})
	im.PushStyleColorImVec4(.Text, lock_col)

	if im.SmallButton(fmt.ctprintf("%s##Lock_%d", lock_icon, engine.Handle(tH).index)) {
		engine.node_set_locked(tH, !is_locked)
	}
	if im.IsItemHovered(im.HoveredFlags_AllowWhenBlockedByPopup) do _vh_node_right_clicked_or_hovered = true
	im.PopStyleColor(4)

	if is_locked {
		widgets.tooltip("Locked: Frozen and protected against changes (Click to Unlock)")
	} else if is_parent_locked {
		widgets.tooltip("Inherited Lock: Parent node is locked (Click to Lock this node explicitly)")
	} else {
		widgets.tooltip("Unlocked (Click to Lock and Freeze)")
	}

	// ── COL 3: GODOT VISIBILITY EYE TOGGLE (RIGHT-ALIGNED, NEVER INDENTS) ──
	im.TableNextColumn()
	eye_icon := icons.ICON_MD_VISIBILITY if t.is_active else icons.ICON_MD_VISIBILITY_OFF
	eye_col := im.Vec4{0.90, 0.93, 1.0, 0.95} if t.is_active else im.Vec4{0.88, 0.35, 0.35, 0.85}

	im.PushStyleColorImVec4(.Button, {0, 0, 0, 0})
	im.PushStyleColorImVec4(.ButtonHovered, {0.30, 0.35, 0.45, 0.45})
	im.PushStyleColorImVec4(.ButtonActive, {0.40, 0.50, 0.70, 0.65})
	im.PushStyleColorImVec4(.Text, eye_col)

	if im.SmallButton(fmt.ctprintf("%s##Eye_%d", eye_icon, engine.Handle(tH).index)) {
		e := undo.edit_begin(tH, &t.is_active, typeid_of(bool), t.is_active ? "Hide Object" : "Show Object")
		t.is_active = !t.is_active
		undo.edit_end(&e)
		if t.scene != nil do t.scene.dirty = true
	}
	if im.IsItemHovered(im.HoveredFlags_AllowWhenBlockedByPopup) do _vh_node_right_clicked_or_hovered = true
	im.PopStyleColor(4)

	widgets.tooltip(t.is_active ? "Visible in Scene (Click to Hide)" : "Hidden in Scene (Click to Show)")

	im.PopID()
	return false
}

// ─────────────────────────────────────────────────────────────
// MAIN WINDOW ENTRY POINT
// ─────────────────────────────────────────────────────────────

@(editor_window={id="hierarchy", title="Hierarchy", icon="LAYERS", width=380, height=620})
hierarchy_window_draw :: proc() {
	_vh_window_hovered = im.IsWindowHovered(im.HoveredFlags_RootAndChildWindows)
	_vh_window_focused = im.IsWindowFocused(im.FocusedFlags_RootAndChildWindows)
	_vh_hover_frame    = gfx.frame_index + 1

	if _vh_ping_flash_timer > 0.0 {
		_vh_ping_flash_timer = max(0.0, _vh_ping_flash_timer - im.GetIO().DeltaTime)
		if _vh_ping_flash_timer <= 0.0 {
			_vh_ping_flash_tH = {}
		}
	}

	scene := engine.sm_scene_get_active()
	if scene != nil {
		if !engine.application_is_playing() {
			if sm := engine.ctx_scene_manager(); sm != nil && engine.sm_loaded_scene_count() > 1 {
				for i := sm.count - 1; i >= 0; i -= 1 {
					other := sm.loaded[i]
					if other == nil || other == scene do continue
					same_guid := scene.asset_guid != {} && other.asset_guid == scene.asset_guid
					same_path := len(scene.path) > 0 && len(other.path) > 0 &&
					             strings.equal_fold(_vh_to_asset_db_path(scene.path), _vh_to_asset_db_path(other.path))
					if same_guid || same_path {
						undo.purge_scene(undo.get(), other)
						engine.sm_scene_unload(other)
					}
				}
			}
		}
		_vh_restore_scene_state(scene)
	}

	if ping_h, pok := engine.inspector_take_pending_ping(); pok {
		_vh_reveal_ancestors(ping_h)
		_vh_ping_flash_tH = ping_h
		_vh_ping_flash_timer = 1.4
		_vh_scroll_to_ping_tH = ping_h
	}
	if ren_h, rok := engine.hierarchy_take_pending_rename(); rok {
		_vh_begin_rename(ren_h)
	}

	// Sync external selection from editor
	ext_sel := engine.inspector_active_selection()
	if ext_sel != {} {
		if ext_sel != _vh_selected_tH {
			_vh_selected_tH = ext_sel
			_vh_mark_prefs_dirty()
		}
		if _vh_anchor_tH == {} {
			_vh_anchor_tH = ext_sel
		}
	} else {
		all_sel := engine.inspector_selection_all()
		if len(all_sel) == 0 && _vh_restored_scene_session_id != 0 {
			if _vh_selected_tH != {} {
				_vh_selected_tH = {}
				_vh_anchor_tH = {}
				_vh_mark_prefs_dirty()
			}
		}
	}

	// Keyboard shortcuts (Del, F2, Ctrl+C, Ctrl+V, Ctrl+D, A-Z letter jump)
	// Only active when the cursor is hovering Hierarchy so WASD in Scene3D never jumps between objects.
	if im.IsWindowHovered(im.HoveredFlags_RootAndChildWindows) && !im.IsMouseDown(.Right) {
		_vh_handle_keyboard_shortcuts()
	}

	// ── SCENE HEADER BANNER CARD & TOP TOOLBAR ──────────────────
	w := engine.ctx_world()
	root_tH: engine.Transform_Handle = {}
	root_t: ^engine.Transform = nil
	if scene != nil && w != nil && engine.pool_valid(&w.transforms, scene.root.handle) {
		root_tH = engine.Transform_Handle(scene.root.handle)
		root_t  = engine.pool_get(&w.transforms, engine.Handle(root_tH))
	}

	ui_s := max(im.GetFontSize() / 14.0, 0.6)
	fh := im.GetFrameHeight()
	st := im.GetStyle()
	p := thm.palette()
	if scene != nil && root_t != nil {
		dl := im.GetWindowDrawList()
		card_pos := im.GetCursorScreenPos()
		card_w := im.GetContentRegionAvail().x
		pad_x := 6.0 * ui_s
		pad_y := 5.0 * ui_s

		scene_title := len(scene.path) > 0 ? filepath.stem(scene.path) : root_t.name
		switch_vis := fmt.ctprintf("%s  %s  %s", icons.ICON_MD_LAYERS, scene_title, icons.ICON_MD_EXPAND_MORE)
		switch_w := im.CalcTextSize(switch_vis).x + 16.0 * ui_s
		status_txt := scene.dirty ? "* UNSAVED" : "SAVED"
		status_cstr := fmt.ctprintf("[%s]", status_txt)
		status_w := im.CalcTextSize(status_cstr).x + 8.0 * ui_s
		save_w: f32 = (scene.dirty && len(scene.path) > 0) ? (im.CalcTextSize(fmt.ctprintf("%s Save", icons.ICON_MD_SAVE)).x + st.FramePadding.x * 2.0 + 8.0 * ui_s) : 0.0

		root_vis := fmt.ctprintf("%s Root Node", icons.ICON_MD_ADD)
		btn_w := math.ceil(im.CalcTextSize(root_vis).x + st.FramePadding.x * 2.0 + 8.0 * ui_s)
		btn_h := fh

		has_back := false
		prev_path := ""
		back_label: cstring = ""
		back_w: f32 = 0.0
		if _vh_prev_scene_path_len > 0 {
			prev_path = string(_vh_prev_scene_path_buf[:_vh_prev_scene_path_len])
			if !strings.equal_fold(filepath.stem(scene.path), filepath.stem(prev_path)) {
				has_back = true
				prev_stem := filepath.stem(prev_path)
				back_vis := fmt.ctprintf("%s %s", icons.ICON_MD_HISTORY, prev_stem)
				back_label = fmt.ctprintf("%s##VHBackSceneBtn", back_vis)
				back_w = clamp(math.ceil(im.CalcTextSize(back_vis).x + st.FramePadding.x * 2.0 + 8.0 * ui_s), 56.0 * ui_s, 160.0 * ui_s)
			}
		}

		left_total := pad_x + switch_w + status_w + save_w + 10.0 * ui_s
		right_total := btn_w + (has_back ? (back_w + 6.0 * ui_s) : 0.0) + pad_x
		wrap_banner := (left_total + right_total) > card_w
		card_h := wrap_banner ? (btn_h * 2.0 + pad_y * 3.0) : max(btn_h + pad_y * 2.0, 34.0 * ui_s)
		card_max := im.Vec2{card_pos.x + card_w, card_pos.y + card_h}

		im.DrawList_AddRectFilled(dl, card_pos, card_max, im.GetColorU32ImVec4(p.bg_elevated), 6.0)
		im.DrawList_AddRect(dl, card_pos, card_max, im.GetColorU32ImVec4(p.border_subtle), 6.0, 1.0)

		im.SetCursorScreenPos({card_pos.x + pad_x, card_pos.y + pad_y})

		// Interactive 1-click Scene Switcher button on the banner
		im.PushStyleColorImVec4(.Button, p.bg_panel)
		im.PushStyleColorImVec4(.ButtonHovered, p.bg_hover)
		im.PushStyleColorImVec4(.ButtonActive, p.bg_active)
		im.PushStyleColorImVec4(.Text, p.accent)
		im.PushStyleVar(.FrameRounding, 4.0)
		im.PushStyleVarImVec2(.FramePadding, {8.0 * ui_s, st.FramePadding.y})
		if im.Button(fmt.ctprintf("%s##VHSceneSwitchBtn", switch_vis), {0, btn_h}) {
			if len(scene.path) > 0 {
				_vh_record_recent_scene(scene.path)
			}
			_vh_scene_nav_show_new_input = false
			im.OpenPopup("##VHSceneNavigatorPopup")
		}
		im.PopStyleVar(2)
		im.PopStyleColor(4)
		widgets.tooltip(fmt.ctprintf("Active Scene: %s\nClick to switch scenes, browse all project .scene files, or create a new scene", len(scene.path) > 0 ? scene.path : scene_title))

		_vh_draw_scene_navigator_popup(scene)
		// Scene navigator actions may synchronously unload & free `scene`; re-fetch live pointers before use!
		scene = engine.sm_scene_get_active()
		if scene == nil {
			im.SetCursorScreenPos({card_pos.x, card_max.y + 5.0 * ui_s})
			return
		}
		root_tH = engine.Transform_Handle(scene.root.handle)
		root_t  = engine.pool_get(&w.transforms, scene.root.handle)

		im.SameLine(0, 6.0 * ui_s)
		status_col := scene.dirty ? p.status_warning : p.status_success
		status_cstr = scene.dirty ? "● Unsaved" : "✓ Saved"
		im.AlignTextToFramePadding()
		im.TextColoredUnformatted(status_col, status_cstr)

		// 1-click Save button right on the banner when dirty (blocked during Play Mode)
		if scene.dirty && len(scene.path) > 0 && !engine.application_is_playing() {
			im.SameLine(0, 4.0 * ui_s)
			im.PushStyleColorImVec4(.Button, thm.with_alpha(p.status_success, 0.20))
			im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(p.status_success, 0.32))
			im.PushStyleColorImVec4(.ButtonActive, thm.with_alpha(p.status_success, 0.40))
			im.PushStyleVar(.FrameRounding, 3.0)
			if im.SmallButton(fmt.ctprintf("%s Save##VHBannerSave", icons.ICON_MD_SAVE)) {
				engine.scene_save(scene, scene.path)
			}
			im.PopStyleVar()
			im.PopStyleColor(3)
			widgets.tooltip(fmt.ctprintf("Save '%s' (Ctrl+S)", scene.path))
		}

		right_row_y := wrap_banner ? (card_pos.y + pad_y * 2.0 + btn_h) : (card_pos.y + pad_y)
		right_start_x := max(card_pos.x + pad_x, card_max.x - right_total)

		// 1-click [< Back] button to return to the previous scene
		if has_back {
			im.SetCursorScreenPos({right_start_x, right_row_y})
			im.PushStyleColorImVec4(.Button, p.bg_panel)
			im.PushStyleColorImVec4(.ButtonHovered, p.bg_hover)
			im.PushStyleColorImVec4(.ButtonActive, p.bg_active)
			im.PushStyleVar(.FrameRounding, 4.0)
			if im.Button(back_label, {back_w, btn_h}) {
				_vh_switch_to_scene_path(prev_path)
				scene = engine.sm_scene_get_active()
				if scene != nil {
					root_tH = engine.Transform_Handle(scene.root.handle)
					root_t  = engine.pool_get(&w.transforms, scene.root.handle)
				} else {
					root_tH = {}
					root_t  = nil
				}
			}
			im.PopStyleVar()
			im.PopStyleColor(3)
			widgets.tooltip(fmt.ctprintf("Switch back to previous scene:\n%s", prev_path))
		}
		if scene == nil || root_t == nil {
			im.SetCursorScreenPos({card_pos.x, card_max.y + 5.0 * ui_s})
			return
		}

		root_btn_x := has_back ? (right_start_x + back_w + 6.0 * ui_s) : max(card_pos.x + pad_x, card_max.x - btn_w - pad_x)
		im.SetCursorScreenPos({root_btn_x, right_row_y})
		im.PushStyleColorImVec4(.Button, p.accent_soft)
		im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(p.accent, 0.26))
		im.PushStyleColorImVec4(.ButtonActive, thm.with_alpha(p.accent, 0.34))
		im.PushStyleVar(.FrameRounding, 4.0)
		if im.Button(fmt.ctprintf("%s##VHQuickRootAdd", root_vis), {min(btn_w, max(48.0, card_max.x - root_btn_x - pad_x)), btn_h}) {
			_vh_select_node(root_tH)
			unified_catalog_open_add_node(root_tH, force_root = true)
		}
		im.PopStyleVar()
		im.PopStyleColor(3)
		widgets.tooltip("Open Unified Node & Component Catalog to add under Scene Root")

		im.SetCursorScreenPos({card_pos.x, card_max.y + 5.0 * ui_s})
	}

	im.PushStyleVarImVec2(.ItemSpacing, {5.0 * ui_s, 6.0 * ui_s})
	im.PushStyleVar(.FrameRounding, 5.0)

	// [+ Add Node] Primary Button -> opens Unified Catalog directly
	im.PushStyleColorImVec4(.Button, p.accent_soft)
	im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(p.accent, 0.26))
	im.PushStyleColorImVec4(.ButtonActive, thm.with_alpha(p.accent, 0.34))
	im.PushStyleColorImVec4(.Border, thm.with_alpha(p.accent, 0.55))
	im.PushStyleVar(.FrameBorderSize, 1.0)
	if im.Button(fmt.ctprintf("%s  Add Node", icons.ICON_MD_ADD)) {
		unified_catalog_open_add_node(_vh_selected_tH, force_root = false)
	}
	im.PopStyleVar()
	im.PopStyleColor(4)
	widgets.tooltip("Open Unified Node & Component Catalog (bundles, components, testing levels & scripts)")
	im.SameLine()
	can_sep_toolbar := _vh_selected_tH != {} && _vh_selected_tH != root_tH
	if !can_sep_toolbar do im.BeginDisabled()
	if im.Button(fmt.ctprintf("%s->Scene##VHSepToScene", icons.ICON_MD_OPEN_IN_NEW)) {
		_vh_open_separate_to_new_scene_modal()
	}
	if !can_sep_toolbar do im.EndDisabled()
	widgets.tooltip("Separate / Move Selected Object(s) into a brand-new .scene file (Ctrl+Shift+D)")

	im.SameLine()
	if im.Button(fmt.ctprintf("%s##CollapseAll", icons.ICON_MD_EXPAND_LESS)) {
		if sc := engine.sm_scene_get_active(); sc != nil {
			_vh_collapse_node_recursive(engine.Transform_Handle(sc.root.handle), sc)
			_vh_mark_prefs_dirty()
		}
	}
	widgets.tooltip("Collapse All Nodes Recursively")

	// Filter Input with Clear button (wraps cleanly onto its own row if zoomed/narrow!)
	im.SameLine()
	avail_w := im.GetContentRegionAvail().x
	if avail_w < 120.0 * ui_s {
		im.NewLine()
		avail_w = im.GetContentRegionAvail().x
	}
	im.PushStyleColorImVec4(.FrameBg, p.bg_recessed)
	sr_vh := widgets.search_bar(_vh_filter_buf[:], widgets.Search_Bar_Opts{
		id    = "##VHFilter",
		hint  = "Search hierarchy...",
		mode  = .Toolbar,
		width = max(60.0, avail_w),
	})
	filter_str := sr_vh.query
	im.PopStyleColor()

	im.PopStyleVar(2)
	im.Separator()

	// ── SCENE TREE VIEW (TABLE) ────────────────────────────────
	clear(&_vh_nav_list)
	_vh_node_right_clicked_or_hovered = false
	scene = engine.sm_scene_get_active()
	if scene == nil {
		im.TextDisabled("No active scene loaded.")
		return
	}

	if w == nil || !engine.pool_valid(&w.transforms, scene.root.handle) {
		im.TextDisabled("Active scene root not found.")
		return
	}

	root_tH = engine.Transform_Handle(scene.root.handle)
	root_t = engine.pool_get(&w.transforms, engine.Handle(root_tH))
	if root_t == nil {
		im.TextDisabled("Root transform invalid.")
		return
	}

	flags := im.TableFlags_BordersInnerV | im.TableFlags_BordersOuter | im.TableFlags_RowBg | im.TableFlags_Resizable | im.TableFlags_ScrollY
	avail_size := im.GetContentRegionAvail()
	bottom_bar_h := fh + 8.0 * ui_s
	table_h := max(100.0, avail_size.y - bottom_bar_h)

	hdr_icon_w := max(
		im.CalcTextSize(fmt.ctprintf(" %s ", icons.ICON_MD_CODE)).x,
		im.CalcTextSize(fmt.ctprintf(" %s ", icons.ICON_MD_VISIBILITY_OFF)).x,
	)
	btn_icon_w := im.CalcTextSize(icons.ICON_MD_VISIBILITY_OFF).x + st.FramePadding.x * 2.0
	icon_col_w := math.ceil(max(hdr_icon_w, btn_icon_w) + st.CellPadding.x * 2.0 + 6.0 * ui_s)

	im.PushStyleColorImVec4(.TableRowBg, {0, 0, 0, 0})
	im.PushStyleColorImVec4(.TableRowBgAlt, thm.with_alpha(p.bg_elevated, p.is_light ? 0.45 : 0.32))
	im.PushStyleColorImVec4(.Header, p.accent_soft)
	im.PushStyleColorImVec4(.HeaderHovered, thm.with_alpha(p.accent, p.is_light ? 0.20 : 0.26))
	im.PushStyleColorImVec4(.HeaderActive, thm.with_alpha(p.accent, p.is_light ? 0.28 : 0.34))

	table_scene_invalidated := false
	if im.BeginTable("##HierarchyTreeTable", 4, flags, {0, table_h}) {
		im.TableSetupColumn("Scene Hierarchy", {.WidthStretch}, 1.0)
		im.TableSetupColumn(fmt.ctprintf(" %s ##ColCode", icons.ICON_MD_CODE), {.WidthFixed}, icon_col_w)
		im.TableSetupColumn(fmt.ctprintf(" %s ##ColLock", icons.ICON_MD_LOCK), {.WidthFixed}, icon_col_w)
		im.TableSetupColumn(fmt.ctprintf(" %s ##ColVis", icons.ICON_MD_VISIBILITY), {.WidthFixed}, icon_col_w)
		im.TableHeadersRow()

		filter_trimmed := strings.trim_space(filter_str)

		// Flatten expanded/matching rows once and draw only visible viewport rows via ImGuiListClipper
		clear(&_vh_flat_rows)
		_vh_collect_flat_rows(root_tH, scene, filter_trimmed, 0)
		prev_ctx_tH := _vh_ctx_open_tH
		_vh_ctx_open_tH = {}

		row_h := max(im.GetFrameHeight(), math.ceil(23.0 * ui_s))
		clipper := im.ListClipper{ItemsCount = -1}
		im.ListClipper_Begin(&clipper, i32(len(_vh_flat_rows)), row_h)
		if len(_vh_flat_rows) > 0 && (_vh_scroll_to_ping_tH != {} || _vh_scroll_to_selected || prev_ctx_tH != {}) {
			for &row, ri in _vh_flat_rows {
				include := (row.tH == _vh_scroll_to_ping_tH) || (row.tH == prev_ctx_tH)
				if !include && _vh_scroll_to_selected {
					include = engine.inspector_selection_contains(row.tH) || (row.tH == _vh_selected_tH) || (engine.inspector_active_selection() == row.tH)
				}
				if include {
					im.ListClipper_IncludeItemByIndex(&clipper, i32(ri))
				}
			}
		}
		for im.ListClipper_Step(&clipper) {
			if table_scene_invalidated do continue
			for idx in clipper.DisplayStart ..< clipper.DisplayEnd {
				if _vh_draw_flat_row(&_vh_flat_rows[idx], filter_trimmed, row_h) {
					table_scene_invalidated = true
					break
				}
			}
		}

		// Empty-space right-click inside the scrollable table child window (re-validate active scene)
		if !table_scene_invalidated && im.BeginPopupContextWindow("##VHTableEmptyCtx", im.PopupFlags_NoOpenOverItems) {
			if live_sc := engine.sm_scene_get_active(); live_sc != nil {
				live_rH := engine.Transform_Handle(live_sc.root.handle)
				if live_rt := engine.pool_get(&w.transforms, live_sc.root.handle); live_rt != nil {
					_vh_node_right_clicked_or_hovered = true
					_vh_draw_root_empty_space_menu(live_rH, live_rt, live_sc)
				}
			}
			im.EndPopup()
		}

		im.EndTable()
	}
	im.PopStyleColor(5)

	// Re-fetch live scene/root pointers if a row context action switched or unloaded the scene.
	if table_scene_invalidated {
		_vh_deferred_toggle_tH = {}
		_vh_deferred_select_tH = {}
		_vh_range_pending = {}
		scene = engine.sm_scene_get_active()
		if scene == nil {
			_draw_instantiate_scene_modal()
			_draw_separate_to_new_scene_modal()
			_draw_new_odin_component_modal()
			return
		}
		root_tH = engine.Transform_Handle(scene.root.handle)
		root_t  = engine.pool_get(&w.transforms, scene.root.handle)
		if root_t == nil {
			_draw_instantiate_scene_modal()
			_draw_separate_to_new_scene_modal()
			_draw_new_odin_component_modal()
			return
		}
	}

	// Process deferred mouse release on already-selected items (preserves multi-selection drag & drop)
	if im.IsMouseDragging(.Left, 4.0) {
		_vh_is_dragging = true
		_vh_deferred_toggle_tH = {}
		_vh_deferred_select_tH = {}
	}

	if im.IsMouseReleased(.Left) {
		if !_vh_is_dragging && !im.IsMouseDragging(.Left, 4.0) {
			if _vh_deferred_toggle_tH != {} {
				_vh_toggle_select_node(_vh_deferred_toggle_tH)
			} else if _vh_deferred_select_tH != {} {
				_vh_select_node(_vh_deferred_select_tH)
			}
		}
		_vh_deferred_toggle_tH = {}
		_vh_deferred_select_tH = {}
		_vh_is_dragging = false
	}

	// Process deferred Shift-click range selection over complete visual tree
	if _vh_range_pending != {} {
		target := _vh_range_pending
		_vh_range_pending = {}
		_vh_range_select_node(target)
	}

	// Guaranteed empty-space right-click anywhere in Hierarchy (inside table empty space or window background)
	// when not right-clicking on a node: selects Root and opens the Root Add Node popup!
	if im.IsWindowHovered(im.HoveredFlags_RootAndChildWindows) &&
	   im.IsMouseReleased(.Right) &&
	   !_vh_node_right_clicked_or_hovered &&
	   !im.IsPopupOpen("", im.PopupFlags_AnyPopupId) {
		_vh_select_node(root_tH)
		im.OpenPopup("##VHRootEmptySpacePopup")
	}

	if im.BeginPopup("##VHRootEmptySpacePopup") {
		_vh_draw_root_empty_space_menu(root_tH, root_t, scene)
		im.EndPopup()
	}

	if im.BeginPopupContextWindow("##VHBackgroundCtx", im.PopupFlags_NoOpenOverItems) {
		_vh_draw_root_empty_space_menu(root_tH, root_t, scene)
		im.EndPopup()
	}

	// Empty space drop target: reparent to scene root (keep_world = true)
	if im.BeginDragDropTarget() {
		if p_nodes := im.AcceptDragDropPayload("HAATI_HIERARCHY_NODES", {}); p_nodes != nil && p_nodes.Data != nil {
			payload := (cast(^VH_Drag_Payload)p_nodes.Data)^
			g := undo.group_begin("Reparent to Root")
			defer undo.group_end(&g)
			undo.record_selection_snapshot()

			reparented := 0
			reparented_handles := make([dynamic]engine.Transform_Handle, context.temp_allocator)
			for i in 0 ..< payload.count {
				dragged_tH := payload.handles[i]
				dt := engine.pool_get(&w.transforms, engine.Handle(dragged_tH))
				if dt != nil && !dt.nested_owned && dragged_tH != {} && dragged_tH != root_tH && !_vh_is_ancestor(dragged_tH, root_tH) {
					undo.record_reparent_to(dragged_tH, root_tH)
					append(&reparented_handles, dragged_tH)
					reparented += 1
				}
			}
			if reparented > 0 {
				scene.dirty = true
				undo.group_commit(&g)
				engine.inspector_request_selection_batch(reparented_handles[:])
				_vh_selected_tH = reparented_handles[len(reparented_handles) - 1]
			}
		} else if p_asset := im.AcceptDragDropPayload("ASSET_PATH", {}); p_asset != nil && p_asset.Data != nil {
			asset_path := string(([^]byte)(p_asset.Data)[:p_asset.DataSize])
			_vh_handle_asset_drop_on_node(root_tH, scene, asset_path)
		}
		im.EndDragDropTarget()
	}

	// Bottom Status Bar
	im.Separator()
	im.TextDisabledUnformatted(fmt.ctprintf("%s %d nodes", icons.ICON_MD_ACCOUNT_TREE, len(_vh_nav_list)))
	all_sel := engine.inspector_selection_all()
	if len(all_sel) > 1 {
		im.SameLine(0, 14)
		im.TextColoredUnformatted(p.accent, fmt.ctprintf("Selected: %d objects", len(all_sel)))
	} else if _vh_selected_tH != {} && engine.pool_valid(&w.transforms, engine.Handle(_vh_selected_tH)) {
		sel_t := engine.pool_get(&w.transforms, engine.Handle(_vh_selected_tH))
		if sel_t != nil {
			badge := _vh_get_badge(sel_t, _vh_selected_tH, scene)
			im.SameLine(0, 14)
			im.TextColoredUnformatted(thm.adapt_badge_color(badge.color), fmt.ctprintf("%s %s [%s]", badge.icon, sel_t.name, badge.type_name))
		}
	} else {
		im.SameLine(0, 14)
		im.TextDisabled("Right-click empty space to add to Root")
	}

	if scene != nil {
		_vh_tick_save(scene, im.GetIO().DeltaTime)
	}

	_draw_instantiate_scene_modal()
	_draw_separate_to_new_scene_modal()
	_draw_new_odin_component_modal()
}
@(phase={key=engine.Phase.EditorShutdown, mode=Editor})
_vh_hierarchy_window_shutdown :: proc() {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	delete(_vh_nav_list)
	_vh_nav_list = nil
	delete(_vh_node_colors)
	_vh_node_colors = nil
	delete(_vh_open_nodes)
	_vh_open_nodes = nil
	delete(_vh_pending_open_nodes)
	_vh_pending_open_nodes = nil
	delete(_vh_pending_close_nodes)
	_vh_pending_close_nodes = nil
	delete(_vh_flat_rows)
	_vh_flat_rows = nil
	if len(_vh_restored_scene_path) > 0 {
		delete(_vh_restored_scene_path)
		_vh_restored_scene_path = ""
	}
	_vh_restored_scene_session_id = 0
	if len(hierarchy_prefs.last_scene_path) > 0 {
		delete(hierarchy_prefs.last_scene_path)
		hierarchy_prefs.last_scene_path = ""
	}
	for &st in hierarchy_prefs.scenes {
		delete(st.scene_path)
		delete(st.active_name)
		delete(st.expanded_local_ids)
		delete(st.collapsed_local_ids)
	}
	delete(hierarchy_prefs.scenes)
	hierarchy_prefs.scenes = nil
}
