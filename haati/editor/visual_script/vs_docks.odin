package visual_script

// =============================================================================
// UNIFIED GRAPH STUDIO DOCKS & SHARED SLOT EDITORS (`vs_docks.odin`)
// =============================================================================
// Column 1 ("My Graph"), Column 3 ("Details Inspector"), shared variable/slot
// editors (`draw_hot_slot_value_editor`, `format_slot_override_value`), and
// enum/struct/delegate dock helpers.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:reflect"
import "core:strings"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import "haati:engine"
import hot "haati:engine/hot_api"
import im "haati:external/odin-imgui"

@(private)
_container_creator_label :: #force_inline proc(ck: engine.VG_Container_Kind) -> cstring {
	switch ck {
	case .Single:        return "Single"
	case .Slice:         return "[] Slice"
	case .Dynamic_Array: return "[+] Dyn"
	case .Fixed_Array:   return "[N] Fixed"
	case .Bounded_Array: return "[<=N] Bounded"
	}
	return "Single"
}

@(private)
_container_short_badge :: #force_inline proc(ck: engine.VG_Container_Kind) -> cstring {
	switch ck {
	case .Single:        return icons.ICON_MD_LINE_END_CIRCLE
	case .Fixed_Array:   return fmt.ctprintf("%s [N]", icons.ICON_MD_GRID_3X3)
	case .Bounded_Array: return fmt.ctprintf("%s [<=]", icons.ICON_MD_DATA_ARRAY)
	case .Slice:         return fmt.ctprintf("%s []", icons.ICON_MD_VIEW_ARRAY)
	case .Dynamic_Array: return fmt.ctprintf("%s [+]", icons.ICON_MD_STACKS_LAYERS)
	}
	return icons.ICON_MD_LINE_END_CIRCLE
}

@(private)
_container_display_label :: #force_inline proc(ck: engine.VG_Container_Kind) -> cstring {
	switch ck {
	case .Single:        return fmt.ctprintf("%s Single Value (T)", icons.ICON_MD_LINE_END_CIRCLE)
	case .Slice:         return fmt.ctprintf("%s [] Slice View ([]T)", icons.ICON_MD_VIEW_ARRAY)
	case .Dynamic_Array: return fmt.ctprintf("%s [dynamic] Heap Array ([dynamic]T)", icons.ICON_MD_STACKS_LAYERS)
	case .Fixed_Array:   return fmt.ctprintf("%s [N] Fixed Stack Array ([N]T)", icons.ICON_MD_GRID_3X3)
	case .Bounded_Array: return fmt.ctprintf("%s [<=N] Bounded Stack Array", icons.ICON_MD_DATA_ARRAY)
	}
	return fmt.ctprintf("%s Single Value (T)", icons.ICON_MD_LINE_END_CIRCLE)
}

@(private = "file")
_container_icon_and_color :: proc(v: engine.VG_Var_Decl) -> (c_icon: cstring, t_icon: cstring, col: im.Vec4) {
	ck := engine.vg_resolve_container_kind(v)
	c_icon, t_icon, col = thm.studio_var_icon_and_color(v.pin_type, ck != .Single, ck == .Bounded_Array, false)
	if ck == .Slice {
		c_icon = icons.ICON_MD_VIEW_ARRAY
	} else if ck == .Dynamic_Array {
		c_icon = icons.ICON_MD_STACKS_LAYERS
	}
	return
}

@(private)
_draw_container_kind_menu_items :: proc(cur_ck: engine.VG_Container_Kind, pt: hot.Hot_Pin_Type) -> (chosen: engine.VG_Container_Kind, changed: bool) {
	_ = pt
	order := [5]engine.VG_Container_Kind{.Single, .Slice, .Dynamic_Array, .Fixed_Array, .Bounded_Array}
	for opt in order {
		if im.MenuItem(_container_display_label(opt), nil, cur_ck == opt) {
			return opt, opt != cur_ck
		}
		if opt == .Slice {
			widgets.tooltip_unsafe("Zero-copy []T view compatible with native Odin slices & sub-slices.", bp_unsafe_tooltip_warning(pt, .Slice, false))
		}
	}
	return cur_ck, false
}

// Shared inline `[+ Element]` / `DragFloat` / `[x]` float slice & dynamic-array editor used by Blueprint Details & Scene Inspector.
draw_f32_list_editor :: proc(
	id_prefix: string,
	list: ^[dynamic]f32,
	min_v: f32 = 0.0,
	max_v: f32 = 0.0,
	use_temp_alloc: bool = false,
) -> (changed: bool) {
	if list == nil do return false
	prev_alloc := context.allocator
	if use_temp_alloc {
		context.allocator = context.temp_allocator
	} else {
		context.allocator = runtime.default_allocator()
	}
	defer context.allocator = prev_alloc

	has_range := max_v > min_v
	for i := 0; i < len(list^); i += 1 {
		im.PushIDInt(i32(i))
		im.TextDisabled("[%d]", i32(i))
		im.SameLine(0, 4)
		im.SetNextItemWidth(max(im.GetContentRegionAvail().x - 28.0, 64.0))
		val := list^[i]
		ch := widgets.drag_float_ue(fmt.ctprintf("##%s_el", id_prefix), &val, 0.02, has_range, min_v, max_v, "%.3f")
		_record_undo_on_widget_activate()
		if ch {
			list^[i] = val
			changed = true
		}
		im.SameLine(0, 4)
		if im.SmallButton(fmt.ctprintf("%s##%s_del", icons.ICON_MD_CLOSE, id_prefix)) {
			ordered_remove(list, i)
			changed = true
			im.PopID()
			break
		}
		im.PopID()
	}
	if im.SmallButton(fmt.ctprintf("+ Element##%s_add", id_prefix)) {
		append(list, f32(0.0))
		changed = true
	}
	if len(list^) > 0 {
		im.SameLine(0, 6)
		if im.SmallButton(fmt.ctprintf("Clear##%s_clr", id_prefix)) {
			clear(list)
			changed = true
		}
	}
	return changed
}

// Formats a float slice/dynamic array into `[a,b,c]` instance_overrides syntax.
format_f32_list_override :: proc(vals: []f32, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, len(vals) * 10 + 4, allocator)
	strings.write_byte(&sb, '[')
	for v, i in vals {
		if i > 0 do strings.write_byte(&sb, ',')
		fmt.sbprintf(&sb, "%.4g", v)
	}
	strings.write_byte(&sb, ']')
	return strings.to_string(sb)
}

// =============================================================================
// Column 1 (Left Dock): Unreal-Style "My Blueprint" + Domain Quick Spawners
// =============================================================================

@(private)
_draw_pin_type_combo :: proc(id: cstring, cur_pt_i32: ^i32, width: f32 = 72.0) -> (changed: bool) {
	cur_pt := hot.Hot_Pin_Type(clamp(cur_pt_i32^, 0, i32(len(hot.Hot_Pin_Type) - 1)))
	if cur_pt == .Exec do cur_pt = .Int
	cur_vis := thm.STUDIO_PIN_TABLE[cur_pt]
	im.SetNextItemWidth(width)
	if im.BeginCombo(id, fmt.ctprintf("%s %s", cur_vis.type_icon, cur_vis.odin_label)) {
		for pt in thm.STUDIO_PICKER_TYPES {
			vis := thm.STUDIO_PIN_TABLE[pt]
			col := thm.studio_pin_color(pt)
			is_sel := pt == cur_pt
			im.PushStyleColorImVec4(.Text, col)
			if im.Selectable(fmt.ctprintf("%s %s##pt_%d", vis.type_icon, vis.odin_label, int(pt)), is_sel) {
				if cur_pt_i32^ != i32(pt) {
					cur_pt_i32^ = i32(pt)
					changed = true
				}
			}
			im.PopStyleColor()
			if pt == .Raw_Ptr {
				widgets.tooltip_unsafe("Zero-cost 64-bit untyped Odin rawptr.", bp_unsafe_tooltip_warning(.Raw_Ptr, .Single, false))
			}
			if is_sel do im.SetItemDefaultFocus()
		}
		im.EndCombo()
	}
	return changed
}

