package editor

// =============================================================================
// BLUEPRINT COMPONENT SCENE INSPECTOR (`view_visual_script_inspector.odin`)
// =============================================================================
// Upgrades `engine.VisualScriptRunner` inside the Scene Entity Inspector into an
// Unreal-style Blueprint Component Card:
//   - Blueprint Asset Selector (`assets/scripts/*.bodin`)
//   - `[ + New Blueprint... ]` 1-click inline Blueprint script creator & baker
//   - `[ Open in Blueprint Studio ]` 1-click launcher
//   - Live per-entity `👁 Instance Editable` scalar & collapsible POD Struct controls
//     grouped by Category, persisted in `r.instance_overrides` with full Undo &
//     Nested-Prefab override tracking.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:strings"
import "haati:editor/icons"
import "haati:editor/inspector"
import thm "haati:editor/theme"
import "undo"
import vs "haati:editor/visual_script"
import "haati:editor/widgets"
import "haati:engine"
import hot "haati:engine/hot_api"
import im "haati:external/odin-imgui"

@(private = "file")
_bp_insp_new_name: [64]byte

@(private = "file")
_bp_edit_sess: undo.Edit_Session

@(private = "file")
_bp_insp_bb_cache: struct {
	bb:        engine.VG_Runtime_Blackboard,
	graph_ptr: ^engine.Visual_Graph,
	var_count: int,
	next_uid:  int,
	owner:     engine.Transform_Handle,
	overrides: string,
}

visual_script_runner_inspector_shutdown :: proc() {
	if _bp_edit_sess.active {
		undo.edit_session_abort(&_bp_edit_sess)
	}
	if _bp_insp_bb_cache.bb.initialized {
		engine.vg_destroy_blackboard(&_bp_insp_bb_cache.bb)
	}
	if _bp_insp_bb_cache.overrides != "" {
		delete(_bp_insp_bb_cache.overrides, runtime.default_allocator())
	}
	_bp_insp_bb_cache = {}
}

@(private = "file")
_bp_insp_get_cached_bb :: proc(r: ^engine.VisualScriptRunner, g: ^engine.Visual_Graph) -> ^engine.VG_Runtime_Blackboard {
	if !_bp_insp_bb_cache.bb.initialized ||
	   _bp_insp_bb_cache.graph_ptr != g ||
	   _bp_insp_bb_cache.var_count != len(g.variables) ||
	   _bp_insp_bb_cache.next_uid != g.next_uid ||
	   _bp_insp_bb_cache.owner != r.owner ||
	   _bp_insp_bb_cache.overrides != r.instance_overrides {
		if _bp_insp_bb_cache.bb.initialized {
			engine.vg_destroy_blackboard(&_bp_insp_bb_cache.bb)
		}
		if _bp_insp_bb_cache.overrides != "" {
			delete(_bp_insp_bb_cache.overrides, runtime.default_allocator())
			_bp_insp_bb_cache.overrides = ""
		}
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		engine.vg_sync_blackboard(g, &_bp_insp_bb_cache.bb)
		if r.instance_overrides != "" {
			engine.vg_apply_instance_overrides(g, &_bp_insp_bb_cache.bb, r.instance_overrides)
			_bp_insp_bb_cache.overrides = strings.clone(r.instance_overrides, runtime.default_allocator())
		}
		context.allocator = prev_a
		_bp_insp_bb_cache.graph_ptr = g
		_bp_insp_bb_cache.var_count = len(g.variables)
		_bp_insp_bb_cache.next_uid  = g.next_uid
		_bp_insp_bb_cache.owner     = r.owner
	}
	return &_bp_insp_bb_cache.bb
}

@(phase={key=engine.Phase.EditorInit, order=2, mode=Editor})
visual_script_runner_inspector_install :: proc() {
	inspector.add_component_wrapper(typeid_of(engine.VisualScriptRunner), _visual_script_runner_inspector)
}

@(private = "file")
_is_struct_field_hidden :: proc(g: ^engine.Visual_Graph, struct_name, field_name: string, depth: int = 0) -> bool {
	if g == nil || struct_name == "" || depth >= 4 do return false
	sd := engine.vg_find_struct_decl(g, struct_name)
	if sd == nil do return false
	for f in sd.fields {
		if f.name == field_name do return f.is_hidden || strings.has_prefix(f.name, "_")
	}
	if sd.using_parent_name != "" && sd.using_parent_name != struct_name {
		return _is_struct_field_hidden(g, sd.using_parent_name, field_name, depth + 1)
	}
	return false
}

