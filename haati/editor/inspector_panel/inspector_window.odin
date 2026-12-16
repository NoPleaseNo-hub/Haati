package inspector_panel

// Inspector: entity & asset inspector.
// Features:
// 1. Unified Identity Card: Entity icon, active toggle, instant inline rename, layer/ID badges, and quick scene actions.
// 2. Proportional Transform Widget: Color-coded X (red), Y (green), Z (blue) inputs, quick [R] zero/reset buttons,
//    uniform scale lock [Link], and Local vs World space coordinate toggling.
// 3. Category-Themed Component Cards: Collapsible cards with category colors (Mesh, Physics, Lighting, Control Rig,
//    Audio, Scripts), context menus (Reset, Copy, Move Up, Move Down, Remove), and deep reflected field inspection.
// 4. Quick Add Component Menu: Searchable categorization for 3D Nodes, Physics, Animation, Audio, 2D, and UI.
// 5. Inspector Pin/Lock: Padlock toggle to freeze inspection on a target entity while navigating the viewport.

import "core:c"
import "core:encoding/uuid"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:path/filepath"
import "core:strings"
import im "haati:external/odin-imgui"
import engine "haati:engine"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import "haati:editor/inspector"
import hierarchy "haati:editor/hierarchy"
import file_exp "haati:editor/file_explorer"
import vs "haati:editor/visual_script"
import undo "haati:editor/undo"
import clip "haati:editor/clipboard"

// Canonical Inspector lock state lives in `inspector.is_locked()` / `inspector.set_locked()`.
// `_vi_locked_target` holds the pinned entity when locked onto a scene Transform (empty when locked to an asset).
@(private = "file")
_vi_locked_target: engine.Transform_Handle = {}
@(private = "file")
_vi_render_layer_recursive: bool = true

@(phase={key=engine.Phase.EditorInit, order=5, mode=Editor})
inspector_panel_init_hooks :: proc() {
	hierarchy.on_script_created = _vi_record_created_script
}

// Programmatically pins the Inspector to `tH` through the unified lock state (`inspector.is_locked()`).
inspector_lock_entity :: proc(tH: engine.Transform_Handle) {
	if tH == {} {
		inspector_unlock()
		return
	}
	_vi_locked_target = tH
	inspector.set_locked(true)
}

// Unlocks both entity and asset inspection through the single canonical lock flag.
inspector_unlock :: proc() {
	_vi_locked_target = {}
	inspector.set_locked(false)
}

// Returns the currently pinned entity handle if the Inspector is locked to an entity.
inspector_locked_target :: proc() -> engine.Transform_Handle {
	if !inspector.is_locked() do return {}
	return _vi_locked_target
}

@(private = "file")
_vi_uniform_scale: bool = false
@(private = "file")
_vi_world_space: bool = false
@(private = "file")
_vi_comp_open: map[engine.Handle]bool
@(private = "file")
_vi_rot_mode_quat: bool = false
@(private = "file")
_vi_mark_transform_dirty :: proc(t: ^engine.Transform) {
	if t != nil && t.scene != nil {
		t.scene.dirty = true
	} else if s := engine.sm_scene_get_active(); s != nil {
		s.dirty = true
	}
}

@(private = "file")
_vi_quats_equivalent :: proc(a, b: [4]f32) -> bool {
	// `q` and `-q` represent the exact same 3D orientation (antipodal continuity).
	d := a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w
	return abs(d) >= 0.99999
}

@(private = "file")
_vi_apply_peer_euler_delta :: proc(peers: []inspector.Multi_Peer, old_deg, new_deg: [3]f32, world_space: bool) {
	// Only overwrite the axis(es) that actually changed so multi-selected objects with
	// different initial rotations preserve their untouched Euler axes cleanly!
	dx := abs(new_deg.x - old_deg.x) > 1e-4
	dy := abs(new_deg.y - old_deg.y) > 1e-4
	dz := abs(new_deg.z - old_deg.z) > 1e-4
	if !dx && !dy && !dz do return
	for pr in peers {
		pt := cast(^engine.Transform)pr.base
		if pt == nil do continue
		ph := engine.Transform_Handle(pr.handle)
		pq := world_space ? engine.transform_world_rotation(ph) : pt.rotation
		prad := engine.quat_to_euler_xyz(pq)
		pdeg := [3]f32{prad.x * (180.0 / math.PI), prad.y * (180.0 / math.PI), prad.z * (180.0 / math.PI)}
		if dx do pdeg.x = new_deg.x
		if dy do pdeg.y = new_deg.y
		if dz do pdeg.z = new_deg.z
		new_pq := engine.quat_from_euler_xyz(pdeg.x * (math.PI / 180.0), pdeg.y * (math.PI / 180.0), pdeg.z * (math.PI / 180.0))
		if world_space {
			engine.transform_set_world_rotation(ph, new_pq)
		} else {
			pt.rotation = new_pq
		}
		_vi_mark_transform_dirty(pt)
	}
}

_vi_cached_euler_deg: [3]f32
@(private = "file")
_vi_cached_euler_quat: [4]f32
@(private = "file")
_vi_cached_euler_world: bool = false
@(private = "file")
_vi_cached_euler_owner: engine.Transform_Handle = {}
@(private = "file")
_vi_name_buf: [256]byte
@(private = "file")
_vi_name_owner: engine.Transform_Handle = {}
@(private = "file")
_vi_name_input_active: bool = false

@(phase={key=engine.Phase.EditorShutdown, mode=Editor})
_inspector_window_shutdown :: proc() {
	if _vi_tr_drag_sess.active {
		undo.edit_session_abort(&_vi_tr_drag_sess)
		_vi_tr_drag_owner = {}
	}
	if _vi_comp_open != nil {
		delete(_vi_comp_open)
		_vi_comp_open = nil
	}
	_vi_cached_euler_owner = {}
	_vi_name_owner = {}
	_vi_name_input_active = false
}

@(private = "file")
_vi_transform_open: bool = true
@(private = "file")
_vi_scroll_to_transform: bool = false
@(private = "file")
_vi_scroll_to_comp: engine.Handle = {}
@(private = "file")
_vi_drop_notice_buf: [256]u8
@(private = "file")
_vi_drop_notice_is_err: bool = false
@(private = "file")
_vi_drop_notice_timer: f32 = 0.0

@(private = "file")
_vi_set_drop_notice :: proc(msg: string, is_err: bool) {
	mem.zero(&_vi_drop_notice_buf, len(_vi_drop_notice_buf))
	if len(msg) > 0 {
		copy(_vi_drop_notice_buf[:len(_vi_drop_notice_buf) - 1], msg)
	}
	_vi_drop_notice_is_err = is_err
	_vi_drop_notice_timer  = is_err ? 8.0 : 3.5
}

@(private = "file")
_vi_peek_dragged_script_path :: proc() -> (path: string, is_script: bool) {
	pl := im.GetDragDropPayload()
	if pl == nil || pl.Data == nil || pl.DataSize <= 0 do return "", false
	if !im.Payload_IsDataType(pl, "ASSET_PATH") do return "", false
	raw_p := string(([^]byte)(pl.Data)[:pl.DataSize])
	return raw_p, hierarchy.inspector_can_accept_script_drop(raw_p)
}

@(private = "file")
_vi_handle_script_drop :: proc(tH: engine.Transform_Handle, asset_path: string) {
	attached, err_msg := hierarchy.inspector_attach_dropped_script(tH, asset_path, context.temp_allocator)
	if attached {
		_vi_set_drop_notice(fmt.tprintf("Attached script '%s'", filepath.base(asset_path)), false)
	} else if err_msg != "" {
		_vi_set_drop_notice(err_msg, true)
	}
}

@(private = "file")
_VI_Tr_Drag_Field :: enum {
	None,
	Position,
	Rotation,
	Scale,
}

@(private = "file")
_vi_tr_drag_sess: undo.Edit_Session
@(private = "file")
_vi_tr_drag_field: _VI_Tr_Drag_Field
@(private = "file")
_vi_tr_drag_owner: engine.Transform_Handle

@(private = "file")
_vi_tr_drag_end :: proc() {
	if _vi_tr_drag_sess.active {
		undo.edit_session_end(&_vi_tr_drag_sess)
	}
	_vi_tr_drag_field = .None
	_vi_tr_drag_owner = {}
}

@(private = "file")
_vi_tr_drag_begin :: proc(
	tH:    engine.Transform_Handle,
	t:     ^engine.Transform,
	peers: []inspector.Multi_Peer,
	field: _VI_Tr_Drag_Field,
	label: string,
) {
	if _vi_tr_drag_sess.active && _vi_tr_drag_field == field && _vi_tr_drag_owner == tH {
		return
	}
	_vi_tr_drag_end()
	targets := make([dynamic]undo.Edit_Target, 0, len(peers) + 1, context.temp_allocator)
	switch field {
	case .None:
		return
	case .Position:
		append(&targets, undo.edit_target_transform(tH, &t.position, typeid_of([3]f32)))
		for p in peers {
			if pt := cast(^engine.Transform)p.base; pt != nil {
				append(&targets, undo.edit_target_pooled(p.handle, &pt.position, typeid_of([3]f32)))
			}
		}
	case .Rotation:
		append(&targets, undo.edit_target_transform(tH, &t.rotation, typeid_of([4]f32)))
		for p in peers {
			if pt := cast(^engine.Transform)p.base; pt != nil {
				append(&targets, undo.edit_target_pooled(p.handle, &pt.rotation, typeid_of([4]f32)))
			}
		}
	case .Scale:
		append(&targets, undo.edit_target_transform(tH, &t.scale, typeid_of([3]f32)))
		for p in peers {
			if pt := cast(^engine.Transform)p.base; pt != nil {
				append(&targets, undo.edit_target_pooled(p.handle, &pt.scale, typeid_of([3]f32)))
			}
		}
	}
	_vi_tr_drag_sess  = undo.edit_session_begin(targets[:], label)
	_vi_tr_drag_field = field
	_vi_tr_drag_owner = tH
}

@(private = "file")
_vi_tr_record_override :: proc(t: ^engine.Transform, peers: []inspector.Multi_Peer, field: _VI_Tr_Drag_Field) {
	if t == nil do return
	switch field {
	case .None:
	case .Position:
		inspector.record_nested_override(&t.position, typeid_of([3]f32), "position", true)
		for p in peers {
			if pt := cast(^engine.Transform)p.base; pt != nil {
				inspector.record_peer_override(p, &pt.position, typeid_of([3]f32), "position")
			}
		}
	case .Rotation:
		inspector.record_nested_override(&t.rotation, typeid_of([4]f32), "rotation", true)
		for p in peers {
			if pt := cast(^engine.Transform)p.base; pt != nil {
				inspector.record_peer_override(p, &pt.rotation, typeid_of([4]f32), "rotation")
			}
		}
	case .Scale:
		inspector.record_nested_override(&t.scale, typeid_of([3]f32), "scale", true)
		for p in peers {
			if pt := cast(^engine.Transform)p.base; pt != nil {
				inspector.record_peer_override(p, &pt.scale, typeid_of([3]f32), "scale")
			}
		}
	}
}