@(private)
_draw_left_my_blueprint_dock :: proc(width, height: f32) {
	p := thm.palette()
	open := im.BeginChild("##bp_left_my_blueprint", {width, height}, {.Borders})
	defer im.EndChild()
	if !open do return

	im.TextColored(p.accent, icons.ICON_MD_ACCOUNT_TREE + " MY GRAPH")
	im.Separator()

	// --- Section 1: Events & Procedures ---
	if im.CollapsingHeader(icons.ICON_MD_DIAMOND + " Events & Procedures", {.DefaultOpen}) {
		has_init          := false
		has_tick          := false
		has_destroy       := false
		has_on_hit        := false
		has_overlap_enter := false
		has_overlap_exit  := false
		for n_idx := 0; n_idx < len(_vs.graph.nodes); n_idx += 1 {
			n := &_vs.graph.nodes[n_idx]
			if n.inline_parent_uid != 0 do continue
			if n.kind == .Event_Init          do has_init          = true
			if n.kind == .Event_Tick          do has_tick          = true
			if n.kind == .Event_Destroy       do has_destroy       = true
			if n.kind == .Event_On_Hit        do has_on_hit        = true
			if n.kind == .Event_On_Overlap_Enter do has_overlap_enter = true
			if n.kind == .Event_On_Overlap_Exit  do has_overlap_exit  = true

			is_top_odin_proc := n.kind == .Odin_Function_Node && n.owner_proc == "" && !engine.vg_is_inline_odin_stmt_node(n)
			if n.kind == .Event_Init || n.kind == .Event_Tick || n.kind == .Event_Destroy || n.kind == .Event_On_Hit || n.kind == .Event_On_Overlap_Enter || n.kind == .Event_On_Overlap_Exit || n.kind == .Event_On_Gameplay_Event || n.kind == .Event_Rig_Eval || n.kind == .Custom_Proc_Entry || is_top_odin_proc {
				is_sel := _vs.selected_node_uid == n.uid && _vs.selected_var_idx < 0 && _vs.selected_struct_idx < 0
				is_sub_active := n.kind == .Custom_Proc_Entry && _active_subgraph_str() == n.hot_proc_target
				prefix: cstring = icons.ICON_MD_PLAY_ARROW
				if n.kind == .Custom_Proc_Entry {
					prefix = icons.ICON_MD_DIAMOND
				} else if is_top_odin_proc {
					prefix = icons.ICON_MD_CODE
				}
				ret_tag := ""
				if n.kind == .Custom_Proc_Entry {
					if rn := engine.vg_find_proc_return_node(&_vs.graph, n.hot_proc_target); rn != nil {
						rstart := (len(rn.inputs) > 0 && rn.inputs[0].pin_type == .Exec) ? 1 : 0
						if len(rn.inputs) > rstart {
							ret_tag = n.is_pure ? " -> [Pure]" : " -> [Ret]"
						}
					}
				}
				lbl := n.kind == .Custom_Proc_Entry \
					? fmt.ctprintf("%s %s%s##ev_%d", prefix, n.hot_proc_target, ret_tag, n.uid) \
					: fmt.ctprintf("%s %s##ev_%d", prefix, n.title, n.uid)
				avail_row := im.GetContentRegionAvail().x
				sel_row_w := f32(0)
				if n.kind == .Custom_Proc_Entry {
					sel_row_w = max(avail_row - thm.px(114.0), thm.px(84.0))
				} else if is_top_odin_proc {
					sel_row_w = max(avail_row - thm.px(64.0), thm.px(96.0))
				}
				if im.Selectable(lbl, is_sel || is_sub_active, {}, {sel_row_w, 0}) {
					_vs.selected_var_idx          = -1
					_vs.selected_struct_idx       = -1
					_vs.selected_struct_field_idx = -1
					if n.kind == .Custom_Proc_Entry {
						_navigate_to_subgraph(n.hot_proc_target)
					} else {
						_navigate_to_subgraph("")
						_focus_canvas_on_node(n)
					}
				}
				if is_top_odin_proc {
					n_uid := n.uid
					im.SameLine(0, 4)
					if im.SmallButton(fmt.ctprintf("%s##exp_op_%d", n.inline_expanded ? "Fold" : "Expand", n_uid)) {
						if n.inline_expanded {
							_ = _collapse_node_inline_compound(n_uid)
						} else {
							_ = _expand_node_inline_compound(n_uid, false)
						}
						break
					}
					widgets.tooltip(n.inline_expanded ? "Collapse inline visual node bubble" : "Expand this Odin procedure into visual nodes in-place")
				}
				if n.kind == .Custom_Proc_Entry {
					n_uid := n.uid
					n_target := strings.clone(n.hot_proc_target, context.temp_allocator)
					if im.BeginDragDropSource({.SourceAllowNullID}) {
						im.SetDragDropPayload("MH_BP_PROC", raw_data(n_target), uint(len(n_target)))
						widgets.textf("%s Call %s()", icons.ICON_MD_DIAMOND, n_target)
						im.EndDragDropSource()
					}
					im.SameLine(0, 2)
					if im.SmallButton(fmt.ctprintf("Call##cp_%d", n_uid)) {
						_spawn_graph_node(.Call_Blueprint_Proc, _canvas_view_spawn_pos(0.4), n_target)
						break
					}
					widgets.tooltip("Spawn a `Call Blueprint Procedure` node for this procedure")
					im.SameLine(0, 2)
					if im.SmallButton(fmt.ctprintf("Dup##dpp_%d", n_uid)) {
						dup_arr := [1]int{n_uid}
						vs_push_undo()
						prev_a := context.allocator
						context.allocator = runtime.default_allocator()
						new_u := make([dynamic]int, 0, 4, context.temp_allocator)
						n_dup := engine.vg_duplicate_nodes_in_graph(&_vs.graph, dup_arr[:], {48.0, 48.0}, "", &new_u)
						context.allocator = prev_a
						if n_dup > 0 {
							_vs.dirty_unbaked    = true
							_vs.last_edit_origin = .Visual_Graph
							_sync_ide_blueprint_context()
							break
						}
					}
					widgets.tooltip("Duplicate procedure & its body (Ctrl+D)")
					im.SameLine(0, 2)
					if im.SmallButton(fmt.ctprintf("Ren##rnp_%d", n_uid)) {
						_ = vs_start_inline_rename_for_node(n_uid)
					}
					widgets.tooltip("Rename procedure (F2)")
					im.SameLine(0, 2)
					if im.SmallButton(fmt.ctprintf("X##dlp_%d", n_uid)) {
						del_target := n_target
						vs_push_undo()
						prev_alloc := context.allocator
						context.allocator = runtime.default_allocator()
						deleted := engine.vg_delete_custom_proc(&_vs.graph, n_uid)
						context.allocator = prev_alloc
						if deleted {
							if _active_subgraph_str() == del_target {
								_navigate_to_subgraph("")
							}
							_vs.dirty_unbaked = true
							_sync_ide_blueprint_context()
							break
						}
					}
					widgets.tooltip("Delete procedure & clean up callers")
				}
			}
		}

		// Domain-filtered `+ Add Event...` popup (keeps plain component scripts uncluttered while still
		// offering all lifecycle/physics/gameplay/rig events cleanly on demand!)
		is_anim_dom := (_vs.graph.domain == .Anim_Motion)
		if im.Button(fmt.ctprintf("%s + Add Event...##bp_add_ev_btn", icons.ICON_MD_BOLT), {-1, 0}) {
			im.OpenPopup("##bp_add_event_popup")
		}
		widgets.tooltip("Add a lifecycle, physics, gameplay, or rig event entry node applicable to this script.")
		if im.BeginPopup("##bp_add_event_popup") {
			show_all := _vs.add_event_show_all_domains
			if !is_anim_dom || show_all {
				im.TextDisabled("Lifecycle")
				if !has_init && im.MenuItem(fmt.ctprintf("%s On Init (BeginPlay / Spawn)", icons.ICON_MD_PLAY_ARROW)) {
					_spawn_graph_node(.Event_Init, {40, 60})
				}
				if !has_tick && im.MenuItem(fmt.ctprintf("%s On Tick (Opt-In Frame Update)", icons.ICON_MD_PLAY_ARROW)) {
					_spawn_graph_node(.Event_Tick, {40, 220})
				}
				if !has_destroy && im.MenuItem(fmt.ctprintf("%s On Destroy (EndPlay Cleanup)", icons.ICON_MD_PLAY_ARROW)) {
					_spawn_graph_node(.Event_Destroy, {40, 380})
				}
				im.Separator()
				im.TextDisabled("Physics & Gameplay")
				if !has_on_hit && im.MenuItem(fmt.ctprintf("%s On Hit (Solid Impulse)", icons.ICON_MD_BOLT)) {
					_spawn_graph_node(.Event_On_Hit, {40, 520})
				}
				if !has_overlap_enter && im.MenuItem(fmt.ctprintf("%s On Overlap Enter (Trigger)", icons.ICON_MD_BOLT)) {
					_spawn_graph_node(.Event_On_Overlap_Enter, {40, 680})
				}
				if !has_overlap_exit && im.MenuItem(fmt.ctprintf("%s On Overlap Exit (Trigger)", icons.ICON_MD_BOLT)) {
					_spawn_graph_node(.Event_On_Overlap_Exit, {40, 840})
				}
				if im.MenuItem(fmt.ctprintf("%s On Gameplay Event (Tag-Filtered)", icons.ICON_MD_BOLT)) {
					_spawn_graph_node(.Event_On_Gameplay_Event, _canvas_view_spawn_pos(0.25), "Gameplay.Custom")
				}
			}
			if is_anim_dom || show_all {
				if !is_anim_dom do im.Separator()
				im.TextDisabled("Animation / Body Harmonics")
				if im.MenuItem(fmt.ctprintf("%s Rig Eval (Body Harmonics)", icons.ICON_MD_WIDGETS)) {
					_vs.graph.domain = .Anim_Motion
					_spawn_graph_node(.Event_Rig_Eval, _canvas_view_spawn_pos(0.25), "Custom_Rig_Harmonics")
				}
			}
			im.Separator()
			im.Checkbox("Show All Domains", &_vs.add_event_show_all_domains)
			im.EndPopup()
		}

		proc_avail := im.GetContentRegionAvail().x
		im.SetNextItemWidth(-1)
		im.InputTextWithHint("##new_proc_nm", "New procedure name...", cstring(raw_data(_vs.new_proc_buf[:])), len(_vs.new_proc_buf))
		btn_half := max((proc_avail - 4.0) * 0.5, thm.px(64.0))
		if im.Button(fmt.ctprintf("+ %s Proc", icons.ICON_MD_DIAMOND), {btn_half, 0}) {
			pnm := sanitize_odin_ident(strings.trim_space(widgets.buf_str(_vs.new_proc_buf[:])), context.temp_allocator)
			if pnm != "" && engine.vg_find_custom_proc_node(&_vs.graph, pnm) == nil {
				_spawn_graph_node(.Custom_Proc_Entry, _canvas_view_spawn_pos(0.28), pnm)
				_vs.new_proc_buf[0] = 0
			}
		}
		widgets.tooltip("Create a new Blueprint Procedure / Event (bindable to `hot.bind_input` or Custom Delegates)")
		im.SameLine(0, 4)
		if im.Button(fmt.ctprintf("+ %s Return", icons.ICON_MD_LINE_START_ARROW), {btn_half, 0}) {
			raw_nm := sanitize_odin_ident(strings.trim_space(widgets.buf_str(_vs.new_proc_buf[:])), context.temp_allocator)
			if raw_nm == "" do raw_nm = _next_unique_custom_event_name("Calc_Value", context.temp_allocator)
			vs_push_undo()
			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			e_uid, _ := engine.vg_create_returning_proc_tunnel(&_vs.graph, raw_nm, "result", .Float, true, {100.0, 140.0})
			context.allocator = prev_alloc
			if en := engine.vg_find_node(&_vs.graph, e_uid); en != nil {
				_vs.dirty_unbaked    = true
				_vs.last_edit_origin = .Visual_Graph
				_vs.new_proc_buf[0]  = 0
				_navigate_to_subgraph(en.hot_proc_target)
				_sync_ide_blueprint_context()
			}
		}
		widgets.tooltip("Create an Expandable Returning Procedure Tunnel (`Entry -> visual nodes -> Return`) that opens in its own breadcrumb sub-graph!")
	}

	// --- Section 1b: Quick Input Actions (Drag straight onto Canvas -> Bind Input!) ---
	if im.CollapsingHeader(icons.ICON_MD_BOLT + " Input Actions") {
		quick_acts := _merged_input_actions(context.temp_allocator)
		for act, ai in quick_acts {
			if act == "" do continue
			im.Selectable(fmt.ctprintf("%s %s##qa_%d", icons.ICON_MD_BOLT, act, ai), false, {}, {max(im.GetContentRegionAvail().x - thm.px(28.0), thm.px(80.0)), 0})
			if im.BeginDragDropSource({.SourceAllowNullID}) {
				im.SetDragDropPayload("MH_BP_INPUT_ACT", raw_data(act), uint(len(act)))
				widgets.textf("%s Bind Input: %s", icons.ICON_MD_BOLT, act)
				im.EndDragDropSource()
			}
			im.SameLine(0, 4)
			if im.SmallButton(fmt.ctprintf("+##qab_%d", ai)) {
				_ = _spawn_hot_bind_input_node(_canvas_view_spawn_pos(0.35), act)
			}
			widgets.tooltip("Drag onto canvas or click `+` to spawn a `hot.bind_input` Call_Proc node for this action")
		}
	}

	im.Separator()

	// --- Section 2: Unified Structs & Fields (Self State Component + POD Structs, Active Struct Target) ---
	if im.CollapsingHeader(icons.ICON_MD_DATA_OBJECT + " Structs & Fields", {.DefaultOpen}) {
		engine.vg_sync_blackboard(&_vs.graph, &_vs.preview_bb)

		// Auto-select the file's primary struct (e.g. `@(component) TestMarker`) when no Blueprint State
		// variables exist, eliminating the empty phantom `This.State` screen on pure Odin scripts!
		if _vs.active_struct_target == "" && len(_vs.graph.variables) == 0 && len(_vs.graph.structs) > 0 {
			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			_vs.active_struct_target = strings.clone(_vs.graph.structs[0].name)
			context.allocator = prev_alloc
		}

		// Ensure `_vs.active_struct_target` resolves to an existing `struct` or `bit_field`
		// (else target the graph's primary component struct `This.<PrimaryName>`).
		active_st_idx := -1
		active_bf_idx := -1
		if _vs.active_struct_target != "" {
			for &st, si in _vs.graph.structs {
				if st.name == _vs.active_struct_target {
					active_st_idx = si
					break
				}
			}
			if active_st_idx < 0 {
				for &bf, bfi in _vs.graph.bit_fields {
					if bf.name == _vs.active_struct_target {
						active_bf_idx = bfi
						break
					}
				}
			}
			if active_st_idx < 0 && active_bf_idx < 0 {
				prev_alloc := context.allocator
				context.allocator = runtime.default_allocator()
				delete(_vs.active_struct_target)
				_vs.active_struct_target = ""
				context.allocator = prev_alloc
			}
		}

		primary_nm := engine.vg_primary_state_name(&_vs.graph)
		active_lbl := active_st_idx >= 0 \
			? fmt.ctprintf("%s This.%s", icons.ICON_MD_WIDGETS, _vs.graph.structs[active_st_idx].name) \
			: (active_bf_idx >= 0 \
				? fmt.ctprintf("%s This.%s (bit_field)", icons.ICON_MD_GRID_3X3, _vs.graph.bit_fields[active_bf_idx].name) \
				: fmt.ctprintf("%s This.%s", icons.ICON_MD_DATA_OBJECT, primary_nm))
		im.TextDisabled("Active:")
		im.SameLine(0, 4)
		im.SetNextItemWidth(max(im.GetContentRegionAvail().x - 4.0, 120.0))
		if im.BeginCombo("##active_struct_sel", active_lbl) {
			if im.Selectable(fmt.ctprintf("%s This.%s (Primary Component Struct)", icons.ICON_MD_DATA_OBJECT, primary_nm), active_st_idx < 0 && active_bf_idx < 0) {
				if _vs.active_struct_target != "" {
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					delete(_vs.active_struct_target)
					_vs.active_struct_target = ""
					context.allocator = prev_alloc
				}
			}
			for &st, si in _vs.graph.structs {
				flds, st_sz, st_al := engine.vg_struct_layout(&_vs.graph, st.name, context.temp_allocator)
				data_b := 0
				for fl in flds do data_b += fl.size
				pad_b := max(st_sz - data_b, 0)
				tag := st.code_authored ? " [Code]" : ""
				pad_txt := pad_b > 0 ? fmt.tprintf(" · %dB pad", pad_b) : ""
				if im.Selectable(fmt.ctprintf("%s This.%s (%dB · al %d%s)%s##sel_st_%d", icons.ICON_MD_WIDGETS, st.name, st_sz, st_al, pad_txt, tag, si), active_st_idx == si) {
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					if _vs.active_struct_target != "" do delete(_vs.active_struct_target)
					_vs.active_struct_target = strings.clone(st.name)
					context.allocator = prev_alloc
				}
			}
			for &bf, bfi in _vs.graph.bit_fields {
				bf_sz := engine.vg_bit_field_byte_size(bf)
				if im.Selectable(fmt.ctprintf("%s This.%s (bit_field %s · %dB)##sel_bf_%d", icons.ICON_MD_GRID_3X3, bf.name, bf.backing_type, bf_sz, bfi), active_bf_idx == bfi) {
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					if _vs.active_struct_target != "" do delete(_vs.active_struct_target)
					_vs.active_struct_target = strings.clone(bf.name)
					context.allocator = prev_alloc
				}
			}
			im.EndCombo()
		}
		widgets.tooltip("Select which data type (`This.<StructName>` or `This.<BitFieldName>`) to inspect/edit — zero ambiguous 'self'!")

		if active_bf_idx >= 0 && active_bf_idx < len(_vs.graph.bit_fields) {
			bf := &_vs.graph.bit_fields[active_bf_idx]
			bf_sz := engine.vg_bit_field_byte_size(bf^)
			tot_bits := 0
			for m in bf.fields do tot_bits += max(m.bit_width, 1)
			im.TextColored(p.accent, "%s", fmt.ctprintf("This.%s : bit_field %s (%d/%d bits · %d B)", bf.name, bf.backing_type, tot_bits, bf_sz * 8, bf_sz))
			for m, mi in bf.fields {
				im.TextDisabled("  [%d] %s : %s | %d bit(s)", i32(mi), fmt.ctprintf("%s", m.name), fmt.ctprintf("%s", m.type_name), i32(m.bit_width))
			}
			if bf.code_authored {
				im.PushStyleColorImVec4(.Text, thm.studio_tokens().domain_odin)
				if im.SmallButton(fmt.ctprintf("%s Jump to Line %d##jbf_%d", icons.ICON_MD_CODE, max(bf.source_line, 1), active_bf_idx)) {
					_jump_to_bodin_line(bf.source_line)
				}
				im.PopStyleColor()
			}
		} else if active_st_idx < 0 {
			delete_var_idx := -1
			commit_inl_var_idx := -1
			for &v, vi in _vs.graph.variables {
				im.PushIDInt(i32(vi))
				is_rt_local := strings.has_prefix(v.name, "_")
				is_inl_edit := (_vs.inline_field_edit_kind == 1 && _vs.inline_field_edit_idx == vi)

				if is_inl_edit {
					avail_x := max(im.GetContentRegionAvail().x, thm.px(160.0))
					btns_w := thm.px(44.0)
					colon_w := thm.px(12.0)
					rem_w := max(avail_x - btns_w - colon_w, thm.px(100.0))
					nm_w := max(rem_w * 0.44, thm.px(52.0))
					tp_w := max(rem_w - nm_w, thm.px(52.0))
					if _vs.inline_field_focus_req {
						im.SetKeyboardFocusHere()
						_vs.inline_field_focus_req = false
					}
					im.SetNextItemWidth(nm_w)
					nm_enter := im.InputText("##inl_vnm", cstring(raw_data(_vs.inline_field_name_buf[:])), len(_vs.inline_field_name_buf), {.EnterReturnsTrue})
					im.SameLine(0, 3)
					im.AlignTextToFramePadding()
					im.TextDisabled(":")
					im.SameLine(0, 3)
					tp_commit, _ := vs_draw_odin_type_autocomplete("##inl_vtp", _vs.inline_field_type_buf[:], &_vs.graph, tp_w, "f32")
					im.SameLine(0, 3)
					ok_btn := im.SmallButton(fmt.ctprintf("%s##inl_vok", icons.ICON_MD_CHECK))
					im.SameLine(0, 2)
					esc_btn := im.SmallButton(fmt.ctprintf("%s##inl_vesc", icons.ICON_MD_CLOSE))
					if esc_btn || im.IsKeyPressed(.Escape, false) {
						_vs.inline_field_edit_kind = 0
					} else if nm_enter || tp_commit || ok_btn {
						commit_inl_var_idx = vi
					}
					im.PopID()
					continue
				}

				if is_rt_local {
					im.BeginDisabled()
					im.PushStyleColorImVec4(.Text, p.text_muted)
					_ = im.SmallButton(icons.ICON_MD_VISIBILITY_OFF)
					im.PopStyleColor()
					im.EndDisabled()
					widgets.tooltip("Runtime-local ('_' prefix): Always hidden in Scene Inspector and UNSAVED in .scene files.")
				} else {
					eye_col := v.instance_editable ? p.status_success : p.text_muted
					im.PushStyleColorImVec4(.Text, eye_col)
					if im.SmallButton(v.instance_editable ? icons.ICON_MD_VISIBILITY : icons.ICON_MD_VISIBILITY_OFF) {
						vs_push_undo()
						v.instance_editable = !v.instance_editable
						_vs.dirty_unbaked   = true
						_sync_ide_blueprint_context()
					}
					im.PopStyleColor()
					widgets.tooltip(v.instance_editable ? "Eye OPEN: Visible in Scene Inspector & Saved in .scene (Click to mark `hide`)" : "Eye CLOSED (`hide` tag): Hidden in Scene Inspector & still Saved in .scene (Click to expose)")
				}

				im.SameLine(0, 4)
				is_hidden := is_rt_local || !v.instance_editable
				c_icon, t_icon, v_col := _container_icon_and_color(v)
				im.TextColored(is_hidden ? thm.with_alpha(v_col, 0.50) : v_col, "%s", fmt.ctprintf("%s %s", c_icon, t_icon))
				im.SameLine(0, 4)
				is_vsel := _vs.selected_var_idx == vi
				sel_w := max(im.GetContentRegionAvail().x - thm.px(26.0), thm.px(64.0))
				if is_hidden {
					im.PushStyleColorImVec4(.Text, p.text_muted)
				}
				v_type_str := engine.vg_var_odin_type_ex(&_vs.graph, v)
				var_lbl := is_rt_local \
					? fmt.ctprintf("%s : %s  [private]", v.name, v_type_str) \
					: (!v.instance_editable \
						? fmt.ctprintf("%s : %s  [hidden]", v.name, v_type_str) \
						: fmt.ctprintf("%s : %s", v.name, v_type_str))
				if im.Selectable(var_lbl, is_vsel, {.AllowDoubleClick}, {sel_w, 0}) {
					_vs.selected_var_idx          = vi
					_vs.selected_struct_idx       = -1
					_vs.selected_struct_field_idx = -1
					_vs.selected_node_uid         = 0
					if im.IsMouseDoubleClicked(.Left) {
						_vs.inline_field_edit_kind = 1
						_vs.inline_field_edit_idx  = vi
						widgets.buf_set(_vs.inline_field_name_buf[:], v.name)
						widgets.buf_set(_vs.inline_field_type_buf[:], v_type_str)
						_vs.inline_field_focus_req = true
					}
				}
				if is_hidden {
					im.PopStyleColor()
				}
				if im.BeginDragDropSource() {
					cname := fmt.ctprintf("%s", v.name)
					im.SetDragDropPayload("MH_BP_VAR", rawptr(cname), uint(len(v.name) + 1))
					im.Text("%s", fmt.ctprintf("%s %s (Ctrl = Get, Alt = Set)", icons.ICON_MD_DATA_OBJECT, v.name))
					im.EndDragDropSource()
				}
				widgets.tooltip_unsafe_delayed(
					"Double-click to edit name & Odin type inline, drag into canvas (Ctrl = Get, Alt = Set), or right-click for actions",
					bp_unsafe_tooltip_warning(v.pin_type, engine.vg_resolve_container_kind(v), false),
				)
				if im.BeginPopupContextItem(fmt.ctprintf("##bp_var_ctx_%d", vi)) {
					if im.MenuItem(fmt.ctprintf("%s Edit Inline (name : type)", icons.ICON_MD_EDIT)) {
						_vs.inline_field_edit_kind = 1
						_vs.inline_field_edit_idx  = vi
						widgets.buf_set(_vs.inline_field_name_buf[:], v.name)
						widgets.buf_set(_vs.inline_field_type_buf[:], v_type_str)
						_vs.inline_field_focus_req = true
					}
					if im.MenuItem(fmt.ctprintf("%s Get '%s'", icons.ICON_MD_DATA_OBJECT, v.name)) {
						_spawn_graph_node(.Get_Variable, _canvas_view_spawn_pos(0.38), v.name)
					}
					if im.MenuItem(fmt.ctprintf("%s Set '%s'", icons.ICON_MD_EDIT, v.name)) {
						_spawn_graph_node(.Set_Variable, _canvas_view_spawn_pos(0.42), v.name)
					}
					if !is_rt_local {
						if im.MenuItem(v.instance_editable ? "Hide in Scene Inspector" : "Expose in Scene Inspector") {
							vs_push_undo()
							v.instance_editable = !v.instance_editable
							_vs.dirty_unbaked   = true
							_sync_ide_blueprint_context()
						}
					}
					im.Separator()
					im.PushStyleColorImVec4(.Text, p.status_error)
					if im.MenuItem(fmt.ctprintf("%s Delete Variable '%s'", icons.ICON_MD_DELETE, v.name)) {
						delete_var_idx = vi
					}
					im.PopStyleColor()
					im.EndPopup()
				}

				im.SameLine(0, 2)
				im.PushStyleColorImVec4(.Button, {0, 0, 0, 0})
				im.PushStyleColorImVec4(.Text, p.text_muted)
				if im.SmallButton(fmt.ctprintf("%s##vedit_btn", icons.ICON_MD_EDIT)) {
					_vs.inline_field_edit_kind = 1
					_vs.inline_field_edit_idx  = vi
					widgets.buf_set(_vs.inline_field_name_buf[:], v.name)
					widgets.buf_set(_vs.inline_field_type_buf[:], v_type_str)
					_vs.inline_field_focus_req = true
				}
				im.PopStyleColor(2)
				widgets.tooltip("Edit variable name & Odin type inline")
				im.PopID()
			}
			if commit_inl_var_idx >= 0 && commit_inl_var_idx < len(_vs.graph.variables) {
				vi := commit_inl_var_idx
				new_nm := sanitize_odin_ident(strings.trim_space(widgets.buf_str(_vs.inline_field_name_buf[:])), context.temp_allocator)
				new_tp := strings.trim_space(widgets.buf_str(_vs.inline_field_type_buf[:]))
				if new_nm != "" && new_nm != _vs.graph.variables[vi].name {
					vs_push_undo()
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					if engine.vg_rename_variable(&_vs.graph, vi, new_nm) {
						_vs.dirty_unbaked = true
						_sync_ide_blueprint_context()
					}
					context.allocator = prev_alloc
				}
				if new_tp != "" {
					_ = _set_var_type_expr_in_ram(vi, new_tp)
				}
				_vs.rename_target_var = -1
				_vs.inline_field_edit_kind = 0
			}
			if delete_var_idx >= 0 {
				if _vs.inline_field_edit_kind == 1 && _vs.inline_field_edit_idx == delete_var_idx {
					_vs.inline_field_edit_kind = 0
				}
				_delete_blueprint_variable(delete_var_idx)
			}

			// Compact single-line Odin inline creator: `name : type [ + ]` with live autocomplete!
			im.Spacing()
			if _vs.new_var_type_buf[0] == 0 {
				widgets.buf_set(_vs.new_var_type_buf[:], "f32")
			}
			nv_avail := max(im.GetContentRegionAvail().x, thm.px(160.0))
			nv_btn_w := thm.px(26.0)
			nv_col_w := thm.px(12.0)
			nv_rem   := max(nv_avail - nv_btn_w - nv_col_w - 8.0, thm.px(110.0))
			nv_nm_w  := max(nv_rem * 0.48, thm.px(56.0))
			nv_tp_w  := max(nv_rem - nv_nm_w, thm.px(56.0))

			if _vs.focus_new_var_name {
				im.SetKeyboardFocusHere()
				_vs.focus_new_var_name = false
			}
			im.SetNextItemWidth(nv_nm_w)
			nv_nm_enter := im.InputTextWithHint("##new_vname", "name", cstring(raw_data(_vs.new_var_buf[:])), len(_vs.new_var_buf), {.EnterReturnsTrue})
			// Support typing `hp: f16` directly in the name box (auto-splits on `:`)
			if raw_nv := widgets.buf_str(_vs.new_var_buf[:]); strings.index_byte(raw_nv, ':') >= 0 {
				if ci := strings.index_byte(raw_nv, ':'); ci >= 0 {
					lhs := strings.trim_space(raw_nv[:ci])
					rhs := strings.trim_space(raw_nv[ci + 1:])
					widgets.buf_set(_vs.new_var_buf[:], lhs)
					if rhs != "" {
						widgets.buf_set(_vs.new_var_type_buf[:], rhs)
					} else {
						_vs.new_var_type_buf[0] = 0
					}
					_vs.focus_new_var_type = true
				}
			}
			if nv_nm_enter {
				_vs.focus_new_var_type = true
			}
			im.SameLine(0, 3)
			im.AlignTextToFramePadding()
			im.TextDisabled(":")
			im.SameLine(0, 3)
			if _vs.focus_new_var_type {
				im.SetKeyboardFocusHere()
				_vs.focus_new_var_type = false
			}
			nv_tp_commit, _ := vs_draw_odin_type_autocomplete("##new_vtype_ac", _vs.new_var_type_buf[:], &_vs.graph, nv_tp_w, "f32")
			im.SameLine(0, 4)
			nv_add_btn := im.Button("+##add_v_go", {nv_btn_w, 0})
			widgets.tooltip("Add Self-State field (`name : type` — supports any Odin type: f16, ^T, []T, [dynamic]T, bit_set, structs, enums)")

			if (nv_tp_commit && im.IsKeyPressed(.Enter, false)) || nv_add_btn {
				vn := sanitize_odin_ident(strings.trim_space(widgets.buf_str(_vs.new_var_buf[:])), context.temp_allocator)
				vt_raw := strings.trim_space(widgets.buf_str(_vs.new_var_type_buf[:]))
				if vt_raw == "" do vt_raw = "f32"
				if vn != "" && engine.vg_find_var_index(&_vs.graph, vn) < 0 {
					vs_push_undo()
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					defer context.allocator = prev_alloc
					vpt, ck_add, flen, custom_t, _ := vs_parse_odin_type_expr(vt_raw, &_vs.graph, context.temp_allocator)
					is_col_name := widgets.is_color_field_name(vn)
					def_v3 := (vpt == .Vec3 && is_col_name) ? [3]f32{1, 1, 1} : [3]f32{}
					def_v4 := (vpt == .Vec4 && is_col_name) ? [4]f32{1, 1, 1, 1} : [4]f32{}
					append(&_vs.graph.variables, engine.VG_Var_Decl{
						name              = strings.clone(vn),
						pin_type          = vpt,
						is_array          = ck_add != .Single,
						container_kind    = ck_add,
						array_is_bounded  = ck_add == .Bounded_Array,
						array_count       = int(flen),
						custom_type_name  = custom_t != "" ? strings.clone(custom_t) : "",
						default_vec3      = def_v3,
						default_vec4      = def_v4,
						instance_editable = !strings.has_prefix(vn, "_"),
						category          = strings.clone("Default"),
						slider_min        = 0.0,
						slider_max        = 10.0,
					})
					_vs.new_var_buf[0]         = 0
					_vs.focus_new_var_name     = true
					_vs.selected_var_idx       = len(_vs.graph.variables) - 1
					_vs.selected_node_uid      = 0
					_vs.preview_bb.initialized = false
					_vs.dirty_unbaked          = true
					_sync_ide_blueprint_context()
				}
			}
		} else {
			st := &_vs.graph.structs[active_st_idx]
			im.PushIDInt(i32(3000 + active_st_idx))
			im.TextColored(thm.studio_pin_color(.Struct_Val), "%s", fmt.ctprintf("%s", st.name))
			im.SameLine()
			if im.SmallButton("Make") {
				n_uid := _spawn_graph_node(.Make_Struct, _canvas_view_spawn_pos(0.36), st.name)
				if nd := engine.vg_find_node(&_vs.graph, n_uid); nd != nil {
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					engine.vg_sync_struct_node_pins(&_vs.graph, nd, st.name)
					context.allocator = prev_alloc
					_vs.dirty_unbaked = true
				}
			}
			im.SameLine(0, 3)
			if im.SmallButton("Break") {
				n_uid := _spawn_graph_node(.Break_Struct, _canvas_view_spawn_pos(0.40), st.name)
				if nd := engine.vg_find_node(&_vs.graph, n_uid); nd != nil {
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					engine.vg_sync_struct_node_pins(&_vs.graph, nd, st.name)
					context.allocator = prev_alloc
					_vs.dirty_unbaked = true
				}
			}
			im.SameLine(0, 3)
			if st.code_authored {
				im.PushStyleColorImVec4(.Text, thm.studio_tokens().domain_odin)
				if im.SmallButton(fmt.ctprintf("%s L%d##jcode_st", icons.ICON_MD_CODE, max(st.source_line, 1))) {
					_jump_to_bodin_line(st.source_line)
				}
				im.PopStyleColor()
				widgets.tooltip("Struct declared in Zone 1 raw Odin code — click to view in Full .bodin!")
			} else if im.SmallButton("X") {
				vs_push_undo()
				prev_alloc := context.allocator
				context.allocator = runtime.default_allocator()
				delete(st.name)
				delete(st.using_parent_name)
				delete(st.using_field_name)
				for &f in st.fields {
					delete(f.name)
					delete(f.custom_type)
				}
				delete(st.fields)
				ordered_remove(&_vs.graph.structs, active_st_idx)
				if _vs.active_struct_target != "" {
					delete(_vs.active_struct_target)
					_vs.active_struct_target = ""
				}
				context.allocator = prev_alloc
				_vs.dirty_unbaked = true
				_sync_ide_blueprint_context()
				im.PopID()
				active_st_idx = -1
			}

			if active_st_idx >= 0 {
				st = &_vs.graph.structs[active_st_idx]
				im.SetNextItemWidth(max(im.GetContentRegionAvail().x - thm.px(46.0), thm.px(96.0)))
				cur_par := st.using_parent_name != "" ? fmt.ctprintf("%s", st.using_parent_name) : cstring("(no using parent)")
				if im.BeginCombo("using##up", cur_par) {
					if im.Selectable("(no using parent)", st.using_parent_name == "") {
						vs_push_undo()
						prev_alloc := context.allocator
						context.allocator = runtime.default_allocator()
						delete(st.using_parent_name)
						st.using_parent_name = ""
						delete(st.using_field_name)
						st.using_field_name = ""
						for &gn in _vs.graph.nodes {
							if (gn.kind == .Make_Struct || gn.kind == .Break_Struct) && gn.target_var_or_type == st.name {
								old_in, old_out := _vs_snapshot_node_pins(&gn, context.temp_allocator)
								engine.vg_sync_struct_node_pins(&_vs.graph, &gn, st.name)
								_vs_remap_and_prune_wires_after_reconfig(gn.uid, old_in, old_out)
							}
						}
						context.allocator = prev_alloc
						_vs.dirty_unbaked = true
						_sync_ide_blueprint_context()
					}
					for &ost in _vs.graph.structs {
						if ost.name == st.name do continue
						if im.Selectable(fmt.ctprintf("%s", ost.name), st.using_parent_name == ost.name) {
							vs_push_undo()
							prev_alloc := context.allocator
							context.allocator = runtime.default_allocator()
							delete(st.using_parent_name)
							st.using_parent_name = strings.clone(ost.name)
							delete(st.using_field_name)
							st.using_field_name = ""
							for &gn in _vs.graph.nodes {
								if (gn.kind == .Make_Struct || gn.kind == .Break_Struct) && gn.target_var_or_type == st.name {
									old_in, old_out := _vs_snapshot_node_pins(&gn, context.temp_allocator)
									engine.vg_sync_struct_node_pins(&_vs.graph, &gn, st.name)
									_vs_remap_and_prune_wires_after_reconfig(gn.uid, old_in, old_out)
								}
							}
							context.allocator = prev_alloc
							_vs.dirty_unbaked = true
							_sync_ide_blueprint_context()
						}
					}
					im.EndCombo()
				}

				toggle_hide_fi   := -1
				delete_field_idx := -1
				commit_inl_sf_fi := -1
				for fi := 0; fi < len(st.fields); fi += 1 {
					fld := &st.fields[fi]
					im.PushIDInt(i32(fi))
					is_rt_local := strings.has_prefix(fld.name, "_")
					is_hidden   := is_rt_local || fld.is_hidden
					is_inl_edit := (_vs.inline_field_edit_kind == 2 && _vs.inline_field_edit_st == active_st_idx && _vs.inline_field_edit_idx == fi)

					if is_inl_edit {
						avail_x := max(im.GetContentRegionAvail().x, thm.px(160.0))
						btns_w  := thm.px(44.0)
						colon_w := thm.px(12.0)
						rem_w   := max(avail_x - btns_w - colon_w, thm.px(100.0))
						nm_w    := max(rem_w * 0.44, thm.px(52.0))
						tp_w    := max(rem_w - nm_w, thm.px(52.0))
						if _vs.inline_field_focus_req {
							im.SetKeyboardFocusHere()
							_vs.inline_field_focus_req = false
						}
						im.SetNextItemWidth(nm_w)
						nm_enter := im.InputText("##inl_sfnm", cstring(raw_data(_vs.inline_field_name_buf[:])), len(_vs.inline_field_name_buf), {.EnterReturnsTrue})
						im.SameLine(0, 3)
						im.AlignTextToFramePadding()
						im.TextDisabled(":")
						im.SameLine(0, 3)
						tp_commit, _ := vs_draw_odin_type_autocomplete("##inl_sftp", _vs.inline_field_type_buf[:], &_vs.graph, tp_w, "f32")
						im.SameLine(0, 3)
						ok_btn := im.SmallButton(fmt.ctprintf("%s##inl_sfok", icons.ICON_MD_CHECK))
						im.SameLine(0, 2)
						esc_btn := im.SmallButton(fmt.ctprintf("%s##inl_sfesc", icons.ICON_MD_CLOSE))
						if esc_btn || im.IsKeyPressed(.Escape, false) {
							_vs.inline_field_edit_kind = 0
						} else if nm_enter || tp_commit || ok_btn {
							commit_inl_sf_fi = fi
						}
						im.PopID()
						continue
					}

					// 1. Visibility eye button (parity with State: toggles `hide` even on `@(component)` structs!)
					if is_rt_local {
						im.BeginDisabled()
						im.PushStyleColorImVec4(.Text, p.text_muted)
						_ = im.SmallButton(icons.ICON_MD_VISIBILITY_OFF)
						im.PopStyleColor()
						im.EndDisabled()
						widgets.tooltip("Private ('_' prefix): Always hidden in Scene Inspector.")
					} else {
						eye_col := !fld.is_hidden ? p.status_success : p.text_muted
						im.PushStyleColorImVec4(.Text, eye_col)
						if im.SmallButton(!fld.is_hidden ? icons.ICON_MD_VISIBILITY : icons.ICON_MD_VISIBILITY_OFF) {
							toggle_hide_fi = fi
						}
						im.PopStyleColor()
						widgets.tooltip(!fld.is_hidden ? "Visible in Scene Inspector (click to add `hide` tag)" : "Hidden via `hide` tag (click to expose in Scene Inspector)")
					}

					im.SameLine(0, 4)
					f_col := thm.studio_pin_color(fld.pin_type)
					ft_lbl := engine.vg_struct_field_odin_type(&_vs.graph, fld^, context.temp_allocator)
					widgets.text_coloredf(is_hidden ? thm.with_alpha(f_col, 0.50) : f_col, "%s", icons.ICON_MD_CIRCLE)
					im.SameLine(0, 3)
					is_fsel := (_vs.selected_struct_idx == active_st_idx && _vs.selected_struct_field_idx == fi)
					sel_w := max(im.GetContentRegionAvail().x - thm.px(26.0), thm.px(64.0))
					if is_hidden do im.PushStyleColorImVec4(.Text, p.text_muted)
					row_lbl := is_rt_local \
						? fmt.ctprintf("%s : %s  [private]##sf_row_%d", fld.name, ft_lbl, fi) \
						: (fld.is_hidden \
							? fmt.ctprintf("%s : %s  [hidden]##sf_row_%d", fld.name, ft_lbl, fi) \
							: fmt.ctprintf("%s : %s##sf_row_%d", fld.name, ft_lbl, fi))
					if im.Selectable(row_lbl, is_fsel, {.AllowDoubleClick}, {sel_w, 0}) {
						_vs.selected_struct_idx       = active_st_idx
						_vs.selected_struct_field_idx = fi
						_vs.selected_var_idx          = -1
						_vs.selected_node_uid         = 0
						if im.IsMouseDoubleClicked(.Left) {
							_vs.inline_field_edit_kind = 2
							_vs.inline_field_edit_st   = active_st_idx
							_vs.inline_field_edit_idx  = fi
							widgets.buf_set(_vs.inline_field_name_buf[:], fld.name)
							widgets.buf_set(_vs.inline_field_type_buf[:], ft_lbl)
							_vs.inline_field_focus_req = true
						}
					}
					if is_hidden do im.PopStyleColor()
					if im.BeginDragDropSource() {
						dotted_fld := fmt.tprintf("%s.%s", st.name, fld.name)
						cname := strings.clone_to_cstring(dotted_fld, context.temp_allocator)
						im.SetDragDropPayload("MH_BP_VAR", rawptr(cname), uint(len(dotted_fld) + 1))
						widgets.text_coloredf(f_col, "%s %s.%s (%s)  [Ctrl=Get | Alt=Set]", icons.ICON_MD_DATA_OBJECT, st.name, fld.name, ft_lbl)
						im.EndDragDropSource()
					}
					widgets.tooltip("Double-click to edit name & Odin type inline, drag onto canvas for Get/Set (Ctrl=Get, Alt=Set), or right-click for actions")

					if im.BeginPopupContextItem(fmt.ctprintf("##sf_ctx_%d", fi)) {
						if im.MenuItem(fmt.ctprintf("%s Edit Inline (name : type)", icons.ICON_MD_EDIT)) {
							_vs.inline_field_edit_kind = 2
							_vs.inline_field_edit_st   = active_st_idx
							_vs.inline_field_edit_idx  = fi
							widgets.buf_set(_vs.inline_field_name_buf[:], fld.name)
							widgets.buf_set(_vs.inline_field_type_buf[:], ft_lbl)
							_vs.inline_field_focus_req = true
						}
						if !is_rt_local {
							if im.MenuItem(!fld.is_hidden ? "Hide in Scene Inspector (`hide`)" : "Expose in Scene Inspector") {
								toggle_hide_fi = fi
							}
						}
						if st.code_authored {
							if im.MenuItem(fmt.ctprintf("%s Jump to Struct in Code (Ln %d)", icons.ICON_MD_CODE, max(st.source_line, 1))) {
								_jump_to_bodin_line(st.source_line)
							}
						}
						im.Separator()
						im.PushStyleColorImVec4(.Text, p.status_error)
						if im.MenuItem(fmt.ctprintf("%s Delete Field '%s'", icons.ICON_MD_DELETE, fld.name)) {
							delete_field_idx = fi
						}
						im.PopStyleColor()
						im.EndPopup()
					}

					im.SameLine(0, 2)
					im.PushStyleColorImVec4(.Button, {0, 0, 0, 0})
					im.PushStyleColorImVec4(.Text, p.text_muted)
					if im.SmallButton(fmt.ctprintf("%s##sf_edit_btn", icons.ICON_MD_EDIT)) {
						_vs.inline_field_edit_kind = 2
						_vs.inline_field_edit_st   = active_st_idx
						_vs.inline_field_edit_idx  = fi
						widgets.buf_set(_vs.inline_field_name_buf[:], fld.name)
						widgets.buf_set(_vs.inline_field_type_buf[:], ft_lbl)
						_vs.inline_field_focus_req = true
					}
					im.PopStyleColor(2)
					widgets.tooltip("Edit field name & Odin type inline")
					im.PopID()
				}
				if commit_inl_sf_fi >= 0 && commit_inl_sf_fi < len(st.fields) {
					cfi := commit_inl_sf_fi
					new_fn := sanitize_odin_ident(strings.trim_space(widgets.buf_str(_vs.inline_field_name_buf[:])), context.temp_allocator)
					new_ft := strings.trim_space(widgets.buf_str(_vs.inline_field_type_buf[:]))
					old_fn := strings.clone(st.fields[cfi].name, context.temp_allocator)
					if new_ft != "" {
						_ = _set_struct_field_type_expr_in_ram(active_st_idx, cfi, new_ft)
					}
					if new_fn != "" && new_fn != old_fn && active_st_idx < len(_vs.graph.structs) && cfi < len(_vs.graph.structs[active_st_idx].fields) {
						_ = _rename_struct_field_in_ram(active_st_idx, cfi, new_fn)
					}
					_vs.sf_edit_target_st = -1
					_vs.sf_edit_target_fi = -1
					_vs.inline_field_edit_kind = 0
				} else if toggle_hide_fi >= 0 {
					_ = _toggle_struct_field_hide_in_ram(active_st_idx, toggle_hide_fi)
				} else if delete_field_idx >= 0 {
					if _vs.inline_field_edit_kind == 2 && _vs.inline_field_edit_st == active_st_idx && _vs.inline_field_edit_idx == delete_field_idx {
						_vs.inline_field_edit_kind = 0
					}
					_ = _delete_struct_field_in_ram(active_st_idx, delete_field_idx)
				}

				// Compact single-line Odin inline creator: `name : type [ + ]` with live autocomplete!
				im.Spacing()
				if _vs.new_struct_field_type_buf[0] == 0 {
					widgets.buf_set(_vs.new_struct_field_type_buf[:], "f32")
				}
				sf_avail := max(im.GetContentRegionAvail().x, thm.px(160.0))
				sf_btn_w := thm.px(26.0)
				sf_col_w := thm.px(12.0)
				sf_rem   := max(sf_avail - sf_btn_w - sf_col_w - 8.0, thm.px(110.0))
				sf_nm_w  := max(sf_rem * 0.48, thm.px(56.0))
				sf_tp_w  := max(sf_rem - sf_nm_w, thm.px(56.0))

				if _vs.focus_new_sf_name {
					im.SetKeyboardFocusHere()
					_vs.focus_new_sf_name = false
				}
				im.SetNextItemWidth(sf_nm_w)
				sf_nm_enter := im.InputTextWithHint("##add_sf_nm", "field_name", cstring(raw_data(_vs.new_struct_field_buf[:])), len(_vs.new_struct_field_buf), {.EnterReturnsTrue})
				if raw_sf := widgets.buf_str(_vs.new_struct_field_buf[:]); strings.index_byte(raw_sf, ':') >= 0 {
					if ci := strings.index_byte(raw_sf, ':'); ci >= 0 {
						lhs := strings.trim_space(raw_sf[:ci])
						rhs := strings.trim_space(raw_sf[ci + 1:])
						widgets.buf_set(_vs.new_struct_field_buf[:], lhs)
						if rhs != "" {
							widgets.buf_set(_vs.new_struct_field_type_buf[:], rhs)
						} else {
							_vs.new_struct_field_type_buf[0] = 0
						}
						_vs.focus_new_sf_type = true
					}
				}
				if sf_nm_enter {
					_vs.focus_new_sf_type = true
				}
				im.SameLine(0, 3)
				im.AlignTextToFramePadding()
				im.TextDisabled(":")
				im.SameLine(0, 3)
				if _vs.focus_new_sf_type {
					im.SetKeyboardFocusHere()
					_vs.focus_new_sf_type = false
				}
				sf_tp_commit, _ := vs_draw_odin_type_autocomplete("##add_sf_tp_ac", _vs.new_struct_field_type_buf[:], &_vs.graph, sf_tp_w, "f32")
				im.SameLine(0, 4)
				sf_add_btn := im.Button("+##add_sf_go", {sf_btn_w, 0})
				widgets.tooltip(fmt.ctprintf("Add field to %s (`name : type` — supports any Odin type: f16, ^T, []T, [dynamic]T, bit_set, bit_field, structs, enums)", st.name))

				if (sf_tp_commit && im.IsKeyPressed(.Enter, false)) || sf_add_btn {
					fnm := sanitize_odin_ident(strings.trim_space(widgets.buf_str(_vs.new_struct_field_buf[:])), context.temp_allocator)
					ft_str := strings.trim_space(widgets.buf_str(_vs.new_struct_field_type_buf[:]))
					if ft_str == "" do ft_str = "f32"
					if _add_field_to_active_struct_in_ram(fnm, ft_str) {
						_vs.new_struct_field_buf[0] = 0
						_vs.focus_new_sf_name = true
					}
				}
				im.PopID()
			}
		}

		im.Separator()
		im.SetNextItemWidth(max(im.GetContentRegionAvail().x - thm.px(72.0), thm.px(88.0)))
		im.InputTextWithHint("##new_struct_nm", "Damage_Info...", cstring(raw_data(_vs.new_struct_buf[:])), len(_vs.new_struct_buf))
		im.SameLine()
		if im.Button("+ Struct") {
			snm := sanitize_odin_ident(strings.trim_space(widgets.buf_str(_vs.new_struct_buf[:])), context.temp_allocator)
			if snm != "" {
				dup := false
				for &es in _vs.graph.structs do if es.name == snm { dup = true; break }
				if !dup {
					vs_push_undo()
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					append(&_vs.graph.structs, engine.VG_Struct_Decl{
						name = strings.clone(snm),
					})
					if _vs.active_struct_target != "" do delete(_vs.active_struct_target)
					_vs.active_struct_target = strings.clone(snm)
					context.allocator = prev_alloc
					_vs.new_struct_buf[0] = 0
					_vs.dirty_unbaked     = true
					_sync_ide_blueprint_context()
				}
			}
		}
		widgets.tooltip("Declare a zero-heap POD Odin struct (supports `using` inheritance & Pin Splitting) and set it as Active Struct")
	}

	im.Separator()

	// --- Section 2B: Odin Enums (`enum u8`) & `bit_set[Enum; u8]` ---
	if im.CollapsingHeader(icons.ICON_MD_LAYERS + " Enums & BitSets (u8)") {
		for ei := 0; ei < len(_vs.graph.enums); ei += 1 {
			en := &_vs.graph.enums[ei]
			im.PushIDInt(i32(2000 + ei))
			im.TextColored(thm.studio_pin_color(.Enum_U8), "%s", fmt.ctprintf("%s", en.name))
			im.SameLine()
			if im.SmallButton("Switch") {
				n_uid := _spawn_graph_node(.Switch_Value, _canvas_view_spawn_pos(0.36), en.name)
				if nd := engine.vg_find_node(&_vs.graph, n_uid); nd != nil {
					prev_alloc := context.allocator
					context.allocator = _vs_alloc()
					engine.vg_configure_switch_node(&_vs.graph, nd, en.name)
					context.allocator = prev_alloc
					_vs.dirty_unbaked = true
				}
			}
			widgets.tooltip("Spawn exhaustive Odin `switch` node for this enum")
			im.SameLine(0, 3)
			if im.SmallButton("BitSet") {
				n_uid := _spawn_graph_node(.BitSet_Op, _canvas_view_spawn_pos(0.40), en.name)
				if nd := engine.vg_find_node(&_vs.graph, n_uid); nd != nil {
					prev_alloc := context.allocator
					context.allocator = _vs_alloc()
					engine.vg_configure_bitset_op(&_vs.graph, nd, .Set_Flag, en.name)
					context.allocator = prev_alloc
					_vs.dirty_unbaked = true
				}
			}
			widgets.tooltip("Spawn `bit_set[Enum; u8]` operation node")
			im.SameLine(0, 3)
			if en.code_authored {
				im.PushStyleColorImVec4(.Text, thm.studio_tokens().domain_odin)
				if im.SmallButton(fmt.ctprintf("%s L%d##jcode_en", icons.ICON_MD_CODE, max(en.source_line, 1))) {
					_jump_to_bodin_line(en.source_line)
				}
				im.PopStyleColor()
				widgets.tooltip("Declared in Zone 1 raw Odin code — click to jump directly to its declaration in Full .bodin!")
			} else {
				if im.SmallButton("X") {
					vs_push_undo()
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					engine.vg_destroy_enum_decl(&_vs.graph.enums[ei])
					ordered_remove(&_vs.graph.enums, ei)
					context.allocator = prev_alloc
					_vs.dirty_unbaked = true
					_sync_ide_blueprint_context()
					im.PopID()
					break
				}
				widgets.tooltip("Delete enum declaration")
			}

			im.Indent(12)
			hb := en.has_bitset
			if im.Checkbox("bit_set[Enum; u8]##bs", &hb) {
				vs_push_undo()
				en.has_bitset = hb
				if hb && en.bitset_name == "" {
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					en.bitset_name = strings.clone(fmt.tprintf("%s_Flags", en.name))
					context.allocator = prev_alloc
				}
				_vs.dirty_unbaked = true
				_sync_ide_blueprint_context()
			}
			for evi := 0; evi < len(en.variants); evi += 1 {
				im.PushIDInt(i32(evi))
				im.TextDisabled("  %s", fmt.ctprintf("%d: %s", evi, en.variants[evi]))
				if len(en.variants) > 1 {
					im.SameLine()
					if im.SmallButton("-##rm_ev") {
						vs_push_undo()
						prev_alloc := context.allocator
						context.allocator = runtime.default_allocator()
						delete(en.variants[evi])
						ordered_remove(&en.variants, evi)
						if evi < len(en.variant_values) {
							delete(en.variant_values[evi])
							ordered_remove(&en.variant_values, evi)
						}
						for &gn in _vs.graph.nodes {
							if gn.kind == .Switch_Value && gn.target_var_or_type == en.name {
								old_in, old_out := _vs_snapshot_node_pins(&gn, context.temp_allocator)
								engine.vg_configure_switch_node(&_vs.graph, &gn, en.name)
								_vs_remap_and_prune_wires_after_reconfig(gn.uid, old_in, old_out)
							}
						}
						context.allocator = prev_alloc
						_vs.dirty_unbaked = true
						_sync_ide_blueprint_context()
						im.PopID()
						break
					}
				}
				im.PopID()
			}
			im.SetNextItemWidth(max(im.GetContentRegionAvail().x - thm.px(54.0), thm.px(78.0)))
			im.InputTextWithHint("##add_evar", "Add_Variant...", cstring(raw_data(_vs.new_enum_var_buf[:])), len(_vs.new_enum_var_buf))
			im.SameLine()
			if im.SmallButton("+ Var") {
				vnm := sanitize_odin_ident(strings.trim_space(widgets.buf_str(_vs.new_enum_var_buf[:])), context.temp_allocator)
				if vnm != "" {
					dup := false
					for ev in en.variants do if ev == vnm { dup = true; break }
					if !dup {
						vs_push_undo()
						prev_alloc := context.allocator
						context.allocator = runtime.default_allocator()
						defer context.allocator = prev_alloc
						append(&en.variants, strings.clone(vnm))
						if len(en.variant_values) > 0 {
							append(&en.variant_values, strings.clone(""))
						}
						_vs.new_enum_var_buf[0] = 0
						for &gn in _vs.graph.nodes {
							if gn.kind == .Switch_Value && gn.target_var_or_type == en.name {
								old_in, old_out := _vs_snapshot_node_pins(&gn, context.temp_allocator)
								engine.vg_configure_switch_node(&_vs.graph, &gn, en.name)
								_vs_remap_and_prune_wires_after_reconfig(gn.uid, old_in, old_out)
							}
						}
						_vs.dirty_unbaked = true
						_sync_ide_blueprint_context()
					}
				}
			}
			im.Unindent(12)
			im.PopID()
		}

		im.SetNextItemWidth(max(im.GetContentRegionAvail().x - thm.px(64.0), thm.px(88.0)))
		im.InputTextWithHint("##new_enum_nm", "Move_State...", cstring(raw_data(_vs.new_enum_buf[:])), len(_vs.new_enum_buf))
		im.SameLine()
		if im.Button("+ Enum") {
			enm := sanitize_odin_ident(strings.trim_space(widgets.buf_str(_vs.new_enum_buf[:])), context.temp_allocator)
			if enm != "" {
				dup := false
				for &e in _vs.graph.enums do if e.name == enm { dup = true; break }
				if !dup {
					vs_push_undo()
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					defer context.allocator = prev_alloc
					ed := engine.VG_Enum_Decl{
						name        = strings.clone(enm),
						has_bitset  = true,
						bitset_name = strings.clone(fmt.tprintf("%s_Flags", enm)),
					}
					append(&ed.variants, strings.clone("None"))
					append(&ed.variants, strings.clone("Active"))
					append(&_vs.graph.enums, ed)
					_vs.new_enum_buf[0] = 0
					_vs.dirty_unbaked   = true
					_sync_ide_blueprint_context()
				}
			}
		}
		widgets.tooltip("Declare an Odin `enum u8` + optional `bit_set[Enum; u8]`")
	}
}

