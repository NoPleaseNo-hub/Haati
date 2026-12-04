package editor

import engine "../engine"
import "undo"

HIERARCHY_DRAG_TYPE :: "HIERARCHY_TRANSFORM"
_HANDLE_NONE :: engine.Transform_Handle{}

@(private)
_hierarchy_force_open: engine.Transform_Handle
@(private)
_hierarchy_rename_target: engine.Transform_Handle
@(private)
_hierarchy_rename_just_finished: bool
@(private)
_hierarchy_scroll_to_sel: bool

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
_paste_subtree_with_undo :: proc(data: []byte, parent: engine.Transform_Handle) -> engine.Transform_Handle {
	tH := engine.scene_paste_subtree(data, parent)
	if tH != {} {
		undo.record_create(tH, parent)
	}
	return tH
}

@(private)
_duplicate_with_undo :: proc(tH: engine.Transform_Handle) -> engine.Transform_Handle {
	result := engine.scene_duplicate_subtree(tH)
	if result != {} {
		w := engine.ctx_world()
		t := engine.pool_get(&w.transforms, engine.Handle(result))
		if t != nil {
			undo.record_create(result, engine.Transform_Handle(t.parent.handle))
		}
	}
	return result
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
_hierarchy_open_ancestors :: proc(tH: engine.Transform_Handle) {
	w := engine.ctx_world()
	if w == nil do return
	t := engine.pool_get(&w.transforms, engine.Handle(tH))
	if t == nil do return
	if engine.pool_valid(&w.transforms, t.parent.handle) {
		_hierarchy_force_open = engine.Transform_Handle(t.parent.handle)
	}
}

@(private)
_begin_rename :: proc(tH: engine.Transform_Handle) {
	_hierarchy_rename_target = tH
	engine.hierarchy_request_rename(tH)
}

hierarchy_apply_pending_select :: proc() {
	if op, ok := engine.inspector_take_pending_selection_op(); ok {
		#partial switch op.op {
		case .Set:
			sel_scene_only(op.target)
			_hierarchy_scroll_to_sel = true
			_hierarchy_open_ancestors(op.target)
		case .Add:
			sel_scene_add(op.target)
			_hierarchy_scroll_to_sel = true
			_hierarchy_open_ancestors(op.target)
		case .Remove:
			sel_scene_remove(op.target)
		case .Toggle:
			sel_scene_toggle(op.target)
			_hierarchy_scroll_to_sel = true
			_hierarchy_open_ancestors(op.target)
		case .Clear:
			sel_scene_clear()
		case .Replace_Set:
			sel_scene_set(op.targets[:])
			if len(op.targets) > 0 {
				last := op.targets[len(op.targets) - 1]
				_hierarchy_scroll_to_sel = true
				_hierarchy_open_ancestors(last)
			}
		}
	} else if pending, ok := engine.inspector_take_pending_select(); ok {
		sel_scene_only(pending)
		_hierarchy_scroll_to_sel = true
		_hierarchy_open_ancestors(pending)
	}
}

@(private)
_hierarchy_handle_is_root :: proc(tH: engine.Transform_Handle) -> bool {
	w := engine.ctx_world()
	t := engine.pool_get(&w.transforms, engine.Handle(tH))
	if t == nil do return false
	return !engine.pool_valid(&w.transforms, t.parent.handle)
}

@(private)
_hierarchy_handle_is_nested :: proc(tH: engine.Transform_Handle) -> bool {
	w := engine.ctx_world()
	cur := tH
	for engine.pool_valid(&w.transforms, engine.Handle(cur)) {
		t := engine.pool_get(&w.transforms, engine.Handle(cur))
		if t == nil do break
		if t.nested_owned do return true
		cur = engine.Transform_Handle(t.parent.handle)
	}
	return false
}