@(editor_window={id="inspector", title="Inspector", icon="TUNE", width=420, height=720})
inspector_window :: proc() {
	any_active := im.IsAnyItemActive()
	inspector.field_edit_frame_begin(any_active)
	if _vi_tr_drag_sess.active && !any_active {
		_vi_tr_drag_end()
	}

	im.PushStyleVarImVec2(.WindowPadding, {10, 10})
	defer im.PopStyleVar()

	if im.IsWindowFocused({.RootWindow, .ChildWindows}) && im.GetIO().KeyCtrl && im.IsKeyPressed(.F) {
		inspector.filter_open_and_focus()
	}

	w := engine.ctx_world()
	if w == nil {
		im.TextDisabled("World not initialized")
		return
	}

	// 1. Resolve Target Handle or Asset Mode (single canonical lock: `inspector.is_locked()`)
	hierarchy.on_script_created = _vi_record_created_script
	tH: engine.Transform_Handle = {}
	asset_mode := false
	if inspector.is_locked() {
		if _vi_locked_target != {} {
			if engine.pool_valid(&w.transforms, engine.Handle(_vi_locked_target)) {
				tH = _vi_locked_target
			} else {
				// Pinned entity was deleted — auto-unlock cleanly.
				inspector_unlock()
			}
		} else if inspector.has_selected_asset() {
			asset_mode = true
		}
	}
	if !asset_mode && tH == {} {
		tH = engine.inspector_active_selection()
		if tH == {} {
			if inspector.has_selected_asset() {
				asset_mode = true
			} else {
				tH = engine.inspector_inspected_selection()
				if tH == {} {
					all := engine.inspector_selection_all()
					if len(all) > 0 {
						tH = all[len(all) - 1]
					}
				}
			}
		}
	}

	t: ^engine.Transform = nil
	if !asset_mode && tH != {} && engine.pool_valid(&w.transforms, engine.Handle(tH)) {
		t = engine.pool_get(&w.transforms, engine.Handle(tH))
	}

	_draw_unified_header(t, tH, asset_mode)
	_draw_filter_bar()
	im.Separator()
	im.Spacing()

	if asset_mode {
		_vi_tr_drag_end()
		inspector.draw_selected_asset_inspector()
		return
	}

	if t == nil {
		_vi_tr_drag_end()
		_draw_empty_selection_card()
		return
	}
	if _vi_tr_drag_sess.active && _vi_tr_drag_owner != tH {
		_vi_tr_drag_end()
	}

	sel_all := engine.inspector_selection_all()
	is_multi := !inspector.is_locked() && inspector.multi_selection_editable(sel_all)
	tr_peers: []inspector.Multi_Peer
	if is_multi {
		tr_peers = inspector.multi_transform_peers(tH, sel_all, context.temp_allocator)
	}

	tr_nested_host, tr_nested_lid := inspector.nested_identity_for_transform(tH)
	prev_host := engine.inspector_set_nested_host(tr_nested_host)
	defer engine.inspector_set_nested_host(prev_host)
	prev_lid := engine.inspector_set_nested_local_id(tr_nested_lid)
	defer engine.inspector_set_nested_local_id(prev_lid)

	undo.push_transform_owner(tH)
	defer undo.pop_owner()

	if _vi_drop_notice_timer > 0 {
		_vi_drop_notice_timer = max(_vi_drop_notice_timer - im.GetIO().DeltaTime, f32(0.0))
		if _vi_drop_notice_timer == 0 {
			mem.zero(&_vi_drop_notice_buf, len(_vi_drop_notice_buf))
		}
	}

	drag_path, dragging_script := _vi_peek_dragged_script_path()
	_ = drag_path

	im.BeginGroup()
	// 2. Quick-Jump Component Pills (when 3+ components are attached)
	_draw_component_jump_strip(t)

	// 3. Card-on-Canvas Transform Widget
	transform_drawn := _draw_transform_widget(t, tH, tr_peers)
	if transform_drawn do im.Spacing()

	// 4. Component Cards
	comps_drawn := _draw_components_list(t, tH, sel_all if is_multi else nil)
	if comps_drawn > 0 do im.Spacing()

	if inspector.filter_is_active() && !transform_drawn && comps_drawn == 0 {
		p := thm.palette()
		im.Spacing()
		im.TextColored(p.text_muted, "No properties match the active filter.")
		im.SameLine()
		if im.SmallButton("Clear Filter") {
			inspector.filter_clear_and_close()
		}
		im.Spacing()
	}

	// 5. Add Component Button, Script Drop Zone & Modal
	_draw_add_component_section(t, tH)

	// Remaining vertical fill so dropping a script anywhere in the Inspector window works!
	rem_h := max(im.GetContentRegionAvail().y, 24.0)
	im.Dummy({max(im.GetContentRegionAvail().x, 60.0), rem_h})
	im.EndGroup()

	// Full-Inspector drag-drop target ONLY while dragging a valid script (never steals .mat/.png/.fmesh slots!)
	if dragging_script && im.BeginDragDropTarget() {
		if p_asset := im.AcceptDragDropPayload("ASSET_PATH", {}); p_asset != nil && p_asset.Data != nil && p_asset.DataSize > 0 {
			dropped := string(([^]byte)(p_asset.Data)[:p_asset.DataSize])
			_vi_handle_script_drop(tH, dropped)
		}
		im.EndDragDropTarget()
	}
}

// ─────────────────────────────────────────────────────────────
// UNIFIED TOP HEADER & ON-DEMAND FILTER BAR
// ─────────────────────────────────────────────────────────────

@(private = "file")
_draw_unified_header :: proc(t: ^engine.Transform, tH: engine.Transform_Handle, asset_mode: bool = false) {
	p := thm.palette()
	fs := inspector.filter_state()
	fh := im.GetFrameHeight()
	btn_sz := im.Vec2{fh, fh}

	// Row 1: [Lock] [Active?] [Icon + Entity Name / Asset Title] ... [Filter] [Focus] [Dup] [Del]
	locked := inspector.is_locked()
	lock_icon: cstring = locked ? icons.ICON_MD_LOCK : icons.ICON_MD_LOCK_OPEN
	if locked {
		im.PushStyleColorImVec4(.Button, thm.with_alpha(p.status_warning, 0.24))
		im.PushStyleColorImVec4(.Text, p.status_warning)
	}
	if widgets.icon_button_centered(lock_icon, "##ViLock", btn_sz) {
		next_locked := !locked
		if next_locked {
			_vi_locked_target = asset_mode ? {} : tH
			inspector.set_locked(true)
		} else {
			inspector_unlock()
		}
	}
	if locked do im.PopStyleColor(2)
	widgets.tooltip(locked ? "Locked (click to follow active selection)" : "Unlocked (click to pin Inspector to current target)")

	filter_active := inspector.filter_is_active()
	action_count := t != nil ? 4 : 1
	right_btns_w := f32(action_count) * (btn_sz.x + 3.0) + 2.0

	if t != nil {
		im.SameLine(0, 5)
		is_active := t.is_active
		if im.Checkbox("##ActiveToggle", &is_active) {
			g := undo.group_begin("Toggle Active")
			defer undo.group_end(&g)
			e := undo.edit_begin(tH, &t.is_active, typeid_of(bool), "Toggle Active")
			t.is_active = is_active
			undo.edit_end(&e)
			undo.group_commit(&g)
			if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		}
		widgets.tooltip("Toggle GameObject Active / Enabled")

		badge := _get_component_badge(t.name)
		im.SameLine(0, 4)
		im.TextColoredUnformatted(badge.text_color, badge.icon)
		im.SameLine(0, 5)

		_vi_commit_entity_rename :: proc(owner_h: engine.Transform_Handle, raw_name: string) {
			new_name := strings.trim_space(raw_name)
			if len(new_name) == 0 || owner_h == {} do return
			w_r := engine.ctx_world()
			if w_r == nil do return
			ot := engine.pool_get(&w_r.transforms, engine.Handle(owner_h))
			if ot == nil || new_name == ot.name do return
			g := undo.group_begin("Rename GameObject")
			defer undo.group_end(&g)
			e := undo.edit_begin(owner_h, &ot.name, typeid_of(string), "Rename GameObject")
			delete(ot.name)
			ot.name = strings.clone(new_name)
			engine.transform_ensure_unique_name(owner_h)
			undo.edit_end(&e)
			undo.group_commit(&g)
			if ot.scene != nil {
				ot.scene.dirty = true
			} else if s := engine.sm_scene_get_active(); s != nil {
				s.dirty = true
			}
		}

		if _vi_name_owner != tH {
			if _vi_name_input_active && _vi_name_owner != {} {
				_vi_commit_entity_rename(_vi_name_owner, engine.buf_str(_vi_name_buf[:]))
			}
			_vi_name_owner = tH
			engine.buf_set(_vi_name_buf[:], t.name)
		} else if !_vi_name_input_active && engine.buf_str(_vi_name_buf[:]) != t.name {
			engine.buf_set(_vi_name_buf[:], t.name)
		}

		name_w := max(im.GetContentRegionAvail().x - right_btns_w - 4.0, 60.0)
		im.SetNextItemWidth(name_w)
		buf_cstr := cstring(raw_data(_vi_name_buf[:]))
		enter_commit := im.InputText("##EntityName", buf_cstr, c.size_t(len(_vi_name_buf)), {.EnterReturnsTrue})
		if enter_commit || im.IsItemDeactivatedAfterEdit() {
			_vi_commit_entity_rename(tH, string(buf_cstr))
			engine.buf_set(_vi_name_buf[:], t.name)
		}
		_vi_name_input_active = im.IsItemActive()
		widgets.tooltip("Entity Name (Enter or click away to apply)")
	} else if asset_mode {
		im.SameLine(0, 8)
		im.TextColoredUnformatted(p.accent, fmt.ctprintf("%s  Asset", icons.ICON_MD_DESCRIPTION))
	} else {
		im.SameLine(0, 8)
		im.TextDisabled("Inspector")
	}

	// Right-aligned action icons
	avail_after := im.GetContentRegionAvail().x
	if avail_after > right_btns_w {
		im.SameLine(im.GetCursorPosX() + avail_after - right_btns_w)
	} else {
		im.SameLine()
	}

	filter_btn_active := fs.open || filter_active
	if filter_btn_active {
		im.PushStyleColorImVec4(.Button, p.accent_soft)
		im.PushStyleColorImVec4(.Text, p.accent)
	}
	if widgets.icon_button_centered(icons.ICON_MD_SEARCH, "##ViFilterBtn", btn_sz) {
		if fs.open && !filter_active {
			inspector.filter_clear_and_close()
		} else {
			inspector.filter_open_and_focus()
		}
	}
	if filter_btn_active do im.PopStyleColor(2)
	widgets.tooltip("Filter properties & Blueprint variables (Ctrl+F)")

	if t != nil {
		im.SameLine(0, 3)
		if widgets.icon_button_centered(icons.ICON_MD_CENTER_FOCUS, "##ViFocus", btn_sz) {
			engine.inspector_request_ping(tH)
		}
		widgets.tooltip("Focus in Scene (F)")

		im.SameLine(0, 3)
		if widgets.icon_button_centered(icons.ICON_MD_CONTENT_COPY, "##ViDup", btn_sz) {
			targets := [1]engine.Transform_Handle{tH}
			if dups := hierarchy.duplicate_handles(targets[:]); len(dups) > 0 {
				hierarchy._vh_select_node(dups[0], true)
			}
		}
		widgets.tooltip("Duplicate Object (Ctrl+D)")

		im.SameLine(0, 3)
		if widgets.icon_button_centered(icons.ICON_MD_DELETE, "##ViDel", btn_sz) {
			targets := [1]engine.Transform_Handle{tH}
			hierarchy._vh_delete_handles(targets[:])
		}
		widgets.tooltip("Delete Object (Del)")

		// Row 2: Render Layer, Local ID, Active 3D Vector Pins clear badge, Collapse/Expand All
		im.SetNextItemWidth(104)
		cur_layer_name := strings.clone_to_cstring(engine.render_layer_name(t.render_layer), context.temp_allocator)
		if im.BeginCombo("##VIRenderLayer", cur_layer_name) {
			im.Checkbox("Apply Recursively to Children", &_vi_render_layer_recursive)
			widgets.tooltip("When checked, changing this node's Render Layer also assigns the same layer to all child nodes below it.")
			im.Separator()
			for def in engine.RENDER_LAYER_DEFS {
				is_sel := t.render_layer == def.mask
				if im.Selectable(strings.clone_to_cstring(def.name, context.temp_allocator), is_sel) {
					if _vi_render_layer_recursive {
						w_rl := engine.ctx_world()
						rl_targets := make([dynamic]undo.Edit_Target, 0, 16, context.temp_allocator)
						_collect_rl_targets :: proc(w_cur: ^engine.World, h: engine.Transform_Handle, out: ^[dynamic]undo.Edit_Target) {
							if w_cur == nil do return
							tr := engine.pool_get(&w_cur.transforms, engine.Handle(h))
							if tr == nil do return
							append(out, undo.edit_target_pooled(engine.Handle(h), &tr.render_layer, typeid_of(u32)))
							for ch in tr.children {
								_collect_rl_targets(w_cur, engine.Transform_Handle(ch.handle), out)
							}
						}
						_collect_rl_targets(w_rl, tH, &rl_targets)
						sess := undo.edit_session_begin(rl_targets[:], "Set Render Layer (Recursive)")
						engine.transform_set_render_layer_recursive(tH, def.mask)
						undo.edit_session_end(&sess)
					} else {
						e := undo.edit_begin(tH, &t.render_layer, typeid_of(u32), "Set Render Layer")
						t.render_layer = def.mask
						undo.edit_end(&e)
						if t.scene != nil do t.scene.dirty = true
					}
				}
			}
			im.EndCombo()
		}
		widgets.tooltip(
			"Visual Culling Layer (matched against Camera.render_layer_mask).\n" +
			"• Cameras only draw Mesh / Sprite / UI nodes whose Render Layer bit is enabled on that Camera.\n" +
			"• Recursive by default (toggleable inside the dropdown).",
		)

		im.SameLine(0, 6)
		im.TextDisabledUnformatted(fmt.ctprintf("#%d", t.local_id))

		if pin_cnt := inspector.vec3_gizmo_count_for_entity(tH); pin_cnt > 0 {
			im.SameLine(0, 8)
			im.PushStyleColorImVec4(.Button, p.accent_soft)
			im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(p.accent, 0.35))
			im.PushStyleColorImVec4(.Text, p.accent)
			if im.SmallButton(fmt.ctprintf("%s %d %s##ClearVecPins", icons.ICON_MD_DIAMOND, pin_cnt, icons.ICON_MD_CLOSE)) {
				inspector.vec3_gizmo_clear_for_entity(tH)
			}
			im.PopStyleColor(3)
			widgets.tooltip("Clear all active 3D Vector Diamond Gizmos on this entity")
		}

		if len(t.components) >= 3 {
			collapse_w := f32(52)
			avail_r2 := im.GetContentRegionAvail().x
			if avail_r2 > collapse_w {
				im.SameLine(im.GetCursorPosX() + avail_r2 - collapse_w)
			} else {
				im.SameLine()
			}
			if im.SmallButton(fmt.ctprintf("%s##CollapseAll", icons.ICON_MD_EXPAND_LESS)) {
				_vi_transform_open = false
				for &c in t.components do _vi_comp_open[c.handle] = false
			}
			widgets.tooltip("Collapse all component cards")
			im.SameLine(0, 2)
			if im.SmallButton(fmt.ctprintf("%s##ExpandAll", icons.ICON_MD_EXPAND_MORE)) {
				_vi_transform_open = true
				for &c in t.components do _vi_comp_open[c.handle] = true
			}
			widgets.tooltip("Expand all component cards")
		}
	}
}