// =============================================================================
// Column 3 (Right Dock): Context-Sensitive Unreal-Style "Details" Inspector
// =============================================================================

@(private)
_draw_target_proc_selector :: proc(n: ^engine.VG_Node) {
	n := n
	proc_names := make([dynamic]string, 0, 12, context.temp_allocator)
	for cn in _vs.graph.nodes {
		if cn.kind == .Custom_Proc_Entry && cn.inline_parent_uid == 0 && cn.hot_proc_target != "" {
			append(&proc_names, cn.hot_proc_target)
		}
	}
	cur_lbl := n.hot_proc_target != "" ? n.hot_proc_target : "<Select Procedure>"
	im.SetNextItemWidth(-1)
	if im.BeginCombo("##det_target_proc", fmt.ctprintf("%s %s", icons.ICON_MD_DIAMOND, cur_lbl)) {
		for pnm in proc_names {
			if im.Selectable(fmt.ctprintf("%s %s (Graph Proc)", icons.ICON_MD_DIAMOND, pnm), n.hot_proc_target == pnm) {
				vs_push_undo()
				if n.kind == .Call_Blueprint_Proc {
					old_in, old_out := _vs_snapshot_node_pins(n)
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					engine.vg_configure_call_blueprint_proc(&_vs.graph, n, pnm)
					context.allocator = prev_alloc
					_vs_remap_and_prune_wires_after_reconfig(n.uid, old_in, old_out)
				} else {
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					if n.hot_proc_target != "" do delete(n.hot_proc_target)
					n.hot_proc_target = strings.clone(pnm)
					context.allocator = prev_alloc
				}
				_vs.dirty_unbaked = true
			}
		}
		if n.kind != .Call_Blueprint_Proc {
			im.Separator()
			for hp in engine.hot_proc_entries() {
				if im.Selectable(fmt.ctprintf("%s @(hot_proc) %s", icons.ICON_MD_BOLT, hp.name), n.hot_proc_target == hp.name) {
					vs_push_undo()
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					if n.hot_proc_target != "" do delete(n.hot_proc_target)
					n.hot_proc_target = strings.clone(hp.name)
					context.allocator = prev_alloc
					_vs.dirty_unbaked = true
				}
			}
		}
		im.EndCombo()
	}
	widgets.tooltip("Select which Blueprint Procedure or `@(hot_proc)` this node binds/unbinds (or drag a Delegate wire on the canvas!)")

	if im.Button(fmt.ctprintf("+ Create & Wire %s Procedure", icons.ICON_MD_DIAMOND), {-1, 0}) {
		vs_push_undo()
		base_nm := n.action_name != "" ? fmt.tprintf("On_%s", sanitize_odin_ident(n.action_name, context.temp_allocator)) : "On_Bound_Event"
		cand := base_nm
		suffix := 2
		for engine.vg_find_custom_proc_node(&_vs.graph, cand) != nil {
			cand = fmt.tprintf("%s_%d", base_nm, suffix)
			suffix += 1
		}
		n_uid := n.uid
		n_pos := n.pos
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		defer context.allocator = prev_alloc
		p_uid := engine.vg_add_node(&_vs.graph, .Custom_Proc_Entry, {max(n_pos.x - 320.0, 20.0), n_pos.y + 180.0}, cand)
		// vg_add_node appends to _vs.graph.nodes and can reallocate the backing slice, invalidating `n`.
		n = engine.vg_find_node(&_vs.graph, n_uid)
		if n == nil do return
		if n.kind == .Call_Blueprint_Proc {
			old_in, old_out := _vs_snapshot_node_pins(n)
			engine.vg_configure_call_blueprint_proc(&_vs.graph, n, cand)
			_vs_remap_and_prune_wires_after_reconfig(n.uid, old_in, old_out)
		} else {
			if n.hot_proc_target != "" do delete(n.hot_proc_target)
			n.hot_proc_target = strings.clone(cand)
		}
		if len(n.inputs) > 1 && n.inputs[1].pin_type == .Delegate {
			for wi := len(_vs.graph.wires) - 1; wi >= 0; wi -= 1 {
				if _vs.graph.wires[wi].to_uid == n.uid && _vs.graph.wires[wi].to_pin == 1 {
					ordered_remove(&_vs.graph.wires, wi)
				}
			}
			append(&_vs.graph.wires, engine.VG_Wire{from_uid = p_uid, from_pin = 0, to_uid = n.uid, to_pin = 1})
		}
		_vs.dirty_unbaked = true
		_sync_ide_blueprint_context()
	}
	widgets.tooltip("Spawns a matching Custom Procedure node and automatically connects its Delegate wire!")
}

