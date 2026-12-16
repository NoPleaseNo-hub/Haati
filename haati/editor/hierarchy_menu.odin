package editor

// Edit-menu selection ops and GameObject create items (Unity's layout). The
// hierarchy context menu is COMPOSED from these registered items via
// menu.draw_menu_sections — the Edit selection band (Cut..Delete) mirrors to
// its top, the GameObject creation band below — never hardcoded entries, so
// plugins extend every section the same way. Actions operate on the scene
// selection: right-click selects the row before the popup opens, so the
// clicked row is the target.

import engine "../engine"
import im "haati:external/odin-imgui"
import clip "clipboard"
import "undo"
import cs "haati:editor/code_studio"
import vs "haati:editor/visual_script"
import hooks "haati:editor/plugin_hooks"
import file_exp "haati:editor/file_explorer"
import hierarchy "haati:editor/hierarchy"
import mat_studio "haati:editor/material_studio"

@(private)
_motion_studio_focused :: #force_inline proc() -> bool {
	return hooks.motion.is_focused != nil && hooks.motion.is_focused()
}

@(private)
_studio_or_graph_owns_shortcuts :: proc() -> bool {
	return file_exp.owns_keyboard_shortcuts() ||
		vs.owns_keyboard_shortcuts() ||
		cs.owns_keyboard_shortcuts() ||
		_motion_studio_focused()
}

// While the CAD Mesh Editor owns Scene3D (and the user has not explicitly focused/hovered Hierarchy),
// Edit -> Delete acts on the edited mesh's vertices / edges / faces instead of deleting the whole object.
@(private)
_mesh_edit_routes_here :: proc() -> bool {
	if hierarchy.hierarchy_is_focused_now() || hierarchy.hierarchy_is_hovered_now() do return false
	return hooks.cad_mesh_editor_owns_viewport()
}

@(private)
_hierarchy_handle_valid :: proc(tH: engine.Transform_Handle) -> bool {
	if tH == _HANDLE_NONE do return false
	w := engine.ctx_world()
	return engine.pool_valid(&w.transforms, engine.Handle(tH))
}

// Target for create/paste actions: the active selected row, or the active
// scene's root when nothing is selected (Unity).
@(private)
_hierarchy_active_or_root :: proc() -> engine.Transform_Handle {
	active := sel_scene_active()
	if _hierarchy_handle_valid(active) do return active
	scene := engine.sm_scene_get_active()
	if scene == nil do return _HANDLE_NONE
	return engine.Transform_Handle(scene.root.handle)
}

// Any selected row that can be moved/duplicated/deleted (not a scene root,
// not inside a nested-scene instance).
// Delete is allowed on prefab-instance content: it records a removed_object on
// the instance (docs/PrefabsSpec.md §4.5), unlike rename/cut/duplicate which have
// no override representation. The scene root is never deletable.
@(private)
_hierarchy_selection_deletable :: proc() -> bool {
	for h in sel_scene_items() {
		if !_hierarchy_handle_valid(h) do continue
		if _hierarchy_handle_is_root(h) do continue
		return true
	}
	return false
}

@(private)
_hierarchy_selection_mutable :: proc() -> bool {
	for h in sel_scene_items() {
		if !_hierarchy_handle_valid(h) do continue
		if _hierarchy_handle_is_root(h) || _hierarchy_handle_is_nested(h) do continue
		return true
	}
	for h in engine.inspector_selection_all() {
		if !_hierarchy_handle_valid(h) do continue
		if _hierarchy_handle_is_root(h) || _hierarchy_handle_is_nested(h) do continue
		return true
	}
	act := engine.inspector_active_selection()
	if _hierarchy_handle_valid(act) && !_hierarchy_handle_is_root(act) && !_hierarchy_handle_is_nested(act) {
		return true
	}
	return false
}

@(private)
_hierarchy_has_selection :: proc() -> bool {
	return _hierarchy_handle_valid(sel_scene_active())
}

// --- Edit: Undo / Redo -------------------------------------------------------
// Enabled during Play too: undo.can_undo/can_redo limit a run to its own steps.

@(private)
_edit_can_undo :: proc() -> bool {
	if cs.code_studio_has_focus() do return cs.code_studio_can_undo()
	if vs.visual_script_has_focus() do return vs.vs_can_undo()
	if mat_studio.mat_editor_has_focus() do return mat_studio.mat_editor_can_undo()
	if _motion_studio_focused() do return hooks.motion.can_undo != nil && hooks.motion.can_undo()
	if hooks.cad_is_in_mode() {
		if hooks.cad.cad_sketch_can_undo != nil && hooks.cad.cad_sketch_can_undo() do return true
	}
	if hooks.cad.mesh_editor_can_undo != nil && hooks.cad.mesh_editor_can_undo() do return true
	s := undo.get()
	return s != nil && undo.can_undo(s)
}