@(private = "file")
_draw_filter_bar :: proc() {
	fs := inspector.filter_state()
	if !fs.open && !inspector.filter_is_active() do return

	p := thm.palette()
	im.Spacing()
	mod_w := f32(72)
	close_w := f32(26)
	input_w := max(im.GetContentRegionAvail().x - mod_w - close_w - 8.0, 80.0)

	if fs.focus_pending {
		im.SetKeyboardFocusHere()
		fs.focus_pending = false
	}
	im.SetNextItemWidth(input_w)
	im.InputTextWithHint("##ViPropFilter", "Filter properties & variables...", cstring(raw_data(fs.query_buf[:])), c.size_t(len(fs.query_buf)))
	if im.IsItemFocused() && im.IsKeyPressed(.Escape) {
		inspector.filter_clear_and_close()
		return
	}

	im.SameLine(0, 4)
	if fs.modified_only {
		im.PushStyleColorImVec4(.Button, p.accent)
		im.PushStyleColorImVec4(.ButtonHovered, p.accent_hover)
		im.PushStyleColorImVec4(.Text, {1, 1, 1, 1})
	} else {
		im.PushStyleColorImVec4(.Button, p.bg_elevated)
		im.PushStyleColorImVec4(.ButtonHovered, p.bg_hover)
		im.PushStyleColorImVec4(.Text, p.text_secondary)
	}
	if im.Button("Modified##ViModOnly", {mod_w, 0}) {
		fs.modified_only = !fs.modified_only
	}
	im.PopStyleColor(3)
	widgets.tooltip("Show only properties modified from component / Blueprint defaults")

	im.SameLine(0, 4)
	if im.Button(fmt.ctprintf("%s##ViFilterClose", icons.ICON_MD_CLOSE), {close_w, 0}) {
		inspector.filter_clear_and_close()
	}
	widgets.tooltip("Clear & close filter (Esc)")
}

@(private = "file")
_draw_component_jump_strip :: proc(t: ^engine.Transform) {
	if t == nil || len(t.components) < 3 || inspector.filter_is_active() do return
	w := engine.ctx_world()
	if w == nil do return
	p := thm.palette()

	im.PushStyleVarImVec2(.FramePadding, {6, 2})
	im.PushStyleVar(.FrameRounding, 10.0)
	defer im.PopStyleVar(2)

	max_x := im.GetWindowPos().x + im.GetWindowWidth() - im.GetStyle().WindowPadding.x
	line_has := false

	draw_pill :: proc(label: cstring, accent: im.Vec4, p: thm.Theme_Palette, max_x: f32, line_has: ^bool) -> bool {
		pill_w := im.CalcTextSize(label, nil, true).x + 14.0
		if line_has^ {
			last_x := im.GetItemRectMax().x
			if last_x + 4.0 + pill_w <= max_x {
				im.SameLine(0, 4)
			}
		}
		line_has^ = true
		im.PushStyleColorImVec4(.Button, thm.lerp_col(p.bg_elevated, accent, 0.14))
		im.PushStyleColorImVec4(.ButtonHovered, thm.lerp_col(p.bg_elevated, accent, 0.28))
		im.PushStyleColorImVec4(.Text, accent)
		clicked := im.SmallButton(label)
		im.PopStyleColor(3)
		return clicked
	}

	if draw_pill("Transform##JumpTr", p.accent, p, max_x, &line_has) {
		_vi_transform_open = true
		_vi_scroll_to_transform = true
	}

	for &comp in t.components {
		if comp.handle.type_key == engine.INVALID_TYPE_KEY do continue
		tid := engine.get_typeid_by_type_key(comp.handle.type_key)
		if tid == nil do continue
		pComp := engine.world_pool_get(w, comp.handle)
		if pComp == nil do continue
		type_name := fmt.tprintf("%v", tid)
		badge := _get_component_badge(type_name)
		short_nm := type_name
		if comp.handle.type_key == .VisualScriptRunner {
			if vsr := cast(^engine.VisualScriptRunner)pComp; vsr != nil && vsr.graph_path != "" {
				base_nm := vsr.graph_path
				if sl := strings.last_index_any(base_nm, "/\\"); sl >= 0 && sl + 1 < len(base_nm) {
					base_nm = base_nm[sl + 1:]
				}
				stem := strings.trim_suffix(base_nm, ".bodin")
				if stem != "" do short_nm = fmt.tprintf("BP: %s", stem)
			}
		}
		if draw_pill(fmt.ctprintf("%s##Jump_%v_%v", short_nm, comp.handle.type_key, comp.handle.index), badge.text_color, p, max_x, &line_has) {
			_vi_comp_open[comp.handle] = true
			_vi_scroll_to_comp = comp.handle
		}
	}
	im.Spacing()
}

@(private = "file")
_begin_inspector_card :: proc() -> (dl: ^im.DrawList, card_min: im.Vec2) {
	dl = im.GetWindowDrawList()
	card_min = im.GetCursorScreenPos()
	im.DrawList_ChannelsSplit(dl, 2)
	im.DrawList_ChannelsSetCurrent(dl, 1)
	return
}

@(private = "file")
_end_inspector_card :: proc(dl: ^im.DrawList, card_min: im.Vec2, accent: im.Vec4, body_open: bool) {
	p := thm.palette()
	im.DrawList_ChannelsSetCurrent(dl, 0)
	card_w := max(im.GetContentRegionAvail().x, 40.0)
	end_y := body_open ? (im.GetCursorScreenPos().y + 2.0) : im.GetItemRectMax().y
	card_max := im.Vec2{card_min.x + card_w, max(end_y, card_min.y + 4.0)}
	if body_open {
		card_bg := thm.lerp_col(p.bg_panel, p.bg_elevated, p.is_light ? 0.45 : 0.52)
		im.DrawList_AddRectFilled(dl, card_min, card_max, im.GetColorU32ImVec4(card_bg), 5.0)
		im.DrawList_AddRect(dl, card_min, card_max, im.GetColorU32ImVec4(thm.with_alpha(p.border_subtle, 0.72)), 5.0, 1.0)
	}
	im.DrawList_AddRectFilled(
		dl,
		{card_min.x, card_min.y + 3},
		{card_min.x + 2.5, card_max.y - 3},
		im.GetColorU32ImVec4(accent),
		1.5,
	)
	im.DrawList_ChannelsMerge(dl)
}

// ─────────────────────────────────────────────────────────────
// EMPTY PLACEHOLDER
// ─────────────────────────────────────────────────────────────