@(private = "file")
_VS_Pin_Sig :: struct {
	name:             string,
	pin_type:         hot.Hot_Pin_Type,
	pass_mode:        hot.Hot_Pass_Mode,
	container_kind:   engine.VG_Container_Kind,
	is_array:         bool,
	custom_type_name: string,
}

@(private = "package")
_vs_snapshot_node_pins :: proc(nd: ^engine.VG_Node, alloc := context.temp_allocator) -> (ins, outs: []_VS_Pin_Sig) {
	if nd == nil do return nil, nil
	in_list := make([]_VS_Pin_Sig, len(nd.inputs), alloc)
	for p, i in nd.inputs {
		in_list[i] = {
			name             = strings.clone(p.name, alloc),
			pin_type         = p.pin_type,
			pass_mode        = p.pass_mode,
			container_kind   = engine.vg_pin_container_kind(p),
			is_array         = p.is_array,
			custom_type_name = strings.clone(p.custom_type_name, alloc),
		}
	}
	out_list := make([]_VS_Pin_Sig, len(nd.outputs), alloc)
	for p, i in nd.outputs {
		out_list[i] = {
			name             = strings.clone(p.name, alloc),
			pin_type         = p.pin_type,
			pass_mode        = p.pass_mode,
			container_kind   = engine.vg_pin_container_kind(p),
			is_array         = p.is_array,
			custom_type_name = strings.clone(p.custom_type_name, alloc),
		}
	}
	return in_list, out_list
}

@(private = "file")
_vs_find_remapped_pin :: proc(old_sig: _VS_Pin_Sig, new_pins: []engine.VG_Pin_Def) -> int {
	for np, ni in new_pins {
		if np.name == old_sig.name &&
		   np.pin_type == old_sig.pin_type &&
		   np.pass_mode == old_sig.pass_mode &&
		   engine.vg_pin_container_kind(np) == old_sig.container_kind &&
		   np.custom_type_name == old_sig.custom_type_name {
			return ni
		}
	}
	for np, ni in new_pins {
		if np.name == old_sig.name && np.pin_type == old_sig.pin_type && engine.vg_pin_container_kind(np) == old_sig.container_kind {
			return ni
		}
	}
	return -1
}

@(private = "package")
_vs_remap_and_prune_wires_after_reconfig_in_graph :: proc(g: ^engine.Visual_Graph, uid: int, old_ins, old_outs: []_VS_Pin_Sig) {
	if g == nil do return
	nd := engine.vg_find_node(g, uid)
	if nd == nil {
		for wi := len(g.wires) - 1; wi >= 0; wi -= 1 {
			if g.wires[wi].to_uid == uid || g.wires[wi].from_uid == uid {
				ordered_remove(&g.wires, wi)
			}
		}
		return
	}
	for wi := len(g.wires) - 1; wi >= 0; wi -= 1 {
		w := &g.wires[wi]
		if w.to_uid == uid {
			if w.to_pin >= 0 && w.to_pin < len(old_ins) {
				if mapped := _vs_find_remapped_pin(old_ins[w.to_pin], nd.inputs[:]); mapped >= 0 {
					w.to_pin = mapped
				} else {
					ordered_remove(&g.wires, wi)
					continue
				}
			}
		}
		if w.from_uid == uid {
			if w.from_pin >= 0 && w.from_pin < len(old_outs) {
				if mapped := _vs_find_remapped_pin(old_outs[w.from_pin], nd.outputs[:]); mapped >= 0 {
					w.from_pin = mapped
				} else {
					ordered_remove(&g.wires, wi)
					continue
				}
			}
		}
		if w.to_uid == uid || w.from_uid == uid {
			sn := engine.vg_find_node(g, w.from_uid)
			dn := engine.vg_find_node(g, w.to_uid)
			if sn == nil || dn == nil ||
			   w.from_pin < 0 || w.from_pin >= len(sn.outputs) ||
			   w.to_pin < 0 || w.to_pin >= len(dn.inputs) {
				ordered_remove(&g.wires, wi)
			} else if ok_conn, _ := engine.vg_can_connect_pins(sn.outputs[w.from_pin], dn.inputs[w.to_pin]); !ok_conn {
				ordered_remove(&g.wires, wi)
			}
		}
	}
}

@(private = "package")
_vs_remap_and_prune_wires_after_reconfig :: proc(uid: int, old_ins, old_outs: []_VS_Pin_Sig) {
	_vs_remap_and_prune_wires_after_reconfig_in_graph(&_vs.graph, uid, old_ins, old_outs)
}

@(private)
_prune_oob_wires_for_node :: proc(uid: int) {
	nd := engine.vg_find_node(&_vs.graph, uid)
	in_len  := nd != nil ? len(nd.inputs)  : 0
	out_len := nd != nil ? len(nd.outputs) : 0
	for wi := len(_vs.graph.wires) - 1; wi >= 0; wi -= 1 {
		w := _vs.graph.wires[wi]
		if (w.to_uid == uid && (w.to_pin < 0 || w.to_pin >= in_len)) ||
		   (w.from_uid == uid && (w.from_pin < 0 || w.from_pin >= out_len)) {
			ordered_remove(&_vs.graph.wires, wi)
		} else if w.to_uid == uid || w.from_uid == uid {
			sn := engine.vg_find_node(&_vs.graph, w.from_uid)
			dn := engine.vg_find_node(&_vs.graph, w.to_uid)
			if sn == nil || dn == nil ||
			   w.from_pin < 0 || w.from_pin >= len(sn.outputs) ||
			   w.to_pin < 0 || w.to_pin >= len(dn.inputs) {
				ordered_remove(&_vs.graph.wires, wi)
			} else if ok_conn, _ := engine.vg_can_connect_pins(sn.outputs[w.from_pin], dn.inputs[w.to_pin]); !ok_conn {
				ordered_remove(&_vs.graph.wires, wi)
			}
		}
	}
}

@(private)
_sync_var_default_to_preview_bb :: proc(vi: int, v: ^engine.VG_Var_Decl) {
	if vi < 0 || vi >= engine.VG_MAX_VARS do return
	#partial switch v.pin_type {
	case .Bool:                   _vs.preview_bb.slots[vi].val_bool = v.default_bool
	case .Int:                    _vs.preview_bb.slots[vi].val_int  = v.default_int
	case .Int64:                  _vs.preview_bb.slots[vi].val_i64  = v.default_i64
	case .U8:                     _vs.preview_bb.slots[vi].val_u8   = u8(v.default_u64 != 0 ? v.default_u64 : u64(max(v.default_int, 0)))
	case .I8:                     _vs.preview_bb.slots[vi].val_i8   = i8(clamp(v.default_int, -128, 127))
	case .U16:                    _vs.preview_bb.slots[vi].val_u16  = u16(v.default_u64 != 0 ? v.default_u64 : u64(max(v.default_int, 0)))
	case .I16:                    _vs.preview_bb.slots[vi].val_i16  = i16(clamp(v.default_int, -32768, 32767))
	case .U32:                    _vs.preview_bb.slots[vi].val_u32  = u32(v.default_u64 != 0 ? v.default_u64 : u64(max(v.default_int, 0)))
	case .U64:                    _vs.preview_bb.slots[vi].val_u64  = v.default_u64
	case .Enum_U8, .BitSet_U8:    _vs.preview_bb.slots[vi].val_u64  = v.default_u64 != 0 ? v.default_u64 : (v.default_int != 0 ? transmute(u64)i64(v.default_int) : 0)
	case .Float:                  _vs.preview_bb.slots[vi].val_f32  = v.default_f32
	case .F64:                    _vs.preview_bb.slots[vi].val_f64  = v.default_f64 != 0 ? v.default_f64 : f64(v.default_f32)
	case .Vec2:                   _vs.preview_bb.slots[vi].val_vec2 = v.default_vec2
	case .Vec3:                   _vs.preview_bb.slots[vi].val_vec3 = v.default_vec3
	case .Vec4:                   _vs.preview_bb.slots[vi].val_vec4 = v.default_vec4
	case .Quat:                   _vs.preview_bb.slots[vi].val_quat = v.default_vec4
	case .String, .Asset:         _vs.preview_bb.initialized = false
	}
	if ck := engine.vg_resolve_container_kind(v^); v.pin_type == .Float && (ck == .Slice || ck == .Dynamic_Array) {
		if seq, has := &_vs.preview_bb.var_f32_seqs[v.name]; has {
			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			resize(seq, len(v.default_f32_list))
			if len(v.default_f32_list) > 0 do copy(seq^[:], v.default_f32_list[:])
			context.allocator = prev_alloc
		}
	}
}

// Formats a runtime/default `Hot_Slot` value into the string serialization format used by
// entity `instance_overrides` and scene inspector live pushes.
format_slot_override_value :: proc(
	pin_type:     hot.Hot_Pin_Type,
	slot:         ^hot.Hot_Slot,
	str_override: string = "",
	allocator := context.temp_allocator,
) -> string {
	if slot == nil && pin_type != .String && pin_type != .Asset do return ""
	#partial switch pin_type {
	case .Bool:             return strings.clone(slot.val_bool ? "true" : "false", allocator)
	case .U8:               return fmt.aprintf("%d", slot.val_u8, allocator = allocator)
	case .I8:               return fmt.aprintf("%d", slot.val_i8, allocator = allocator)
	case .U16:              return fmt.aprintf("%d", slot.val_u16, allocator = allocator)
	case .I16:              return fmt.aprintf("%d", slot.val_i16, allocator = allocator)
	case .Int:              return fmt.aprintf("%d", slot.val_int, allocator = allocator)
	case .U32:              return fmt.aprintf("%d", slot.val_u32, allocator = allocator)
	case .Int64:            return fmt.aprintf("%d", slot.val_i64, allocator = allocator)
	case .U64:              return fmt.aprintf("%d", slot.val_u64, allocator = allocator)
	case .Float:            return fmt.aprintf("%.4f", slot.val_f32, allocator = allocator)
	case .F64:              return fmt.aprintf("%.8f", slot.val_f64, allocator = allocator)
	case .Enum_U8:
		if (slot.flags & hot.HOT_SLOT_FLAG_SIGNED) != 0 {
			return fmt.aprintf("%d", transmute(i64)slot.val_u64, allocator = allocator)
		}
		return fmt.aprintf("%d", slot.val_u64, allocator = allocator)
	case .BitSet_U8:
		return fmt.aprintf("%d", slot.val_u64, allocator = allocator)
	case .Vec2:             return fmt.aprintf("%.4f,%.4f", slot.val_vec2.x, slot.val_vec2.y, allocator = allocator)
	case .Vec3:             return fmt.aprintf("%.4f,%.4f,%.4f", slot.val_vec3.x, slot.val_vec3.y, slot.val_vec3.z, allocator = allocator)
	case .Vec4:             return fmt.aprintf("%.4f,%.4f,%.4f,%.4f", slot.val_vec4.x, slot.val_vec4.y, slot.val_vec4.z, slot.val_vec4.w, allocator = allocator)
	case .Quat:             return fmt.aprintf("%.4f,%.4f,%.4f,%.4f", slot.val_quat.x, slot.val_quat.y, slot.val_quat.z, slot.val_quat.w, allocator = allocator)
	case .String, .Asset:
		s := str_override
		if s == "" && slot != nil {
			s = hot.slot_read_string(slot)
		}
		return strings.clone(s, allocator)
	case .Gameplay_Tag:
		tn := engine.gameplay_tag_name(engine.Gameplay_Tag(slot.val_u32))
		return tn != "" ? strings.clone(tn, allocator) : strings.clone("None", allocator)
	}
	return ""
}

// Persistent single-active combo input buffer so `.EnterReturnsTrue` / `+` buttons
// inside `draw_hot_slot_value_editor` combos preserve typed text across frames.
@(private = "file") _slot_combo_edit_id: im.ID
@(private = "file") _slot_combo_edit_buf: [128]byte

@(private = "file")
_slot_combo_edit_prepare :: proc(input_id: cstring, initial: string) -> []byte {
	wid := im.GetID(input_id)
	if im.IsWindowAppearing() || _slot_combo_edit_id != wid {
		_slot_combo_edit_id = wid
		widgets.buf_set(_slot_combo_edit_buf[:], initial)
	}
	return _slot_combo_edit_buf[:]
}