@(private)
_edit_can_redo :: proc() -> bool {
	if cs.code_studio_has_focus() do return cs.code_studio_can_redo()
	if vs.visual_script_has_focus() do return vs.vs_can_redo()
	if mat_studio.mat_editor_has_focus() do return mat_studio.mat_editor_can_redo()
	if _motion_studio_focused() do return hooks.motion.can_redo != nil && hooks.motion.can_redo()
	if hooks.cad_is_in_mode() {
		if hooks.cad.cad_sketch_can_redo != nil && hooks.cad.cad_sketch_can_redo() do return true
	}
	if hooks.cad.mesh_editor_can_redo != nil && hooks.cad.mesh_editor_can_redo() do return true
	s := undo.get()
	return s != nil && undo.can_redo(s)
}

@(menu_item={path="Edit/Undo", order=-100, shortcut="Ctrl+Z", enabled=_edit_can_undo})
edit_undo_menu :: proc() {
	if cs.code_studio_has_focus() {
		cs.code_studio_undo()
		return
	}
	if vs.visual_script_has_focus() {
		vs.vs_undo()
		return
	}
	if mat_studio.mat_editor_has_focus() {
		mat_studio.mat_editor_undo()
		return
	}
	if _motion_studio_focused() {
		if hooks.motion.undo_active != nil do _ = hooks.motion.undo_active()
		return
	}
	if hooks.cad_is_in_mode() {
		if hooks.cad.cad_sketch_can_undo != nil && hooks.cad.cad_sketch_can_undo() {
			if hooks.cad.cad_sketch_undo != nil do hooks.cad.cad_sketch_undo()
			return
		}
	}
	if hooks.cad.mesh_editor_can_undo != nil && hooks.cad.mesh_editor_can_undo() {
		if hooks.cad.mesh_editor_undo != nil do hooks.cad.mesh_editor_undo()
		return
	}
	if s := undo.get(); s != nil && undo.can_undo(s) {
		undo.apply_undo(s)
		return
	}
}

@(menu_item={path="Edit/Redo", order=-99, shortcut="Ctrl+Shift+Z", enabled=_edit_can_redo})
edit_redo_menu :: proc() {
	if cs.code_studio_has_focus() {
		cs.code_studio_redo()
		return
	}
	if vs.visual_script_has_focus() {
		vs.vs_redo()
		return
	}
	if mat_studio.mat_editor_has_focus() {
		mat_studio.mat_editor_redo()
		return
	}
	if _motion_studio_focused() {
		if hooks.motion.redo_active != nil do _ = hooks.motion.redo_active()
		return
	}
	if hooks.cad_is_in_mode() {
		if hooks.cad.cad_sketch_can_redo != nil && hooks.cad.cad_sketch_can_redo() {
			if hooks.cad.cad_sketch_redo != nil do hooks.cad.cad_sketch_redo()
			return
		}
	}
	if hooks.cad.mesh_editor_can_redo != nil && hooks.cad.mesh_editor_can_redo() {
		if hooks.cad.mesh_editor_redo != nil do hooks.cad.mesh_editor_redo()
		return
	}
	if s := undo.get(); s != nil && undo.can_redo(s) {
		undo.apply_redo(s)
		return
	}
}

// --- Edit: selection ops (Cut..Delete band, mirrored to hierarchy popup) -----

// Pending Cut: pasting MOVES this subtree instead of inserting the clipboard
// copy (Unity). Cleared by Copy, invalidated automatically if the object dies.
@(private)
_hierarchy_cut_tH: engine.Transform_Handle

@(private)
_hierarchy_cut_pending :: proc() -> bool {
	return _hierarchy_handle_valid(_hierarchy_cut_tH) &&
		!_hierarchy_handle_is_root(_hierarchy_cut_tH) &&
		!_hierarchy_handle_is_nested(_hierarchy_cut_tH)
}

// --- The Edit menu acts on the selection, wherever it is --------------------------
//
// One selection for the whole editor (selection.odin): while it lives in the
// project, Cut, Copy, Paste, Duplicate, Rename and Delete act on the selected
// files, the same operations the project view's own shortcuts run. Otherwise
// they act on the scene objects, as below.