@(private = "file")
_draw_empty_selection_card :: proc() {
	p := thm.palette()
	im.Spacing()
	im.Spacing()
	center_x := im.GetWindowWidth() * 0.5

	im.SetCursorPosX(center_x - 30)
	im.TextColoredUnformatted(p.text_muted, fmt.ctprintf("%s", icons.ICON_MD_TUNE))

	im.Spacing()
	t1_w := im.CalcTextSize("No GameObject Selected").x
	im.SetCursorPosX(center_x - t1_w * 0.5)
	im.TextColored(p.text_secondary, "No GameObject Selected")

	im.Spacing()
	im.TextWrapped("Select an object in the Scene Viewport or Hierarchy to inspect its properties.")

	im.Spacing()
	im.Separator()
	im.Spacing()

	im.TextDisabled("Quick Creation:")
	if im.Button(fmt.ctprintf("%s  Create Empty Node", icons.ICON_MD_ADD), {-1, 30}) {
		s := engine.sm_scene_get_active()
		parentH := s != nil ? engine.Transform_Handle(s.root.handle) : {}
		g := undo.group_begin("Create Empty Node")
		defer undo.group_end(&g)
		undo.record_selection_snapshot()
		h := engine.transform_new("GameObject", parentH)
		if h != {} {
			engine.transform_ensure_unique_name(h)
			undo.record_create(h, parentH)
			if s != nil do s.dirty = true
			undo.group_commit(&g)
			hierarchy._vh_select_node(h, true)
		}
	}
}

// ─────────────────────────────────────────────────────────────
// SEGMENTED TRANSFORM CARD
// ─────────────────────────────────────────────────────────────

@(private = "file")
_draw_segmented_pill_pair :: proc(
	left_lbl:  cstring,
	right_lbl: cstring,
	is_right:  bool,
	p:         thm.Theme_Palette,
) -> (pick_left, pick_right: bool) {
	im.PushStyleVarImVec2(.FramePadding, {6, 1})
	im.PushStyleVar(.FrameRounding, 3.0)
	defer im.PopStyleVar(2)

	if !is_right {
		im.PushStyleColorImVec4(.Button, p.accent)
		im.PushStyleColorImVec4(.ButtonHovered, p.accent_hover)
		im.PushStyleColorImVec4(.Text, {1, 1, 1, 1})
	} else {
		im.PushStyleColorImVec4(.Button, p.bg_elevated)
		im.PushStyleColorImVec4(.ButtonHovered, p.bg_hover)
		im.PushStyleColorImVec4(.Text, p.text_secondary)
	}
	pick_left = im.SmallButton(left_lbl)
	im.PopStyleColor(3)

	im.SameLine(0, 1)

	if is_right {
		im.PushStyleColorImVec4(.Button, p.accent)
		im.PushStyleColorImVec4(.ButtonHovered, p.accent_hover)
		im.PushStyleColorImVec4(.Text, {1, 1, 1, 1})
	} else {
		im.PushStyleColorImVec4(.Button, p.bg_elevated)
		im.PushStyleColorImVec4(.ButtonHovered, p.bg_hover)
		im.PushStyleColorImVec4(.Text, p.text_secondary)
	}
	pick_right = im.SmallButton(right_lbl)
	im.PopStyleColor(3)
	return
}

@(private = "file")
_draw_colored_axis_badge :: proc(axis: cstring, bg_col: [4]f32) -> bool {
	im.PushStyleColorImVec4(im.Col.Button, bg_col)
	im.PushStyleColorImVec4(im.Col.ButtonHovered, {min(1.0, bg_col.r * 1.2), min(1.0, bg_col.g * 1.2), min(1.0, bg_col.b * 1.2), 1.0})
	ui_s := max(im.GetFontSize() / 14.0, 0.6)
	fh := im.GetFrameHeight()
	im.PushStyleColorImVec4(im.Col.ButtonActive, {bg_col.r * 0.8, bg_col.g * 0.8, bg_col.b * 0.8, 1.0})
	im.PushStyleColorImVec4(im.Col.Text, {1.0, 1.0, 1.0, 1.0})
	clicked := im.Button(axis, {math.ceil(max(18.0 * ui_s, fh * 0.80)), fh})
	im.PopStyleColor(4)
	return clicked
}