@(private)
_nested_removal_target :: proc(tH: engine.Transform_Handle) -> (host: engine.Transform_Handle, obj_lid: engine.Local_ID, scene: ^engine.Scene, ok: bool) {
	w := engine.ctx_world()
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

@(private)
_delete_selected :: proc() {
	targets := sel_scene_top_level()
	w := engine.ctx_world()
	g := undo.group_begin("Delete Selected")
	defer undo.group_end(&g)
	undo.record_selection_snapshot()
	deleted := 0
	for h in targets {
		if !engine.pool_valid(&w.transforms, engine.Handle(h)) do continue
		if _hierarchy_handle_is_root(h) do continue
		nested_host, obj_lid, scene, is_prefab_content := _nested_removal_target(h)
		undo.record_delete(h)
		if is_prefab_content {
			if _, ok := engine.nested_scene_record_object_removed(scene, nested_host, obj_lid); ok {
				undo.record_object_removed_on_instance(scene, nested_host, obj_lid)
			}
		}
		deleted += 1
	}
	if deleted > 0 do undo.group_commit(&g)
	sel_scene_clear()
}

@(private)
_duplicate_selected :: proc() {
	targets := sel_scene_top_level()
	w := engine.ctx_world()
	if w == nil do return

	fallback := make([dynamic]engine.Transform_Handle, 0, 8, context.temp_allocator)
	if len(targets) == 0 {
		cand := engine.inspector_selection_all()
		if len(cand) > 0 {
			for h in cand {
				if !_hierarchy_handle_valid(h) || _hierarchy_handle_is_root(h) || _hierarchy_handle_is_nested(h) do continue
				dup := false
				for ex in fallback do if ex == h { dup = true; break }
				if !dup do append(&fallback, h)
			}
		}
		if len(fallback) == 0 {
			act := engine.inspector_active_selection()
			if _hierarchy_handle_valid(act) && !_hierarchy_handle_is_root(act) && !_hierarchy_handle_is_nested(act) {
				append(&fallback, act)
			}
		}
		if len(fallback) > 1 {
			for i := len(fallback) - 1; i >= 0; i -= 1 {
				h := fallback[i]
				has_anc := false
				for anc in fallback {
					if anc != h && _is_ancestor(anc, h) {
						has_anc = true
						break
					}
				}
				if has_anc do ordered_remove(&fallback, i)
			}
		}
		targets = fallback[:]
	}

	g := undo.group_begin("Duplicate Selected")
	defer undo.group_end(&g)
	undo.record_selection_snapshot()
	results := make([dynamic]engine.Transform_Handle, context.temp_allocator)
	for h in targets {
		if !engine.pool_valid(&w.transforms, engine.Handle(h)) do continue
		if _hierarchy_handle_is_root(h) || _hierarchy_handle_is_nested(h) do continue
		result := _duplicate_with_undo(h)
		if result == {} do continue
		engine._transform_append_name_suffix(result, "_copy")
		engine.transform_ensure_unique_name(result)
		append(&results, result)
	}
	if len(results) > 0 {
		undo.group_commit(&g)
		sel_scene_clear()
		for r in results do sel_scene_add(r)
		engine.inspector_set_selection_all(results[:])
		last_res := results[len(results) - 1]
		engine.inspector_set_active_selection(last_res)
		engine.inspector_set_inspected_selection(last_res)
		if s := engine.sm_scene_get_active(); s != nil {
			s.dirty = true
		}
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
	_hierarchy_force_open = new_parent
}

@(private)
_is_ancestor :: proc(potential_ancestor: engine.Transform_Handle, node: engine.Transform_Handle) -> bool {
	w := engine.ctx_world()
	n := engine.pool_get(&w.transforms, engine.Handle(node))
	if n == nil do return false
	current := n.parent
	for engine.pool_valid(&w.transforms, current.handle) {
		if current.handle == engine.Handle(potential_ancestor) do return true
		ct := engine.pool_get(&w.transforms, current.handle)
		current = ct.parent
	}
	return false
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