@(private)
_edit_can_cut :: proc() -> bool {
	if _studio_or_graph_owns_shortcuts() do return false
	return sel_in_project() || _hierarchy_selection_mutable()
}
@(private)
_edit_can_copy :: proc() -> bool {
	if _studio_or_graph_owns_shortcuts() do return false
	return sel_in_project() || _hierarchy_has_selection()
}
@(private)
_edit_can_paste :: proc() -> bool {
	if _studio_or_graph_owns_shortcuts() do return false
	return sel_in_project() ? project_ops_can_paste() : _hierarchy_can_paste()
}
@(private)
_Duplicate_Target :: enum u8 {
	None = 0,
	Scene,
	File_Explorer,
	Legacy_Project,
	Material_Graph,
	Visual_Script,
}

@(private)
_duplicate_handled_frame: i32 = -1

@(private)
_resolve_duplicate_target :: proc() -> _Duplicate_Target {
	if im.GetCurrentContext() != nil {
		if im.GetIO().WantTextInput do return .None
		if im.GetTopMostPopupModal() != nil do return .None
	}
	if cs.owns_keyboard_shortcuts() do return .None
	if hooks.motion.is_focused != nil && hooks.motion.is_focused() do return .None

	// Pass 1: Hovered panel takes precedence so Ctrl+D acts on what the cursor points at.
	if mat_studio.mat_editor_is_hovered_now() {
		return mat_studio.mat_editor_can_duplicate() ? .Material_Graph : .None
	}
	if vs.visual_script_is_hovered_now() {
		return vs.vs_can_duplicate_selected() ? .Visual_Script : .None
	}
	if file_exp.explorer_is_hovered_now() {
		return file_exp.explorer_can_duplicate() ? .File_Explorer : .None
	}
	if _scene_view_is_hovered_now() || _scene_2d_is_hovered_now() || hierarchy.hierarchy_is_hovered_now() {
		return _hierarchy_selection_mutable() ? .Scene : .None
	}

	// Pass 2: Focus / menu-click fallback.
	if mat_studio.mat_editor_has_focus() {
		return mat_studio.mat_editor_can_duplicate() ? .Material_Graph : .None
	}
	if vs.visual_script_has_focus() {
		return vs.vs_can_duplicate_selected() ? .Visual_Script : .None
	}
	if file_exp.explorer_is_active_for_shortcuts() {
		return file_exp.explorer_can_duplicate() ? .File_Explorer : .None
	}
	if sel_in_project() do return .Legacy_Project
	if _hierarchy_selection_mutable() do return .Scene
	return .None
}

@(private)
_edit_can_duplicate :: proc() -> bool {
	return _resolve_duplicate_target() != .None
}
@(private)
_edit_can_rename :: proc() -> bool {
	if _studio_or_graph_owns_shortcuts() do return false
	return sel_in_project() ? _project_selection_renameable() : _hierarchy_can_rename()
}
@(private)
_edit_can_delete :: proc() -> bool {
	if _studio_or_graph_owns_shortcuts() do return false
	if hooks.cad_is_tool_busy() do return false
	if !sel_in_project() && _mesh_edit_routes_here() {
		return hooks.cad.mesh_editor_has_sub_selection != nil && hooks.cad.mesh_editor_has_sub_selection()
	}
	return sel_in_project() || _hierarchy_selection_deletable()
}

@(menu_separator={path="Edit", order=-60})
@(menu_item={path="Edit/Cut", order=-50, shortcut="Ctrl+X", enabled=_edit_can_cut})
hierarchy_cut_menu :: proc() {
	if sel_in_project() {
		project_ops_cut()
		return
	}
	active := sel_scene_active()
	if !_hierarchy_handle_valid(active) do return
	if _hierarchy_handle_is_root(active) || _hierarchy_handle_is_nested(active) do return
	_hierarchy_cut_tH = active
}

@(menu_item={path="Edit/Copy", order=-49, shortcut="Ctrl+C", enabled=_edit_can_copy})
hierarchy_copy_menu :: proc() {
	if sel_in_project() {
		project_ops_copy()
		return
	}
	active := sel_scene_active()
	if !_hierarchy_handle_valid(active) do return
	_hierarchy_cut_tH = _HANDLE_NONE
	clip.copy_hierarchy(engine.scene_copy_subtree(active))
}

@(private)
_hierarchy_can_paste :: proc() -> bool {
	target := _hierarchy_active_or_root()
	if target == _HANDLE_NONE || _hierarchy_handle_is_nested(target) do return false
	if _hierarchy_cut_pending() {
		return target != _hierarchy_cut_tH && !_is_ancestor(_hierarchy_cut_tH, target)
	}
	return clip.has_hierarchy()
}