@(private = "file")
_draw_transform_widget :: proc(t: ^engine.Transform, tH: engine.Transform_Handle, peers: []inspector.Multi_Peer) -> bool {
	p := thm.palette()
	pos_mod := abs(t.position.x) > 1e-5 || abs(t.position.y) > 1e-5 || abs(t.position.z) > 1e-5
	q_id := engine.QUAT_IDENTITY
	rot_mod := abs(t.rotation.x - q_id.x) > 1e-5 || abs(t.rotation.y - q_id.y) > 1e-5 || abs(t.rotation.z - q_id.z) > 1e-5 || abs(t.rotation.w - q_id.w) > 1e-5
	scl_mod := abs(t.scale.x - 1) > 1e-5 || abs(t.scale.y - 1) > 1e-5 || abs(t.scale.z - 1) > 1e-5

	show_pos := !inspector.filter_is_active() || inspector.filter_matches("position", "Position", "Transform", pos_mod)
	show_rot := !inspector.filter_is_active() || inspector.filter_matches("rotation", "Rotation", "Transform", rot_mod)
	show_scl := !inspector.filter_is_active() || inspector.filter_matches("scale", "Scale", "Transform", scl_mod)
	if !show_pos && !show_rot && !show_scl {
		return false
	}

	if _vi_scroll_to_transform {
		im.SetScrollHereY(0.15)
		_vi_scroll_to_transform = false
		_vi_transform_open = true
	}

	dl, card_min := _begin_inspector_card()

	im.PushStyleColorImVec4(im.Col.Header, thm.lerp_col(p.bg_elevated, p.accent, p.is_light ? 0.06 : 0.08))
	im.PushStyleColorImVec4(im.Col.HeaderHovered, p.bg_hover)
	im.PushStyleColorImVec4(im.Col.HeaderActive, p.bg_active)

	want_open := inspector.filter_is_active() ? true : _vi_transform_open
	im.SetNextItemOpen(want_open)
	open := im.CollapsingHeader(fmt.ctprintf("%s  Transform", icons.ICON_MD_OPEN_WITH), {.DefaultOpen, .AllowOverlap})
	im.PopStyleColor(3)

	// Inline segmented pills [Local|World] and [Euler|Quat] right-aligned in the Transform header bar.
	tw := engine.transform_world(tH)
	pill_block_w := f32(174)
	avail_hdr := im.GetContentRegionAvail().x
	header_btn_hit := false
	if avail_hdr > pill_block_w {
		im.SameLine(im.GetCursorPosX() + avail_hdr - pill_block_w)
		l_hit, w_hit := _draw_segmented_pill_pair("Local##Spc", "World##Spc", _vi_world_space, p)
		if l_hit { _vi_world_space = false; header_btn_hit = true }
		if w_hit { _vi_world_space = true;  header_btn_hit = true }
		im.SameLine(0, 6)
		e_hit, q_hit := _draw_segmented_pill_pair("Euler##RotM", "Quat##RotM", _vi_rot_mode_quat, p)
		if e_hit {
			header_btn_hit = true
			if _vi_rot_mode_quat {
				_vi_rot_mode_quat = false
				curr_q := _vi_world_space ? tw.rotation : t.rotation
				rad := engine.quat_to_euler_xyz(curr_q)
				_vi_cached_euler_deg = {rad.x * (180.0 / math.PI), rad.y * (180.0 / math.PI), rad.z * (180.0 / math.PI)}
			}
		}
		if q_hit { _vi_rot_mode_quat = true; header_btn_hit = true }
	}
	if !inspector.filter_is_active() {
		if header_btn_hit {
			open = want_open
		}
		_vi_transform_open = open
	}

	if !open {
		_end_inspector_card(dl, card_min, p.accent, false)
		return true
	}

	ui_s := max(im.GetFontSize() / 14.0, 0.6)
	fh := im.GetFrameHeight()
	badge_w := math.ceil(max(18.0 * ui_s, fh * 0.80))
	icon_btn_sz := im.Vec2{fh, fh}
	lbl_x := math.ceil(max(62.0 * ui_s, im.CalcTextSize("Position").x + 12.0 * ui_s))
	link_x := lbl_x + fh + math.ceil(4.0 * ui_s)
	X_OFFSET := link_x + fh + math.ceil(6.0 * ui_s)
	three_badges_pad := (badge_w + 2.0 * ui_s) * 3.0 + 8.0 * ui_s + 2.0
	four_badges_pad  := (badge_w + 2.0 * ui_s) * 4.0 + 12.0 * ui_s + 2.0

	im.Indent(6.0 * ui_s)

	// ── 1. POSITION ──────────────────────────────────────────
	if show_pos {
		pos := _vi_world_space ? tw.position : t.position
		im.AlignTextToFramePadding()
		im.TextColored(p.text_secondary, "Position")
		im.SameLine(lbl_x)

		if pos_mod do im.PushStyleColorImVec4(.Text, p.accent)
		if widgets.icon_button_centered(icons.ICON_MD_REFRESH, "##ResPos", icon_btn_sz) {
			_vi_tr_drag_begin(tH, t, peers, .Position, "Reset Position")
			if _vi_world_space {
				engine.transform_set_world_position(tH, {0, 0, 0})
				for pr in peers {
					engine.transform_set_world_position(engine.Transform_Handle(pr.handle), {0, 0, 0})
				}
			} else {
				t.position = {0, 0, 0}
				for pr in peers {
					if pt := cast(^engine.Transform)pr.base; pt != nil do pt.position = {0, 0, 0}
				}
			}
			_vi_tr_drag_end()
			_vi_tr_record_override(t, peers, .Position)
			if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		}
		if pos_mod do im.PopStyleColor()
		widgets.tooltip("Reset Position to (0, 0, 0)")

		im.SameLine(X_OFFSET)
		avail_w := im.GetContentRegionAvail().x
		if avail_w < three_badges_pad + 90.0 * ui_s {
			im.NewLine()
			avail_w = im.GetContentRegionAvail().x
		}
		item_w := max(25.0, (avail_w - three_badges_pad - 6.0) / 3.0)

		pos_specs := [3]_Transform_Axis_Spec{
			{"X##Pos", "##PosX", p.axis_x, "Click to reset X to 0", 0},
			{"Y##Pos", "##PosY", p.axis_y, "Click to reset Y to 0", 0},
			{"Z##Pos", "##PosZ", p.axis_z, "Click to reset Z to 0", 0},
		}
		prev_pos := pos
		pos_chg, pos_act, pos_deact, pos_reset := _draw_transform_axes(&pos, pos_specs, item_w, 0.05, -10000.0, 10000.0, "%.2f")
		if pos_reset {
			_vi_tr_drag_begin(tH, t, peers, .Position, "Reset Position Axis")
			if _vi_world_space {
				engine.transform_set_world_position(tH, pos)
				for pr in peers {
					pw := engine.transform_world(engine.Transform_Handle(pr.handle))
					np := pw.position
					for ax in 0 ..< 3 do if pos[ax] != prev_pos[ax] do np[ax] = pos[ax]
					engine.transform_set_world_position(engine.Transform_Handle(pr.handle), np)
				}
			} else {
				t.position = pos
				for pr in peers {
					if pt := cast(^engine.Transform)pr.base; pt != nil {
						for ax in 0 ..< 3 do if pos[ax] != prev_pos[ax] do pt.position[ax] = pos[ax]
					}
				}
			}
			_vi_tr_drag_end()
			_vi_tr_record_override(t, peers, .Position)
			if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		} else {
			if pos_act || (pos_chg && !_vi_tr_drag_sess.active) {
				_vi_tr_drag_begin(tH, t, peers, .Position, "Change Position")
			}
			if pos_chg {
				delta := pos - prev_pos
				if _vi_world_space {
					engine.transform_set_world_position(tH, pos)
					for pr in peers {
						pw := engine.transform_world(engine.Transform_Handle(pr.handle))
						engine.transform_set_world_position(engine.Transform_Handle(pr.handle), pw.position + delta)
					}
				} else {
					t.position = pos
					for pr in peers {
						if pt := cast(^engine.Transform)pr.base; pt != nil do pt.position += delta
					}
				}
				if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
			}
			if pos_deact && _vi_tr_drag_sess.active && _vi_tr_drag_field == .Position {
				_vi_tr_drag_end()
				_vi_tr_record_override(t, peers, .Position)
			}
		}
	}

	// ── 2. ROTATION (Euler degrees or Quaternion) ───────────
	if show_rot {
		im.AlignTextToFramePadding()
		im.TextColored(p.text_secondary, "Rotation")
		im.SameLine(lbl_x)

		if rot_mod do im.PushStyleColorImVec4(.Text, p.accent)
		if widgets.icon_button_centered(icons.ICON_MD_REFRESH, "##ResRot", icon_btn_sz) {
			_vi_tr_drag_begin(tH, t, peers, .Rotation, "Reset Rotation")
			if _vi_world_space {
				engine.transform_set_world_rotation(tH, engine.QUAT_IDENTITY)
				for pr in peers {
					engine.transform_set_world_rotation(engine.Transform_Handle(pr.handle), engine.QUAT_IDENTITY)
				}
			} else {
				t.rotation = engine.QUAT_IDENTITY
				for pr in peers {
					if pt := cast(^engine.Transform)pr.base; pt != nil do pt.rotation = engine.QUAT_IDENTITY
				}
			}
			_vi_cached_euler_deg = {0, 0, 0}
			_vi_tr_drag_end()
			_vi_tr_record_override(t, peers, .Rotation)
			if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		}
		if rot_mod do im.PopStyleColor()
		widgets.tooltip("Reset Rotation to Identity")

		im.SameLine(X_OFFSET)
		avail_w := im.GetContentRegionAvail().x

		if !_vi_rot_mode_quat {
			if avail_w < three_badges_pad + 90.0 * ui_s {
				im.NewLine()
				avail_w = im.GetContentRegionAvail().x
			}
			item_w := max(25.0, (avail_w - three_badges_pad - 6.0) / 3.0)

			curr_q := _vi_world_space ? tw.rotation : t.rotation
			if _vi_cached_euler_owner != tH || _vi_cached_euler_world != _vi_world_space || (_vi_tr_drag_field != .Rotation && !_vi_quats_equivalent(curr_q, _vi_cached_euler_quat)) {
				_vi_cached_euler_owner = tH
				_vi_cached_euler_world = _vi_world_space
				_vi_cached_euler_quat  = curr_q
				rad := engine.quat_to_euler_xyz(curr_q)
				_vi_cached_euler_deg = [3]f32{
					rad.x * (180.0 / math.PI),
					rad.y * (180.0 / math.PI),
					rad.z * (180.0 / math.PI),
				}
			}

			prev_euler_deg := _vi_cached_euler_deg
			euler_deg := _vi_cached_euler_deg
			rot_specs := [3]_Transform_Axis_Spec{
				{"X##Rot", "##RotX", p.axis_x, "Click to reset Pitch (X) to 0°", 0},
				{"Y##Rot", "##RotY", p.axis_y, "Click to reset Yaw (Y) to 0°", 0},
				{"Z##Rot", "##RotZ", p.axis_z, "Click to reset Roll (Z) to 0°", 0},
			}
			rot_chg, rot_act, rot_deact, rot_reset := _draw_transform_axes(&euler_deg, rot_specs, item_w, 0.5, -360.0, 360.0, "%.1f°")
			if rot_reset {
				_vi_tr_drag_begin(tH, t, peers, .Rotation, "Reset Rotation Axis")
				_vi_cached_euler_deg = euler_deg
				rad := [3]f32{
					euler_deg.x * (math.PI / 180.0),
					euler_deg.y * (math.PI / 180.0),
					euler_deg.z * (math.PI / 180.0),
				}
				new_q := engine.quat_from_euler_xyz(rad.x, rad.y, rad.z)
				_vi_cached_euler_quat = new_q
				if _vi_world_space {
					engine.transform_set_world_rotation(tH, new_q)
				} else {
					t.rotation = new_q
				}
				_vi_apply_peer_euler_delta(peers, prev_euler_deg, euler_deg, _vi_world_space)
				_vi_tr_drag_end()
				_vi_tr_record_override(t, peers, .Rotation)
				_vi_mark_transform_dirty(t)
			} else {
				if rot_act || (rot_chg && !_vi_tr_drag_sess.active) {
					_vi_tr_drag_begin(tH, t, peers, .Rotation, "Change Rotation")
				}
				if rot_chg {
					_vi_cached_euler_deg = euler_deg
					rad := [3]f32{
						euler_deg.x * (math.PI / 180.0),
						euler_deg.y * (math.PI / 180.0),
						euler_deg.z * (math.PI / 180.0),
					}
					new_q := engine.quat_from_euler_xyz(rad.x, rad.y, rad.z)
					_vi_cached_euler_quat = new_q
					if _vi_world_space {
						engine.transform_set_world_rotation(tH, new_q)
					} else {
						t.rotation = new_q
					}
					_vi_apply_peer_euler_delta(peers, prev_euler_deg, euler_deg, _vi_world_space)
					_vi_mark_transform_dirty(t)
				}
				if rot_deact && _vi_tr_drag_sess.active && _vi_tr_drag_field == .Rotation {
					_vi_tr_drag_end()
					_vi_tr_record_override(t, peers, .Rotation)
				}
			}
		} else {
			if avail_w < four_badges_pad + 100.0 * ui_s {
				im.NewLine()
				avail_w = im.GetContentRegionAvail().x
			}
			item_w := max(20.0, (avail_w - four_badges_pad - 6.0) / 4.0)

			quat := _vi_world_space ? tw.rotation : t.rotation
			qarr := [4]f32{quat.x, quat.y, quat.z, quat.w}
			quat_specs := [4]_Transform_Axis_Spec{
				{"X##Quat", "##QuatX", p.axis_x, "Quaternion X", 0},
				{"Y##Quat", "##QuatY", p.axis_y, "Quaternion Y", 0},
				{"Z##Quat", "##QuatZ", p.axis_z, "Quaternion Z", 0},
				{"W##Quat", "##QuatW", p.axis_w, "Quaternion W (Scalar)", 1.0},
			}
			q_chg, q_act, q_deact, q_reset := _draw_transform_axes(&qarr, quat_specs, item_w, 0.01, -1.0, 1.0, "%.3f")
			if q_reset || q_act || q_chg || q_deact {
				if q_reset || q_act || (q_chg && !_vi_tr_drag_sess.active) {
					_vi_tr_drag_begin(tH, t, peers, .Rotation, "Change Rotation")
				}
				if q_reset || q_chg {
					quat.x, quat.y, quat.z, quat.w = qarr[0], qarr[1], qarr[2], qarr[3]
					len_sq := quat.x*quat.x + quat.y*quat.y + quat.z*quat.z + quat.w*quat.w
					if len_sq > 0.000001 && !math.is_nan(len_sq) && !math.is_inf(len_sq) {
						inv_len := 1.0 / math.sqrt(len_sq)
						quat.x *= inv_len
						quat.y *= inv_len
						quat.z *= inv_len
						quat.w *= inv_len
					} else {
						quat = engine.QUAT_IDENTITY
					}

					if _vi_world_space {
						engine.transform_set_world_rotation(tH, quat)
						for pr in peers do engine.transform_set_world_rotation(engine.Transform_Handle(pr.handle), quat)
					} else {
						t.rotation = quat
						for pr in peers do if pt := cast(^engine.Transform)pr.base; pt != nil do pt.rotation = quat
					}

					rad := engine.quat_to_euler_xyz(quat)
					_vi_cached_euler_deg = [3]f32{
						rad.x * (180.0 / math.PI),
						rad.y * (180.0 / math.PI),
						rad.z * (180.0 / math.PI),
					}
					if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
				}
				if (q_reset || q_deact) && _vi_tr_drag_sess.active && _vi_tr_drag_field == .Rotation {
					_vi_tr_drag_end()
					_vi_tr_record_override(t, peers, .Rotation)
				}
			}
		}
	}

	// ── 3. SCALE ─────────────────────────────────────────────
	if show_scl {
		scl := t.scale
		im.AlignTextToFramePadding()
		im.TextColored(p.text_secondary, "Scale")
		im.SameLine(lbl_x)

		if scl_mod do im.PushStyleColorImVec4(.Text, p.accent)
		if widgets.icon_button_centered(icons.ICON_MD_REFRESH, "##ResScl", icon_btn_sz) {
			_vi_tr_drag_begin(tH, t, peers, .Scale, "Reset Scale")
			t.scale = {1, 1, 1}
			for pr in peers {
				if pt := cast(^engine.Transform)pr.base; pt != nil do pt.scale = {1, 1, 1}
			}
			_vi_tr_drag_end()
			_vi_tr_record_override(t, peers, .Scale)
			if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		}
		if scl_mod do im.PopStyleColor()
		widgets.tooltip("Reset Scale to (1, 1, 1)")

		im.SameLine(link_x)
		if _vi_uniform_scale {
			im.PushStyleColorImVec4(im.Col.Button, p.accent)
			im.PushStyleColorImVec4(im.Col.ButtonHovered, p.accent_hover)
			im.PushStyleColorImVec4(im.Col.Text, {1.0, 1.0, 1.0, 1.0})
		} else {
			im.PushStyleColorImVec4(im.Col.Button, p.bg_elevated)
			im.PushStyleColorImVec4(im.Col.ButtonHovered, p.bg_hover)
			im.PushStyleColorImVec4(im.Col.Text, p.text_muted)
		}
		clicked_link := widgets.icon_button_centered(icons.ICON_MD_LINK, "##LinkScl", icon_btn_sz)
		im.PopStyleColor(3)
		if clicked_link {
			_vi_uniform_scale = !_vi_uniform_scale
		}
		widgets.tooltip(_vi_uniform_scale ? "Uniform Scale: LOCKED (axes scale proportionally)" : "Uniform Scale: UNLOCKED (independent axes)")

		im.SameLine(X_OFFSET)
		avail_w := im.GetContentRegionAvail().x
		if avail_w < three_badges_pad + 90.0 * ui_s {
			im.NewLine()
			avail_w = im.GetContentRegionAvail().x
		}
		item_w := max(25.0, (avail_w - three_badges_pad - 6.0) / 3.0)

		scl_specs := [3]_Transform_Axis_Spec{
			{"X##Scl", "##SclX", p.axis_x, "Click to reset X scale to 1.0", 1.0},
			{"Y##Scl", "##SclY", p.axis_y, "Click to reset Y scale to 1.0", 1.0},
			{"Z##Scl", "##SclZ", p.axis_z, "Click to reset Z scale to 1.0", 1.0},
		}
		prev_scl := scl
		scl_chg, scl_act, scl_deact, scl_reset := _draw_transform_axes(&scl, scl_specs, item_w, 0.02, 0.0001, 10000.0, "%.2f", lock_ratio = _vi_uniform_scale)
		if scl_reset || scl_act || scl_chg || scl_deact {
			if scl_reset || scl_act || (scl_chg && !_vi_tr_drag_sess.active) {
				_vi_tr_drag_begin(tH, t, peers, .Scale, scl_reset ? "Reset Scale Axis" : "Change Scale")
			}
			if scl_reset || scl_chg {
				if math.is_nan(scl.x) || math.is_inf(scl.x) do scl.x = 1.0
				if math.is_nan(scl.y) || math.is_inf(scl.y) do scl.y = 1.0
				if math.is_nan(scl.z) || math.is_inf(scl.z) do scl.z = 1.0
				t.scale = scl
				for pr in peers {
					if pt := cast(^engine.Transform)pr.base; pt != nil {
						for ax in 0 ..< 3 do if scl[ax] != prev_scl[ax] do pt.scale[ax] = scl[ax]
					}
				}
				if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
			}
			if (scl_reset || scl_deact) && _vi_tr_drag_sess.active && _vi_tr_drag_field == .Scale {
				_vi_tr_drag_end()
				_vi_tr_record_override(t, peers, .Scale)
			}
		}
	}

	im.Unindent(6.0 * ui_s)
	im.Spacing()
	_end_inspector_card(dl, card_min, p.accent, true)
	return true
}

