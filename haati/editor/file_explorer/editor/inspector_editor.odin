package file_explorer_editor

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
import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"
import im "haati:external/odin-imgui"
import engine "haati:engine"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import "haati:editor/inspector"
import file_exp "haati:editor/file_explorer"
import vs "haati:editor/visual_script"
import undo "haati:editor/undo"
import clip "haati:editor/clipboard"

@(private = "file")
_vi_locked: bool = false
@(private = "file")
_vi_locked_target: engine.Transform_Handle = {}
@(private = "file")
_vi_render_layer_recursive: bool = true

@(private = "file")
_vi_uniform_scale: bool = false
@(private = "file")
_vi_world_space: bool = false
@(private = "file")
_vi_comp_open: map[engine.Handle]bool
@(private = "file")
_vi_rot_mode_quat: bool = false
@(private = "file")
_vi_cached_euler_deg: [3]f32
@(private = "file")
_vi_cached_euler_owner: engine.Transform_Handle = {}
@(private = "file")
_vi_name_buf: [256]byte
@(private = "file")
_vi_name_owner: engine.Transform_Handle = {}

@(private = "file")
_vi_transform_open: bool = true
@(private = "file")
_vi_scroll_to_transform: bool = false
@(private = "file")
_vi_scroll_to_comp: engine.Handle = {}