@(menu_item={path="Edit/Paste", order=-48, shortcut="Ctrl+V", enabled=_edit_can_paste})
hierarchy_paste_menu :: proc() {
	if sel_in_project() {
		project_ops_paste()
		return
	}
	if !_hierarchy_can_paste() do return
	target := _hierarchy_active_or_root()
	// The pasted or moved object becomes the selection. The tracker attaches
	// that to the paste's own undo step, so one undo also restores what was
	// selected before.
	if _hierarchy_cut_pending() {
		undo.record_reparent_to(_hierarchy_cut_tH, target)
		sel_scene_only(_hierarchy_cut_tH)
		_hierarchy_cut_tH = _HANDLE_NONE
	} else {
		result := _paste_subtree_with_undo(clip.paste_hierarchy(), target, "_copy")
		if result != _HANDLE_NONE do sel_scene_only(result)
	}
}

@(menu_item={path="Edit/Duplicate", order=-47, shortcut="Ctrl+D", enabled=_edit_can_duplicate})
hierarchy_duplicate_menu :: proc() {
	if im.GetCurrentContext() != nil {
		_duplicate_handled_frame = im.GetFrameCount()
	}
	switch _resolve_duplicate_target() {
	case .Scene:
		_duplicate_selected()
	case .File_Explorer:
		_ = file_exp.explorer_duplicate_selected()
	case .Legacy_Project:
		project_ops_duplicate()
	case .Material_Graph:
		_ = mat_studio.mat_editor_duplicate_selected()
	case .Visual_Script:
		_ = vs.vs_duplicate_selected_nodes()
	case .None:
	}
}

@(private)
_hierarchy_can_rename :: proc() -> bool {
	active := sel_scene_active()
	return _hierarchy_handle_valid(active) && !_hierarchy_handle_is_nested(active)
}

@(menu_item={path="Edit/Rename", order=-46, shortcut="F2", enabled=_edit_can_rename})
hierarchy_rename_menu :: proc() {
	if sel_in_project() {
		if _project_selection_renameable() do _project_begin_rename_selected()
		return
	}
	if !_hierarchy_can_rename() do return
	_begin_rename(sel_scene_active())
}

@(menu_separator={path="Edit", order=-40})
@(menu_item={path="Edit/Delete", order=-45, shortcut="Delete", enabled=_edit_can_delete})
hierarchy_delete_menu :: proc() {
	if hooks.cad_is_tool_busy() do return
	if !sel_in_project() && _mesh_edit_routes_here() {
		// Never delete the whole object while editing its mesh in Scene3D
		if hooks.cad.mesh_editor_delete_selection != nil {
			hooks.cad.mesh_editor_delete_selection()
		}
		return
	}
	if sel_in_project() {
		project_ops_delete()
		return
	}
	if _hierarchy_cut_tH != _HANDLE_NONE && sel_scene_is(_hierarchy_cut_tH) {
		_hierarchy_cut_tH = _HANDLE_NONE
	}
	_delete_selected()
}

// --- GameObject creation band (shared: menu bar + hierarchy popup) -----------

@(menu_item={path="GameObject/Create Empty", order=-100})
hierarchy_create_empty_menu :: proc() {
	scene := engine.sm_scene_get_active()
	if scene == nil do return
	// What was made becomes the selection, in the create's own undo step
	// (the selection tracker attaches it).
	sel_scene_only(undo.record_create_child("Transform", engine.Transform_Handle(scene.root.handle)))
}

@(private)
// Creating a child under prefab-instance content is representable as an
// added_object, so nested targets are allowed here.
_hierarchy_can_create_child :: proc() -> bool {
	active := sel_scene_active()
	if !_hierarchy_handle_valid(active) do return engine.sm_scene_get_active() != nil
	return true
}

@(menu_item={path="GameObject/Create Empty Child", order=-99, enabled=_hierarchy_can_create_child})
hierarchy_create_empty_child_menu :: proc() {
	parent := _hierarchy_active_or_root()
	if parent == _HANDLE_NONE do return
	// A child under prefab content is an added_object on the instance
	// (docs/PrefabsSpec.md §4.4) — the capture pass picks it up on save.
	sel_scene_only(undo.record_create_child("Transform", parent))
}

@(private)
_hierarchy_can_create_parent :: proc() -> bool {
	active := sel_scene_active()
	return _hierarchy_handle_valid(active) && !_hierarchy_handle_is_root(active) && !_hierarchy_handle_is_nested(active)
}

@(menu_item={path="GameObject/Create Empty Parent", order=-98, enabled=_hierarchy_can_create_parent})
hierarchy_create_empty_parent_menu :: proc() {
	if !_hierarchy_can_create_parent() do return
	_create_empty_parent(sel_scene_active())
}