@(private = "file")
_Transform_Axis_Spec :: struct {
	badge:   cstring,
	drag_id: cstring,
	color:   im.Vec4,
	tip:     cstring,
	def_val: f32,
}

@(private = "file")
_draw_transform_axes :: proc(
	vals:       ^[$N]f32,
	specs:      [N]_Transform_Axis_Spec,
	item_w:     f32,
	speed:      f32,
	min_v:      f32,
	max_v:      f32,
	format:     cstring,
	lock_ratio: bool = false,
) -> (changed: bool, activated: bool, deactivated_after_edit: bool, reset_clicked: bool) {
	old_vals := vals^
	for i in 0 ..< N {
		if i > 0 do im.SameLine(0, 4)
		sp := specs[i]
		if _draw_colored_axis_badge(sp.badge, sp.color) {
			vals[i] = sp.def_val
			if lock_ratio {
				for j in 0 ..< N do vals[j] = sp.def_val
			}
			changed = true
			reset_clicked = true
		}
		widgets.tooltip(sp.tip)
		im.SameLine(0, 2)
		im.SetNextItemWidth(item_w)
		if im.DragFloat(sp.drag_id, &vals[i], speed, min_v, max_v, format) {
			if lock_ratio {
				vals[i] = max(0.0001, vals[i])
				if abs(old_vals[i]) > 0.0001 {
					ratio := vals[i] / old_vals[i]
					for j in 0 ..< N do if j != i do vals[j] = max(0.0001, vals[j] * ratio)
				}
			}
			changed = true
		}
		if im.IsItemActivated() do activated = true
		if im.IsItemDeactivatedAfterEdit() do deactivated_after_edit = true
	}
	return
}

// ─────────────────────────────────────────────────────────────
// COMPONENT CARDS LIST
// ─────────────────────────────────────────────────────────────

@(private = "file")
_vsr_has_visible_match :: proc(r: ^engine.VisualScriptRunner, type_name: string) -> bool {
	if !inspector.filter_is_active() do return true
	if r == nil do return false
	fs := inspector.filter_state()
	q := inspector.filter_query()
	if !fs.modified_only && q != "" {
		if inspector.filter_matches("Blueprint", r.graph_path, type_name, false) do return true
	}
	g := vs.get_live_graph_if_open(r.graph_path)
	if g == nil {
		g = engine.visual_script_get_cached_graph(r.graph_path)
	}
	if g == nil do return false
	for v in g.variables {
		if !v.instance_editable || strings.has_prefix(v.name, "_") do continue
		hum := widgets.humanize_label(v.name, context.temp_allocator)
		is_ov := strings.contains(r.instance_overrides, fmt.tprintf("%s=", v.name)) ||
		         strings.contains(r.instance_overrides, fmt.tprintf("%s.", v.name))
		if inspector.filter_matches(v.name, hum, "Blueprint", is_ov) do return true
		if v.pin_type == .Struct_Val {
			flds, _, _ := engine.vg_struct_layout(g, v.custom_type_name, context.temp_allocator)
			for fl in flds {
				if strings.has_prefix(fl.name, "_") do continue
				dkey := fmt.tprintf("%s.%s", v.name, fl.name)
				fov := strings.contains(r.instance_overrides, fmt.tprintf("%s=", dkey))
				fhum := widgets.humanize_label(fl.name, context.temp_allocator)
				if inspector.filter_matches(fl.name, fhum, "Blueprint", fov) do return true
			}
		}
	}
	return false
}

