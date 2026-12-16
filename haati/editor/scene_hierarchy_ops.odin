package editor

import engine "../engine"
import hierarchy "haati:editor/hierarchy"
import "undo"

HIERARCHY_DRAG_TYPE :: "HIERARCHY_TRANSFORM"
_HANDLE_NONE :: engine.Transform_Handle{}

Scene_Edit_Frame :: struct {
	path: string,
	guid: engine.Asset_GUID,
}

@(private)
_edit_stack: [dynamic]Scene_Edit_Frame

hierarchy_edit_stack_clear :: proc() {
	for &f in _edit_stack do delete(f.path)
	clear(&_edit_stack)
}

@(private)
_paste_subtree_with_undo :: proc(data: []byte, parent: engine.Transform_Handle, name_suffix := "") -> engine.Transform_Handle {
	return hierarchy.paste_subtree(data, parent, name_suffix)
}

@(private)
_edit_stack_guid_present :: proc(guid: engine.Asset_GUID) -> bool {
	if guid == (engine.Asset_GUID{}) do return false
	cur := engine.sm_scene_get_active()
	if cur != nil && cur.asset_guid == guid do return true
	for f in _edit_stack {
		if f.guid == guid do return true
	}
	return false
}

@(private)
_begin_rename :: proc(tH: engine.Transform_Handle) {
	engine.hierarchy_request_rename(tH)
}

hierarchy_apply_pending_select :: proc() {
	if op, ok := engine.inspector_take_pending_selection_op(); ok {
		#partial switch op.op {
		case .Set:
			sel_scene_only(op.target)
		case .Add:
			sel_scene_add(op.target)
		case .Remove:
			sel_scene_remove(op.target)
		case .Toggle:
			sel_scene_toggle(op.target)
		case .Clear:
			sel_scene_clear()
		case .Replace_Set:
			sel_scene_set(op.targets[:])
		}
	} else if pending, ok := engine.inspector_take_pending_select(); ok {
		sel_scene_only(pending)
	}
}

@(private)
_hierarchy_handle_is_root :: #force_inline proc(tH: engine.Transform_Handle) -> bool {
	return hierarchy.handle_is_root(tH)
}

@(private)
_hierarchy_handle_is_nested :: #force_inline proc(tH: engine.Transform_Handle) -> bool {
	return hierarchy.handle_is_nested(tH)
}

@(private)
_delete_selected :: proc() {
	_ = hierarchy.delete_handles(sel_scene_top_level())
	sel_scene_clear()
}

@(private)
_duplicate_selected :: proc() {
	targets := sel_scene_top_level()
	if len(targets) == 0 {
		targets = engine.inspector_selection_all()
	}
	fallback_one: [1]engine.Transform_Handle
	if len(targets) == 0 {
		if act := engine.inspector_active_selection(); act != {} {
			fallback_one[0] = act
			targets = fallback_one[:]
		}
	}
	results := hierarchy.duplicate_handles(targets, "_copy", context.temp_allocator)
	if len(results) > 0 {
		sel_scene_clear()
		for r in results do sel_scene_add(r)
	}
}

@(private)
_create_empty_parent :: proc(tH: engine.Transform_Handle) {
	w := engine.ctx_world()
	t := engine.pool_get(&w.transforms, engine.Handle(tH))
	if t == nil do return

	sibling_idx := engine.transform_get_sibling_index(tH)
	old_parent := engine.Transform_Handle(t.parent.handle)

	g := undo.group_begin("Create Empty Parent")
	defer undo.group_end(&g)

	new_parent := undo.record_create_child("Transform", old_parent)
	if new_parent == {} do return
	undo.record_reparent_to(new_parent, old_parent, sibling_idx)
	undo.record_reparent_to(tH, new_parent)
	undo.group_commit(&g)

	sel_scene_only(new_parent)
}

@(private)
_is_ancestor :: #force_inline proc(potential_ancestor: engine.Transform_Handle, node: engine.Transform_Handle) -> bool {
	return hierarchy.is_ancestor(potential_ancestor, node)
}

hierarchy_get_selected :: proc() -> engine.Transform_Handle {
	return sel_scene_active()
}

@(menu_item={path="Edit/Toggle Transform Active", order=0, shortcut="Alt+Shift+A"})
hierarchy_toggle_active_menu :: proc() {
	w := engine.ctx_world()
	if w == nil do return
	sel_scene_prune()
	targets := sel_scene_items()
	if len(targets) == 0 do return
	g := undo.group_begin("Toggle Active")
	defer undo.group_end(&g)
	toggled := 0
	for tH in targets {
		t := engine.pool_get(&w.transforms, engine.Handle(tH))
		if t == nil do continue
		e := undo.edit_begin(tH, &t.is_active, typeid_of(bool), "Toggle Active")
		defer undo.edit_end(&e)
		t.is_active = !t.is_active
		toggled += 1
	}
	if toggled > 0 do undo.group_commit(&g)
}

shutdown_hierarchy_views :: proc() {
	hierarchy_edit_stack_clear()
	delete(_edit_stack)
	_edit_stack = nil
	selection_shutdown()
}