@(editor_window={id="inspector", title="Inspector", icon="TUNE", width=420, height=720})
inspector_window :: proc() {
	inspector.field_edit_frame_begin(im.IsAnyItemActive())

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

	// 1. Resolve Target Handle or Asset Mode
	tH: engine.Transform_Handle = {}
	asset_mode := false
	if _vi_locked && _vi_locked_target != {} && engine.pool_valid(&w.transforms, engine.Handle(_vi_locked_target)) {
		tH = _vi_locked_target
	} else {
		if _vi_locked && _vi_locked_target != {} && !engine.pool_valid(&w.transforms, engine.Handle(_vi_locked_target)) {
			_vi_locked = false
			_vi_locked_target = {}
		}
		if inspector.is_locked() && inspector.has_selected_asset() {
			asset_mode = true
		} else {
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
		inspector.draw_selected_asset_inspector()
		return
	}

	if t == nil {
		_draw_empty_selection_card()
		return
	}

	undo.push_transform_owner(tH)
	defer undo.pop_owner()

	// 2. Quick-Jump Component Pills (when 3+ components are attached)
	_draw_component_jump_strip(t)

	// 3. Card-on-Canvas Transform Widget
	transform_drawn := _draw_transform_widget(t, tH)
	if transform_drawn do im.Spacing()

	// 4. Component Cards
	comps_drawn := _draw_components_list(t, tH)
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

	// 5. Add Component Button & Modal
	_draw_add_component_section(t, tH)
}

// ─────────────────────────────────────────────────────────────
// UNIFIED TOP HEADER & ON-DEMAND FILTER BAR
// ─────────────────────────────────────────────────────────────

@(private = "file")
_draw_unified_header :: proc(t: ^engine.Transform, tH: engine.Transform_Handle, asset_mode: bool = false) {
	p := thm.palette()
	fs := inspector.filter_state()
	fh := im.GetFrameHeight()
	btn_sz := im.Vec2{26, fh}

	// Row 1: [Lock] [Active?] [Icon + Entity Name / Asset Title] ... [Filter] [Focus] [Dup] [Del]
	locked := asset_mode ? inspector.is_locked() : _vi_locked
	lock_icon := locked ? icons.ICON_MD_LOCK : icons.ICON_MD_LOCK_OPEN
	if locked {
		im.PushStyleColorImVec4(.Button, thm.with_alpha(p.status_warning, 0.24))
		im.PushStyleColorImVec4(.Text, p.status_warning)
	}
	if im.Button(fmt.ctprintf("%s##ViLock", lock_icon), btn_sz) {
		if asset_mode {
			inspector.set_locked(!locked)
		} else {
			_vi_locked = !_vi_locked
			_vi_locked_target = _vi_locked ? tH : {}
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
			e := undo.edit_begin(tH, &t.is_active, typeid_of(bool), "Toggle Active")
			t.is_active = is_active
			undo.edit_end(&e)
			if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		}
		widgets.tooltip("Toggle GameObject Active / Enabled")

		badge := _get_component_badge(t.name)
		im.SameLine(0, 4)
		im.TextColoredUnformatted(badge.text_color, badge.icon)
		im.SameLine(0, 5)

		if _vi_name_owner != tH {
			_vi_name_owner = tH
			_vi_name_buf = {}
			copy(_vi_name_buf[:], t.name)
		}

		name_w := max(im.GetContentRegionAvail().x - right_btns_w - 4.0, 60.0)
		im.SetNextItemWidth(name_w)
		buf_cstr := cstring(raw_data(_vi_name_buf[:]))
		if im.InputText("##EntityName", buf_cstr, c.size_t(len(_vi_name_buf)), {.EnterReturnsTrue}) {
			new_name := strings.trim_space(string(buf_cstr))
			if len(new_name) > 0 && new_name != t.name {
				e := undo.edit_begin(tH, &t.name, typeid_of(string), "Rename GameObject")
				delete(t.name)
				t.name = strings.clone(new_name)
				undo.edit_end(&e)
				if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
			}
		}
		widgets.tooltip("Entity Name (press Enter to apply)")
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

	if fs.open || filter_active {
		im.PushStyleColorImVec4(.Button, p.accent_soft)
		im.PushStyleColorImVec4(.Text, p.accent)
	}
	if im.Button(fmt.ctprintf("%s##ViFilterBtn", icons.ICON_MD_SEARCH), btn_sz) {
		if fs.open && !filter_active {
			inspector.filter_clear_and_close()
		} else {
			inspector.filter_open_and_focus()
		}
	}
	if fs.open || filter_active do im.PopStyleColor(2)
	widgets.tooltip("Filter properties & Blueprint variables (Ctrl+F)")

	if t != nil {
		im.SameLine(0, 3)
		if im.Button(fmt.ctprintf("%s##ViFocus", icons.ICON_MD_CENTER_FOCUS), btn_sz) {
			engine.inspector_request_ping(tH)
		}
		widgets.tooltip("Focus in Scene (F)")

		im.SameLine(0, 3)
		if im.Button(fmt.ctprintf("%s##ViDup", icons.ICON_MD_CONTENT_COPY), btn_sz) {
			w_dup := engine.ctx_world()
			t_cur := w_dup != nil ? engine.pool_get(&w_dup.transforms, engine.Handle(tH)) : nil
			parentH := t_cur != nil ? engine.Transform_Handle(t_cur.parent.handle) : {}
			g := undo.group_begin("Duplicate Object")
			defer undo.group_end(&g)
			undo.record_selection_snapshot()
			new_h := engine.scene_duplicate_subtree(tH)
			if new_h != {} {
				undo.record_create(new_h, parentH)
				engine.transform_ensure_unique_name(new_h)
				if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
				undo.group_commit(&g)
				_vh_select_node(new_h, true)
			}
		}
		widgets.tooltip("Duplicate Object (Ctrl+D)")

		im.SameLine(0, 3)
		if im.Button(fmt.ctprintf("%s##ViDel", icons.ICON_MD_DELETE), btn_sz) {
			targets := [1]engine.Transform_Handle{tH}
			_vh_delete_handles(targets[:])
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
						engine.transform_set_render_layer_recursive(tH, def.mask)
					} else {
						t.render_layer = def.mask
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
				stem := strings.trim_suffix(strings.trim_suffix(base_nm, ".bodin"), ".mhgraph")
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
			undo.record_create(h, parentH)
			if s != nil do s.dirty = true
			engine.transform_ensure_unique_name(h)
			undo.group_commit(&g)
			_vh_select_node(h, true)
		}
	}
	if im.Button(fmt.ctprintf("%s  Create Armature Deformed Mesh", icons.ICON_MD_ANIMATION), {-1, 30}) {
		s := engine.sm_scene_get_active()
		parentH := s != nil ? engine.Transform_Handle(s.root.handle) : {}
		g := undo.group_begin("Create Armature Deformed Mesh")
		defer undo.group_end(&g)
		undo.record_selection_snapshot()
		h := engine.transform_new("ArmatureDeformedMesh", parentH)
		if h != {} {
			undo.record_create(h, parentH)
			engine.transform_add_comp(h, .ArmatureDeformedMesh)
			if s != nil do s.dirty = true
			engine.transform_ensure_unique_name(h)
			undo.group_commit(&g)
			_vh_select_node(h, true)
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
_draw_transform_widget :: proc(t: ^engine.Transform, tH: engine.Transform_Handle) -> bool {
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
		if im.Button(fmt.ctprintf("%s##ResPos", icons.ICON_MD_REFRESH), icon_btn_sz) {
			e := undo.edit_begin(tH, &t.position, typeid_of([3]f32), "Reset Position")
			if _vi_world_space {
				engine.transform_set_world_position(tH, {0, 0, 0})
			} else {
				t.position = {0, 0, 0}
			}
			undo.edit_end(&e)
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
		if _draw_transform_axes(&pos, pos_specs, item_w, 0.05, -10000.0, 10000.0, "%.2f") {
			e := undo.edit_begin(tH, &t.position, typeid_of([3]f32), "Change Position")
			if _vi_world_space {
				engine.transform_set_world_position(tH, pos)
			} else {
				t.position = pos
			}
			undo.edit_end(&e)
			if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		}
	}

	// ── 2. ROTATION (Euler degrees or Quaternion) ───────────
	if show_rot {
		im.AlignTextToFramePadding()
		im.TextColored(p.text_secondary, "Rotation")
		im.SameLine(lbl_x)

		if rot_mod do im.PushStyleColorImVec4(.Text, p.accent)
		if im.Button(fmt.ctprintf("%s##ResRot", icons.ICON_MD_REFRESH), icon_btn_sz) {
			e := undo.edit_begin(tH, &t.rotation, typeid_of([4]f32), "Reset Rotation")
			if _vi_world_space {
				engine.transform_set_world_rotation(tH, engine.QUAT_IDENTITY)
			} else {
				t.rotation = engine.QUAT_IDENTITY
			}
			_vi_cached_euler_deg = {0, 0, 0}
			undo.edit_end(&e)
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
			if _vi_cached_euler_owner != tH {
				_vi_cached_euler_owner = tH
				rad := engine.quat_to_euler_xyz(curr_q)
				_vi_cached_euler_deg = [3]f32{
					rad.x * (180.0 / math.PI),
					rad.y * (180.0 / math.PI),
					rad.z * (180.0 / math.PI),
				}
			}

			euler_deg := _vi_cached_euler_deg
			rot_specs := [3]_Transform_Axis_Spec{
				{"X##Rot", "##RotX", p.axis_x, "Click to reset Pitch (X) to 0°", 0},
				{"Y##Rot", "##RotY", p.axis_y, "Click to reset Yaw (Y) to 0°", 0},
				{"Z##Rot", "##RotZ", p.axis_z, "Click to reset Roll (Z) to 0°", 0},
			}
			if _draw_transform_axes(&euler_deg, rot_specs, item_w, 0.5, -360.0, 360.0, "%.1f°") {
				_vi_cached_euler_deg = euler_deg
				rad := [3]f32{
					euler_deg.x * (math.PI / 180.0),
					euler_deg.y * (math.PI / 180.0),
					euler_deg.z * (math.PI / 180.0),
				}
				new_q := engine.quat_from_euler_xyz(rad.x, rad.y, rad.z)
				e := undo.edit_begin(tH, &t.rotation, typeid_of([4]f32), "Change Rotation")
				if _vi_world_space {
					engine.transform_set_world_rotation(tH, new_q)
				} else {
					t.rotation = new_q
				}
				undo.edit_end(&e)
				if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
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
			if _draw_transform_axes(&qarr, quat_specs, item_w, 0.01, -1.0, 1.0, "%.3f") {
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

				e := undo.edit_begin(tH, &t.rotation, typeid_of([4]f32), "Change Rotation")
				if _vi_world_space {
					engine.transform_set_world_rotation(tH, quat)
				} else {
					t.rotation = quat
				}
				undo.edit_end(&e)

				rad := engine.quat_to_euler_xyz(quat)
				_vi_cached_euler_deg = [3]f32{
					rad.x * (180.0 / math.PI),
					rad.y * (180.0 / math.PI),
					rad.z * (180.0 / math.PI),
				}
				if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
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
		if im.Button(fmt.ctprintf("%s##ResScl", icons.ICON_MD_REFRESH), icon_btn_sz) {
			e := undo.edit_begin(tH, &t.scale, typeid_of([3]f32), "Reset Scale")
			t.scale = {1, 1, 1}
			undo.edit_end(&e)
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
		clicked_link := im.Button(fmt.ctprintf("%s##LinkScl", icons.ICON_MD_LINK), icon_btn_sz)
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
		if _draw_transform_axes(&scl, scl_specs, item_w, 0.02, 0.0001, 10000.0, "%.2f", lock_ratio = _vi_uniform_scale) {
			if math.is_nan(scl.x) || math.is_inf(scl.x) do scl.x = 1.0
			if math.is_nan(scl.y) || math.is_inf(scl.y) do scl.y = 1.0
			if math.is_nan(scl.z) || math.is_inf(scl.z) do scl.z = 1.0
			e := undo.edit_begin(tH, &t.scale, typeid_of([3]f32), "Change Scale")
			t.scale = scl
			undo.edit_end(&e)
			if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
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
) -> bool {
	changed := false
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
	}
	return changed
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
_draw_components_list :: proc(t: ^engine.Transform, tH: engine.Transform_Handle) -> int {
	w := engine.ctx_world()
	if w == nil do return 0

	prev_ent := inspector.set_current_entity_owner(tH)
	defer inspector.set_current_entity_owner(prev_ent)

	remove_idx: int = -1
	move_from: int = -1
	move_to: int = -1
	drawn_count := 0

	for idx in 0 ..< len(t.components) {
		comp := &t.components[idx]
		if comp.handle.type_key == engine.INVALID_TYPE_KEY do continue
		tid := engine.get_typeid_by_type_key(comp.handle.type_key)
		if tid == nil do continue

		pComp := engine.world_pool_get(w, comp.handle)
		if pComp == nil do continue

		type_name := fmt.tprintf("%v", tid)
		badge := _get_component_badge(type_name)

		if inspector.filter_is_active() {
			prev_cf := inspector.set_current_comp_filter_name(type_name)
			vis := false
			if comp.handle.type_key == .VisualScriptRunner {
				vis = _vsr_has_visible_match(cast(^engine.VisualScriptRunner)pComp, type_name)
			} else {
				vis = inspector.struct_has_visible_match(pComp, tid, type_name)
			}
			inspector.set_current_comp_filter_name(prev_cf)
			if !vis do continue
		}

		drawn_count += 1
		im.PushIDPtr(pComp)

		if _vi_scroll_to_comp == comp.handle {
			im.SetScrollHereY(0.15)
			_vi_scroll_to_comp = {}
			_vi_comp_open[comp.handle] = true
		}

		dl, card_min := _begin_inspector_card()

		p := thm.palette()
		im.PushStyleColorImVec4(im.Col.Header, badge.bg_color)
		im.PushStyleColorImVec4(im.Col.HeaderHovered, p.bg_hover)
		im.PushStyleColorImVec4(im.Col.HeaderActive, p.bg_active)

		card_title := fmt.ctprintf("%s  %s###Card_%v_%v", badge.icon, type_name, comp.handle.type_key, comp.handle.index)
		bp_script_path := ""
		if comp.handle.type_key == .VisualScriptRunner {
			if vsr := cast(^engine.VisualScriptRunner)pComp; vsr != nil && vsr.graph_path != "" {
				bp_script_path = vsr.graph_path
				base_nm := bp_script_path
				if sl := strings.last_index_any(base_nm, "/\\"); sl >= 0 && sl + 1 < len(base_nm) {
					base_nm = base_nm[sl + 1:]
				}
				stem_nm := strings.trim_suffix(strings.trim_suffix(base_nm, ".bodin"), ".mhgraph")
				if stem_nm != "" {
					card_title = fmt.ctprintf("%s  Blueprint: %s###Card_%v_%v", badge.icon, stem_nm, comp.handle.type_key, comp.handle.index)
				}
			}
		}
		is_open := inspector.filter_is_active() ? true : (_vi_comp_open[comp.handle] or_else true)
		im.SetNextItemOpen(is_open)
		header_open := im.CollapsingHeader(card_title, {.AllowOverlap})
		im.PopStyleColor(3)

		if im.IsItemHovered() && im.IsMouseDoubleClicked(.Left) {
			if bp_script_path != "" {
				file_exp.open_script_in_ide(bp_script_path, 1)
			} else {
				inspector.open_component_source(comp.handle.type_key)
			}
		}
		if im.IsItemHovered() && im.IsMouseClicked(.Right) {
			im.OpenPopup("##CompMenu")
		}

		// Button bar on the right side of the card header
		wall_spacer: f32 = 14.0
		btn_w: f32 = 22.0
		gap: f32 = 4.0

		src_path, src_line, has_src := inspector.component_source_location(comp.handle.type_key)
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
			code_btn_label := fmt.ctprintf("%s##CodeBtn_%v_%v", icons.ICON_MD_CODE, comp.handle.type_key, comp.handle.index)
			if im.SmallButton(code_btn_label) {
				code_clicked = true
				if bp_script_path != "" {
					file_exp.open_script_in_ide(bp_script_path, 1)
				} else {
					inspector.open_component_source(comp.handle.type_key)
				}
			}
			widgets.tooltip(bp_script_path != "" ? fmt.ctprintf("Open Blueprint Studio: %s", bp_script_path) : fmt.ctprintf("Edit Script: Open %s source code\n%s:%d", type_name, src_path, src_line))
		}

		im.SameLine(menu_btn_x)
		ctx_btn_label := fmt.ctprintf("%s##CtxBtn_%v_%v", icons.ICON_MD_MORE_HORIZ, comp.handle.type_key, comp.handle.index)
		menu_clicked := im.SmallButton(ctx_btn_label)
		if menu_clicked {
			im.OpenPopup("##CompMenu")
		}

		if !inspector.filter_is_active() {
			if code_clicked || menu_clicked {
				header_open = is_open
				_vi_comp_open[comp.handle] = is_open
			} else {
				_vi_comp_open[comp.handle] = header_open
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
						inspector.open_component_source(comp.handle.type_key)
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
					e := undo.edit_begin(comp.handle, tid, "Paste Component Values")
					clip.paste_component_values(pComp, tid, comp.handle.type_key)
					undo.edit_end(&e)
					if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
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
			undo.push_component_owner(comp.handle)
			inspector.draw_inspector(any{pComp, tid})
			undo.pop_owner()
			inspector.set_current_comp_filter_name(prev_cf)
			if inspector.inspector_changed {
				engine.type_on_validate(comp.handle.type_key, pComp)
				if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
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
		undo.record_remove_component(tH, comp_to_remove.handle)
		if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	}
	if move_from >= 0 && move_to >= 0 && move_from < len(t.components) && move_to < len(t.components) {
		t.components[move_from], t.components[move_to] = t.components[move_to], t.components[move_from]
		if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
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
	def_name := _vh_default_odin_component_name(preferred)
	copy(_vi_new_script_name_buf[:len(_vi_new_script_name_buf) - 1], def_name)
	def_folder := _vh_default_odin_component_folder()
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
		unified_catalog_open_attach(tH)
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
			struct_name := _vh_sanitize_odin_identifier(raw_name)

			im.Spacing()
			clean_sub := _vh_draw_odin_folder_selector_and_preview("VIInline", &_vi_new_script_folder_buf, struct_name, -1)

			im.Spacing()
			can_create := len(struct_name) > 0
			if !can_create do im.BeginDisabled()
			im.PushStyleColorImVec4(.Button, thm.with_alpha(p.status_success, 0.22))
			im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(p.status_success, 0.34))
			if im.Button(fmt.ctprintf("%s  Create & Open in IDE", icons.ICON_MD_CHECK), {190, 28}) || (enter_pressed && can_create) {
				if created_path, ok := _vh_create_and_open_odin_component(struct_name, clean_sub); ok {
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