@(private = "file")
_draw_components_list :: proc(t: ^engine.Transform, tH: engine.Transform_Handle, multi_sel: []engine.Transform_Handle) -> int {
	w := engine.ctx_world()
	if w == nil do return 0

	prev_ent := inspector.set_current_entity_owner(tH)
	defer inspector.set_current_entity_owner(prev_ent)

	is_multi := len(multi_sel) > 1
	common_comps: []inspector.Multi_Component
	if is_multi {
		common_comps = inspector.multi_common_components(tH, multi_sel, context.temp_allocator)
	}
	comp_count := len(common_comps) if is_multi else len(t.components)

	remove_idx: int = -1
	move_from: int = -1
	move_to: int = -1
	drawn_count := 0

	for loop_i in 0 ..< comp_count {
		idx := common_comps[loop_i].comp_index if is_multi else loop_i
		if idx < 0 || idx >= len(t.components) do continue
		comp_peers := common_comps[loop_i].peers if is_multi else nil
		comp_handle := t.components[idx].handle
		if comp_handle.type_key == engine.INVALID_TYPE_KEY do continue
		tid := engine.get_typeid_by_type_key(comp_handle.type_key)
		if tid == nil do continue

		pComp := engine.world_pool_get(w, comp_handle)
		if pComp == nil do continue

		type_name := fmt.tprintf("%v", tid)
		badge := _get_component_badge(type_name)

		if inspector.filter_is_active() {
			prev_cf := inspector.set_current_comp_filter_name(type_name)
			vis := false
			if comp_handle.type_key == .VisualScriptRunner {
				vis = _vsr_has_visible_match(cast(^engine.VisualScriptRunner)pComp, type_name)
			} else {
				vis = inspector.struct_has_visible_match(pComp, tid, type_name)
			}
			inspector.set_current_comp_filter_name(prev_cf)
			if !vis do continue
		}

		drawn_count += 1
		im.PushIDPtr(pComp)

		if _vi_scroll_to_comp == comp_handle {
			im.SetScrollHereY(0.15)
			_vi_scroll_to_comp = {}
			_vi_comp_open[comp_handle] = true
		}

		dl, card_min := _begin_inspector_card()

		p := thm.palette()
		im.PushStyleColorImVec4(im.Col.Header, badge.bg_color)
		im.PushStyleColorImVec4(im.Col.HeaderHovered, p.bg_hover)
		im.PushStyleColorImVec4(im.Col.HeaderActive, p.bg_active)

		card_title := fmt.ctprintf("%s  %s###Card_%v_%v", badge.icon, type_name, comp_handle.type_key, comp_handle.index)
		bp_script_path := ""
		if comp_handle.type_key == .VisualScriptRunner {
			if vsr := cast(^engine.VisualScriptRunner)pComp; vsr != nil && vsr.graph_path != "" {
				bp_script_path = vsr.graph_path
				base_nm := bp_script_path
				if sl := strings.last_index_any(base_nm, "/\\"); sl >= 0 && sl + 1 < len(base_nm) {
					base_nm = base_nm[sl + 1:]
				}
				stem_nm := strings.trim_suffix(base_nm, ".bodin")
				if stem_nm != "" {
					card_title = fmt.ctprintf("%s  Blueprint: %s###Card_%v_%v", badge.icon, stem_nm, comp_handle.type_key, comp_handle.index)
				}
			}
		}
		is_open := inspector.filter_is_active() ? true : (_vi_comp_open[comp_handle] or_else true)
		im.SetNextItemOpen(is_open)
		header_open := im.CollapsingHeader(card_title, {.AllowOverlap})
		im.PopStyleColor(3)

		if im.IsItemHovered() && im.IsMouseDoubleClicked(.Left) {
			if bp_script_path != "" {
				file_exp.open_script_in_ide(bp_script_path, 1)
			} else {
				inspector.open_component_source(comp_handle.type_key)
			}
		}
		if im.IsItemHovered() && im.IsMouseClicked(.Right) {
			im.OpenPopup("##CompMenu")
		}

		// Button bar on the right side of the card header (scales cleanly with frame height)
		hdr_fh := im.GetFrameHeight()
		wall_spacer := max(hdr_fh * 0.45, 10.0)
		btn_w := hdr_fh
		gap: f32 = 4.0

		src_path, src_line, has_src := inspector.component_source_location(comp_handle.type_key)
		if bp_script_path != "" {
			src_path = bp_script_path
			src_line = 1
			has_src = true
		}

		avail_right := im.GetCursorPosX() + im.GetContentRegionAvail().x
		menu_btn_x := avail_right - btn_w - wall_spacer
		code_btn_x := menu_btn_x - btn_w - gap

		code_clicked := false
		if has_src {
			im.SameLine(code_btn_x)
			code_btn_id := fmt.ctprintf("##CodeBtn_%v_%v", comp_handle.type_key, comp_handle.index)
			if widgets.icon_button_centered(icons.ICON_MD_CODE, code_btn_id, {btn_w, hdr_fh}) {
				code_clicked = true
				if bp_script_path != "" {
					file_exp.open_script_in_ide(bp_script_path, 1)
				} else {
					inspector.open_component_source(comp_handle.type_key)
				}
			}
			widgets.tooltip(bp_script_path != "" ? fmt.ctprintf("Open Blueprint Studio: %s", bp_script_path) : fmt.ctprintf("Edit Script: Open %s source code\n%s:%d", type_name, src_path, src_line))
		}

		im.SameLine(menu_btn_x)
		ctx_btn_id := fmt.ctprintf("##CtxBtn_%v_%v", comp_handle.type_key, comp_handle.index)
		menu_clicked := widgets.icon_button_centered(icons.ICON_MD_MORE_HORIZ, ctx_btn_id, {btn_w, hdr_fh})
		if menu_clicked {
			im.OpenPopup("##CompMenu")
		}

		if !inspector.filter_is_active() {
			if code_clicked || menu_clicked {
				header_open = is_open
				_vi_comp_open[comp_handle] = is_open
			} else {
				_vi_comp_open[comp_handle] = header_open
			}
		}

		if im.BeginPopup("##CompMenu") {
			im.TextColoredUnformatted(badge.text_color, fmt.ctprintf("%s  %s", badge.icon, bp_script_path != "" ? bp_script_path : type_name))
			im.Separator()

			if has_src {
				im.TextDisabledUnformatted(fmt.ctprintf("%s:%d", src_path, src_line))
				if im.MenuItem(bp_script_path != "" ? fmt.ctprintf("%s  Open in Blueprint Studio (.bodin)...", icons.ICON_MD_SCHEMA) : fmt.ctprintf("%s  Inspect Component Script (.odin)...", icons.ICON_MD_CODE)) {
					if bp_script_path != "" {
						file_exp.open_script_in_ide(bp_script_path, 1)
					} else {
						inspector.open_component_source(comp_handle.type_key)
					}
				}
				if im.MenuItem(fmt.ctprintf("%s  Copy Script Path & Line", icons.ICON_MD_CONTENT_COPY)) {
					im.SetClipboardText(fmt.ctprintf("%s:%d", src_path, src_line))
				}
				im.Separator()
			}

			if im.MenuItem(fmt.ctprintf("%s  Copy Values", icons.ICON_MD_CONTENT_COPY)) {
				clip.copy(any{pComp, tid})
			}
			if clip.can_paste(tid) {
				if im.MenuItem(fmt.ctprintf("%s  Paste Values", icons.ICON_MD_CONTENT_PASTE)) {
					e := undo.edit_begin(comp_handle, tid, "Paste Component Values")
					clip.paste_component_values(pComp, tid, comp_handle.type_key)
					undo.edit_end(&e)
					if t.scene != nil {
						t.scene.dirty = true
					} else if s := engine.sm_scene_get_active(); s != nil {
						s.dirty = true
					}
				}
			}

			im.Separator()
			if idx > 0 {
				if im.MenuItem(fmt.ctprintf("%s  Move Up", icons.ICON_MD_EXPAND_LESS)) {
					move_from = idx
					move_to = idx - 1
				}
			}
			if idx < len(t.components) - 1 {
				if im.MenuItem(fmt.ctprintf("%s  Move Down", icons.ICON_MD_EXPAND_MORE)) {
					move_from = idx
					move_to = idx + 1
				}
			}

			im.Separator()
			if im.MenuItem(fmt.ctprintf("%s  Remove Component", icons.ICON_MD_DELETE)) {
				remove_idx = idx
			}
			im.EndPopup()
		}

		if header_open {
			im.Indent(8)
			im.Spacing()

			prev_comp_changed := inspector.inspector_changed
			inspector.inspector_changed = false
			prev_cf := inspector.set_current_comp_filter_name(type_name)
			prev_peers := inspector.multi_set_peers(comp_peers)
			comp_lid := (cast(^engine.CompData)pComp).local_id
			prev_clid := engine.inspector_set_nested_local_id(comp_lid)
			undo.push_component_owner(comp_handle)
			inspector.draw_inspector(any{pComp, tid})
			undo.pop_owner()
			engine.inspector_set_nested_local_id(prev_clid)
			inspector.multi_set_peers(prev_peers)
			inspector.set_current_comp_filter_name(prev_cf)
			if inspector.inspector_changed {
				if p_live := engine.world_pool_get(w, comp_handle); p_live != nil {
					engine.type_on_validate(comp_handle.type_key, p_live)
				}
				for pr in comp_peers {
					if pr_live := engine.world_pool_get(w, pr.handle); pr_live != nil {
						engine.type_on_validate(pr.handle.type_key, pr_live)
					}
				}
				if t.scene != nil {
					t.scene.dirty = true
				} else if s := engine.sm_scene_get_active(); s != nil {
					s.dirty = true
				}
			}
			inspector.inspector_changed |= prev_comp_changed

			im.Spacing()
			im.Unindent(8)
		}

		_end_inspector_card(dl, card_min, badge.text_color, header_open)
		im.PopID()
		im.Spacing()
	}

	if remove_idx >= 0 && remove_idx < len(t.components) {
		comp_to_remove := t.components[remove_idx]
		comp_lid := comp_to_remove.local_id
		host_tH, owner_target_lid := inspector.nested_identity_for_transform(tH)
		is_nested_comp := false
		added_type_guid := ""
		added_payload: []u8
		added_payload_ok := false
		if raw_c := engine.world_pool_get(w, comp_to_remove.handle); raw_c != nil {
			cb := cast(^engine.CompData)raw_c
			if comp_lid == 0 do comp_lid = cb.local_id
			is_nested_comp = cb.nested_owned
			if !is_nested_comp && host_tH != {} && comp_lid != 0 && t.scene != nil {
				if guid := engine.get_guid_by_type_key(comp_to_remove.handle.type_key); guid != {} {
					added_type_guid = uuid.to_string(guid, context.temp_allocator)
					if ctid := engine.get_typeid_by_type_key(comp_to_remove.handle.type_key); ctid != nil {
						added_payload, added_payload_ok = engine.tlv_encode_any(
							raw_c, ctid, context.temp_allocator, engine.EXT_TYPE_KEY, added_type_guid,
						)
					}
				}
			}
		}
		g := undo.group_begin("Remove Component")
		defer undo.group_end(&g)
		undo.record_remove_component(tH, comp_to_remove.handle)
		if host_tH != {} && comp_lid != 0 && t.scene != nil {
			if is_nested_comp {
				if created, ok := engine.nested_scene_record_component_removed(t.scene, host_tH, comp_lid); created && ok {
					undo.record_component_removed_on_instance(t.scene, host_tH, comp_lid)
				}
			} else if engine.nested_scene_unrecord_component_added(t.scene, host_tH, comp_lid) && added_payload_ok {
				owner_lid := owner_target_lid if owner_target_lid != 0 else t.local_id
				undo.record_added_component_removed_on_instance(
					t.scene, host_tH, owner_lid, comp_lid, added_type_guid, added_payload,
				)
			}
		}
		undo.group_commit(&g)
		if t.scene != nil {
			t.scene.dirty = true
		} else if s := engine.sm_scene_get_active(); s != nil {
			s.dirty = true
		}
	}
	if move_from >= 0 && move_to >= 0 && move_from < len(t.components) && move_to < len(t.components) {
		t.components[move_from], t.components[move_to] = t.components[move_to], t.components[move_from]
		undo.record_reorder_components(tH, move_from, move_to)
		if t.scene != nil {
			t.scene.dirty = true
		} else if s := engine.sm_scene_get_active(); s != nil {
			s.dirty = true
		}
	}
	return drawn_count
}

// ─────────────────────────────────────────────────────────────
// ADD COMPONENT SECTION & SEARCH MENU
// ─────────────────────────────────────────────────────────────

@(private = "file")
_vi_inline_new_script_open: bool = false
@(private = "file")
_vi_inline_new_script_focus: bool = false
@(private = "file")
_vi_new_script_name_buf: [128]u8
@(private = "file")
_vi_new_script_folder_buf: [256]u8
@(private = "file")
_vi_last_created_script_path: [256]u8
@(private = "file")
_vi_last_created_script_name: [128]u8

@(private = "file")
_vi_prefill_new_script_buf :: proc(preferred: string) {
	mem.zero(&_vi_new_script_name_buf, len(_vi_new_script_name_buf))
	mem.zero(&_vi_new_script_folder_buf, len(_vi_new_script_folder_buf))
	def_name := hierarchy._vh_default_odin_component_name(preferred)
	copy(_vi_new_script_name_buf[:len(_vi_new_script_name_buf) - 1], def_name)
	def_folder := hierarchy._vh_default_odin_component_folder()
	if len(def_folder) > 0 {
		copy(_vi_new_script_folder_buf[:len(_vi_new_script_folder_buf) - 1], def_folder)
	}
}

@(private = "package")
_vi_record_created_script :: proc(struct_name, norm_path: string) {
	mem.zero(&_vi_last_created_script_path, len(_vi_last_created_script_path))
	mem.zero(&_vi_last_created_script_name, len(_vi_last_created_script_name))
	copy(_vi_last_created_script_path[:len(_vi_last_created_script_path) - 1], norm_path)
	copy(_vi_last_created_script_name[:len(_vi_last_created_script_name) - 1], struct_name)
}