// Shared ImGui widget editor operating directly on a `hot.Hot_Slot` (used by Blueprint defaults,
// inline node controls, AND the Scene Inspector `VisualScriptRunner` card).
draw_hot_slot_value_editor :: proc(
	g:                ^engine.Visual_Graph,
	id_tag:           string,
	pin_type:         hot.Hot_Pin_Type,
	custom_type_name: string,
	slot:             ^hot.Hot_Slot,
	in_str:           string = "",
	display_lbl:      string = "",
	slider_min:       f32 = 0,
	slider_max:       f32 = 0,
	width:            f32 = -1.0,
	compact:          bool = false,
	record_vs_undo:   bool = false,
	is_color:         bool = false,
	pin_name:             string = "",
	enum_variants:        string = "",
	create_event_clicked: ^bool = nil,
	sibling_comp_name:    string = "",
) -> (changed: bool, new_str: string) {
	if slot == nil do return false, in_str
	lbl := display_lbl != "" ? fmt.ctprintf("%s##%s", display_lbl, id_tag) : fmt.ctprintf("##%s", id_tag)
	sem_name := pin_name != "" ? pin_name : display_lbl
	#partial switch pin_type {
	case .Bool:
		bt := slot.val_bool
		if im.Checkbox(lbl, &bt) {
			if record_vs_undo do vs_push_undo()
			slot.val_bool = bt
			return true, in_str
		}
	case .U8:
		s1: u8 = 1
		uv := slot.val_u8
		if width != 0 do im.SetNextItemWidth(width)
		ch := im.InputScalar(lbl, .U8, &uv, &s1)
		if record_vs_undo do _record_undo_on_widget_activate()
		if ch { slot.val_u8 = uv; return true, in_str }
	case .I8:
		s1: i8 = 1
		iv := slot.val_i8
		if width != 0 do im.SetNextItemWidth(width)
		ch := im.InputScalar(lbl, .S8, &iv, &s1)
		if record_vs_undo do _record_undo_on_widget_activate()
		if ch { slot.val_i8 = iv; return true, in_str }
	case .U16:
		s1: u16 = 1
		uv := slot.val_u16
		if width != 0 do im.SetNextItemWidth(width)
		ch := im.InputScalar(lbl, .U16, &uv, &s1)
		if record_vs_undo do _record_undo_on_widget_activate()
		if ch { slot.val_u16 = uv; return true, in_str }
	case .I16:
		iv := slot.val_i16
		if width != 0 do im.SetNextItemWidth(width)
		ch := widgets.drag_scalar_ue(lbl, .S16, &iv, 0.25)
		if record_vs_undo do _record_undo_on_widget_activate()
		if ch { slot.val_i16 = iv; return true, in_str }
	case .Int:
		it := slot.val_int
		if width != 0 do im.SetNextItemWidth(width)
		ch := widgets.drag_int_ue(lbl, &it, 0.25)
		if record_vs_undo do _record_undo_on_widget_activate()
		if ch { slot.val_int = it; return true, in_str }
	case .U32:
		uv := slot.val_u32
		if width != 0 do im.SetNextItemWidth(width)
		ch := widgets.drag_scalar_ue(lbl, .U32, &uv, 0.25)
		if record_vs_undo do _record_undo_on_widget_activate()
		if ch { slot.val_u32 = uv; return true, in_str }
	case .Int64:
		iv := slot.val_i64
		if width != 0 do im.SetNextItemWidth(width)
		ch := widgets.drag_scalar_ue(lbl, .S64, &iv, 0.25)
		if record_vs_undo do _record_undo_on_widget_activate()
		if ch { slot.val_i64 = iv; return true, in_str }
	case .U64:
		uv := slot.val_u64
		if width != 0 do im.SetNextItemWidth(width)
		ch := widgets.drag_scalar_ue(lbl, .U64, &uv, 0.25)
		if record_vs_undo do _record_undo_on_widget_activate()
		if ch { slot.val_u64 = uv; return true, in_str }
	case .Float:
		fv := slot.val_f32
		if width != 0 do im.SetNextItemWidth(width)
		ch := widgets.drag_float_ue(lbl, &fv, 0.02, !compact && slider_max > slider_min, slider_min, slider_max, "%.2f")
		if record_vs_undo do _record_undo_on_widget_activate()
		if ch { slot.val_f32 = fv; return true, in_str }
	case .F64:
		dv := slot.val_f64
		if width != 0 do im.SetNextItemWidth(width)
		ch := widgets.drag_scalar_ue(lbl, .Double, &dv, 0.02, "%.3f")
		if record_vs_undo do _record_undo_on_widget_activate()
		if ch { slot.val_f64 = dv; return true, in_str }
	case .Enum_U8:
		cur_u64 := slot.val_u64
		if ed := g != nil ? engine.vg_find_enum_decl(g, custom_type_name) : nil; ed != nil && len(ed.variants) > 0 {
			found_i := engine.vg_enum_find_variant_index_by_value(ed^, transmute(i64)cur_u64)
			cur_i := found_i >= 0 ? found_i : clamp(int(transmute(i64)cur_u64), 0, len(ed.variants) - 1)
			if width != 0 do im.SetNextItemWidth(width)
			enum_ch := false
			if im.BeginCombo(lbl, fmt.ctprintf("%s", ed.variants[cur_i])) {
				for vr, evi in ed.variants {
					if im.Selectable(fmt.ctprintf("%s##ev_%s", vr, id_tag), cur_i == evi) {
						if record_vs_undo do vs_push_undo()
						ev := engine.vg_enum_variant_value(ed^, evi)
						slot.val_u64 = transmute(u64)ev
						enum_ch      = true
					}
				}
				im.EndCombo()
			}
			if enum_ch do return true, in_str
		} else if enum_variants != "" {
			vars := strings.split(enum_variants, ",", context.temp_allocator)
			if len(vars) > 0 {
				cur_i := clamp(int(transmute(i64)cur_u64), 0, len(vars) - 1)
				if width != 0 do im.SetNextItemWidth(width)
				enum_ch := false
				if im.BeginCombo(lbl, fmt.ctprintf("%s", strings.trim_space(vars[cur_i]))) {
					for vr, evi in vars {
						vtr := strings.trim_space(vr)
						if im.Selectable(fmt.ctprintf("%s##cat_ev_%s_%d", vtr, id_tag, evi), cur_i == evi) {
							if record_vs_undo do vs_push_undo()
							slot.val_u64 = u64(evi)
							enum_ch      = true
						}
					}
					im.EndCombo()
				}
				if enum_ch do return true, in_str
				return false, in_str
			}
		} else {
			s1: u8 = 1
			uv := u8(clamp(transmute(i64)cur_u64, 0, 255))
			if width != 0 do im.SetNextItemWidth(width)
			ch := im.InputScalar(lbl, .U8, &uv, &s1)
			if record_vs_undo do _record_undo_on_widget_activate()
			if ch { slot.val_u64 = u64(uv); return true, in_str }
		}
	case .BitSet_U8:
		if !compact {
			if ed := g != nil ? engine.vg_find_enum_decl(g, custom_type_name) : nil; ed != nil && len(ed.variants) > 0 {
				if display_lbl != "" do im.TextDisabled("%s:", fmt.ctprintf("%s", display_lbl))
				mask_v := slot.val_u64
				for vr, evi in ed.variants {
					ev := engine.vg_enum_variant_value(ed^, evi)
					bit_idx, ok_b := engine.vg_bitset_enum_bit_index(g, custom_type_name, ev)
					if !ok_b do continue
					bit := u64(1) << bit_idx
					has := (mask_v & bit) != 0
					if im.Checkbox(fmt.ctprintf("%s##bs_%s_%d", vr, id_tag, evi), &has) {
						if record_vs_undo do vs_push_undo()
						if has do mask_v |= bit
						else   do mask_v &= ~bit
						slot.val_u64 = mask_v
						return true, in_str
					}
				}
				return false, in_str
			}
		}
		s1: u64 = 1
		uv := slot.val_u64
		if width != 0 do im.SetNextItemWidth(width)
		ch := im.InputScalar(lbl, .U64, &uv, &s1)
		if record_vs_undo do _record_undo_on_widget_activate()
		if ch { slot.val_u64 = uv; return true, in_str }
	case .Vec2:
		v2 := slot.val_vec2
		if width != 0 do im.SetNextItemWidth(width)
		ch := im.DragFloat2(lbl, &v2, 0.02)
		if record_vs_undo do _record_undo_on_widget_activate()
		if ch { slot.val_vec2 = v2; return true, in_str }
	case .Vec3:
		v3 := slot.val_vec3
		sem := widgets.infer_field_semantic(sem_name, .Vec3)
		if is_color || custom_type_name == "[3]u8" do sem = .Color_RGB
		#partial switch sem {
		case .Color_RGB:
			cflags: im.ColorEditFlags = compact ? {.NoInputs, .Uint8, .PickerHueWheel} : {.Uint8, .PickerHueWheel}
			if !compact && width != 0 do im.SetNextItemWidth(width)
			ch := im.ColorEdit3(lbl, &v3, cflags)
			if record_vs_undo do _record_undo_on_widget_activate()
			if ch { slot.val_vec3 = v3; return true, in_str }
		case .Rotation_Euler:
			ch := false
			if compact {
				ch = _draw_compact_vec3_xyz_caps(id_tag, &v3, 0.5, "%.0f°", width, clamp_deg = true)
			} else {
				if width != 0 do im.SetNextItemWidth(width)
				ch = im.DragFloat3(lbl, &v3, 0.5, -360.0, 360.0, "%.1f°")
			}
			if record_vs_undo do _record_undo_on_widget_activate()
			if ch { slot.val_vec3 = v3; return true, in_str }
		case .Direction:
			if compact {
				ch := _draw_compact_vec3_xyz_caps(id_tag, &v3, 0.02, "%.2f", width)
				if record_vs_undo do _record_undo_on_widget_activate()
				if ch { slot.val_vec3 = v3; return true, in_str }
			} else {
				drag_w := width
				if width > 28 {
					drag_w = width - 26
				} else if width < 0 {
					drag_w = -26
				}
				if drag_w != 0 do im.SetNextItemWidth(drag_w)
				ch := im.DragFloat3(lbl, &v3, 0.02, 0, 0, "%.3f")
				if record_vs_undo do _record_undo_on_widget_activate()
				im.SameLine(0, 2)
				if im.SmallButton(fmt.ctprintf("N##nrm_%s", id_tag)) {
					lsq := v3.x * v3.x + v3.y * v3.y + v3.z * v3.z
					if lsq > 1e-12 {
						if record_vs_undo do vs_push_undo()
						v3 /= math.sqrt(lsq)
						ch = true
					}
				}
				widgets.tooltip("Normalize direction vector to unit length")
				if ch { slot.val_vec3 = v3; return true, in_str }
			}
		case:
			spd: f32 = sem == .Scale ? 0.01 : 0.02
			ch := false
			if compact {
				ch = _draw_compact_vec3_xyz_caps(id_tag, &v3, spd, "%.2f", width)
			} else {
				if width != 0 do im.SetNextItemWidth(width)
				ch = im.DragFloat3(lbl, &v3, spd)
			}
			if record_vs_undo do _record_undo_on_widget_activate()
			if ch { slot.val_vec3 = v3; return true, in_str }
		}
	case .Vec4:
		v4 := slot.val_vec4
		sem := widgets.infer_field_semantic(sem_name, .Vec4)
		if is_color do sem = .Color_RGBA
		#partial switch sem {
		case .Color_RGBA:
			cflags: im.ColorEditFlags = compact ? {.NoInputs, .AlphaBar} : {.AlphaBar}
			if !compact && width != 0 do im.SetNextItemWidth(width)
			ch := im.ColorEdit4(lbl, &v4, cflags)
			if record_vs_undo do _record_undo_on_widget_activate()
			if ch { slot.val_vec4 = v4; return true, in_str }
		case .Rotation_Quat:
			q := v4
			if q == {} do q = {0, 0, 0, 1}
			deg := engine.quat_to_euler_xyz(q)
			if width != 0 do im.SetNextItemWidth(width)
			ch := im.DragFloat3(lbl, &deg, 0.5, -360.0, 360.0, "%.1f°")
			if record_vs_undo do _record_undo_on_widget_activate()
			if ch {
				slot.val_vec4 = engine.quat_from_euler_xyz(deg.x, deg.y, deg.z)
				return true, in_str
			}
		case:
			if width != 0 do im.SetNextItemWidth(width)
			ch := im.DragFloat4(lbl, &v4, 0.02)
			if record_vs_undo do _record_undo_on_widget_activate()
			if ch { slot.val_vec4 = v4; return true, in_str }
		}
	case .Quat:
		q4 := slot.val_quat
		if q4 == {} do q4 = {0, 0, 0, 1}
		deg := engine.quat_to_euler_xyz(q4)
		if width != 0 do im.SetNextItemWidth(width)
		ch := im.DragFloat3(lbl, &deg, 0.5, -360.0, 360.0, "%.1f°")
		if record_vs_undo do _record_undo_on_widget_activate()
		if ch {
			slot.val_quat = engine.quat_from_euler_xyz(deg.x, deg.y, deg.z)
			return true, in_str
		}
	case .String, .Asset:
		src_s := in_str
		if src_s == "" do src_s = hot.slot_read_string(slot)
		if pin_type == .String {
			// Zero-hardcoding RTTI Component & Field pickers for `hot.has_component` / `get_comp_*` / `set_comp_*`!
			if pin_name == "comp_name" {
				if width != 0 do im.SetNextItemWidth(width)
				disp_c := src_s != "" ? fmt.ctprintf("%s", src_s) : cstring("<Component>")
				if im.BeginCombo(lbl, disp_c) {
					comps := engine.component_list_registered_names(context.temp_allocator)
					for cn, ci in comps {
						if im.Selectable(fmt.ctprintf("%s##cmp_p_%s_%d", cn, id_tag, ci), cn == src_s) {
							if record_vs_undo do vs_push_undo()
							im.EndCombo()
							return true, strings.clone(cn, context.temp_allocator)
						}
					}
					im.Separator()
					cid := fmt.ctprintf("##cmp_cust_%s", id_tag)
					cbuf := _slot_combo_edit_prepare(cid, src_s)
					im.SetNextItemWidth(-1)
					if im.InputTextWithHint(cid, "Component name...", cstring(raw_data(cbuf)), len(cbuf), {.EnterReturnsTrue}) {
						if record_vs_undo do vs_push_undo()
						_slot_combo_edit_id = 0
						im.EndCombo()
						return true, strings.clone(widgets.buf_str(cbuf), context.temp_allocator)
					}
					im.EndCombo()
				}
				return false, in_str
			} else if pin_name == "field_name" {
				if width != 0 do im.SetNextItemWidth(width)
				disp_f := src_s != "" ? fmt.ctprintf("%s", src_s) : cstring("<Field>")
				if im.BeginCombo(lbl, disp_f) {
					fields := engine.component_list_field_names(sibling_comp_name, context.temp_allocator)
					if len(fields) == 0 {
						im.TextDisabled("Pick a Component first")
					}
					for fnm, fi in fields {
						if im.Selectable(fmt.ctprintf("%s##fld_p_%s_%d", fnm, id_tag, fi), fnm == src_s) {
							if record_vs_undo do vs_push_undo()
							im.EndCombo()
							return true, strings.clone(fnm, context.temp_allocator)
						}
					}
					im.Separator()
					fid := fmt.ctprintf("##fld_cust_%s", id_tag)
					fbuf := _slot_combo_edit_prepare(fid, src_s)
					im.SetNextItemWidth(-1)
					if im.InputTextWithHint(fid, "Field name...", cstring(raw_data(fbuf)), len(fbuf), {.EnterReturnsTrue}) {
						if record_vs_undo do vs_push_undo()
						_slot_combo_edit_id = 0
						im.EndCombo()
						return true, strings.clone(widgets.buf_str(fbuf), context.temp_allocator)
					}
					im.EndCombo()
				}
				return false, in_str
			}
			sem := widgets.infer_field_semantic(sem_name, .String)
			if sem == .Input_Action {
				acts := _merged_input_actions(context.temp_allocator)
				if width != 0 do im.SetNextItemWidth(width)
				disp_act := src_s != "" ? fmt.ctprintf("%s", src_s) : cstring("<Action>")
				if im.BeginCombo(lbl, disp_act) {
					for act, ai in acts {
						if im.Selectable(fmt.ctprintf("%s##act_p_%s_%d", act, id_tag, ai), act == src_s) {
							if record_vs_undo do vs_push_undo()
							im.EndCombo()
							return true, strings.clone(act, context.temp_allocator)
						}
					}
					im.Separator()
					aid := fmt.ctprintf("##act_cust_%s", id_tag)
					abuf := _slot_combo_edit_prepare(aid, src_s)
					im.SetNextItemWidth(-1)
					if im.InputTextWithHint(aid, "Custom action...", cstring(raw_data(abuf)), len(abuf), {.EnterReturnsTrue}) {
						if record_vs_undo do vs_push_undo()
						_slot_combo_edit_id = 0
						im.EndCombo()
						return true, strings.clone(widgets.buf_str(abuf), context.temp_allocator)
					}
					im.EndCombo()
				}
				return false, in_str
			} else if sem == .Event_Proc && g != nil {
				if width != 0 do im.SetNextItemWidth(width)
				disp_ev := src_s != "" ? fmt.ctprintf("%s", src_s) : cstring("<Event Proc>")
				if im.BeginCombo(lbl, disp_ev) {
					for &cn, cni in g.nodes {
						if cn.kind != .Custom_Proc_Entry || cn.inline_parent_uid != 0 do continue
						enm := cn.hot_proc_target != "" ? cn.hot_proc_target : cn.title
						if enm == "" do continue
						if im.Selectable(fmt.ctprintf("%s %s##ev_pick_%s_%d", icons.ICON_MD_DIAMOND, enm, id_tag, cni), enm == src_s) {
							if record_vs_undo do vs_push_undo()
							im.EndCombo()
							return true, strings.clone(enm, context.temp_allocator)
						}
					}
					if create_event_clicked != nil {
						im.Separator()
						if widgets.menu_item_colored(
							fmt.ctprintf("%s + Create New Event##ev_new_%s", icons.ICON_MD_ADD, id_tag),
							thm.studio_pin_color(.Delegate),
						) {
							create_event_clicked^ = true
							im.EndCombo()
							return false, in_str
						}
					}
					im.Separator()
					eid := fmt.ctprintf("##ev_cust_%s", id_tag)
					ebuf := _slot_combo_edit_prepare(eid, src_s)
					im.SetNextItemWidth(-1)
					if im.InputTextWithHint(eid, "Proc name...", cstring(raw_data(ebuf)), len(ebuf), {.EnterReturnsTrue}) {
						if record_vs_undo do vs_push_undo()
						_slot_combo_edit_id = 0
						im.EndCombo()
						return true, strings.clone(widgets.buf_str(ebuf), context.temp_allocator)
					}
					im.EndCombo()
				}
				return false, in_str
			}
		}
		sbuf: [256]byte
		widgets.buf_set(sbuf[:], src_s)
		if width != 0 do im.SetNextItemWidth(width)
		hint: cstring = pin_type == .Asset ? "assets/..." : "default string..."
		ch := im.InputTextWithHint(lbl, hint, cstring(raw_data(sbuf[:])), len(sbuf))
		if record_vs_undo do _record_undo_on_widget_activate()
		if ch {
			return true, strings.clone(widgets.buf_str(sbuf[:]), context.temp_allocator)
		}
	case .Gameplay_Tag:
		cur_tag := engine.Gameplay_Tag(slot.val_u32)
		if cur_tag == engine.GAMEPLAY_TAG_NONE && in_str != "" {
			cur_tag = engine.gameplay_tag_make(in_str)
		}
		cur_name := engine.gameplay_tag_name(cur_tag)
		disp := cur_name != "" ? cur_name : "None"
		if width != 0 do im.SetNextItemWidth(width)
		if im.BeginCombo(lbl, fmt.ctprintf("%s", disp)) {
			if im.Selectable(fmt.ctprintf("None##gt_%s", id_tag), cur_tag == engine.GAMEPLAY_TAG_NONE) {
				if record_vs_undo do vs_push_undo()
				slot.val_u32 = 0
				im.EndCombo()
				return true, ""
			}
			tid := fmt.ctprintf("##new_gt_%s", id_tag)
			tbuf := _slot_combo_edit_prepare(tid, "")
			im.SetNextItemWidth(160)
			enter_tag := im.InputTextWithHint(
				tid,
				"New tag (e.g. Status.Burn)...",
				cstring(raw_data(tbuf)),
				len(tbuf),
				{.EnterReturnsTrue},
			)
			im.SameLine()
			add_clicked := im.SmallButton(fmt.ctprintf("+##add_gt_%s", id_tag))
			if enter_tag || add_clicked {
				cand := strings.trim_space(widgets.buf_str(tbuf))
				if cand != "" {
					if record_vs_undo do vs_push_undo()
					nt := engine.gameplay_tag_make(cand)
					slot.val_u32 = u32(nt)
					_slot_combo_edit_id = 0
					im.EndCombo()
					return true, strings.clone(engine.gameplay_tag_name(nt), context.temp_allocator)
				}
			}
			im.Separator()
			all_tags := engine.gameplay_tag_list_all(context.temp_allocator)
			for t in all_tags {
				tn := engine.gameplay_tag_name(t)
				if tn == "" do continue
				if im.Selectable(fmt.ctprintf("%s##gt_item_%s_%u", tn, id_tag, u32(t)), t == cur_tag) {
					if record_vs_undo do vs_push_undo()
					slot.val_u32 = u32(t)
					im.EndCombo()
					return true, strings.clone(tn, context.temp_allocator)
				}
			}
			im.EndCombo()
		}
	}
	return false, in_str
}

// Compact Unreal-style color-capped XYZ numeric mini-boxes (`X` red, `Y` green, `Z` blue)
// for unconnected vector / scale / rotation / position pins directly on BP_Node rows!
@(private = "file")
_draw_compact_vec3_xyz_caps :: proc(id_tag: string, v3: ^[3]f32, spd: f32, fmt_s: cstring, width: f32, clamp_deg: bool = false) -> (changed: bool) {
	if v3 == nil do return false
	total_w := width > 36.0 ? width : 114.0
	gap := f32(2.0)
	each_w := max((total_w - gap * 2.0) / 3.0, 28.0)
	caps := [3]im.Vec4{
		{0.85, 0.25, 0.25, 0.95}, // X red
		{0.25, 0.78, 0.36, 0.95}, // Y green
		{0.28, 0.56, 0.94, 0.95}, // Z blue
	}
	dl := im.GetWindowDrawList()
	im.BeginGroup()
	for ci in 0 ..< 3 {
		if ci > 0 do im.SameLine(0, gap)
		p0 := im.GetCursorScreenPos()
		im.SetNextItemWidth(each_w)
		val := v3^[ci]
		ch := clamp_deg \
			? widgets.drag_float_ue(fmt.ctprintf("##v3c_%s_%d", id_tag, ci), &val, spd, true, -360.0, 360.0, fmt_s) \
			: widgets.drag_float_ue(fmt.ctprintf("##v3c_%s_%d", id_tag, ci), &val, spd, false, 0.0, 0.0, fmt_s)
		p1 := im.GetItemRectMax()
		im.DrawList_AddRectFilled(dl, {p0.x, p0.y + 1.0}, {p0.x + 2.5, p1.y - 1.0}, im.GetColorU32ImVec4(caps[ci]), 1.5)
		if ch {
			v3^[ci] = val
			changed = true
		}
	}
	im.EndGroup()
	return changed
}

@(private)
_draw_default_value_widgets :: proc(
	g: ^engine.Visual_Graph,
	id_tag: string,
	pin_type: hot.Hot_Pin_Type,
	custom_type_name: string,
	p_bool: ^bool,
	p_int: ^i32,
	p_i64: ^i64,
	p_u64: ^u64,
	p_f32: ^f32,
	p_f64: ^f64,
	p_v2: ^[2]f32,
	p_v3: ^[3]f32,
	p_v4: ^[4]f32,
	p_str: ^string,
	display_lbl: string = "",
	width: f32 = -1.0,
	compact: bool = false,
	is_color: bool = false,
	pin_name: string = "",
	enum_variants: string = "",
	create_event_clicked: ^bool = nil,
	sibling_comp_name: string = "",
) -> bool {
	slot := hot.Hot_Slot{pin_type = pin_type}
	#partial switch pin_type {
	case .Bool:              slot.val_bool = p_bool^
	case .Enum_U8:
		slot.val_u64 = engine.vg_enum_resolve_value(g, custom_type_name, p_str^, p_u64^, p_int^)
	case .BitSet_U8:         slot.val_u64  = p_u64^ != 0 ? p_u64^ : u64(max(p_int^, 0))
	case .U8:                slot.val_u8   = u8(p_u64^ != 0 ? p_u64^ : u64(clamp(p_int^, 0, 255)))
	case .I8:                slot.val_i8   = i8(clamp(p_int^, -128, 127))
	case .U16:               slot.val_u16  = u16(p_u64^ != 0 ? p_u64^ : u64(clamp(p_int^, 0, 65535)))
	case .I16:               slot.val_i16  = i16(clamp(p_int^, -32768, 32767))
	case .Int:               slot.val_int  = p_int^
	case .U32, .Gameplay_Tag: slot.val_u32 = u32(p_u64^ != 0 ? p_u64^ : u64(max(p_int^, 0)))
	case .Int64:             slot.val_i64  = p_i64^
	case .U64:               slot.val_u64  = p_u64^
	case .Float:             slot.val_f32  = p_f32^
	case .F64:               slot.val_f64  = p_f64^ != 0 ? p_f64^ : f64(p_f32^)
	case .Vec2:              slot.val_vec2 = p_v2^
	case .Vec3:              slot.val_vec3 = p_v3^
	case .Vec4:              slot.val_vec4 = p_v4^
	case .Quat:              slot.val_quat = p_v4^
	}
	ch, ed_s := draw_hot_slot_value_editor(
		g, id_tag, pin_type, custom_type_name, &slot, p_str^, display_lbl,
		0, 0, width, compact, record_vs_undo = true, is_color = is_color,
		pin_name = pin_name, enum_variants = enum_variants, create_event_clicked = create_event_clicked,
		sibling_comp_name = sibling_comp_name,
	)
	if !ch do return false
	#partial switch pin_type {
	case .Bool:             p_bool^ = slot.val_bool
	case .U8:
		p_u64^ = u64(slot.val_u8)
		p_int^ = i32(slot.val_u8)
	case .Enum_U8:
		p_u64^ = slot.val_u64
		p_int^ = i32(transmute(i64)slot.val_u64)
		if p_str^ != "" {
			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			delete(p_str^)
			context.allocator = prev_alloc
			p_str^ = ""
		}
	case .BitSet_U8:
		p_u64^ = slot.val_u64
		p_int^ = i32(min(slot.val_u64, u64(max(i32))))
	case .U16:
		p_u64^ = u64(slot.val_u16)
		p_int^ = i32(slot.val_u16)
	case .U32, .Gameplay_Tag:
		p_u64^ = u64(slot.val_u32)
		p_int^ = i32(min(slot.val_u32, u32(max(i32))))
		if pin_type == .Gameplay_Tag {
			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			if p_str^ != "" do delete(p_str^)
			p_str^ = (slot.val_u32 != 0 && ed_s != "") ? strings.clone(ed_s) : ""
			context.allocator = prev_alloc
		}
	case .I8:
		p_int^ = i32(slot.val_i8)
		p_i64^ = i64(slot.val_i8)
	case .I16:
		p_int^ = i32(slot.val_i16)
		p_i64^ = i64(slot.val_i16)
	case .Int:
		p_int^ = slot.val_int
		p_i64^ = i64(slot.val_int)
	case .Int64:
		p_i64^ = slot.val_i64
		p_int^ = i32(clamp(slot.val_i64, i64(min(i32)), i64(max(i32))))
	case .U64:
		p_u64^ = slot.val_u64
		p_int^ = i32(min(slot.val_u64, u64(max(i32))))
	case .Float:            p_f32^ = slot.val_f32
	case .F64:              p_f64^ = slot.val_f64; p_f32^ = f32(slot.val_f64)
	case .Vec2:             p_v2^  = slot.val_vec2
	case .Vec3:             p_v3^  = slot.val_vec3
	case .Vec4:             p_v4^  = slot.val_vec4
	case .Quat:             p_v4^  = slot.val_quat
	case .String, .Asset:
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		if p_str^ != "" do delete(p_str^)
		p_str^ = strings.clone(ed_s)
		context.allocator = prev_alloc
	}
	return true
}