@(private = "file")
_has_override_key :: proc(overrides_str: string, key: string) -> bool {
	if overrides_str == "" || key == "" do return false
	if strings.contains(overrides_str, fmt.tprintf("%s=", key)) do return true
	escaped := engine.vg_escape_override_token(key, context.temp_allocator)
	return strings.contains(overrides_str, fmt.tprintf("%s=", escaped))
}

@(private = "file")
_push_runner_override_with_undo :: proc(
	ctx:           ^inspector.Component_Ctx,
	r:             ^engine.VisualScriptRunner,
	runner_handle: engine.Handle,
	runner_ok:     bool,
	key:           string,
	new_val_str:   string,
	is_dragging:   bool,
) {
	if ctx == nil || r == nil || key == "" do return
	if strings.has_prefix(key, "_") do return

	if runner_ok {
		if !_bp_edit_sess.active {
			_bp_edit_sess = undo.edit_session_begin(
				{undo.edit_target_pooled(runner_handle, &r.instance_overrides, typeid_of(string))},
				"Blueprint Variable",
			)
		}
	}

	updated := engine.vg_set_instance_override_value(r.instance_overrides, key, new_val_str, context.temp_allocator)
	if r.instance_overrides != "" do delete(r.instance_overrides)
	r.instance_overrides = strings.clone(updated)

	if runner_ok && !is_dragging {
		undo.edit_session_end(&_bp_edit_sess)
	}
	inspector.mark_inspector_changed()
}

@(private = "file")
_read_struct_field_slot :: proc(blob: []u8, f: engine.VG_Struct_Field_Layout) -> (slot: hot.Hot_Slot, init_str: string) {
	return engine.vg_read_struct_field_slot(blob, f)
}

@(private = "file")
_sync_runner_scalar_to_live_bb :: proc(r: ^engine.VisualScriptRunner, g: ^engine.Visual_Graph, vi: int, pin_type: hot.Hot_Pin_Type, val_str: string) {
	if r == nil || g == nil do return
	if pin_type == .String || pin_type == .Asset {
		engine.visual_script_set_entity_string_var(r.owner, vi, val_str)
		return
	}
	if ptr := engine.visual_script_get_entity_var_ptr(r.owner, vi); ptr != nil {
		bb := _bp_insp_get_cached_bb(r, g)
		if bb != nil && vi >= 0 && vi < len(bb.slots) {
			engine.vg_write_slot_to_var_ptr(ptr, pin_type, &bb.slots[vi])
		}
	}
}

@(private = "file")
_sync_runner_struct_to_live_bb :: proc(r: ^engine.VisualScriptRunner, g: ^engine.Visual_Graph, var_name: string, sz: int) {
	if r == nil || g == nil || sz <= 0 do return
	if live_blob := engine.visual_script_get_entity_var_blob_ptr(r.owner, var_name, sz); live_blob != nil {
		bb := _bp_insp_get_cached_bb(r, g)
		if bb != nil {
			if updated_blob, has_b := bb.var_blobs[var_name]; has_b && len(updated_blob) >= sz {
				runtime.mem_copy(live_blob, &updated_blob[0], sz)
			}
		}
	}
}

@(private = "file")
_bp_var_default_vec4 :: proc(v: engine.VG_Var_Decl) -> [4]f32 {
	#partial switch v.pin_type {
	case .Vec2: return {v.default_vec2.x, v.default_vec2.y, 0, 0}
	case .Vec3: return {v.default_vec3.x, v.default_vec3.y, v.default_vec3.z, 0}
	case .Vec4: return v.default_vec4
	case .Quat: return v.default_vec4
	}
	return {}
}