@(private = "file")
_draw_add_component_section :: proc(t: ^engine.Transform, tH: engine.Transform_Handle) {
	im.Spacing()
	im.Separator()
	im.Spacing()

	p := thm.palette()
	avail_w := im.GetContentRegionAvail().x
	new_script_w: f32 = 128.0
	add_btn_w := max(120.0, avail_w - new_script_w - 6.0)

	im.PushStyleColorImVec4(im.Col.Button, p.accent_soft)
	im.PushStyleColorImVec4(im.Col.ButtonHovered, thm.with_alpha(p.accent, 0.26))
	im.PushStyleColorImVec4(im.Col.Border, thm.with_alpha(p.accent, 0.55))
	im.PushStyleVar(.FrameBorderSize, 1.0)
	if im.Button(fmt.ctprintf("%s   Add Component...", icons.ICON_MD_ADD), {add_btn_w, 32}) {
		hierarchy.unified_catalog_open_attach(tH)
	}
	im.PopStyleVar()
	im.PopStyleColor(3)
	widgets.tooltip("Search and attach any engine or custom gameplay component to this Node")

	im.SameLine(0, 6)
	im.PushStyleColorImVec4(im.Col.Button, p.bg_elevated)
	im.PushStyleColorImVec4(im.Col.ButtonHovered, p.bg_hover)
	if im.Button(fmt.ctprintf("%s New Script", icons.ICON_MD_CODE), {new_script_w, 32}) {
		_vi_inline_new_script_open = !_vi_inline_new_script_open
		if _vi_inline_new_script_open {
			_vi_prefill_new_script_buf(t.name)
			_vi_inline_new_script_focus = true
		}
	}
	im.PopStyleColor(2)
	widgets.tooltip("Create a new Odin @(component) script in your project and open it in your IDE")

	// ── Dedicated Script Drag-and-Drop Target Zone ──
	{
		drag_p, is_script_drag := _vi_peek_dragged_script_path()
		zone_h: f32 = is_script_drag ? 34.0 : 24.0
		im.Spacing()
		bg_col  := is_script_drag ? thm.with_alpha(p.accent, 0.16) : thm.with_alpha(p.bg_elevated, 0.55)
		bdr_col := is_script_drag ? p.accent : thm.with_alpha(p.border_subtle, 0.65)
		txt_col := is_script_drag ? p.accent : p.text_muted
		im.PushStyleColorImVec4(.Button, bg_col)
		im.PushStyleColorImVec4(.ButtonHovered, bg_col)
		im.PushStyleColorImVec4(.ButtonActive, bg_col)
		im.PushStyleColorImVec4(.Border, bdr_col)
		im.PushStyleColorImVec4(.Text, txt_col)
		im.PushStyleVar(.FrameBorderSize, is_script_drag ? 1.5 : 1.0)
		drop_lbl := is_script_drag \
			? fmt.ctprintf("%s  Drop '%s' here to attach as Component##VIScriptDropZone", icons.ICON_MD_ADD_CIRCLE_OUTLINE, filepath.base(drag_p)) \
			: fmt.ctprintf("%s  Drag & drop .bodin / .odin script here to attach##VIScriptDropZone", icons.ICON_MD_ADD_CIRCLE_OUTLINE)
		_ = im.Button(drop_lbl, {-1, zone_h})
		im.PopStyleVar()
		im.PopStyleColor(5)
		if im.BeginDragDropTarget() {
			if p_asset := im.AcceptDragDropPayload("ASSET_PATH", {}); p_asset != nil && p_asset.Data != nil && p_asset.DataSize > 0 {
				dropped := string(([^]byte)(p_asset.Data)[:p_asset.DataSize])
				_vi_handle_script_drop(tH, dropped)
			}
			im.EndDragDropTarget()
		}
	}

	// Dismissible script drop status / error banner
	notice_txt := string(cstring(raw_data(_vi_drop_notice_buf[:])))
	if len(notice_txt) > 0 {
		im.Spacing()
		ncol := _vi_drop_notice_is_err ? p.status_warning : p.status_success
		im.PushStyleColorImVec4(.ChildBg, thm.with_alpha(ncol, 0.12))
		im.PushStyleColorImVec4(.Border, thm.with_alpha(ncol, 0.50))
		if im.BeginChild("##VIDropNoticeBanner", {0, 38}, {.Borders}) {
			ic := _vi_drop_notice_is_err ? icons.ICON_MD_WARNING : icons.ICON_MD_CHECK
			im.TextColored(ncol, "%s", fmt.ctprintf("%s  %s", ic, notice_txt))
			im.SameLine(max(180.0, im.GetContentRegionAvail().x - 22.0))
			if im.SmallButton(fmt.ctprintf("%s##VIDismissDropNotice", icons.ICON_MD_CLOSE)) {
				mem.zero(&_vi_drop_notice_buf, len(_vi_drop_notice_buf))
				_vi_drop_notice_timer = 0
			}
		}
		im.EndChild()
		im.PopStyleColor(2)
	}

	// ── Inline "Create New Odin Component (.odin)" drawer inside Inspector ──
	if _vi_inline_new_script_open {
		im.Spacing()
		im.PushStyleColorImVec4(.ChildBg, p.bg_elevated)
		if im.BeginChild("##VIInlineNewScriptBox", {0, 224}, {.Borders}) {
			im.TextColoredUnformatted(p.status_success, fmt.ctprintf("%s  Create New Odin Component (.odin)", icons.ICON_MD_CODE))
			im.SameLine(max(220.0, im.GetContentRegionAvail().x - 22.0))
			if im.SmallButton(fmt.ctprintf("%s##VICloseInlineScript", icons.ICON_MD_CLOSE)) {
				_vi_inline_new_script_open = false
			}

			im.TextDisabled("Component Struct Name (PascalCase):")
			if _vi_inline_new_script_focus {
				im.SetKeyboardFocusHere()
				_vi_inline_new_script_focus = false
			}
			im.SetNextItemWidth(-1)
			enter_pressed := im.InputTextWithHint(
				"##VIInlineCompNameInput",
				"Enter component struct name (e.g. CamPawn)...",
				cstring(raw_data(_vi_new_script_name_buf[:])),
				len(_vi_new_script_name_buf),
				{.EnterReturnsTrue},
			)

			raw_name := strings.trim_space(string(cstring(raw_data(_vi_new_script_name_buf[:]))))
			struct_name := hierarchy._vh_sanitize_odin_identifier(raw_name)

			im.Spacing()
			clean_sub := hierarchy._vh_draw_odin_folder_selector_and_preview("VIInline", &_vi_new_script_folder_buf, struct_name, -1)

			im.Spacing()
			can_create := len(struct_name) > 0
			if !can_create do im.BeginDisabled()
			im.PushStyleColorImVec4(.Button, thm.with_alpha(p.status_success, 0.22))
			im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(p.status_success, 0.34))
			if im.Button(fmt.ctprintf("%s  Create & Open in IDE", icons.ICON_MD_CHECK), {190, 28}) || (enter_pressed && can_create) {
				if created_path, ok := hierarchy._vh_create_and_open_odin_component(struct_name, clean_sub); ok {
					_vi_record_created_script(struct_name, created_path)
					_vi_inline_new_script_open = false
				}
			}
			im.PopStyleColor(2)
			if !can_create do im.EndDisabled()

			im.SameLine(0, 8)
			if im.Button(fmt.ctprintf("%s  Cancel", icons.ICON_MD_CLOSE), {90, 28}) {
				_vi_inline_new_script_open = false
			}
		}
		im.EndChild()
		im.PopStyleColor(1)
	}

	// ── Confirmation banner after creating a script ──
	last_created_path := string(cstring(raw_data(_vi_last_created_script_path[:])))
	last_created_name := string(cstring(raw_data(_vi_last_created_script_name[:])))
	if len(last_created_path) > 0 {
		im.Spacing()
		im.PushStyleColorImVec4(.ChildBg, p.bg_elevated)
		if im.BeginChild("##VILastCreatedBanner", {0, 62}, {.Borders}) {
			im.TextColoredUnformatted(p.status_success, fmt.ctprintf("%s  Script Ready: component_%s.odin", icons.ICON_MD_CHECK, last_created_name))
			im.SameLine(max(200.0, im.GetContentRegionAvail().x - 22.0))
			if im.SmallButton(fmt.ctprintf("%s##VIDismissCreated", icons.ICON_MD_CLOSE)) {
				mem.zero(&_vi_last_created_script_path, len(_vi_last_created_script_path))
			}
			if im.SmallButton(fmt.ctprintf("%s  Open in IDE", icons.ICON_MD_CODE)) {
				file_exp.open_script_in_ide(last_created_path, 6)
			}
			im.SameLine(0, 6)
			if im.SmallButton(fmt.ctprintf("%s  Reveal in File Explorer", icons.ICON_MD_FOLDER)) {
				file_exp.reveal_in_os(last_created_path)
			}
			im.SameLine(0, 8)
			im.TextDisabled("(Rebuild / Hot-Reload to attach)")
		}
		im.EndChild()
		im.PopStyleColor(1)
	}
}

// ─────────────────────────────────────────────────────────────
// BADGE STYLING HELPERS
// ─────────────────────────────────────────────────────────────

@(private = "file")
Component_Badge :: struct {
	icon:       cstring,
	text_color: im.Vec4,
	bg_color:   im.Vec4,
}

@(private = "file")
_get_component_badge :: proc(name: string) -> Component_Badge {
	p := thm.palette()
	name_lower := strings.to_lower(name, context.temp_allocator)

	make_badge :: proc(p: thm.Theme_Palette, icon: cstring, raw_hue: [4]f32) -> Component_Badge {
		fg := thm.adapt_badge_color(raw_hue)
		// Calm Antigravity tonal surface with a subtle 7% whisper of category hue
		bg := thm.lerp_col(p.bg_elevated, fg, p.is_light ? 0.06 : 0.08)
		return {icon, fg, bg}
	}

	if strings.contains(name_lower, "springarm") {
		return make_badge(p, icons.ICON_MD_OPEN_WITH, {0.95, 0.70, 0.26, 1.0})
	}
	if strings.contains(name_lower, "camera") {
		return make_badge(p, icons.ICON_MD_VIDEOCAM, {0.36, 0.78, 0.94, 1.0})
	}
	if strings.contains(name_lower, "spotlight") || (strings.contains(name_lower, "spot") && strings.contains(name_lower, "light")) {
		return make_badge(p, icons.ICON_MD_FLASHLIGHT_ON, {0.96, 0.80, 0.28, 1.0})
	}
	if strings.contains(name_lower, "directional") || strings.contains(name_lower, "sunlight") {
		return make_badge(p, icons.ICON_MD_WB_SUNNY, {0.98, 0.82, 0.32, 1.0})
	}
	if strings.contains(name_lower, "light") {
		return make_badge(p, icons.ICON_MD_LIGHTBULB, {0.96, 0.80, 0.28, 1.0})
	}
	if strings.contains(name_lower, "controlrig") || strings.contains(name_lower, "armature") || strings.contains(name_lower, "skeleton") {
		return make_badge(p, icons.ICON_MD_SKELETON, {0.72, 0.54, 0.98, 1.0})
	}
	if strings.contains(name_lower, "humanoid") || strings.contains(name_lower, "character") {
		return make_badge(p, icons.ICON_MD_DIRECTIONS_RUN, {0.62, 0.56, 0.98, 1.0})
	}
	if strings.contains(name_lower, "anim") || strings.contains(name_lower, "skinned") {
		return make_badge(p, icons.ICON_MD_ANIMATION, {0.72, 0.54, 0.98, 1.0})
	}
	if strings.contains(name_lower, "navmesh") || strings.contains(name_lower, "path") {
		return make_badge(p, icons.ICON_MD_ROUTE, {0.38, 0.84, 0.68, 1.0})
	}
	if strings.contains(name_lower, "agent") || strings.contains(name_lower, "ai") {
		return make_badge(p, icons.ICON_MD_SMART_TOY, {0.38, 0.84, 0.68, 1.0})
	}
	if strings.contains(name_lower, "mesh") || strings.contains(name_lower, "renderer") {
		return make_badge(p, icons.ICON_MD_DEPLOYED_CODE, {0.48, 0.66, 0.97, 1.0})
	}
	if strings.contains(name_lower, "csg") || strings.contains(name_lower, "brush") {
		return make_badge(p, icons.ICON_MD_JOIN_FULL, {0.42, 0.74, 0.96, 1.0})
	}
	if strings.contains(name_lower, "collider") || strings.contains(name_lower, "rigid") || strings.contains(name_lower, "physics") {
		return make_badge(p, icons.ICON_MD_WIDGETS, {0.94, 0.58, 0.26, 1.0})
	}
	if strings.contains(name_lower, "audio") {
		return make_badge(p, icons.ICON_MD_SPEAKER, {0.92, 0.46, 0.68, 1.0})
	}
	if strings.contains(name_lower, "visualscript") || strings.contains(name_lower, "blueprint") || strings.contains(name_lower, "graph") {
		return make_badge(p, icons.ICON_MD_SCHEMA, {0.44, 0.82, 0.96, 1.0})
	}
	if strings.contains(name_lower, "sprite") {
		return make_badge(p, icons.ICON_MD_IMAGE, {0.32, 0.78, 0.56, 1.0})
	}
	if strings.contains(name_lower, "text") || strings.contains(name_lower, "canvas") || strings.contains(name_lower, "rect") {
		return make_badge(p, icons.ICON_MD_DESCRIPTION, {0.72, 0.76, 0.84, 1.0})
	}

	return make_badge(p, icons.ICON_MD_CODE, {0.34, 0.82, 0.56, 1.0})
}