@(private)
_draw_right_details_inspector :: proc(width, height: f32) {
	p := thm.palette()
	open := im.BeginChild("##bp_right_details", {width, height}, {.Borders})
	defer im.EndChild()
	if !open do return

	im.TextColored(p.accent, icons.ICON_MD_TUNE + " DETAILS")
	im.Separator()

	// --- Mode A2: Struct Field Details Inspector (`This.<Struct>.<field>`) ---
	if _vs.selected_struct_idx >= 0 && _vs.selected_struct_idx < len(_vs.graph.structs) {
		st_i := _vs.selected_struct_idx
		st   := &_vs.graph.structs[st_i]
		if _vs.selected_struct_field_idx >= 0 && _vs.selected_struct_field_idx < len(st.fields) {
			fi  := _vs.selected_struct_field_idx
			fld := &st.fields[fi]
			if _vs.sf_edit_target_st != st_i || _vs.sf_edit_target_fi != fi {
				_vs.sf_edit_target_st = st_i
				_vs.sf_edit_target_fi = fi
				widgets.buf_set(_vs.sf_rename_buf[:], fld.name)
				widgets.buf_set(_vs.sf_type_buf[:], engine.vg_struct_field_odin_type(&_vs.graph, fld^, context.temp_allocator))
				widgets.buf_set(_vs.sf_tag_buf[:], _read_struct_field_tag_in_ram(st_i, fi, context.temp_allocator))
			}

			im.TextColored(thm.studio_pin_color(.Struct_Val), "%s", fmt.ctprintf("Struct Field (%s.%s)", st.name, fld.name))
			im.Separator()

			im.TextDisabled("Field Name:")
			sf_ren_w := max(im.GetContentRegionAvail().x - thm.px(66.0), thm.px(72.0))
			im.SetNextItemWidth(sf_ren_w)
			sf_ren_enter := im.InputText("##sfd_ren", cstring(raw_data(_vs.sf_rename_buf[:])), len(_vs.sf_rename_buf), {.EnterReturnsTrue, .AutoSelectAll})
			sf_ren_blur  := im.IsItemDeactivatedAfterEdit()
			im.SameLine(0, 4)
			sf_ren_btn   := im.SmallButton("Rename##sfd_ren_go")
			if sf_ren_enter || sf_ren_blur || sf_ren_btn {
				new_fn := strings.trim_space(widgets.buf_str(_vs.sf_rename_buf[:]))
				if new_fn != "" && new_fn != fld.name {
					if _rename_struct_field_in_ram(st_i, fi, new_fn) {
						_vs.sf_edit_target_st = -1
						_vs.sf_edit_target_fi = -1
						return
					}
				}
			}

			im.TextDisabled("Odin Type (autocomplete):")
			sfd_tp_w := max(im.GetContentRegionAvail().x - thm.px(44.0), thm.px(88.0))
			sfd_tp_commit, _ := vs_draw_odin_type_autocomplete("##sfd_type_ac", _vs.sf_type_buf[:], &_vs.graph, sfd_tp_w, "f32")
			im.SameLine(0, 4)
			sfd_tp_set := im.SmallButton("Set##sfd_tp_go")
			if sfd_tp_commit || sfd_tp_set {
				if _set_struct_field_type_expr_in_ram(st_i, fi, widgets.buf_str(_vs.sf_type_buf[:])) {
					_vs.sf_edit_target_st = -1
					_vs.sf_edit_target_fi = -1
					return
				}
			}
			// 1-click container/pointer wrap helpers
			wrap_sf_pref := ""
			if im.SmallButton("[]##sfd_w_sl")        do wrap_sf_pref = "[]"
			im.SameLine(0, 3)
			if im.SmallButton("[dynamic]##sfd_w_dn") do wrap_sf_pref = "[dynamic]"
			im.SameLine(0, 3)
			if im.SmallButton("[8]##sfd_w_fx")       do wrap_sf_pref = "[8]"
			im.SameLine(0, 3)
			if im.SmallButton("^##sfd_w_pt")         do wrap_sf_pref = "^"
			if wrap_sf_pref != "" {
				_, elem_cur := vs_split_type_prefix(widgets.buf_str(_vs.sf_type_buf[:]))
				if elem_cur == "" do elem_cur = "f32"
				wrapped := strings.concatenate({wrap_sf_pref, elem_cur}, context.temp_allocator)
				widgets.buf_set(_vs.sf_type_buf[:], wrapped)
				if _set_struct_field_type_expr_in_ram(st_i, fi, wrapped) {
					_vs.sf_edit_target_st = -1
					_vs.sf_edit_target_fi = -1
					return
				}
			}

			im.Separator()
			is_priv := strings.has_prefix(fld.name, "_")
			if is_priv {
				im.TextDisabled("Private ('_' prefix) — always hidden in Scene Inspector.")
			} else {
				exposed := !fld.is_hidden
				if im.Checkbox("Expose in Scene Inspector##sfd_vis", &exposed) {
					if _toggle_struct_field_hide_in_ram(st_i, fi) {
						_vs.sf_edit_target_st = -1
						_vs.sf_edit_target_fi = -1
					}
					return
				}
				widgets.tooltip("Unchecked adds the Odin `hide` struct tag; checked removes `hide` so the field appears in the Scene Inspector.")
			}

			if st.code_authored {
				im.Spacing()
				im.TextDisabled("Inspector Tags (`...`):")
				sf_tag_w := max(im.GetContentRegionAvail().x - thm.px(52.0), thm.px(72.0))
				im.SetNextItemWidth(sf_tag_w)
				tag_enter := im.InputTextWithHint("##sfd_tag", `range:"0, 10" tooltip:"..." readonly`, cstring(raw_data(_vs.sf_tag_buf[:])), len(_vs.sf_tag_buf), {.EnterReturnsTrue})
				tag_blur  := im.IsItemDeactivatedAfterEdit()
				im.SameLine(0, 4)
				tag_apply := im.SmallButton("Set##sfd_tag_go")
				if tag_enter || tag_blur || tag_apply {
					if _set_struct_field_tag_in_ram(st_i, fi, widgets.buf_str(_vs.sf_tag_buf[:])) {
						_vs.sf_edit_target_st = -1
						_vs.sf_edit_target_fi = -1
						return
					}
				}
				// Quick short-tag preset pills
				append_tag := ""
				if im.SmallButton("+ range##sft_rng")    do append_tag = `range:"0, 10"`
				im.SameLine(0, 3)
				if im.SmallButton("+ tooltip##sft_tip")  do append_tag = `tooltip:"Description"`
				im.SameLine(0, 3)
				if im.SmallButton("+ readonly##sft_ro")  do append_tag = "readonly"
				if append_tag != "" {
					cur_t := strings.trim_space(widgets.buf_str(_vs.sf_tag_buf[:]))
					next_t := cur_t != "" ? fmt.tprintf("%s %s", cur_t, append_tag) : append_tag
					if _set_struct_field_tag_in_ram(st_i, fi, next_t) {
						_vs.sf_edit_target_st = -1
						_vs.sf_edit_target_fi = -1
						return
					}
				}
				im.Spacing()
				if im.Button(fmt.ctprintf("%s Jump to %s (Ln %d)", icons.ICON_MD_CODE, st.name, max(st.source_line, 1)), {-1, 0}) {
					_jump_to_bodin_line(st.source_line)
				}
			}

			im.Spacing()
			im.PushStyleColorImVec4(.Button, thm.with_alpha(p.status_error, 0.25))
			im.PushStyleColorImVec4(.Text, p.status_error)
			if im.Button(fmt.ctprintf("%s Delete Field '%s'", icons.ICON_MD_DELETE, fld.name), {-1, 0}) {
				_ = _delete_struct_field_in_ram(st_i, fi)
			}
			im.PopStyleColor(2)
			return
		}
	}

	// --- Mode A: Variable Details Inspector ---
	if _vs.selected_var_idx >= 0 && _vs.selected_var_idx < len(_vs.graph.variables) {
		vi := _vs.selected_var_idx
		v  := &_vs.graph.variables[vi]
		if _vs.rename_target_var != vi {
			_vs.rename_target_var = vi
			widgets.buf_set(_vs.rename_buf[:], v.name)
			widgets.buf_set(_vs.var_type_buf[:], engine.vg_var_odin_type_ex(&_vs.graph, v^))
			widgets.buf_set(_vs.cat_buf[:],    v.category)
			widgets.buf_set(_vs.tip_buf[:],    v.tooltip_text)
		}

		im.TextColored(thm.studio_tokens().domain_blueprint, "Graph Variable")
		im.TextDisabled("Variable Name (F2):")
		ren_avail := max(im.GetContentRegionAvail().x - 58.0, 80.0)
		im.SetNextItemWidth(ren_avail)
		if _vs.var_rename_focus_req {
			im.SetKeyboardFocusHere()
			_vs.var_rename_focus_req = false
		}
		vren_sub := im.InputText("##var_ren", cstring(raw_data(_vs.rename_buf[:])), len(_vs.rename_buf), {.EnterReturnsTrue, .AutoSelectAll})
		vren_blur := im.IsItemDeactivatedAfterEdit()
		im.SameLine(0, 4)
		vren_btn := im.SmallButton("Rename##var_ren_go")
		if vren_sub || vren_blur || vren_btn {
			new_nm := strings.trim_space(widgets.buf_str(_vs.rename_buf[:]))
			if new_nm != "" && new_nm != v.name {
				vs_push_undo()
				prev_alloc := context.allocator
				context.allocator = runtime.default_allocator()
				renamed := engine.vg_rename_variable(&_vs.graph, vi, new_nm)
				context.allocator = prev_alloc
				if renamed {
					widgets.buf_set(_vs.rename_buf[:], v.name)
					_vs.dirty_unbaked = true
					_sync_ide_blueprint_context()
				}
			}
		}

		cur_ck := engine.vg_resolve_container_kind(v^)
		im.TextDisabled("Odin Type (autocomplete):")
		vd_tp_w := max(im.GetContentRegionAvail().x - thm.px(44.0), thm.px(88.0))
		vd_tp_commit, _ := vs_draw_odin_type_autocomplete("##vd_type_ac", _vs.var_type_buf[:], &_vs.graph, vd_tp_w, "f32")
		im.SameLine(0, 4)
		vd_tp_set := im.SmallButton("Set##vd_tp_go")
		if vd_tp_commit || vd_tp_set {
			if _set_var_type_expr_in_ram(vi, widgets.buf_str(_vs.var_type_buf[:])) {
				cur_ck = engine.vg_resolve_container_kind(v^)
				widgets.buf_set(_vs.var_type_buf[:], engine.vg_var_odin_type_ex(&_vs.graph, v^))
			}
		}
		wrap_v_pref := ""
		if im.SmallButton("[]##vd_w_sl")        do wrap_v_pref = "[]"
		im.SameLine(0, 3)
		if im.SmallButton("[dynamic]##vd_w_dn") do wrap_v_pref = "[dynamic]"
		im.SameLine(0, 3)
		if im.SmallButton("[8]##vd_w_fx")       do wrap_v_pref = "[8]"
		im.SameLine(0, 3)
		if im.SmallButton("^##vd_w_pt")         do wrap_v_pref = "^"
		if wrap_v_pref != "" {
			_, elem_cur := vs_split_type_prefix(widgets.buf_str(_vs.var_type_buf[:]))
			if elem_cur == "" do elem_cur = "f32"
			wrapped := strings.concatenate({wrap_v_pref, elem_cur}, context.temp_allocator)
			widgets.buf_set(_vs.var_type_buf[:], wrapped)
			if _set_var_type_expr_in_ram(vi, wrapped) {
				cur_ck = engine.vg_resolve_container_kind(v^)
			}
		}
		if v.pin_type == .Enum_U8 || v.pin_type == .BitSet_U8 {
			cur_en := v.custom_type_name != "" ? v.custom_type_name : "<Select Enum>"
			im.SetNextItemWidth(-1)
			if im.BeginCombo("Enum Type##vd_enm", fmt.ctprintf("%s", cur_en)) {
				for &ed in _vs.graph.enums {
					if im.Selectable(fmt.ctprintf("%s", ed.name), v.custom_type_name == ed.name) {
						vs_push_undo()
						prev_alloc := context.allocator
						context.allocator = runtime.default_allocator()
						changed_ec := engine.vg_set_variable_type(&_vs.graph, vi, v.pin_type, engine.vg_resolve_container_kind(v^), ed.name)
						context.allocator = prev_alloc
						if changed_ec {
							_vs.preview_bb.initialized = false
							_vs.dirty_unbaked = true
							_sync_ide_blueprint_context()
						}
					}
				}
				im.EndCombo()
			}
		} else if v.pin_type == .Struct_Val {
			cur_st := v.custom_type_name != "" ? v.custom_type_name : "<Select Struct>"
			im.SetNextItemWidth(-1)
			if im.BeginCombo("Struct Type##vd_st", fmt.ctprintf("%s", cur_st)) {
				for &st in _vs.graph.structs {
					if im.Selectable(fmt.ctprintf("%s", st.name), v.custom_type_name == st.name) {
						vs_push_undo()
						prev_alloc := context.allocator
						context.allocator = runtime.default_allocator()
						changed_sc := engine.vg_set_variable_type(&_vs.graph, vi, v.pin_type, engine.vg_resolve_container_kind(v^), st.name)
						context.allocator = prev_alloc
						if changed_sc {
							_vs.preview_bb.initialized = false
							_vs.dirty_unbaked = true
							_sync_ide_blueprint_context()
						}
					}
				}
				im.EndCombo()
			}
			if v.custom_type_name != "" {
				flds, sz, al := engine.vg_struct_layout(&_vs.graph, v.custom_type_name, context.temp_allocator)
				data_b := 0
				for fl in flds do data_b += fl.size
				pad_b := max(sz - data_b, 0)
				if pad_b > 0 {
					im.TextDisabled("Layout: %s", fmt.ctprintf("%d fields · %d B · align %d · %d B pad", len(flds), sz, al, pad_b))
				} else {
					im.TextDisabled("Layout: %s", fmt.ctprintf("%d fields · %d B · align %d · 0 B pad", len(flds), sz, al))
				}
			}
		}
		is_rt_local_var := strings.has_prefix(v.name, "_")
		edit_tmp := !is_rt_local_var && v.instance_editable
		if is_rt_local_var do im.BeginDisabled()
		if im.Checkbox(fmt.ctprintf("%s Instance Editable (Scene Inspector)", icons.ICON_MD_VISIBILITY), &edit_tmp) {
			vs_push_undo()
			v.instance_editable = edit_tmp
			_vs.dirty_unbaked = true
			_sync_ide_blueprint_context()
		}
		if is_rt_local_var do im.EndDisabled()
		widgets.tooltip(is_rt_local_var ? "Runtime-local ('_' prefix): always hidden & unsaved (remove leading '_' to expose or persist)." : "Open Eye: Visible in Scene Inspector & Saved in .scene. Unchecked (`hide`): Hidden in Inspector & still Saved.")

		im.Separator()
		im.TextDisabled("Default Value:")
		if v.pin_type == .Float && cur_ck != .Single {
			if draw_f32_list_editor(fmt.tprintf("vd_f32l_%d", vi), &v.default_f32_list, v.slider_min, v.slider_max) {
				_sync_var_default_to_preview_bb(vi, v)
				_vs.dirty_unbaked = true
			}
		} else if _draw_default_value_widgets(
			&_vs.graph, fmt.tprintf("vd_%d", vi), v.pin_type, v.custom_type_name,
			&v.default_bool, &v.default_int, &v.default_i64, &v.default_u64,
			&v.default_f32, &v.default_f64, &v.default_vec2, &v.default_vec3, &v.default_vec4,
			&v.default_str,
		) {
			_sync_var_default_to_preview_bb(vi, v)
			_vs.dirty_unbaked = true
		}
		if v.pin_type == .Float {
			im.TextDisabled("Inspector Slider Range (Min / Max):")
			im.SetNextItemWidth(115)
			smin_tmp := v.slider_min
			smin_ch := widgets.drag_float_ue("##vd_smin", &smin_tmp, 0.02)
			_record_undo_on_widget_activate()
			if smin_ch { v.slider_min = smin_tmp; _vs.dirty_unbaked = true }
			im.SameLine()
			im.SetNextItemWidth(115)
			smax_tmp := v.slider_max
			smax_ch := widgets.drag_float_ue("##vd_smax", &smax_tmp, 0.02)
			_record_undo_on_widget_activate()
			if smax_ch { v.slider_max = smax_tmp; _vs.dirty_unbaked = true }
		}

		im.Separator()
		im.TextDisabled("Category:")
		im.SetNextItemWidth(-1)
		cat_ch := im.InputTextWithHint("##vd_cat", "Gameplay / Movement...", cstring(raw_data(_vs.cat_buf[:])), len(_vs.cat_buf))
		_record_undo_on_widget_activate()
		if cat_ch {
			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			if v.category != "" do delete(v.category)
			v.category = strings.clone(widgets.buf_str(_vs.cat_buf[:]))
			context.allocator = prev_alloc
			_vs.dirty_unbaked = true
		}

		im.TextDisabled("Documentation / Tooltip:")
		im.SetNextItemWidth(-1)
		tip_ch := im.InputTextWithHint("##vd_tip", "Describe variable...", cstring(raw_data(_vs.tip_buf[:])), len(_vs.tip_buf))
		_record_undo_on_widget_activate()
		if tip_ch {
			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			if v.tooltip_text != "" do delete(v.tooltip_text)
			v.tooltip_text = strings.clone(widgets.buf_str(_vs.tip_buf[:]))
			context.allocator = prev_alloc
			_vs.dirty_unbaked = true
		}

		return
	}

	// --- Mode B: Selected Graph Node Details Inspector ---
	sel_uid := _vs.selected_node_uid
	if n := engine.vg_find_node(&_vs.graph, sel_uid); n != nil {
		hint := n.hot_proc_target != "" ? n.hot_proc_target : n.title
		cat, col := _node_category_and_color(n.kind, hint)
		im.TextColored(col, "%s", fmt.ctprintf("%s", cat))
		im.SameLine()
		widgets.text_disabledf("(#%d)", n.uid)
		im.TextWrapped("%s", fmt.ctprintf("%s", n.title))
		en_tmp := n.enabled
		if im.Checkbox("Node Enabled", &en_tmp) {
			vs_push_undo()
			n.enabled = en_tmp
			_vs.dirty_unbaked = true
		}
		im.Separator()

		#partial switch n.kind {
		case .Get_Variable, .Set_Variable:
			miss_vn, is_miss := vg_node_missing_var_name(&_vs.graph, n)
			if is_miss {
				im.TextColored(p.status_error, "%s", fmt.ctprintf("%s Missing Variable: '%s'", icons.ICON_MD_ERROR, miss_vn != "" ? miss_vn : "<none>"))
				if miss_vn != "" {
					if im.Button(fmt.ctprintf("%s Recreate Variable '%s'", icons.ICON_MD_ADD_CIRCLE_OUTLINE, miss_vn), {-1, 0}) {
						_ = _recreate_missing_var_from_node(n)
					}
				}
				im.Separator()
			}
			im.TextDisabled("Bound Variable:")
			cur_bv := n.var_name != "" ? n.var_name : "<Select Variable>"
			im.SetNextItemWidth(-1)
			if im.BeginCombo("##det_var_rebind", fmt.ctprintf("%s", cur_bv)) {
				for &rv in _vs.graph.variables {
					if im.Selectable(fmt.ctprintf("%s : %s", rv.name, engine.vg_var_odin_type_ex(&_vs.graph, rv)), n.var_name == rv.name) {
						vs_push_undo()
						prev_alloc := context.allocator
						context.allocator = runtime.default_allocator()
						if n.var_name != "" do delete(n.var_name)
						n.var_name = strings.clone(rv.name)
						if n.title != "" do delete(n.title)
						n.title = strings.clone(fmt.tprintf("%s %s", n.kind == .Get_Variable ? "Get" : "Set", rv.name))
						_sync_var_nodes_pins(&_vs.graph, rv.name, rv.pin_type, engine.vg_resolve_container_kind(rv), rv.custom_type_name)
						_prune_oob_wires_for_node(n.uid)
						if _, now_ok := vg_validate_graph_for_compile(&_vs.graph, context.temp_allocator); now_ok && _vs.compile_block_err != "" {
							delete(_vs.compile_block_err)
							_vs.compile_block_err = ""
						}
						context.allocator = prev_alloc
						_vs.dirty_unbaked = true
						_sync_ide_blueprint_context()
					}
				}
				im.EndCombo()
			}

		case .For_Loop:
			im.TextDisabled("Odin `for` Loop Mode:")
			mode_lbls := [5]cstring{
				"Range (first..=last)",
				"Range (first..<last)",
				"For Elem in Array",
				"For &Elem (^Ref) in Array",
				"While Condition",
			}
			mi := i32(n.for_mode)
			im.SetNextItemWidth(-1)
			if im.ComboChar("##det_for_mode", &mi, raw_data(mode_lbls[:]), 5) {
				vs_push_undo()
				old_in, old_out := _vs_snapshot_node_pins(n, context.temp_allocator)
				prev_alloc := context.allocator
				context.allocator = runtime.default_allocator()
				engine.vg_configure_for_loop(&_vs.graph, n, engine.VG_For_Mode(mi), n.target_var_or_type)
				context.allocator = prev_alloc
				_vs_remap_and_prune_wires_after_reconfig(n.uid, old_in, old_out)
				_vs.dirty_unbaked = true
			}
			if n.for_mode == .For_In_Value || n.for_mode == .For_In_Ref {
				cur_av := n.target_var_or_type != "" ? n.target_var_or_type : "<Select Array Var>"
				im.SetNextItemWidth(-1)
				if im.BeginCombo("Array Var##det_for_arr", fmt.ctprintf("%s", cur_av)) {
					for &v in _vs.graph.variables {
						if !v.is_array do continue
						if im.Selectable(fmt.ctprintf("%s : %s", v.name, engine.vg_var_odin_type_ex(&_vs.graph, v)), n.target_var_or_type == v.name) {
							vs_push_undo()
							old_in, old_out := _vs_snapshot_node_pins(n, context.temp_allocator)
							prev_alloc := context.allocator
							context.allocator = runtime.default_allocator()
							engine.vg_configure_for_loop(&_vs.graph, n, n.for_mode, v.name)
							context.allocator = prev_alloc
							_vs_remap_and_prune_wires_after_reconfig(n.uid, old_in, old_out)
							_vs.dirty_unbaked = true
						}
					}
					im.EndCombo()
				}
			}
			rev_tmp := n.loop_reverse
			if im.Checkbox("#reverse Iteration Order##det_for_rev", &rev_tmp) {
				vs_push_undo()
				n.loop_reverse    = rev_tmp
				_vs.dirty_unbaked = true
			}

		case .Array_Op:
			im.TextDisabled("Array Operation Mode:")
			aop_lbls := [9]cstring{"Get Copy arr[i]", "Get ^Ref (&arr[i])", "Set Element", "Append", "Pop", "Clear", "Len / Count", "Swap Remove", "Sub-Slice (arr[start:end])"}
			ai := clamp(i32(n.sub_op), 0, 8)
			im.SetNextItemWidth(-1)
			if im.ComboChar("##det_aop_mode", &ai, raw_data(aop_lbls[:]), 9) {
				vs_push_undo()
				old_in, old_out := _vs_snapshot_node_pins(n, context.temp_allocator)
				prev_alloc := context.allocator
				context.allocator = runtime.default_allocator()
				engine.vg_configure_array_op(&_vs.graph, n, engine.VG_Array_Op_Mode(ai), n.target_var_or_type)
				context.allocator = prev_alloc
				_vs_remap_and_prune_wires_after_reconfig(n.uid, old_in, old_out)
				_vs.dirty_unbaked = true
			}
			cur_av := n.target_var_or_type != "" ? n.target_var_or_type : "<Select Array Var>"
			im.SetNextItemWidth(-1)
			if im.BeginCombo("Array Var##det_aop_var", fmt.ctprintf("%s", cur_av)) {
				for &v in _vs.graph.variables {
					if !v.is_array do continue
					if im.Selectable(fmt.ctprintf("%s : %s", v.name, engine.vg_var_odin_type_ex(&_vs.graph, v)), n.target_var_or_type == v.name) {
						vs_push_undo()
						old_in, old_out := _vs_snapshot_node_pins(n, context.temp_allocator)
						prev_alloc := context.allocator
						context.allocator = runtime.default_allocator()
						engine.vg_configure_array_op(&_vs.graph, n, engine.VG_Array_Op_Mode(ai), v.name)
						context.allocator = prev_alloc
						_vs_remap_and_prune_wires_after_reconfig(n.uid, old_in, old_out)
						_vs.dirty_unbaked = true
					}
				}
				im.EndCombo()
			}

		case .BitSet_Op:
			im.TextDisabled("BitSet Operation:")
			bs_lbls := [5]cstring{"Set Flag (+=)", "Clear Flag (-=)", "Toggle Flag (~)", "Has Flag (in)", "Is Empty (== {})"}
			bi := clamp(i32(n.sub_op), 0, 4)
			im.SetNextItemWidth(-1)
			if im.ComboChar("##det_bs_mode", &bi, raw_data(bs_lbls[:]), 5) {
				vs_push_undo()
				old_in, old_out := _vs_snapshot_node_pins(n, context.temp_allocator)
				prev_alloc := context.allocator
				context.allocator = runtime.default_allocator()
				engine.vg_configure_bitset_op(&_vs.graph, n, engine.VG_BitSet_Op_Mode(bi), n.target_var_or_type)
				context.allocator = prev_alloc
				_vs_remap_and_prune_wires_after_reconfig(n.uid, old_in, old_out)
				_vs.dirty_unbaked = true
			}
			cur_en := n.target_var_or_type != "" ? n.target_var_or_type : "<Select Enum>"
			im.SetNextItemWidth(-1)
			if im.BeginCombo("Enum Type##det_bs_enum", fmt.ctprintf("%s", cur_en)) {
				for &ed in _vs.graph.enums {
					if im.Selectable(fmt.ctprintf("%s", ed.name), n.target_var_or_type == ed.name) {
						vs_push_undo()
						old_in, old_out := _vs_snapshot_node_pins(n, context.temp_allocator)
						prev_alloc := context.allocator
						context.allocator = runtime.default_allocator()
						engine.vg_configure_bitset_op(&_vs.graph, n, engine.VG_BitSet_Op_Mode(bi), ed.name)
						context.allocator = prev_alloc
						_vs_remap_and_prune_wires_after_reconfig(n.uid, old_in, old_out)
						_vs.dirty_unbaked = true
					}
				}
				im.EndCombo()
			}

		case .Switch_Value:
			im.TextDisabled("Exhaustive Odin `switch` Target:")
			cur_en := n.target_var_or_type != "" ? n.target_var_or_type : "(Integer 0..N Cases)"
			im.SetNextItemWidth(-1)
			if im.BeginCombo("Enum Type##det_sw_enum", fmt.ctprintf("%s", cur_en)) {
				if im.Selectable("(Integer 0..N Cases)", n.target_var_or_type == "") {
					vs_push_undo()
					old_in, old_out := _vs_snapshot_node_pins(n, context.temp_allocator)
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					engine.vg_configure_switch_node(&_vs.graph, n, "")
					context.allocator = prev_alloc
					_vs_remap_and_prune_wires_after_reconfig(n.uid, old_in, old_out)
					_vs.dirty_unbaked = true
				}
				for &ed in _vs.graph.enums {
					if im.Selectable(fmt.ctprintf("%s", ed.name), n.target_var_or_type == ed.name) {
						vs_push_undo()
						old_in, old_out := _vs_snapshot_node_pins(n, context.temp_allocator)
						prev_alloc := context.allocator
						context.allocator = runtime.default_allocator()
						engine.vg_configure_switch_node(&_vs.graph, n, ed.name)
						context.allocator = prev_alloc
						_vs_remap_and_prune_wires_after_reconfig(n.uid, old_in, old_out)
						_vs.dirty_unbaked = true
					}
				}
				im.EndCombo()
			}
			if n.target_var_or_type == "" {
				cc := i32(clamp(n.sub_op > 0 ? n.sub_op : 3, 2, 16))
				im.SetNextItemWidth(-1)
				if im.DragInt("Case Count##det_sw_cnt", &cc, 0.25, 2, 16) {
					vs_push_undo()
					old_in, old_out := _vs_snapshot_node_pins(n, context.temp_allocator)
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					n.sub_op = int(clamp(cc, 2, 16))
					engine.vg_configure_switch_node(&_vs.graph, n, "")
					context.allocator = prev_alloc
					_vs_remap_and_prune_wires_after_reconfig(n.uid, old_in, old_out)
					_vs.dirty_unbaked = true
				}
			}

		case .Make_Struct, .Break_Struct:
			cur_st := n.target_var_or_type != "" ? n.target_var_or_type : "<Select Struct>"
			im.SetNextItemWidth(-1)
			if im.BeginCombo("Struct Type##det_st_nm", fmt.ctprintf("%s", cur_st)) {
				for &st in _vs.graph.structs {
					if im.Selectable(fmt.ctprintf("%s", st.name), n.target_var_or_type == st.name) {
						vs_push_undo()
						old_in, old_out := _vs_snapshot_node_pins(n, context.temp_allocator)
						prev_alloc := context.allocator
						context.allocator = runtime.default_allocator()
						engine.vg_sync_struct_node_pins(&_vs.graph, n, st.name)
						context.allocator = prev_alloc
						_vs_remap_and_prune_wires_after_reconfig(n.uid, old_in, old_out)
						_vs.dirty_unbaked = true
					}
				}
				im.EndCombo()
			}

		case .Get_Component:
			im.TextDisabled("Target Component Type:")
			cur_comp := n.target_var_or_type != "" ? n.target_var_or_type : "Light"
			im.SetNextItemWidth(-1)
			if im.BeginCombo("Component##det_gc_comp", fmt.ctprintf("%s", cur_comp)) {
				set_comp := proc(node: ^engine.VG_Node, cname: string) {
					vs_push_undo()
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					if node.target_var_or_type != "" do delete(node.target_var_or_type)
					node.target_var_or_type = strings.clone(cname)
					if node.title != "" do delete(node.title)
					node.title = strings.clone(fmt.tprintf("Get Component: %s", cname))
					if len(node.outputs) > 1 {
						if node.outputs[1].custom_type_name != "" do delete(node.outputs[1].custom_type_name)
						node.outputs[1].custom_type_name = strings.clone(cname)
					}
					context.allocator = prev_alloc
					_prune_oob_wires_for_node(node.uid)
					_vs.dirty_unbaked = true
				}
				if im.Selectable("Transform", cur_comp == "Transform") {
					set_comp(n, "Transform")
				}
				for kn in reflect.enum_field_names(engine.TypeKey) {
					if im.Selectable(fmt.ctprintf("%s##gc_tk_%s", kn, kn), cur_comp == kn) {
						set_comp(n, kn)
					}
				}
				im.EndCombo()
			}

		case .Event_On_Gameplay_Event:
			im.TextDisabled("Gameplay Event Tag Filter (hierarchical prefix, blank = all):")
			if _vs.rename_target_uid != n.uid {
				_vs.rename_target_uid = n.uid
				widgets.buf_set(_vs.action_custom_buf[:], n.action_name)
			}
			im.SetNextItemWidth(-1)
			if im.InputTextWithHint("##det_gev_tag", "e.g. Combat.Damage", cstring(raw_data(_vs.action_custom_buf[:])), len(_vs.action_custom_buf), {.EnterReturnsTrue}) || im.IsItemDeactivatedAfterEdit() {
				tnm := strings.trim_space(widgets.buf_str(_vs.action_custom_buf[:]))
				if tnm != n.action_name {
					vs_push_undo()
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					if n.action_name != "" do delete(n.action_name)
					n.action_name = strings.clone(tnm)
					delete(n.title)
					n.title = strings.clone(tnm != "" ? fmt.tprintf("Event: On Gameplay (%s)", tnm) : "Event: On Gameplay (All)")
					context.allocator = prev_alloc
					_vs.dirty_unbaked = true
				}
			}

		case .Event_Rig_Eval:
			im.TextDisabled("Rig Eval Procedure Registration Name (`@(event = \"rig_eval:...\")`):")
			if _vs.rename_target_uid != n.uid {
				_vs.rename_target_uid = n.uid
				widgets.buf_set(_vs.action_custom_buf[:], n.action_name)
			}
			im.SetNextItemWidth(-1)
			if im.InputTextWithHint("##det_rig_eval_nm", "e.g. Body_Harmonics_Custom", cstring(raw_data(_vs.action_custom_buf[:])), len(_vs.action_custom_buf), {.EnterReturnsTrue}) || im.IsItemDeactivatedAfterEdit() {
				rnm := strings.trim_space(widgets.buf_str(_vs.action_custom_buf[:]))
				if rnm != "" && rnm != n.action_name {
					vs_push_undo()
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					if n.action_name != "" do delete(n.action_name)
					n.action_name = strings.clone(rnm)
					delete(n.title)
					n.title = strings.clone(fmt.tprintf("Event: Rig Eval (%s)", rnm))
					context.allocator = prev_alloc
					_vs.dirty_unbaked = true
				}
			}

		case .Bind_Input_Action, .Unbind_Input_Action:
			im.TextDisabled("Input Manager Action:")
			actions := _merged_input_actions(context.temp_allocator)
			cur_act := n.action_name != "" ? n.action_name : "Jump"
			im.SetNextItemWidth(-1)
			if im.BeginCombo("##det_act_combo", fmt.ctprintf("%s", cur_act)) {
				for act in actions {
					if im.Selectable(fmt.ctprintf("%s", act), n.action_name == act) {
						vs_push_undo()
						prev_alloc := context.allocator
						context.allocator = runtime.default_allocator()
						if n.action_name != "" do delete(n.action_name)
						n.action_name = strings.clone(act)
						delete(n.title)
						n.title = strings.clone(fmt.tprintf("%s Input Action (%s)", n.kind == .Bind_Input_Action ? "Bind" : "Unbind", act))
						context.allocator = prev_alloc
						_vs.dirty_unbaked = true
					}
				}
				im.EndCombo()
			}
			if _vs.rename_target_uid != n.uid {
				_vs.rename_target_uid = n.uid
				widgets.buf_set(_vs.action_custom_buf[:], n.action_name)
			}
			im.SetNextItemWidth(-1)
			if im.InputTextWithHint("##det_act_txt", "Custom action name...", cstring(raw_data(_vs.action_custom_buf[:])), len(_vs.action_custom_buf), {.EnterReturnsTrue}) {
				anm := strings.trim_space(widgets.buf_str(_vs.action_custom_buf[:]))
				if anm != "" && anm != n.action_name {
					vs_push_undo()
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					if n.action_name != "" do delete(n.action_name)
					n.action_name = strings.clone(anm)
					delete(n.title)
					n.title = strings.clone(fmt.tprintf("%s Input Action (%s)", n.kind == .Bind_Input_Action ? "Bind" : "Unbind", anm))
					context.allocator = prev_alloc
					_vs.dirty_unbaked = true
				}
			}

			if n.kind == .Bind_Input_Action {
				edge_lbls := [4]cstring{"Pressed", "Released", "Both (Pressed & Released)", "Held (Every Frame Down)"}
				edge_i := i32(n.trigger_edge)
				im.TextDisabled("Trigger Edge:")
				im.SetNextItemWidth(-1)
				if im.ComboChar("##det_edge", &edge_i, raw_data(edge_lbls[:]), 4) {
					vs_push_undo()
					n.trigger_edge    = hot.Hot_Trigger_Edge(edge_i)
					_vs.dirty_unbaked = true
				}
				im.TextDisabled("Listener Priority (0..63):")
				im.SetNextItemWidth(-1)
				pri_tmp := clamp(n.input_priority, 0, engine.HOT_INPUT_MAX_PRIORITY)
				pri_ch := widgets.drag_int_ue("##det_prio", &pri_tmp, 0.25, true, 0, engine.HOT_INPUT_MAX_PRIORITY)
				widgets.tooltip_delayed("6-bit Priority in 16B Hot_Input_Slot (0 = lowest, 63 = highest).\nRecommended: 1 = Locomotion, 5 = Ability/Channel, 15 = Gameplay UI, 63 = Hard Modal.\nMax 253 discrete u8 actions (+ 254 Move, 255 Look) so every slot fits 4-per-cache-line.", 0.35)
				_record_undo_on_widget_activate()
				if pri_ch {
					n.input_priority  = clamp(pri_tmp, 0, engine.HOT_INPUT_MAX_PRIORITY)
					_vs.dirty_unbaked = true
				}
				con_tmp := n.consume_input
				if im.Checkbox("Consume Input (Exclusive)", &con_tmp) {
					vs_push_undo()
					n.consume_input   = con_tmp
					_vs.dirty_unbaked = true
				}
				widgets.tooltip_delayed("Checked (default): Exclusive — highest active priority owns the action; lower priorities stop.\nUnchecked: Passthrough — fires AND lets lower priorities also receive the event.\nAny shadowed held key automatically receives ONE clean release/cancel signal.", 0.35)
				im.Separator()
				im.TextDisabled("Bound Target Procedure:")
				_draw_target_proc_selector(n)
			}

		case .Bind_Input_Vector, .Unbind_Input_Vector:
			chan_lbls := [2]cstring{"Movement Vector ([2]f32)", "Look / Aim Vector ([2]f32)"}
			chan_i: i32 = n.is_look_vector ? 1 : 0
			im.TextDisabled("Vector Channel:")
			im.SetNextItemWidth(-1)
			if im.ComboChar("##det_vchan", &chan_i, raw_data(chan_lbls[:]), 2) {
				vs_push_undo()
				n.is_look_vector = chan_i == 1
				prev_alloc := context.allocator
				context.allocator = runtime.default_allocator()
				delete(n.title)
				n.title = strings.clone(fmt.tprintf("%s Input Vector (%s)", n.kind == .Bind_Input_Vector ? "Bind" : "Unbind", n.is_look_vector ? "Look" : "Move"))
				context.allocator = prev_alloc
				_vs.dirty_unbaked = true
			}
			if n.kind == .Bind_Input_Vector {
				im.SetNextItemWidth(-1)
				vpri_tmp := clamp(n.input_priority, 0, engine.HOT_INPUT_MAX_PRIORITY)
				vpri_ch := widgets.drag_int_ue("Priority##det_vprio", &vpri_tmp, 0.25, true, 0, engine.HOT_INPUT_MAX_PRIORITY)
				widgets.tooltip_delayed("6-bit Priority (0..63) on dedicated Move (ID 254: WASD + Left Stick) or Look (ID 255: Mouse + Right Stick).", 0.35)
				_record_undo_on_widget_activate()
				if vpri_ch { n.input_priority = clamp(vpri_tmp, 0, engine.HOT_INPUT_MAX_PRIORITY); _vs.dirty_unbaked = true }
				vcon_tmp := n.consume_input
				if im.Checkbox("Consume Vector (Exclusive)", &vcon_tmp) { vs_push_undo(); n.consume_input = vcon_tmp; _vs.dirty_unbaked = true }
				widgets.tooltip_delayed("Exclusive stops lower-priority Move/Look handlers and delivers a clean {0, 0} cancel if stolen mid-hold.", 0.35)
				im.Separator()
				im.TextDisabled("Bound Target Procedure:")
				_draw_target_proc_selector(n)
			}

		case .Bind_Debug_Key, .Unbind_Debug_Key:
			im.TextColored(thm.studio_tokens().scancode_badge_fg, "[DEV] Direct Scancode Binding")
			im.SetNextItemWidth(-1)
			if im.BeginCombo("##det_dbg_key", _debug_key_label(n.debug_key_code)) {
				for preset in _DEBUG_KEY_PRESETS {
					if im.Selectable(preset.label, n.debug_key_code == preset.code) {
						vs_push_undo()
						n.debug_key_code = preset.code
						prev_alloc := context.allocator
						context.allocator = runtime.default_allocator()
						delete(n.title)
						n.title = strings.clone(fmt.tprintf("[DEV] %s Debug Key (%s)", n.kind == .Bind_Debug_Key ? "Bind" : "Unbind", string(preset.label)))
						context.allocator = prev_alloc
						_vs.dirty_unbaked = true
					}
				}
				im.EndCombo()
			}
			if n.kind == .Bind_Debug_Key {
				edge_lbls := [4]cstring{"Pressed", "Released", "Both", "Held"}
				edge_i := i32(n.trigger_edge)
				im.SetNextItemWidth(-1)
				if im.ComboChar("Edge##det_dk_edge", &edge_i, raw_data(edge_lbls[:]), 4) {
					vs_push_undo()
					n.trigger_edge    = hot.Hot_Trigger_Edge(edge_i)
					_vs.dirty_unbaked = true
				}
				im.SetNextItemWidth(-1)
				dkpri_tmp := clamp(n.input_priority, 0, engine.HOT_INPUT_MAX_PRIORITY)
				dkpri_ch := widgets.drag_int_ue("Priority##det_dk_prio", &dkpri_tmp, 0.25, true, 0, engine.HOT_INPUT_MAX_PRIORITY)
				widgets.tooltip_delayed("6-bit Priority (0..63) for dev debug key listener.", 0.35)
				_record_undo_on_widget_activate()
				if dkpri_ch { n.input_priority = clamp(dkpri_tmp, 0, engine.HOT_INPUT_MAX_PRIORITY); _vs.dirty_unbaked = true }
				im.Separator()
				im.TextDisabled("Bound Target Procedure:")
				_draw_target_proc_selector(n)
			}

		case .Delegate_Bind, .Delegate_Unbind, .Delegate_Broadcast:
			im.TextDisabled("Custom Odin Delegate:")
			cur_d := n.delegate_name != "" ? n.delegate_name : "<Select Delegate>"
			im.SetNextItemWidth(-1)
			if im.BeginCombo("##det_del_nm", fmt.ctprintf("%s %s", icons.ICON_MD_DIAMOND, cur_d)) {
				for d in _vs.graph.delegates {
					if im.Selectable(fmt.ctprintf("%s %s", icons.ICON_MD_DIAMOND, d), n.delegate_name == d) {
						vs_push_undo()
						prev_alloc := context.allocator
						context.allocator = runtime.default_allocator()
						if n.delegate_name != "" do delete(n.delegate_name)
						n.delegate_name = strings.clone(d)
						context.allocator = prev_alloc
						_vs.dirty_unbaked = true
					}
				}
				im.EndCombo()
			}
			if n.kind != .Delegate_Broadcast {
				im.Separator()
				im.TextDisabled("Target Procedure:")
				_draw_target_proc_selector(n)
			}

		case .Custom_Proc_Entry:
			if _vs.rename_target_uid != n.uid {
				_vs.rename_target_uid = n.uid
				widgets.buf_set(_vs.rename_buf[:], n.hot_proc_target)
			}
			im.TextDisabled("Event / Procedure Name:")
			ev_ren_w := max(im.GetContentRegionAvail().x - 58.0, 80.0)
			im.SetNextItemWidth(ev_ren_w)
			ev_ren_sub := im.InputText("##det_proc_ren", cstring(raw_data(_vs.rename_buf[:])), len(_vs.rename_buf), {.EnterReturnsTrue})
			ev_ren_blur := im.IsItemDeactivatedAfterEdit()
			im.SameLine(0, 4)
			ev_ren_btn := im.SmallButton("Rename##det_proc_rengo")
			if ev_ren_sub || ev_ren_blur || ev_ren_btn {
				new_p := sanitize_odin_ident(strings.trim_space(widgets.buf_str(_vs.rename_buf[:])), context.temp_allocator)
				old_p := strings.clone(n.hot_proc_target, context.temp_allocator)
				if new_p != "" && new_p != old_p {
					vs_push_undo()
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					renamed := engine.vg_rename_custom_proc(&_vs.graph, n.uid, new_p)
					context.allocator = prev_alloc
					if renamed {
						if _active_subgraph_str() == old_p {
							widgets.buf_set(_vs.active_subgraph[:], new_p)
						}
						widgets.buf_set(_vs.rename_buf[:], new_p)
						_vs.dirty_unbaked = true
						_sync_ide_blueprint_context()
					}
				}
			}

			im.Separator()
			// Count user parameters (`pi >= 2`, skipping split children)
			param_count := 0
			for pi in 2 ..< len(n.outputs) {
				op := n.outputs[pi]
				if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
				param_count += 1
			}
			im.TextColored(p.accent, "Parameters (%d)", i32(param_count))

			if param_count == 0 {
				im.TextDisabled("(No parameters — add one below or on the node)")
			}

			// Editable Blueprint Parameter List (Rename, Change Type, Container, ^Ref, Reorder, Delete)
			param_ord := 0
			for pi := 2; pi < len(n.outputs); pi += 1 {
				op := n.outputs[pi]
				if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
				cur_ord := param_ord
				param_ord += 1

				im.PushIDInt(i32(4100 + pi))
				op_col := _pin_color(op)
				cur_ck := engine.vg_pin_container_kind(op)
				is_ref := op.pass_mode == .By_Reference

				// Row 1: Parameter Name + Reorder Up/Down + Delete
				is_editing_this := (_vs.det_param_edit_uid == n.uid && _vs.det_param_edit_idx == pi)
				row_name_w := max(im.GetContentRegionAvail().x - 68.0, 72.0)
				im.SetNextItemWidth(row_name_w)
				nm_submitted := false
				nm_blurred   := false
				if is_editing_this {
					nm_submitted = im.InputText("##dp_nm", cstring(raw_data(_vs.det_param_name_buf[:])), len(_vs.det_param_name_buf), {.EnterReturnsTrue})
					nm_blurred   = im.IsItemDeactivatedAfterEdit()
				} else {
					tmp_nm_buf: [64]byte
					widgets.buf_set(tmp_nm_buf[:], op.name)
					im.InputText("##dp_nm", cstring(raw_data(tmp_nm_buf[:])), len(tmp_nm_buf))
					if im.IsItemActivated() {
						_vs.det_param_edit_uid = n.uid
						_vs.det_param_edit_idx = pi
						widgets.buf_set(_vs.det_param_name_buf[:], op.name)
					}
				}
				if is_editing_this && (nm_submitted || nm_blurred) {
					want_nm := strings.trim_space(widgets.buf_str(_vs.det_param_name_buf[:]))
					_vs.det_param_edit_idx = -1
					if want_nm != "" && want_nm != op.name {
						vs_push_undo()
						prev_a := context.allocator
						context.allocator = runtime.default_allocator()
						edited := engine.vg_custom_proc_edit_param(&_vs.graph, n.uid, pi, want_nm, op.pin_type, cur_ck, op.custom_type_name, is_ref)
						context.allocator = prev_a
						if edited {
							_vs.dirty_unbaked = true
							_sync_ide_blueprint_context()
							op = n.outputs[pi]
						}
					}
				}

				im.SameLine(0, 2)
				can_up := cur_ord > 0
				if !can_up do im.BeginDisabled()
				if im.SmallButton(fmt.ctprintf("%s##dp_up", icons.ICON_MD_ARROW_DROP_UP)) {
					vs_push_undo()
					prev_a := context.allocator
					context.allocator = runtime.default_allocator()
					moved := engine.vg_custom_proc_move_param(&_vs.graph, n.uid, pi, -1)
					context.allocator = prev_a
					if moved {
						_vs.det_param_edit_idx = -1
						_vs.dirty_unbaked = true
						_sync_ide_blueprint_context()
						im.PopID()
						break
					}
				}
				if !can_up do im.EndDisabled()
				widgets.tooltip("Move parameter up")

				im.SameLine(0, 2)
				can_dn := cur_ord + 1 < param_count
				if !can_dn do im.BeginDisabled()
				if im.SmallButton(fmt.ctprintf("%s##dp_dn", icons.ICON_MD_ARROW_DROP_DOWN)) {
					vs_push_undo()
					prev_a := context.allocator
					context.allocator = runtime.default_allocator()
					moved := engine.vg_custom_proc_move_param(&_vs.graph, n.uid, pi, +1)
					context.allocator = prev_a
					if moved {
						_vs.det_param_edit_idx = -1
						_vs.dirty_unbaked = true
						_sync_ide_blueprint_context()
						im.PopID()
						break
					}
				}
				if !can_dn do im.EndDisabled()
				widgets.tooltip("Move parameter down")

				im.SameLine(0, 2)
				im.PushStyleColorImVec4(.Text, p.status_error)
				if im.SmallButton(fmt.ctprintf("%s##dp_del", icons.ICON_MD_CLOSE)) {
					vs_push_undo()
					prev_a := context.allocator
					context.allocator = runtime.default_allocator()
					if engine.vg_custom_proc_remove_param(&_vs.graph, n.uid, op.name) {
						_vs.det_param_edit_idx = -1
						_vs.dirty_unbaked = true
						_sync_ide_blueprint_context()
					}
					context.allocator = prev_a
					im.PopStyleColor()
					im.PopID()
					break
				}
				im.PopStyleColor()
				widgets.tooltip("Remove parameter")

				// Row 2: Type Picker + Container Picker + `^Ref` Toggle
				r2_avail := max(im.GetContentRegionAvail().x, 120.0)
				ref_btn_w := f32(34.0)
				tp_w := max((r2_avail - ref_btn_w - 8.0) * 0.54, 62.0)
				ck_w := max(r2_avail - ref_btn_w - tp_w - 8.0, 56.0)
				pt_i32 := i32(op.pin_type)
				if _draw_pin_type_combo("##dp_pt", &pt_i32, tp_w) {
					new_pt := hot.Hot_Pin_Type(clamp(pt_i32, 0, i32(len(hot.Hot_Pin_Type) - 1)))
					if new_pt != op.pin_type {
						arr_l := _extract_param_array_len(op)
						new_cust := _default_custom_type_for_param(new_pt, cur_ck, arr_l, op.custom_type_name, context.temp_allocator)
						vs_push_undo()
						prev_a := context.allocator
						context.allocator = runtime.default_allocator()
						if engine.vg_custom_proc_edit_param(&_vs.graph, n.uid, pi, op.name, new_pt, cur_ck, new_cust, is_ref) {
							_vs.dirty_unbaked = true
							_sync_ide_blueprint_context()
							op = n.outputs[pi]
							cur_ck = engine.vg_pin_container_kind(op)
						}
						context.allocator = prev_a
					}
				}
				im.SameLine(0, 4)
				im.SetNextItemWidth(ck_w)
				if im.BeginCombo("##dp_ck", _container_creator_label(cur_ck)) {
					if next_ck, ck_ch := _draw_container_kind_menu_items(cur_ck, op.pin_type); ck_ch {
						arr_l := _extract_param_array_len(op)
						new_cust := _default_custom_type_for_param(op.pin_type, next_ck, arr_l, op.custom_type_name, context.temp_allocator)
						vs_push_undo()
						prev_a := context.allocator
						context.allocator = runtime.default_allocator()
						if engine.vg_custom_proc_edit_param(&_vs.graph, n.uid, pi, op.name, op.pin_type, next_ck, new_cust, is_ref) {
							_vs.dirty_unbaked = true
							_sync_ide_blueprint_context()
							op = n.outputs[pi]
							cur_ck = engine.vg_pin_container_kind(op)
						}
						context.allocator = prev_a
					}
					im.EndCombo()
				}
				im.SameLine(0, 4)
				ref_col := is_ref ? thm.studio_pin_color(.Delegate) : p.text_muted
				im.PushStyleColorImVec4(.Button, is_ref ? thm.with_alpha(ref_col, 0.30) : thm.with_alpha(op_col, 0.12))
				im.PushStyleColorImVec4(.Text, ref_col)
				if im.SmallButton(is_ref ? "^T##dp_ref" : " T##dp_ref") {
					vs_push_undo()
					prev_a := context.allocator
					context.allocator = runtime.default_allocator()
					if engine.vg_custom_proc_edit_param(&_vs.graph, n.uid, pi, op.name, op.pin_type, cur_ck, op.custom_type_name, !is_ref) {
						_vs.dirty_unbaked = true
						_sync_ide_blueprint_context()
						op = n.outputs[pi]
						is_ref = op.pass_mode == .By_Reference
					}
					context.allocator = prev_a
				}
				im.PopStyleColor(2)
				widgets.tooltip(is_ref ? "Pass by Mutable Reference (^T) — click for Value Copy (T)" : "Pass by Value Copy (T) — click for Mutable Reference (^T)")

				// Conditional Row 3: Fixed/Bounded array count, Enum, or Struct selector
				if cur_ck == .Fixed_Array || cur_ck == .Bounded_Array {
					arr_l := _extract_param_array_len(op)
					im.AlignTextToFramePadding()
					im.TextDisabled("Len:")
					im.SameLine(0, 4)
					im.SetNextItemWidth(max(im.GetContentRegionAvail().x, 70.0))
					if im.InputInt("##dp_alen", &arr_l, 1, 4) {
						arr_l = clamp(arr_l, 1, 4096)
						new_cust := _default_custom_type_for_param(op.pin_type, cur_ck, arr_l, op.custom_type_name, context.temp_allocator)
						vs_push_undo()
						prev_a := context.allocator
						context.allocator = runtime.default_allocator()
						if engine.vg_custom_proc_edit_param(&_vs.graph, n.uid, pi, op.name, op.pin_type, cur_ck, new_cust, is_ref) {
							_vs.dirty_unbaked = true
							_sync_ide_blueprint_context()
							op = n.outputs[pi]
						}
						context.allocator = prev_a
					}
				}
				if op.pin_type == .Enum_U8 || op.pin_type == .BitSet_U8 {
					cur_en := _strip_param_array_prefix(op.custom_type_name)
					im.SetNextItemWidth(-1)
					if im.BeginCombo("##dp_enm", cur_en != "" ? fmt.ctprintf("%s", cur_en) : cstring("<Select Enum>")) {
						for ed in _vs.graph.enums {
							if im.Selectable(fmt.ctprintf("%s", ed.name), cur_en == ed.name) {
								arr_l := _extract_param_array_len(op)
								new_cust := _default_custom_type_for_param(op.pin_type, cur_ck, arr_l, ed.name, context.temp_allocator)
								vs_push_undo()
								prev_a := context.allocator
								context.allocator = runtime.default_allocator()
								if engine.vg_custom_proc_edit_param(&_vs.graph, n.uid, pi, op.name, op.pin_type, cur_ck, new_cust, is_ref) {
									_vs.dirty_unbaked = true
									_sync_ide_blueprint_context()
									op = n.outputs[pi]
									cur_en = _strip_param_array_prefix(op.custom_type_name)
								}
								context.allocator = prev_a
							}
						}
						im.EndCombo()
					}
				} else if op.pin_type == .Struct_Val && len(_vs.graph.structs) > 0 {
					cur_st := _strip_param_array_prefix(op.custom_type_name)
					im.SetNextItemWidth(-1)
					if im.BeginCombo("##dp_st", cur_st != "" ? fmt.ctprintf("%s", cur_st) : cstring("<Select Struct>")) {
						for sd in _vs.graph.structs {
							if im.Selectable(fmt.ctprintf("%s", sd.name), cur_st == sd.name) {
								arr_l := _extract_param_array_len(op)
								new_cust := _default_custom_type_for_param(op.pin_type, cur_ck, arr_l, sd.name, context.temp_allocator)
								vs_push_undo()
								prev_a := context.allocator
								context.allocator = runtime.default_allocator()
								if engine.vg_custom_proc_edit_param(&_vs.graph, n.uid, pi, op.name, op.pin_type, cur_ck, new_cust, is_ref) {
									_vs.dirty_unbaked = true
									_sync_ide_blueprint_context()
									op = n.outputs[pi]
									cur_st = _strip_param_array_prefix(op.custom_type_name)
								}
								context.allocator = prev_a
							}
						}
						im.EndCombo()
					}
				}

				im.Spacing()
				im.PopID()
			}

			// Visual + Quick-Syntax `+ Add Parameter` Builder
			im.Separator()
			im.TextDisabled("Add Parameter:")
			if _vs.det_add_param_type <= 0 do _vs.det_add_param_type = i32(hot.Hot_Pin_Type.Float)
			if _vs.det_add_param_arr_len <= 0 do _vs.det_add_param_arr_len = 8
			im.SetNextItemWidth(-1)
			add_sub := im.InputTextWithHint("##det_add_pnm", "param_name or b: f32", cstring(raw_data(_vs.det_add_param_buf[:])), len(_vs.det_add_param_buf), {.EnterReturnsTrue})
			add_r2 := max(im.GetContentRegionAvail().x, 120.0)
			add_tp_w := max(add_r2 * 0.52, 66.0)
			add_ck_w := max(add_r2 - add_tp_w - 4.0, 58.0)
			_draw_pin_type_combo("##det_add_pt", &_vs.det_add_param_type, add_tp_w)
			im.SameLine(0, 4)
			im.SetNextItemWidth(add_ck_w)
			add_pt := hot.Hot_Pin_Type(clamp(_vs.det_add_param_type, 0, i32(len(hot.Hot_Pin_Type) - 1)))
			if im.BeginCombo("##det_add_ck", _container_creator_label(_vs.det_add_param_ck)) {
				if next_ck, ck_ch := _draw_container_kind_menu_items(_vs.det_add_param_ck, add_pt); ck_ch {
					_vs.det_add_param_ck = next_ck
				}
				im.EndCombo()
			}
			if _vs.det_add_param_ck == .Fixed_Array || _vs.det_add_param_ck == .Bounded_Array {
				im.AlignTextToFramePadding()
				im.TextDisabled("Count:")
				im.SameLine(0, 6)
				im.SetNextItemWidth(max(im.GetContentRegionAvail().x, 70.0))
				if im.InputInt("##det_add_alen", &_vs.det_add_param_arr_len, 1, 4) {
					_vs.det_add_param_arr_len = clamp(_vs.det_add_param_arr_len, 1, 4096)
				}
			}
			if (add_pt == .Enum_U8 || add_pt == .BitSet_U8) && len(_vs.graph.enums) > 0 {
				cur_ac := widgets.buf_str(_vs.det_add_param_custom[:])
				if cur_ac == "" do cur_ac = _vs.graph.enums[0].name
				im.SetNextItemWidth(-1)
				if im.BeginCombo("##det_add_enm", fmt.ctprintf("%s", cur_ac)) {
					for ed in _vs.graph.enums {
						if im.Selectable(fmt.ctprintf("%s", ed.name), cur_ac == ed.name) {
							widgets.buf_set(_vs.det_add_param_custom[:], ed.name)
						}
					}
					im.EndCombo()
				}
			} else if add_pt == .Struct_Val {
				if len(_vs.graph.structs) > 0 {
					cur_as := widgets.buf_str(_vs.det_add_param_custom[:])
					if cur_as == "" do cur_as = _vs.graph.structs[0].name
					im.SetNextItemWidth(-1)
					if im.BeginCombo("##det_add_st", fmt.ctprintf("%s", cur_as)) {
						for sd in _vs.graph.structs {
							if im.Selectable(fmt.ctprintf("%s", sd.name), cur_as == sd.name) {
								widgets.buf_set(_vs.det_add_param_custom[:], sd.name)
							}
						}
						im.EndCombo()
					}
				} else {
					im.SetNextItemWidth(-1)
					im.InputTextWithHint("##det_add_ct", "Custom struct type...", cstring(raw_data(_vs.det_add_param_custom[:])), len(_vs.det_add_param_custom))
				}
			}
			im.Checkbox("Pass by Reference (^T)##det_add_ref", &_vs.det_add_param_is_ref)
			if im.Button("+ Add Parameter##det_add_pgo", {-1, 0}) || add_sub {
				if _try_add_custom_event_param_with_fallback(
					n.uid,
					widgets.buf_str(_vs.det_add_param_buf[:]),
					add_pt,
					_vs.det_add_param_ck,
					_vs.det_add_param_arr_len,
					_vs.det_add_param_is_ref,
					widgets.buf_str(_vs.det_add_param_custom[:]),
				) {
					_vs.det_add_param_buf[0] = 0
				}
			}

		case .Call_Blueprint_Proc:
			im.TextDisabled("Target Blueprint Procedure:")
			_draw_target_proc_selector(n)

		case .EQS_Run_Query:
			gen, mode, dbg, los_flt, los_inv := engine.vg_eqs_unpack_sub_op(n.sub_op)
			gen_lbls := [5]cstring{"Nav2D Grid", "Nav2D Donut", "Air3D Grid (Flying / Probes)", "Air3D Donut", "Custom Generator"}
			gen_i := i32(gen)
			im.TextDisabled("Generator Space:")
			im.SetNextItemWidth(-1)
			if im.ComboChar("##det_eqs_gen", &gen_i, raw_data(gen_lbls[:]), len(gen_lbls)) {
				vs_push_undo()
				n.sub_op = engine.vg_eqs_pack_sub_op(hot.Hot_EQS_Generator_Kind(gen_i), mode, dbg, los_flt, los_inv)
				_vs.dirty_unbaked = true
			}

			mode_lbls := [4]cstring{"Single Best", "Random Best 5%", "Random Best 25%", "All Sorted (Multi-Point)"}
			mode_i := i32(mode)
			im.TextDisabled("Run Mode:")
			im.SetNextItemWidth(-1)
			if im.ComboChar("##det_eqs_mode", &mode_i, raw_data(mode_lbls[:]), len(mode_lbls)) {
				vs_push_undo()
				n.sub_op = engine.vg_eqs_pack_sub_op(gen, hot.Hot_EQS_Run_Mode(mode_i), dbg, los_flt, los_inv)
				_vs.dirty_unbaked = true
			}

			if im.Checkbox("Debug Draw 3D Scores##det_eqs_dbg", &dbg) {
				vs_push_undo()
				n.sub_op = engine.vg_eqs_pack_sub_op(gen, mode, dbg, los_flt, los_inv)
				_vs.dirty_unbaked = true
			}
			if im.Checkbox("Physics LoS Filter##det_eqs_los", &los_flt) {
				vs_push_undo()
				n.sub_op = engine.vg_eqs_pack_sub_op(gen, mode, dbg, los_flt, los_inv)
				_vs.dirty_unbaked = true
			}
			if los_flt {
				if im.Checkbox("Invert LoS (Prefer Hidden Cover)##det_eqs_linv", &los_inv) {
					vs_push_undo()
					n.sub_op = engine.vg_eqs_pack_sub_op(gen, mode, dbg, los_flt, los_inv)
					_vs.dirty_unbaked = true
				}
			}
			im.Separator()
			im.TextDisabled("On Complete Procedure:")
			_draw_target_proc_selector(n)

		case .Make_Literal:
			im.TextDisabled("Literal Value Type:")
			lit_kinds := [5]struct {
				tag:   string,
				label: cstring,
				title: string,
				pt:    hot.Hot_Pin_Type,
			}{
				{"f32",    "Float (f32)",   "Literal Float (f32)", .Float},
				{"i32",    "Int (i32)",     "Literal Int (i32)",   .Int},
				{"bool",   "Bool",          "Literal Bool",        .Bool},
				{"string", "String / Text", "Literal String",      .String},
				{"u8",     "Byte (u8)",     "Literal Byte (u8)",   .U8},
			}
			cur_pt := len(n.outputs) > 0 ? n.outputs[0].pin_type : hot.Hot_Pin_Type.Float
			cur_lbl: cstring = "Float (f32)"
			for lk in lit_kinds {
				if lk.pt == cur_pt {
					cur_lbl = lk.label
					break
				}
			}
			im.SetNextItemWidth(-1)
			if im.BeginCombo("Type##det_lit_type", cur_lbl) {
				for lk in lit_kinds {
					if im.Selectable(lk.label, lk.pt == cur_pt) && lk.pt != cur_pt {
						vs_push_undo()
						prev_alloc := context.allocator
						context.allocator = runtime.default_allocator()
						if n.target_var_or_type != "" do delete(n.target_var_or_type)
						n.target_var_or_type = strings.clone(lk.tag)
						if n.title != "" do delete(n.title)
						n.title = strings.clone(lk.title)
						if len(n.inputs) > 0 do n.inputs[0].pin_type = lk.pt
						if len(n.outputs) > 0 do n.outputs[0].pin_type = lk.pt
						context.allocator = prev_alloc
						_prune_oob_wires_for_node(n.uid)
						_vs.dirty_unbaked = true
					}
				}
				im.EndCombo()
			}

		case .Odin_Function_Node:
			if im.Button(fmt.ctprintf("%s Open Scoped Popup IDE", icons.ICON_MD_CODE), {-1, 0}) {
				_open_odin_node_in_popup_ide(n)
			}
			im.Separator()
			im.TextDisabled("Add Input Pin:")
			im.SetNextItemWidth(134)
			im.InputTextWithHint("##det_pnm", "pin_name", cstring(raw_data(_vs.new_pin_buf[:])), len(_vs.new_pin_buf))
			im.SameLine()
			_draw_pin_type_combo("##det_pt", &_vs.new_pin_type, 74.0)
			if im.Checkbox(fmt.ctprintf("Pass By Reference (%s ^T)##det_pref", icons.ICON_MD_DIAMOND), &_vs.new_pin_is_ref) && _vs.new_pin_is_ref {
				_vs.new_pin_is_slice = false
			}
			widgets.tooltip_unsafe("Pass mutable ^T address directly into node.", bp_unsafe_tooltip_warning(.Float, .Single, true))
			if im.Checkbox("Pass As Slice ([]T)##det_pslice", &_vs.new_pin_is_slice) && _vs.new_pin_is_slice {
				_vs.new_pin_is_ref = false
			}
			widgets.tooltip_unsafe("Pass a zero-copy []T slice into node.", bp_unsafe_tooltip_warning(.Float, .Slice, false))
			if im.Button("+ Add Pin to Node", {-1, 0}) {
				pnm := sanitize_odin_ident(strings.trim_space(widgets.buf_str(_vs.new_pin_buf[:])), context.temp_allocator)
				if pnm != "" {
					vs_push_undo()
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					append(&n.inputs, engine.VG_Pin_Def{
						name           = strings.clone(pnm),
						pin_type       = hot.Hot_Pin_Type(_vs.new_pin_type),
						pass_mode      = _vs.new_pin_is_ref ? .By_Reference : .Copy_Value,
						is_array       = _vs.new_pin_is_slice,
						container_kind = _vs.new_pin_is_slice ? .Slice : .Single,
					})
					context.allocator = prev_alloc
					_vs.new_pin_buf[0] = 0
					_vs.dirty_unbaked  = true
				}
			}
		case .Call_Proc:
			im.TextDisabled("Universal Catalog Procedure:")
			qual_disp := n.call_import_alias != "" ? fmt.tprintf("%s.%s()", n.call_import_alias, n.hot_proc_target) : fmt.tprintf("%s()", n.hot_proc_target)
			im.TextColored(thm.palette().accent, "%s", fmt.ctprintf("%s", qual_disp))
			if n.call_import_path != "" {
				im.TextDisabled("Import: %s", fmt.ctprintf("%s", n.call_import_path))
			}
			if ce, has_ce := engine.proc_catalog_find_entry(n.call_import_path, n.hot_proc_target, context.temp_allocator); has_ce {
				im.TextWrapped("%s", fmt.ctprintf("%s", ce.sig))
				if ce.doc != "" {
					im.TextDisabled("%s", fmt.ctprintf("%s", ce.doc))
				}
			}
			has_ret := false
			for op in n.outputs {
				if op.pin_type != .Exec { has_ret = true; break }
			}
			if has_ret {
				pure_tmp := n.is_pure
				if im.Checkbox("Pure (No Exec Pins)##det_cp_pure", &pure_tmp) {
					vs_push_undo()
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					n.is_pure = pure_tmp
					has_in_ex := len(n.inputs) > 0 && n.inputs[0].pin_type == .Exec
					if pure_tmp && has_in_ex {
						_vs_destroy_pin_strings(&n.inputs[0])
						ordered_remove(&n.inputs, 0)
						for wi := len(_vs.graph.wires) - 1; wi >= 0; wi -= 1 {
							w := &_vs.graph.wires[wi]
							if w.to_uid == n.uid {
								if w.to_pin == 0 {
									ordered_remove(&_vs.graph.wires, wi)
								} else if w.to_pin > 0 {
									w.to_pin -= 1
								}
							}
						}
					} else if !pure_tmp && !has_in_ex {
						inject_at(&n.inputs, 0, engine.VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
						for &w in _vs.graph.wires do if w.to_uid == n.uid do w.to_pin += 1
					}
					has_out_ex := len(n.outputs) > 0 && n.outputs[0].pin_type == .Exec
					if pure_tmp && has_out_ex {
						_vs_destroy_pin_strings(&n.outputs[0])
						ordered_remove(&n.outputs, 0)
						for wi := len(_vs.graph.wires) - 1; wi >= 0; wi -= 1 {
							w := &_vs.graph.wires[wi]
							if w.from_uid == n.uid {
								if w.from_pin == 0 {
									ordered_remove(&_vs.graph.wires, wi)
								} else if w.from_pin > 0 {
									w.from_pin -= 1
								}
							}
						}
					} else if !pure_tmp && !has_out_ex {
						inject_at(&n.outputs, 0, engine.VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
						for &w in _vs.graph.wires do if w.from_uid == n.uid do w.from_pin += 1
					}
					context.allocator = prev_alloc
					_prune_oob_wires_for_node(n.uid)
					_vs.dirty_unbaked = true
				}
			}
		}

		// _draw_target_proc_selector above can append to _vs.graph.nodes and invalidate `n`.
		n = engine.vg_find_node(&_vs.graph, sel_uid)
		if n == nil do return

		// Unwired Input Pin Defaults
		has_unwired := false
		create_ev_pin_idx := -1
		node_pos_snap := n.pos
		for &ip, ipi in n.inputs {
			if ip.pin_type == .Exec || ip.pin_type == .Delegate || ip.pass_mode == .By_Reference do continue
			wired := false
			for w in _vs.graph.wires do if w.to_uid == n.uid && w.to_pin == ipi { wired = true; break }
			if !wired {
				if !has_unwired {
					im.Separator()
					im.TextDisabled("Unwired Input Defaults:")
					has_unwired = true
				}
				ce_clicked := false
				sib_comp := ""
				if ip.name == "field_name" {
					for sp in n.inputs {
						if sp.name == "comp_name" {
							sib_comp = sp.default_str
							break
						}
					}
				}
				if _draw_default_value_widgets(
					&_vs.graph, fmt.tprintf("uwd_%d", ipi), ip.pin_type, ip.custom_type_name,
					&ip.default_bool, &ip.default_int, &ip.default_i64, &ip.default_u64,
					&ip.default_f32, &ip.default_f64, &ip.default_vec2, &ip.default_vec3, &ip.default_vec4,
					&ip.default_str, ip.name,
					pin_name = ip.name, enum_variants = ip.enum_variants, create_event_clicked = &ce_clicked,
					sibling_comp_name = sib_comp,
				) {
					_vs.dirty_unbaked = true
				}
				if ce_clicked do create_ev_pin_idx = ipi
			}
		}
		if create_ev_pin_idx >= 0 {
			ev_nm := _next_unique_custom_event_name("On_Custom_Event", context.temp_allocator)
			_ = _spawn_graph_node(.Custom_Proc_Entry, {max(node_pos_snap.x - 320.0, 20.0), node_pos_snap.y + 180.0}, ev_nm)
			if rn := engine.vg_find_node(&_vs.graph, sel_uid); rn != nil && create_ev_pin_idx < len(rn.inputs) {
				prev_alloc := context.allocator
				context.allocator = runtime.default_allocator()
				if rn.inputs[create_ev_pin_idx].default_str != "" do delete(rn.inputs[create_ev_pin_idx].default_str)
				rn.inputs[create_ev_pin_idx].default_str = strings.clone(ev_nm)
				context.allocator = prev_alloc
				_vs.dirty_unbaked = true
			}
		}

		im.Separator()
		if im.Button(fmt.ctprintf("%s Delete Selected BP_Node (Del)", icons.ICON_MD_DELETE), {-1, 0}) {
			_delete_node_by_uid(n.uid)
		}
		return
	}

	// --- Mode C: Graph Overview ---
	im.TextDisabled("Active Graph Asset:")
	im.TextWrapped("%s", fmt.ctprintf("%s", _vs.graph_rel_path))
	im.Separator()
	im.TextDisabled("Active Using Spaces:")
	for sp in _vs.graph.using_spaces {
		im.BulletText("%s", fmt.ctprintf("using %s", sp))
	}
	im.Separator()
	im.TextDisabled("Shortcuts:\n  - Del / Backspace: Delete selected BP_Node(s)\n  - F7: Bake .odin & Hot-Swap\n  - Right/Left-Drag Pin: Context-Sensitive BP_Node Spawner\n  - Right-Click Canvas: Domain-Filtered BP_Node Palette\n  - Hover BP_Node (Idle): View Function Doc-Comment")
}

// =============================================================================
// Main Entry: Unified Graph Studio Window (`haati_visual_script`)
// =============================================================================