@(private = "file")
_draw_bp_trailing_buttons :: proc(
	ctx:           ^inspector.Component_Ctx,
	r:             ^engine.VisualScriptRunner,
	g:             ^engine.Visual_Graph,
	runner_handle: engine.Handle,
	runner_ok:     bool,
	col_id:        u64,
	pin_type:      hot.Hot_Pin_Type,
	var_name:      string,
	field_name:    string,
	var_idx:       int,
	struct_sz:     int,
	humanized:     string,
	is_ov:         bool,
	sem:           widgets.Field_Semantic,
	auto_sem:      widgets.Field_Semantic,
	show_col_btn:  bool,
	show_vec3_pin: bool,
) -> (reset_clicked: bool, normalize_clicked: bool) {
	p := thm.palette()
	fh := im.GetFrameHeight()
	sz := im.Vec2{fh, fh}
	is_col_mode := widgets.field_semantic_is_color(sem)
	is_vec4 := pin_type == .Vec4
	key := field_name != "" ? fmt.tprintf("%s.%s", var_name, field_name) : var_name
	pin_id := inspector.vec3_gizmo_make_id(r.owner, runner_handle, key)
	sem_popup := fmt.ctprintf("##BpSemPop_%x", col_id)

	if show_col_btn {
		im.SameLine(0, 2)
		if is_col_mode {
			im.PushStyleColorImVec4(.Button, p.accent_soft)
			im.PushStyleColorImVec4(.Text, p.accent)
		} else {
			im.PushStyleColorImVec4(.Button, im.Vec4{0, 0, 0, 0})
			im.PushStyleColorImVec4(.Text, p.text_muted)
		}
		if im.Button(fmt.ctprintf("%s##BpCol_%x", icons.ICON_MD_PALETTE, col_id), sz) {
			inspector.field_toggle_color_mode_id(col_id, is_col_mode, is_vec4)
		}
		im.PopStyleColor(2)
		if im.IsItemClicked(.Right) {
			im.OpenPopup(sem_popup)
		}
		widgets.tooltip(is_col_mode ? "Switch to Raw Vector Floats (Right-click for mode menu)" : "Switch to Color Swatch Picker (Right-click for mode menu)")
	}

	if show_vec3_pin && runner_ok {
		pinned := inspector.vec3_gizmo_is_pinned(pin_id)
		active_pin := pinned && inspector.vec3_gizmo_selected() == pin_id
		im.SameLine(0, 2)
		if active_pin {
			im.PushStyleColorImVec4(.Button, p.accent)
			im.PushStyleColorImVec4(.ButtonHovered, p.accent_hover)
			im.PushStyleColorImVec4(.Text, {1, 1, 1, 1})
		} else if pinned {
			im.PushStyleColorImVec4(.Button, p.accent_soft)
			im.PushStyleColorImVec4(.ButtonHovered, p.bg_hover)
			im.PushStyleColorImVec4(.Text, p.accent)
		} else {
			im.PushStyleColorImVec4(.Button, im.Vec4{0, 0, 0, 0})
			im.PushStyleColorImVec4(.ButtonHovered, p.bg_hover)
			im.PushStyleColorImVec4(.Text, p.text_muted)
		}
		nm_src := field_name != "" ? field_name : var_name
		btn_icon := inspector.vec3_gizmo_icon_for_semantic(sem)
		if im.Button(fmt.ctprintf("%s##BpVec_%x", btn_icon, col_id), sz) {
			giz_sem := widgets.field_semantic_is_gizmoable(sem) ? sem : widgets.Field_Semantic.Position
			if !widgets.field_semantic_is_gizmoable(sem) {
				inspector.field_set_semantic_override_id(col_id, .Position)
			}
			inspector.vec3_gizmo_toggle_blueprint(
				r.owner,
				runner_handle,
				var_name,
				field_name,
				var_idx,
				humanized,
				inspector.vec3_gizmo_default_local_space(nm_src),
				giz_sem,
			)
		}
		im.PopStyleColor(3)
		if im.IsItemClicked(.Right) {
			im.OpenPopup(sem_popup)
		}
		if pin := inspector.vec3_gizmo_find(pin_id); pin != nil {
			sp_lbl := pin.local_space ? "Local Space" : "World Space"
			state_lbl := active_pin ? "ACTIVE" : "PINNED"
			widgets.tooltip(fmt.ctprintf("3D %s Gizmo %s (%s)\nClick: Hide | Right-click: Change Mode / Space", widgets.field_semantic_label(pin.semantic), state_lbl, sp_lbl))
		} else {
			widgets.tooltip(fmt.ctprintf("Toggle 3D %s Gizmo in Scene Viewport\nClick: Pin 3D Gizmo | Right-click: Switch Mode (Pos / Dir / Scale / Rot / Color / Raw)", widgets.field_semantic_label(sem)))
		}
	}

	_, _, norm_req := inspector.draw_vec_semantic_popup(sem_popup, col_id, is_vec4, sem, auto_sem, pin_id)
	normalize_clicked = norm_req

	if is_ov {
		im.SameLine(0, 2)
		im.PushStyleColorImVec4(.Button, im.Vec4{0, 0, 0, 0})
		im.PushStyleColorImVec4(.ButtonHovered, p.accent_soft)
		im.PushStyleColorImVec4(.Text, p.accent)
		if im.Button(fmt.ctprintf("%s##BpRes_%x", icons.ICON_MD_REFRESH, col_id), sz) {
			_push_runner_override_with_undo(ctx, r, runner_handle, runner_ok, key, "", false)
			if field_name != "" {
				_sync_runner_struct_to_live_bb(r, g, var_name, struct_sz)
			} else {
				_sync_runner_scalar_to_live_bb(r, g, var_idx, pin_type, "")
			}
			reset_clicked = true
		}
		im.PopStyleColor(3)
		widgets.tooltip("Reset variable to Blueprint default")
	}
	return
}

@(private = "file")
_draw_bp_unified_field_row :: proc(
	ctx:              ^inspector.Component_Ctx,
	r:                ^engine.VisualScriptRunner,
	g:                ^engine.Visual_Graph,
	runner_handle:    engine.Handle,
	runner_ok:        bool,
	id_tag:           string,
	pin_type:         hot.Hot_Pin_Type,
	custom_type_name: string,
	slot:             ^hot.Hot_Slot,
	in_str:           string,
	raw_name:         string,
	type_label:       string,
	tooltip_text:     string,
	var_name:         string,
	field_name:       string,
	var_idx:          int,
	struct_sz:        int,
	is_ov:            bool,
	def_v4:           [4]f32,
) -> (changed: bool, new_str: string) {
	humanized := widgets.humanize_label(raw_name, context.temp_allocator)
	if humanized == "" do humanized = raw_name
	col_id := inspector.vec3_gizmo_make_id(r.owner, runner_handle, fmt.tprintf("%s.%s", var_name, field_name))
	val_kind := widgets.Field_Value_Kind.Other
	if pin_type == .Vec3 do val_kind = .Vec3
	else if pin_type == .Vec4 do val_kind = .Vec4
	else if pin_type == .Quat do val_kind = .Quat
	sem, auto_sem := inspector.field_semantic_for_id(col_id, raw_name, val_kind)
	is_col_mode := widgets.field_semantic_is_color(sem)
	auto_col := widgets.field_semantic_is_color(auto_sem)
	show_col_btn := (pin_type == .Vec3 || pin_type == .Vec4) && (auto_col || is_col_mode)
	show_vec3_pin := pin_type == .Vec3 && !is_col_mode && runner_ok

	fh := im.GetFrameHeight()
	btn_step := fh + 2.0
	trailing := f32(0)
	if show_col_btn  do trailing += btn_step
	if show_vec3_pin do trailing += btn_step
	if is_ov         do trailing += btn_step

	prev_meta := inspector.row_meta_push(raw_name, type_label, "", is_ov, is_ov, def_v4)
	defer inspector.row_meta_pop(prev_meta)

	if is_ov do im.PushStyleColorImVec4(.Text, inspector.override_text_color())

	prev_tw := inspector.current_field_trailing_w
	inspector.current_field_trailing_w = trailing

	row_lbl := inspector.field_row(widgets.temp_cstr(humanized))
	#partial switch pin_type {
	case .Vec2:
		if inspector.drag_float2(row_lbl, &slot.val_vec2, 0.05) {
			changed = true
		}
		new_str = in_str
	case .Vec3:
		if sem == .Color_RGB {
			if im.ColorEdit3(row_lbl, &slot.val_vec3) do changed = true
		} else {
			speed := f32(0.05)
			format: cstring = "%g"
			#partial switch sem {
			case .Rotation_Euler:
				speed = 0.5
				format = "%.1f°"
			case .Direction:
				speed = 0.02
			}
			if inspector.drag_float3(row_lbl, &slot.val_vec3, speed, format = format) do changed = true
		}
		new_str = in_str
	case .Vec4:
		if sem == .Color_RGBA {
			if im.ColorEdit4(row_lbl, &slot.val_vec4, {.AlphaBar}) do changed = true
		} else if sem == .Rotation_Quat {
			euler := engine.quat_to_euler_xyz(slot.val_vec4)
			if inspector.drag_float3(row_lbl, &euler, 0.5, format = "%.1f°") {
				slot.val_vec4 = engine.quat_from_euler_xyz(euler.x, euler.y, euler.z)
				changed = true
			}
		} else {
			if inspector.drag_float4(row_lbl, &slot.val_vec4, 0.05) do changed = true
		}
		new_str = in_str
	case:
		changed, new_str = vs.draw_hot_slot_value_editor(
			g,
			id_tag,
			pin_type,
			custom_type_name,
			slot,
			in_str,
			"",
			0,
			0,
			0,
			false,
			false,
			is_col_mode,
		)
	}

	inspector.current_field_trailing_w = prev_tw
	if is_ov do im.PopStyleColor()

	if tooltip_text != "" {
		widgets.tooltip(fmt.ctprintf("%s\n(%s : %s)", tooltip_text, raw_name, type_label))
	}

	_, norm_clicked := _draw_bp_trailing_buttons(
		ctx, r, g, runner_handle, runner_ok, col_id, pin_type,
		var_name, field_name, var_idx, struct_sz, humanized, is_ov,
		sem, auto_sem, show_col_btn, show_vec3_pin,
	)
	if norm_clicked && pin_type == .Vec3 {
		v := slot.val_vec3
		l := math.sqrt(v.x * v.x + v.y * v.y + v.z * v.z)
		if l > 1e-6 {
			slot.val_vec3 = {v.x / l, v.y / l, v.z / l}
			changed = true
		}
	}
	return changed, new_str
}

@(private = "file")
_visual_script_runner_inspector :: proc(ctx: ^inspector.Component_Ctx) {
	r := cast(^engine.VisualScriptRunner)ctx.ptr
	if r == nil {
		inspector.draw_component(ctx)
		return
	}
	p := thm.palette()
	owner_info, owner_ok := undo.current_owner()
	runner_handle := owner_info.handle
	runner_ok := owner_ok && owner_info.kind == .Pooled

	// Close any continuous drag session once the mouse/item is released (1 undo step per drag!).
	if _bp_edit_sess.active && !im.IsAnyItemActive() && !im.IsMouseDown(.Left) {
		undo.edit_session_end(&_bp_edit_sess)
	}

	// 1. Blueprint Asset Selector + `[ + New ]` + `[ Open Studio ]`
	if !inspector.filter_is_active() {
		im.TextColored(p.accent, icons.ICON_MD_ACCOUNT_TREE + " Blueprint Script Asset (.bodin)")
		cur_lbl := r.graph_path != "" ? filepath.base(r.graph_path) : "<Select .bodin>"

		im.SetNextItemWidth(max(im.GetContentRegionAvail().x - 74.0, 110.0))
		if im.BeginCombo("##vsr_bp_combo", fmt.ctprintf("%s", cur_lbl)) {
			assets := vs.list_blueprint_assets_cached(context.temp_allocator, force_refresh = im.IsWindowAppearing())
			for rel in assets {
				if im.Selectable(fmt.ctprintf("%s##bp_%s", rel, rel), r.graph_path == rel) {
					sess: undo.Edit_Session
					if runner_ok {
						sess = undo.edit_session_begin({
							undo.edit_target_pooled(runner_handle, &r.graph_path, typeid_of(string)),
							undo.edit_target_pooled(runner_handle, &r.compiled_proc_name, typeid_of(string)),
						}, "Assign Blueprint")
					}
					if r.graph_path != "" do delete(r.graph_path)
					r.graph_path = strings.clone(rel)
					base_no_ext := strings.trim_suffix(filepath.base(rel), ".bodin")
					proc_sym := fmt.tprintf("mhgraph_%s", vs.sanitize_odin_ident(base_no_ext, context.temp_allocator))
					if r.compiled_proc_name != "" do delete(r.compiled_proc_name)
					r.compiled_proc_name = strings.clone(proc_sym)
					r.init_fired = false
					if runner_ok do undo.edit_session_end(&sess)
					inspector.mark_inspector_changed()
				}
			}
			im.EndCombo()
		}
		widgets.tooltip("Select which `.bodin` (Blueprint Odin) script drives this entity")

		im.SameLine()
		if im.Button("+ New##vsr_new_bp", {66, 0}) {
			im.OpenPopup("##vsr_create_bp_popup")
		}
		widgets.tooltip("Create a brand-new Blueprint script, attach it to this entity, and open it in Blueprint Studio!")

		if im.BeginPopup("##vsr_create_bp_popup") {
			im.TextColored(p.accent, "New Entity Blueprint Script")
			im.SetNextItemWidth(220)
			im.InputTextWithHint("##vsr_new_nm", "e.g. door_switch_bp", cstring(raw_data(_bp_insp_new_name[:])), len(_bp_insp_new_name))
			if im.Button("Create, Attach & Open Studio", {-1, 0}) {
				nm := strings.trim_space(string(cstring(raw_data(_bp_insp_new_name[:]))))
				if nm != "" {
					if rel_p, proc_nm, ok := vs.create_new_blueprint_asset(nm, switch_in_studio = false); ok {
						sess: undo.Edit_Session
						if runner_ok {
							sess = undo.edit_session_begin({
								undo.edit_target_pooled(runner_handle, &r.graph_path, typeid_of(string)),
								undo.edit_target_pooled(runner_handle, &r.compiled_proc_name, typeid_of(string)),
							}, "Create & Attach Blueprint")
						}
						if r.graph_path != ""         do delete(r.graph_path)
						if r.compiled_proc_name != "" do delete(r.compiled_proc_name)
						r.graph_path         = strings.clone(rel_p)
						r.compiled_proc_name = strings.clone(proc_nm)
						r.init_fired         = false
						if runner_ok do undo.edit_session_end(&sess)
						_bp_insp_new_name[0] = 0
						open_in_blueprint_studio(rel_p)
						inspector.mark_inspector_changed()
						im.CloseCurrentPopup()
					}
				}
			}
			im.EndPopup()
		}

		im.PushStyleColorImVec4(.Button, thm.with_alpha(p.accent, 0.24))
		if im.Button(fmt.ctprintf("%s Open in Blueprint Studio", icons.ICON_MD_CODE), {-1, 0}) {
			open_in_blueprint_studio(r.graph_path)
		}
		im.PopStyleColor()
		widgets.tooltip("Open this Blueprint in the 3-Column Unreal/Odin Blueprint Studio (`My Blueprint` | `Graph` | `DETAILS`)")
	}

	// 2. Live Open Graph (if active in Blueprint Studio) OR Cached Disk Graph
	g := vs.get_live_graph_if_open(r.graph_path)
	if g == nil {
		g = engine.visual_script_get_cached_graph(r.graph_path)
	}
	if g != nil {
		if !inspector.filter_is_active() {
			vs.draw_runner_perf_and_fuse_status(g, engine.visual_script_get_entity_bb(r.owner), r.owner, inline = false, reset_btn_id = "Reset Loop Fuse##vsr_fuse")
		}

		bb := _bp_insp_get_cached_bb(r, g)

		// Collect unique categories in order of appearance among visible variables.
		categories := make([dynamic]string, 0, 8, context.temp_allocator)
		filtering := inspector.filter_is_active()
		for v, vi in g.variables {
			if !v.instance_editable || strings.has_prefix(v.name, "_") || vi >= engine.VG_MAX_VARS do continue
			is_var_ov := _has_override_key(r.instance_overrides, v.name)
			hum := widgets.humanize_label(v.name, context.temp_allocator)
			var_vis := !filtering || inspector.filter_matches(v.name, hum, "Blueprint", is_var_ov)
			if !var_vis && v.pin_type == .Struct_Val {
				flds, _, _ := engine.vg_struct_layout(g, v.custom_type_name, context.temp_allocator)
				for fl in flds {
					if strings.has_prefix(fl.name, "_") || _is_struct_field_hidden(g, v.custom_type_name, fl.name) do continue
					dkey := fmt.tprintf("%s.%s", v.name, fl.name)
					fov := _has_override_key(r.instance_overrides, dkey)
					fhum := widgets.humanize_label(fl.name, context.temp_allocator)
					if inspector.filter_matches(fl.name, fhum, "Blueprint", fov) {
						var_vis = true
						break
					}
				}
			}
			if !var_vis do continue
			cat := v.category != "" ? v.category : "Default"
			seen := false
			for existing in categories {
				if existing == cat { seen = true; break }
			}
			if !seen do append(&categories, cat)
		}

		if len(categories) > 0 {
			if !filtering {
				im.Separator()
				im.TextColored(p.accent, icons.ICON_MD_TUNE + " Exposed Variables")
			}

			for cat in categories {
				if filtering do im.SetNextItemOpen(true)
				cat_flags: im.TreeNodeFlags = {.DefaultOpen, .SpanAvailWidth}
				im.PushStyleColorImVec4(.Header, thm.with_alpha(p.bg_elevated, 0.75))
				cat_open := im.TreeNodeEx(fmt.ctprintf("%s##vsr_cat_%s", cat, cat), cat_flags)
				im.PopStyleColor()
				if !cat_open do continue

				for v, vi in g.variables {
					if !v.instance_editable || strings.has_prefix(v.name, "_") || vi >= engine.VG_MAX_VARS do continue
					vcat := v.category != "" ? v.category : "Default"
					if vcat != cat do continue

					hum := widgets.humanize_label(v.name, context.temp_allocator)
					is_ov := _has_override_key(r.instance_overrides, v.name)
					ck := engine.vg_resolve_container_kind(v)
					vtype_str := engine.vg_var_odin_type_ex(g, v)

					im.PushIDInt(i32(vi))

					if ck != .Single {
						if filtering && !inspector.filter_matches(v.name, hum, "Blueprint", is_ov) {
							im.PopID()
							continue
						}
						c_ic := ck == .Slice ? icons.ICON_MD_VIEW_ARRAY : (ck == .Dynamic_Array ? icons.ICON_MD_STACKS_LAYERS : icons.ICON_MD_GRID_3X3)
						_, _, v_col := thm.studio_var_icon_and_color(v.pin_type, true, ck == .Bounded_Array, false)
						im.AlignTextToFramePadding()
						im.TextColored(v_col, "%s", fmt.ctprintf("%s", c_ic))
						im.SameLine(0, 4)
						if is_ov do im.PushStyleColorImVec4(.Text, inspector.override_text_color())
						widgets.textf("%s", hum)
						if is_ov do im.PopStyleColor()
						widgets.tooltip(fmt.ctprintf("%s : %s", v.name, vtype_str))
						if is_ov {
							im.SameLine()
							if im.SmallButton(fmt.ctprintf("%s##BpArrRes_%d", icons.ICON_MD_REFRESH, vi)) {
								_push_runner_override_with_undo(ctx, r, runner_handle, runner_ok, v.name, "", false)
							}
							widgets.tooltip("Reset array to Blueprint default")
						}
						if v.pin_type == .Float {
							edit_seq := make([dynamic]f32, 0, len(v.default_f32_list), context.temp_allocator)
							if cur_seq, has_seq := bb.var_f32_seqs[v.name]; has_seq {
								for val in cur_seq do append(&edit_seq, val)
							} else {
								for val in v.default_f32_list do append(&edit_seq, val)
							}
							im.Indent(10)
							if vs.draw_f32_list_editor(fmt.tprintf("vsr_f32s_%d", vi), &edit_seq, 0, 0, use_temp_alloc = true) {
								new_list_str := vs.format_f32_list_override(edit_seq[:], context.temp_allocator)
								_push_runner_override_with_undo(ctx, r, runner_handle, runner_ok, v.name, new_list_str, im.IsAnyItemActive())
								engine.visual_script_sync_entity_var_f32_seq(r.owner, v.name, raw_data(edit_seq[:]), i32(len(edit_seq)), -1)
							}
							im.Unindent(10)
						}
						im.PopID()
						continue
					}

					if v.pin_type == .Struct_Val {
						flds, sz, _ := engine.vg_struct_layout(g, v.custom_type_name, context.temp_allocator)
						parent_match := !filtering || inspector.filter_matches(v.name, hum, "Blueprint", is_ov)
						any_field_match := parent_match
						if !any_field_match {
							for fl in flds {
								if fl.container_kind != .Single do continue
								if strings.has_prefix(fl.name, "_") || _is_struct_field_hidden(g, v.custom_type_name, fl.name) do continue
								if fl.pin_type in (bit_set[hot.Hot_Pin_Type]{.Exec, .Delegate, .Struct_Val}) do continue
								dkey := fmt.tprintf("%s.%s", v.name, fl.name)
								fov := _has_override_key(r.instance_overrides, dkey)
								fhum := widgets.humanize_label(fl.name, context.temp_allocator)
								if inspector.filter_matches(fl.name, fhum, "Blueprint", fov) {
									any_field_match = true
									break
								}
							}
						}
						if !any_field_match {
							im.PopID()
							continue
						}

						if filtering do im.SetNextItemOpen(true)
						_, t_icon, v_col := thm.studio_var_icon_and_color(v.pin_type, false, false, false)
						im.TextColored(v_col, "%s", fmt.ctprintf("%s", t_icon))
						im.SameLine(0, 4)
						if im.TreeNodeEx(fmt.ctprintf("%s : %s##vsr_st_%d", hum, v.custom_type_name, vi), {.DefaultOpen}) {
							if v.tooltip_text != "" {
								widgets.tooltip(fmt.ctprintf("%s", v.tooltip_text))
							}
							blob_slice := bb.var_blobs[v.name]
							for fl, fi in flds {
								if fl.container_kind != .Single do continue
								if strings.has_prefix(fl.name, "_") || _is_struct_field_hidden(g, v.custom_type_name, fl.name) do continue
								if fl.pin_type in (bit_set[hot.Hot_Pin_Type]{.Exec, .Delegate, .Struct_Val}) do continue
								dotted_key := fmt.tprintf("%s.%s", v.name, fl.name)
								is_fov := _has_override_key(r.instance_overrides, dotted_key)
								fhum := widgets.humanize_label(fl.name, context.temp_allocator)
								if filtering && !parent_match && !inspector.filter_matches(fl.name, fhum, "Blueprint", is_fov) {
									continue
								}
								im.PushIDInt(i32(fi))
								f_slot, f_init_str := _read_struct_field_slot(blob_slice[:], fl)
								f_id := fmt.tprintf("vsr_sf_%d_%d", vi, fi)
								f_ch, f_ed_s := _draw_bp_unified_field_row(
									ctx, r, g, runner_handle, runner_ok, f_id,
									fl.pin_type, fl.custom_type, &f_slot, f_init_str,
									fl.name, fmt.tprintf("%v", fl.pin_type), "",
									v.name, fl.name, vi, sz, is_fov, {},
								)
								if f_ch {
									new_fv := (fl.pin_type == .String || fl.pin_type == .Asset) \
										? f_ed_s \
										: vs.format_slot_override_value(fl.pin_type, &f_slot, "", context.temp_allocator)
									_push_runner_override_with_undo(ctx, r, runner_handle, runner_ok, dotted_key, new_fv, im.IsAnyItemActive())
									_sync_runner_struct_to_live_bb(r, g, v.name, sz)
								}
								im.PopID()
							}
							im.TreePop()
						}
						im.PopID()
						continue
					}

					if filtering && !inspector.filter_matches(v.name, hum, "Blueprint", is_ov) {
						im.PopID()
						continue
					}

					init_str := hot.slot_read_string(&bb.slots[vi])
					id_tag   := fmt.tprintf("vsr_var_%d", vi)
					changed, edited_str := _draw_bp_unified_field_row(
						ctx, r, g, runner_handle, runner_ok, id_tag,
						v.pin_type, v.custom_type_name, &bb.slots[vi], init_str,
						v.name, vtype_str, v.tooltip_text,
						v.name, "", vi, 0, is_ov, _bp_var_default_vec4(v),
					)
					if changed {
						new_val_str := (v.pin_type == .String || v.pin_type == .Asset) \
							? edited_str \
							: vs.format_slot_override_value(v.pin_type, &bb.slots[vi], "", context.temp_allocator)
						_push_runner_override_with_undo(ctx, r, runner_handle, runner_ok, v.name, new_val_str, im.IsAnyItemActive())
						_sync_runner_scalar_to_live_bb(r, g, vi, v.pin_type, new_val_str)
					}
					im.PopID()
				}
				im.TreePop()
			}

			if r.instance_overrides != "" {
				if im.SmallButton("Reset All to Blueprint Defaults") {
					before_json := undo.capture_json(&r.instance_overrides, typeid_of(string), context.temp_allocator)
					delete(r.instance_overrides)
					r.instance_overrides = ""
					inspector.field_edit_begin(
						&r.instance_overrides,
						typeid_of(string),
						offset_of(engine.VisualScriptRunner, instance_overrides),
						"Reset Blueprint Overrides",
						before_json,
					)
					inspector.field_edit_end()
					inspector.record_nested_override(ctx.ptr, ctx.tid, "instance_overrides", true)
					inspector.mark_inspector_changed()
				}
			}
		}
	}

	if !inspector.filter_is_active() {
		im.Separator()
		if im.TreeNodeEx("Advanced Runner Properties##vsr_raw", {}) {
			inspector.draw_component(ctx)
			im.TreePop()
		}
	}
}
