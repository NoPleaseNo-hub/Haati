package visual_script

// Visual Script Studio: subgraph tab bar, dock layout, embedded Odin panel & main graph canvas window.

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import cs "haati:editor/code_studio"
import "haati:editor/icons"
import nc "haati:editor/node_canvas"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import wnd "haati:editor/window"
import "haati:engine"
import gfx "haati:engine/gfx"
import hot "haati:engine/hot_api"
import im "haati:external/odin-imgui"

@(private = "package")
_vs_pin_set_bound_expr :: proc(pin: ^engine.VG_Pin_Def, expr: string) {
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	engine.vg_pin_set_bound_expr(pin, expr)
}

@(private)
_draw_subgraph_tab_bar_and_header :: proc() -> ^engine.VG_Node {
	p   := thm.palette()
	st  := thm.studio_tokens()
	io  := im.GetIO()
	sub := _active_subgraph_str()

	// Back / Forward History Buttons + Alt+Left / Alt+Right
	if _vs.window_focused && !io.WantTextInput && !im.IsAnyItemActive() && io.KeyAlt {
		if im.IsKeyPressed(.LeftArrow, false)  do _nav_go_back()
		if im.IsKeyPressed(.RightArrow, false) do _nav_go_forward()
	}

	im.BeginDisabled(_vs.nav_hist_cursor <= 0)
	if im.SmallButton(icons.ICON_MD_ARROW_LEFT) do _nav_go_back()
	im.EndDisabled()
	widgets.tooltip("Back in graph navigation history (Alt+Left)")

	im.SameLine(0, 3)
	im.BeginDisabled(_vs.nav_hist_cursor + 1 >= _vs.nav_hist_len)
	if im.SmallButton(icons.ICON_MD_ARROW_RIGHT) do _nav_go_forward()
	im.EndDisabled()
	widgets.tooltip("Forward in graph navigation history (Alt+Right)")

	im.SameLine(0, 8)
	// EventGraph Root Tab
	ev_act := sub == "" && !_vs.show_all_subgraph_nodes
	im.PushStyleColorImVec4(.Button, ev_act ? thm.with_alpha(p.accent, 0.38) : thm.with_alpha(p.text_muted, 0.14))
	if im.SmallButton("EventGraph") {
		_vs.show_all_subgraph_nodes = false
		_navigate_to_subgraph("")
	}
	im.PopStyleColor()

	// Procedure Sub-Graph Tabs
	for &cn in _vs.graph.nodes {
		if cn.kind != .Custom_Proc_Entry || cn.inline_parent_uid != 0 || cn.hot_proc_target == "" do continue
		im.SameLine(0, 4)
		p_act := sub == cn.hot_proc_target && !_vs.show_all_subgraph_nodes
		col := cn.proc_use_odin_body ? thm.with_alpha(st.subgraph_odin_tint, 0.42) : thm.with_alpha(st.subgraph_bp_tint, 0.40)
		im.PushStyleColorImVec4(.Button, p_act ? col : thm.with_alpha(p.text_muted, 0.14))
		if im.SmallButton(fmt.ctprintf("%s %s##sgt_%d", icons.ICON_MD_DIAMOND, cn.hot_proc_target, cn.uid)) {
			_vs.show_all_subgraph_nodes = false
			_navigate_to_subgraph(cn.hot_proc_target)
		}
		im.PopStyleColor()
	}

	im.SameLine(0, 6)
	all_col := _vs.show_all_subgraph_nodes ? thm.with_alpha(p.accent, 0.36) : thm.with_alpha(p.text_muted, 0.12)
	im.PushStyleColorImVec4(.Button, all_col)
	if im.SmallButton("All Nodes") {
		_vs.show_all_subgraph_nodes = !_vs.show_all_subgraph_nodes
	}
	im.PopStyleColor()
	widgets.tooltip("Toggle showing EventGraph + all Custom Procedure sub-graphs on one canvas")

	im.SameLine(0, 6)
	if im.SmallButton("+ Custom Event") {
		cand := _next_unique_custom_event_name("On_Action_1", context.temp_allocator)
		_spawn_graph_node(.Custom_Proc_Entry, _canvas_view_spawn_pos(0.25), cand)
	}

	// Streamlined 1-Row Procedure Breadcrumb Bar when viewing a Custom Procedure / Tunnel Sub-Graph
	if sub != "" && !_vs.show_all_subgraph_nodes {
		if entry := engine.vg_find_custom_proc_node(&_vs.graph, sub); entry != nil {
			entry_uid := entry.uid
			im.Separator()
			im.PushStyleVar(.FrameBorderSize, 0.0)
			if im.SmallButton("EventGraph##sg_bc_root") {
				im.PopStyleVar()
				_navigate_to_subgraph("")
				return nil
			}
			im.SameLine(0, 4)
			im.TextDisabled("›")
			im.SameLine(0, 4)

			sig_sb := strings.builder_make(0, 96, context.temp_allocator)
			fmt.sbprintf(&sig_sb, "%s(", entry.hot_proc_target)
			p_written := 0
			for pi in 2 ..< len(entry.outputs) {
				op := entry.outputs[pi]
				if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
				if p_written > 0 do strings.write_string(&sig_sb, ", ")
				fmt.sbprintf(&sig_sb, "%s: %s", op.name, engine.vg_format_param_type(op, &_vs.graph, context.temp_allocator))
				p_written += 1
			}
			strings.write_byte(&sig_sb, ')')
			if rn := engine.vg_find_proc_return_node(&_vs.graph, entry.hot_proc_target); rn != nil {
				rstart := (len(rn.inputs) > 0 && rn.inputs[0].pin_type == .Exec) ? 1 : 0
				if len(rn.inputs) > rstart {
					strings.write_string(&sig_sb, " -> (")
					r_written := 0
					for ri in rstart ..< len(rn.inputs) {
						rp := rn.inputs[ri]
						if rp.pin_type == .Exec || rp.pin_type == .Delegate || rp.split_parent_name != "" do continue
						if r_written > 0 do strings.write_string(&sig_sb, ", ")
						fmt.sbprintf(&sig_sb, "%s: %s", rp.name, engine.vg_format_param_type(rp, &_vs.graph, context.temp_allocator))
						r_written += 1
					}
					strings.write_byte(&sig_sb, ')')
				}
			}
			widgets.text_coloredf(thm.studio_pin_color(.Delegate), "%s %s", icons.ICON_MD_DIAMOND, strings.to_string(sig_sb))

			is_ro_sg := _vs.graph_rel_path != "" && cs.is_protected_readonly_script_path(_vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator))
			if is_ro_sg do im.BeginDisabled()

			im.SameLine(0, 10)
			pure_col := entry.is_pure ? thm.with_alpha(p.status_success, 0.32) : thm.with_alpha(p.text_muted, 0.14)
			im.PushStyleColorImVec4(.Button, pure_col)
			if im.SmallButton(entry.is_pure ? fmt.ctprintf("%s Pure", icons.ICON_MD_FUNCTIONS) : fmt.ctprintf("%s Exec", icons.ICON_MD_PLAY_ARROW)) {
				vs_push_undo()
				prev_alloc := context.allocator
				context.allocator = runtime.default_allocator()
				_ = engine.vg_proc_set_pure(&_vs.graph, entry_uid, !entry.is_pure)
				context.allocator = prev_alloc
				_vs.dirty_unbaked    = true
				_vs.last_edit_origin = .Visual_Graph
				_sync_ide_blueprint_context()
				entry = engine.vg_find_node(&_vs.graph, entry_uid)
				if entry == nil {
					im.PopStyleColor()
					if is_ro_sg do im.EndDisabled()
					im.PopStyleVar()
					return nil
				}
			}
			im.PopStyleColor()
			widgets.tooltip(entry.is_pure ? "Pure Function Tunnel (no Exec pins; evaluated on-demand). Click for Exec-flow mode." : "Exec-Flow Procedure Tunnel. Click to switch to Pure Function mode.")

			// Segmented Visual | Odin Body toggle
			has_body_card := false
			for &bn in _vs.graph.nodes {
				if bn.kind == .Odin_Function_Node && bn.owner_proc == entry.hot_proc_target {
					has_body_card = true
					break
				}
			}
			im.SameLine(0, 6)
			bp_col   := !entry.proc_use_odin_body ? thm.with_alpha(st.subgraph_bp_tint, 0.42) : thm.with_alpha(p.text_muted, 0.14)
			odin_col := entry.proc_use_odin_body  ? thm.with_alpha(st.subgraph_odin_tint, 0.42) : thm.with_alpha(p.text_muted, 0.14)
			im.PushStyleColorImVec4(.Button, bp_col)
			if im.SmallButton("Visual") {
				if entry.proc_use_odin_body do vs_push_undo()
				entry.proc_use_odin_body = false
				_vs.dirty_unbaked = true
			}
			im.PopStyleColor()
			im.SameLine(0, 2)
			im.PushStyleColorImVec4(.Button, odin_col)
			if im.SmallButton("Odin") {
				if !entry.proc_use_odin_body do vs_push_undo()
				entry.proc_use_odin_body = true
				_vs.dirty_unbaked = true
			}
			im.PopStyleColor()
			widgets.tooltip("Toggle whether this tunnel compiles its visual node chain OR preserves its handwritten Odin body verbatim!")

			// Consolidated `+ Pin ▾` popover (replaces noisy 2nd toolbar row, reclaiming ~36px of canvas space!)
			im.SameLine(0, 8)
			im.PushStyleColorImVec4(.Button, thm.with_alpha(p.accent, 0.22))
			if im.SmallButton(fmt.ctprintf("%s + Pin ▾##sg_add_pin_btn", icons.ICON_MD_ADD)) {
				im.OpenPopup("##sg_add_pin_pop")
			}
			im.PopStyleColor()
			widgets.tooltip("Add typed Input Parameter or Return Output pin to this Procedure Tunnel")
			if im.BeginPopup("##sg_add_pin_pop") {
				im.TextColored(p.accent, "Add Input Parameter")
				if _vs.new_proc_param_type <= 0 do _vs.new_proc_param_type = i32(hot.Hot_Pin_Type.Float)
				im.SetNextItemWidth(130)
				sg_p_sub := im.InputTextWithHint("##sg_new_pnm", "param or b: f32", cstring(raw_data(_vs.new_proc_param_buf[:])), len(_vs.new_proc_param_buf), {.EnterReturnsTrue})
				im.SameLine(0, 4)
				_draw_pin_type_combo("##sg_new_pt", &_vs.new_proc_param_type, 82.0)
				im.SameLine(0, 4)
				if im.Button("+ Param##sg_p_go") || sg_p_sub {
					if _try_add_custom_event_param_with_fallback(entry_uid, widgets.buf_str(_vs.new_proc_param_buf[:]), hot.Hot_Pin_Type(_vs.new_proc_param_type)) {
						_vs.new_proc_param_buf[0] = 0
					}
					entry = engine.vg_find_node(&_vs.graph, entry_uid)
				}
				im.Separator()
				im.TextColored(p.status_success, "Add Return Output")
				if _vs.new_proc_ret_type <= 0 do _vs.new_proc_ret_type = i32(hot.Hot_Pin_Type.Float)
				im.SetNextItemWidth(130)
				sg_r_sub := im.InputTextWithHint("##sg_new_rnm", "result", cstring(raw_data(_vs.new_proc_ret_buf[:])), len(_vs.new_proc_ret_buf), {.EnterReturnsTrue})
				im.SameLine(0, 4)
				_draw_pin_type_combo("##sg_new_rt", &_vs.new_proc_ret_type, 82.0)
				im.SameLine(0, 4)
				if im.Button("+ Return##sg_r_go") || sg_r_sub {
					rnm := sanitize_odin_ident(strings.trim_space(widgets.buf_str(_vs.new_proc_ret_buf[:])), context.temp_allocator)
					if rnm == "" do rnm = "result"
					vs_push_undo()
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					ok_ret := engine.vg_proc_add_return_pin(&_vs.graph, entry_uid, rnm, hot.Hot_Pin_Type(_vs.new_proc_ret_type))
					context.allocator = prev_alloc
					if ok_ret {
						_vs.new_proc_ret_buf[0] = 0
						_vs.dirty_unbaked       = true
						_vs.last_edit_origin    = .Visual_Graph
						_sync_ide_blueprint_context()
					}
					entry = engine.vg_find_node(&_vs.graph, entry_uid)
				}
				im.EndPopup()
			}
			if entry == nil {
				if is_ro_sg do im.EndDisabled()
				im.PopStyleVar()
				return nil
			}

			// Inline Rename / Delete
			im.SameLine(0, 6)
			if _vs.proc_rename_uid == entry.uid {
				im.SetNextItemWidth(120)
				entered := im.InputText("##sg_proc_ren", cstring(raw_data(_vs.proc_rename_buf[:])), len(_vs.proc_rename_buf), {.EnterReturnsTrue})
				im.SameLine(0, 2)
				if im.SmallButton("Apply") || entered {
					new_p := sanitize_odin_ident(strings.trim_space(widgets.buf_str(_vs.proc_rename_buf[:])), context.temp_allocator)
					if new_p != "" && new_p != entry.hot_proc_target {
						vs_push_undo()
						prev_a := context.allocator
						context.allocator = _vs_alloc()
						renamed_sg := engine.vg_rename_custom_proc(&_vs.graph, entry.uid, new_p)
						context.allocator = prev_a
						if renamed_sg {
							widgets.buf_set(_vs.active_subgraph[:], new_p)
							_vs.dirty_unbaked = true
							_sync_ide_blueprint_context()
						}
					}
					_vs.proc_rename_uid = 0
				}
			} else {
				if im.SmallButton("Rename") {
					_vs.proc_rename_uid = entry.uid
					widgets.buf_set(_vs.proc_rename_buf[:], entry.hot_proc_target)
				}
			}
			im.SameLine(0, 4)
			if im.SmallButton("Delete") {
				vs_push_undo()
				prev_a := context.allocator
				context.allocator = _vs_alloc()
				deleted_sg := engine.vg_delete_custom_proc(&_vs.graph, entry.uid)
				context.allocator = prev_a
				if deleted_sg {
					if is_ro_sg do im.EndDisabled()
					im.PopStyleVar()
					_navigate_to_subgraph("")
					_vs.dirty_unbaked = true
					_sync_ide_blueprint_context()
					return nil
				}
			}
			if is_ro_sg do im.EndDisabled()
			im.PopStyleVar()

			// Only replace the Framed Tunnel Bubble canvas with a full embedded editor when
			// `proc_use_odin_body` is true AND there is no interior Scoped Odin Body Card on canvas!
			if entry.proc_use_odin_body && !has_body_card {
				return entry
			}
		} else if loc := engine.vg_find_local_proc_node(&_vs.graph, sub); loc != nil && loc.kind == .Odin_Function_Node {
			im.Separator()
			im.PushStyleVar(.FrameBorderSize, 0.0)
			if im.SmallButton("EventGraph##sg_bc_root_od") {
				im.PopStyleVar()
				_navigate_to_subgraph("")
				return nil
			}
			im.SameLine(0, 4)
			im.TextDisabled("›")
			im.SameLine(0, 4)
			im.TextColored(p.status_info, "%s", fmt.ctprintf("%s (Popped-Out Odin Proc)", loc.title))
			im.SameLine(0, 10)
			if im.SmallButton(fmt.ctprintf("%s Edit Code##sg_pop_code", icons.ICON_MD_CODE)) {
				_open_odin_node_in_popup_ide(loc)
			}
			im.SameLine(0, 6)
			if im.SmallButton(fmt.ctprintf("%s Back to Canvas##sg_pop_back", icons.ICON_MD_CLOSE_FULLSCREEN)) {
				im.PopStyleVar()
				_navigate_to_subgraph("")
				return nil
			}
			im.PopStyleVar()
		}
	}
	return nil
}

@(private = "file")
_build_bp_studio_default_dock_layout :: proc(dockspace_id: im.ID, size: im.Vec2, code_preset: int = 0) {
	im.DockBuilderRemoveNode(dockspace_id)
	im.DockBuilderAddNode(dockspace_id, transmute(im.DockNodeFlags)i32(wnd.DOCK_NODE_FLAG_DOCKSPACE))
	im.DockBuilderSetNodeSize(dockspace_id, size)

	center := dockspace_id
	switch code_preset {
	case 1:
		// Side-by-Side Coding: Full-height Odin Code on Right, My Blueprint + Details stacked Left, Graph Canvas Center
		left, left_bot, right: im.ID
		im.DockBuilderSplitNode(center, .Left,  0.19, &left,  &center)
		im.DockBuilderSplitNode(center, .Right, 0.38, &right, &center)
		im.DockBuilderSplitNode(left,   .Down,  0.46, &left_bot, &left)
		im.DockBuilderDockWindow("My Blueprint###bp_inner_my_graph", left)
		im.DockBuilderDockWindow("Details###bp_inner_details", left_bot)
		im.DockBuilderDockWindow("Odin Code###bp_inner_code", right)
		im.DockBuilderDockWindow("Graph Canvas###bp_inner_graph", center)
	case 2:
		// Side-by-Side Coding (Left): Full-height Odin Code on Left, My Blueprint + Details stacked Right, Graph Canvas Center
		left, right, right_bot: im.ID
		im.DockBuilderSplitNode(center, .Left,  0.38, &left,  &center)
		im.DockBuilderSplitNode(center, .Right, 0.22, &right, &center)
		im.DockBuilderSplitNode(right,  .Down,  0.46, &right_bot, &right)
		im.DockBuilderDockWindow("Odin Code###bp_inner_code", left)
		im.DockBuilderDockWindow("My Blueprint###bp_inner_my_graph", right)
		im.DockBuilderDockWindow("Details###bp_inner_details", right_bot)
		im.DockBuilderDockWindow("Graph Canvas###bp_inner_graph", center)
	case:
		// Classic Layout: My Blueprint Left, Details Right, Odin Code Bottom, Graph Canvas Center
		left, right, bottom: im.ID
		im.DockBuilderSplitNode(center, .Left,  0.19, &left,   &center)
		im.DockBuilderSplitNode(center, .Right, 0.22, &right,  &center)
		im.DockBuilderSplitNode(center, .Down,  0.30, &bottom, &center)
		im.DockBuilderDockWindow("My Blueprint###bp_inner_my_graph", left)
		im.DockBuilderDockWindow("Details###bp_inner_details", right)
		im.DockBuilderDockWindow("Odin Code###bp_inner_code", bottom)
		im.DockBuilderDockWindow("Graph Canvas###bp_inner_graph", center)
	}
	im.DockBuilderFinish(dockspace_id)
}

@(private = "file")
_draw_bp_odin_code_panel :: proc() {
	p := thm.palette()
	tab_specs := [2]cstring{"Clean .odin", "Scoped Node"}
	_vs.code_drawer_tab = clamp(_vs.code_drawer_tab, 0, 1)
	for lbl, ti in tab_specs {
		if ti > 0 do im.SameLine(0, 2)
		act := _vs.code_drawer_tab == ti
		im.PushStyleColorImVec4(.Button, act ? thm.with_alpha(p.accent, 0.38) : thm.with_alpha(p.text_muted, 0.14))
		if im.SmallButton(fmt.ctprintf("%s##bp_code_tab_%d", lbl, ti)) {
			_vs.code_drawer_tab = ti
		}
		im.PopStyleColor()
	}
	if _vs.code_drawer_tab == 0 && _vs.graph_rel_path != "" {
		im.SameLine(0, 10)
		im.PushStyleColorImVec4(.Button, thm.with_alpha(p.accent, 0.22))
		if im.SmallButton(fmt.ctprintf("%s Sync Graph -> Code##bp_sync_g2c", icons.ICON_MD_SYNC)) {
			_, _ = sync_graph_to_open_clean_odin_tab(&_vs.graph, _vs.graph_rel_path, force_replace = true)
			_vs.last_synced_graph_hash = _compute_visual_graph_code_hash(&_vs.graph)
		}
		im.PopStyleColor()
		widgets.tooltip("Regenerate Clean .odin in RAM from the current Blueprint Graph above (without saving to disk)")
	}
	im.Separator()

	rem := im.GetContentRegionAvail()
	if rem.y < 32.0 do rem.y = 32.0

	switch _vs.code_drawer_tab {
	case 0:
		// Show the clean `.odin` V2 sibling file directly when it exists; otherwise preview live V2 Odin!
		sib_rel := ""
		if _vs.graph_rel_path != "" {
			sib_rel = engine.vg_bodin_sibling_odin_path(_vs.graph_rel_path, context.temp_allocator)
		}
		sib_abs := sib_rel != "" ? _vs_resolve_graph_path(sib_rel, context.temp_allocator) : ""
		if sib_abs != "" && os.exists(sib_abs) {
			// Auto-scroll `Clean .odin` drawer to the selected node's declaration when node selection changes!
			if _vs.selected_node_uid > 0 && _vs.selected_node_uid != _vs.last_synced_node_uid {
				_vs.last_synced_node_uid = _vs.selected_node_uid
				if sel_n := engine.vg_find_node(&_vs.graph, _vs.selected_node_uid); sel_n != nil {
					target_sym := ""
					#partial switch sel_n.kind {
					case .Event_Init:          target_sym = "on_init"
					case .Event_Tick:          target_sym = "on_tick"
					case .Event_Destroy:       target_sym = "on_destroy"
					case .Event_On_Trigger:    target_sym = "on_trigger"
					case .Event_On_Hit:        target_sym = "on_hit"
					case .Event_On_Overlap_Enter: target_sym = "on_overlap_enter"
					case .Event_On_Overlap_Exit:  target_sym = "on_overlap_exit"
					case .Get_Variable, .Set_Variable: target_sym = "State"
					case .Odin_Function_Node: target_sym = sanitize_odin_ident(sel_n.title, context.temp_allocator)
					case .Custom_Proc_Entry:  target_sym = sanitize_odin_ident(sel_n.hot_proc_target != "" ? sel_n.hot_proc_target : sel_n.title, context.temp_allocator)
					}
					if target_sym != "" {
						src_for_jump, has_tab := cs.get_open_tab_text(sib_abs, context.temp_allocator)
						if !has_tab {
							if raw_j, jerr := os.read_entire_file(sib_abs, context.temp_allocator); jerr == nil {
								src_for_jump = string(raw_j)
							}
						}
						if src_for_jump != "" {
							for sy in cs.extract_odin_outline_symbols(src_for_jump, context.temp_allocator) {
								if sy.name == target_sym && sy.line > 0 {
									// Scroll & flash ONLY — NEVER steal keyboard focus or alter caret/selection from Graph Canvas!
									cs.scroll_open_tab_to_line_no_focus(sib_abs, sy.line)
									break
								}
							}
						}
					}
				}
			}
			req_save, req_hs := cs.draw_embedded_script_panel(sib_abs, rem, true)
			if req_save {
				_ = compile_and_save_v2(false)
			} else if req_hs {
				_ = compile_in_ram_only()
			}
		} else {
			im.TextDisabledUnformatted("Unsaved Clean .odin Scratch Buffer (live editable — Save to write .odin + .bodin V3)")
			im.SameLine(0, 8)
			if im.SmallButton(fmt.ctprintf("%s Save Clean .odin + .bodin", icons.ICON_MD_SAVE)) {
				_ = compile_and_save_v2(false)
			}
			cur_vm_h := engine.vg_compute_graph_vm_hash(&_vs.graph)
			preview_dir := sib_abs != "" ? filepath.dir(sib_abs) : _vs_resolve_graph_path("assets/scripts", context.temp_allocator)
			if preview_dir != _vs.clean_preview_cached_dir || _vs.clean_preview_cached_pkg == "" {
				prev_a := context.allocator
				context.allocator = runtime.default_allocator()
				if _vs.clean_preview_cached_dir != "" do delete(_vs.clean_preview_cached_dir)
				if _vs.clean_preview_cached_pkg != "" do delete(_vs.clean_preview_cached_pkg)
				_vs.clean_preview_cached_dir = strings.clone(preview_dir)
				pkg_s, _ := engine.expected_odin_package_for_dir(preview_dir, sib_abs, context.temp_allocator)
				_vs.clean_preview_cached_pkg = strings.clone(pkg_s)
				context.allocator = prev_a
			}
			if (!_vs.clean_preview_user_dirty && cur_vm_h != _vs.clean_preview_vm_hash) || len(_vs.clean_preview_sp.buf) == 0 {
				clean_preview := transpile_graph_to_clean_v2_odin(&_vs.graph, "", context.temp_allocator, _vs.clean_preview_cached_pkg)
				preview_hash := hash.fnv64a(transmute([]u8)clean_preview)
				if preview_hash != _vs.clean_preview_gen_hash || len(_vs.clean_preview_sp.buf) == 0 {
					cs.scratchpad_init_or_seed(&_vs.clean_preview_sp, clean_preview)
					_vs.clean_preview_gen_hash = preview_hash
				}
				_vs.clean_preview_vm_hash = cur_vm_h
			}
			prev_sp_src := strings.clone(_vs.clean_preview_sp.last_src, context.temp_allocator)
			ed_avail := im.GetContentRegionAvail()
			code_now, _, _ := cs.scratchpad_draw_editor(&_vs.clean_preview_sp, "##bp_v2_clean_scratch", ed_avail, fill_available = true)
			if code_now != prev_sp_src {
				_vs.clean_preview_user_dirty = true
				_vs.dirty_unbaked = true
				_vs.last_edit_origin = .Text_Tab
				g_name := _vs.graph.name != "" ? _vs.graph.name : "new_blueprint"
				bodin_async_sync_notify_edit("__unsaved_clean_scratch__.odin", g_name, code_now, &_vs.graph)
			}
		}

	case 1:
		target_n: ^engine.VG_Node = nil
		if _vs.selected_node_uid > 0 {
			cand := engine.vg_find_node(&_vs.graph, _vs.selected_node_uid)
			if cand != nil && (cand.kind == .Odin_Function_Node || cand.kind == .Custom_Proc_Entry) {
				target_n = cand
			}
		}
		if target_n == nil && _active_subgraph_str() != "" {
			target_n = engine.vg_find_custom_proc_node(&_vs.graph, _active_subgraph_str())
		}
		if target_n == nil {
			for &nd in _vs.graph.nodes {
				if (nd.kind == .Odin_Function_Node || nd.kind == .Custom_Proc_Entry) && _is_node_visible_in_subgraph(&nd) {
					target_n = &nd
					break
				}
			}
		}
		_draw_embedded_scoped_node_or_proc(target_n, rem)
	}
}

@(private = "file")
_pick_action_combo :: proc(combo_id: cstring, cur_act: string, all_actions: []string, fallback := "Jump") -> (picked: string, changed: bool) {
	preview := cur_act != "" ? cur_act : fallback
	if im.BeginCombo(combo_id, fmt.ctprintf("%s", preview)) {
		for act in all_actions {
			if im.Selectable(fmt.ctprintf("%s", act), cur_act == act) {
				picked  = act
				changed = true
			}
		}
		im.EndCombo()
	}
	return
}

@(private = "file")
_apply_make_array_elem_type :: proc(n: ^engine.VG_Node, elem_type: string) {
	vs_push_undo()
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	engine.vg_configure_make_array(&_vs.graph, n, elem_type, max(len(n.inputs), 1))
	context.allocator = prev_a
	_vs.dirty_unbaked = true
}

draw_visual_script_studio_window :: proc() {
	ensure_visual_script_init()
	p  := thm.palette()
	st := thm.studio_tokens()
	io := im.GetIO()

	_vs.window_hovered = im.IsWindowHovered(im.HoveredFlags_RootAndChildWindows | im.HoveredFlags_DockHierarchy)
	_vs.window_focused = im.IsWindowFocused({.RootWindow, .ChildWindows, .DockHierarchy})
	_vs.focus_frame    = gfx.frame_index + 1

	// `F2` Stylized Inline Rename & `M` Mute/Bypass toggle (requires window focus, never bare hover hijack)
	if visual_script_has_focus() && !io.WantTextInput && !im.IsPopupOpen("", im.PopupFlags_AnyPopupId) && !io.KeyCtrl && !io.KeyAlt {
		if im.IsKeyPressed(.F2, false) {
			started := false
			if _vs.selected_node_uid > 0 {
				started = vs_start_inline_rename_for_node(_vs.selected_node_uid)
			}
			if !started {
				for &n, ni in _vs.graph.nodes {
					if _is_node_visible_in_subgraph(&n) && (n.kind == .Custom_Proc_Entry || n.kind == .Odin_Function_Node) && nc.canvas_is_selected(&_vs.canvas, ni) {
						started = vs_start_inline_rename_for_node(n.uid)
						if started do break
					}
				}
			}
			if !started && _vs.selected_var_idx >= 0 && _vs.selected_var_idx < len(_vs.graph.variables) {
				_vs.var_rename_focus_req = true
			}
		} else if !im.IsAnyItemActive() && im.IsKeyPressed(.M, false) {
			toggled_any := false
			for &n, ni in _vs.graph.nodes {
				if _is_node_visible_in_subgraph(&n) && (nc.canvas_is_selected(&_vs.canvas, ni) || n.uid == _vs.selected_node_uid) {
					if !toggled_any {
						vs_push_undo()
						toggled_any = true
					}
					n.enabled = !n.enabled
				}
			}
			if toggled_any {
				_vs.dirty_unbaked    = true
				_vs.last_edit_origin = .Visual_Graph
			}
		}
	}

	if visual_script_has_focus() && !io.WantTextInput && !im.IsAnyItemActive() && !im.IsPopupOpen("", im.PopupFlags_AnyPopupId) && io.KeyCtrl && !io.KeyAlt && im.GetFrameCount() != _vs.last_undo_redo_frame {
		collect_sel_uids :: proc(alloc := context.temp_allocator) -> []int {
			out := make([dynamic]int, 0, 8, alloc)
			for &n, ni in _vs.graph.nodes {
				if !_is_node_visible_in_subgraph(&n) do continue
				if nc.canvas_is_selected(&_vs.canvas, ni) || n.uid == _vs.selected_node_uid {
					dup := false
					for u in out do if u == n.uid { dup = true; break }
					if !dup do append(&out, n.uid)
				}
			}
			return out[:]
		}
		select_uids_on_canvas :: proc(uids: []int) {
			if len(uids) == 0 do return
			nc.canvas_clear_selection(&_vs.canvas)
			for &n, ni in _vs.graph.nodes {
				for u in uids {
					if n.uid == u {
						nc.canvas_set_selected(&_vs.canvas, ni, true)
						break
					}
				}
			}
			_vs.selected_node_uid = uids[len(uids) - 1]
			_vs.selected_var_idx  = -1
		}

		if im.IsKeyPressed(.Z, false) {
			if io.KeyShift {
				vs_redo()
			} else {
				vs_undo()
			}
		} else if im.IsKeyPressed(.Y, false) {
			vs_redo()
		} else if !io.KeyShift && im.IsKeyPressed(.C, false) {
			sel := collect_sel_uids()
			if len(sel) > 0 {
				engine.vg_copy_nodes_to_clipboard(&_vs.graph, sel, &_vs.clipboard, runtime.default_allocator())
				_vs.clipboard_paste_count = 0
			}
		} else if !io.KeyShift && im.IsKeyPressed(.V, false) {
			if len(_vs.clipboard.nodes) > 0 {
				vs_push_undo()
				_vs.clipboard_paste_count += 1
				step := f32(_vs.clipboard_paste_count) * 40.0
				new_uids := make([dynamic]int, 0, len(_vs.clipboard.nodes), context.temp_allocator)
				prev_a := context.allocator
				context.allocator = _vs_alloc()
				pasted := engine.vg_paste_clipboard_into_graph(&_vs.graph, &_vs.clipboard, {step, step}, _active_subgraph_str(), &new_uids)
				context.allocator = prev_a
				if pasted > 0 {
					select_uids_on_canvas(new_uids[:])
					_vs.dirty_unbaked = true
					_vs.last_edit_origin = .Visual_Graph
					_sync_ide_blueprint_context()
				}
			}
		} else if !io.KeyShift && im.IsKeyPressed(.D, false) {
			_ = vs_duplicate_selected_nodes({40.0, 40.0})
		}
	}

	// Single Merged Blueprint Toolbar
	_draw_blueprint_top_toolbar()

	// Continuous Async `.odin` <-> Blueprint RAM Live Sync (zero UI stalls, no Compile needed!)
	_ = _sync_canvas_to_graph_comments(&_vs.graph)
	if _vs.clean_preview_user_dirty && !_vs.dragging_wire && !_vs.pin_drop_pending {
		if applied, _, _, _ := bodin_async_sync_poll_and_apply(&_vs.graph, "__unsaved_clean_scratch__.odin", context.temp_allocator); applied {
			_vs_cancel_wire_and_pin_drop()
			_sync_graph_to_canvas_comments()
			_vs.preview_bb.initialized = false
			_vs.last_synced_graph_hash = _compute_visual_graph_code_hash(&_vs.graph)
			_vs.clean_preview_vm_hash  = _vs.last_synced_graph_hash
			_sync_ide_blueprint_context()
		}
	}
	if _vs.graph_rel_path != "" {
		abs_bp := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
		sib_odin := engine.vg_bodin_sibling_odin_path(abs_bp, context.temp_allocator)
		if sib_odin != "" {
			cur_rev := cs.dirty_tabs_revision()
			if cur_rev != _vs.async_sync_dirty_rev || !engine.paths_equal(sib_odin, _vs.async_sync_last_path) {
				if open_ram, is_open := cs.get_open_tab_text(sib_odin, context.temp_allocator); is_open {
					_vs.async_sync_dirty_rev = cur_rev
					path_changed := !engine.paths_equal(sib_odin, _vs.async_sync_last_path)
					if path_changed {
						pa := context.allocator
						context.allocator = runtime.default_allocator()
						if _vs.async_sync_last_path != "" do delete(_vs.async_sync_last_path)
						_vs.async_sync_last_path = strings.clone(sib_odin)
						context.allocator = pa
						_vs.last_seen_sib_tab_hash = 0
					}
					if !strings.contains(open_ram, engine.BODIN_GENERATED_BEGIN) {
						open_h := vg_hash_normalized_odin_src(open_ram)
						sib_changed := _vs.last_seen_sib_tab_hash == 0 || open_h != _vs.last_seen_sib_tab_hash
						_vs.last_seen_sib_tab_hash = open_h
						if sib_changed && (strings.trim_space(open_ram) == "" || _vs.last_g2c_written_hash == 0 || open_h != _vs.last_g2c_written_hash) {
							_vs.last_edit_origin = .Text_Tab
							_vs.dirty_unbaked = true
							bodin_async_sync_notify_edit(sib_odin, _vs.graph.name, open_ram, &_vs.graph, immediate = false)
						}
					}
				}
			}
			// Poll sibling `.odin` lifts onto `_vs.graph` (never clobber if visual edits superseded the async lift,
			// and defer while a wire drag or pin-drop popup holds borrowed `VG_Pin_Def` strings from `_vs.graph`!)
			if _vs.last_edit_origin != .Visual_Graph && !_vs.dragging_wire && !_vs.pin_drop_pending {
				if applied, _, _, _ := bodin_async_sync_poll_and_apply(&_vs.graph, sib_odin, context.temp_allocator); applied {
					_vs_cancel_wire_and_pin_drop()
					_sync_graph_to_canvas_comments()
					_vs.preview_bb.initialized = false
					_vs.dirty_unbaked = true
					_vs.last_synced_graph_hash = _compute_visual_graph_code_hash(&_vs.graph)
					// Leave `last_g2c_written_hash = 0` so `Ctrl+S` preserves user's edited `.odin` verbatim!
					_vs.last_g2c_written_hash = 0
					_sync_ide_blueprint_context()
				}
			}
			// Reverse Live Sync (Blueprint Graph -> Clean `.odin` RAM tab):
			// Whenever the user adds/wires/edits/deletes nodes on the Graph Canvas (and is NOT actively typing
			// in Code Studio and no async Code->Graph lift or unlifted external tab edit is pending),
			// immediately reflect those changes into `Clean .odin`!
			cur_g_hash := _compute_visual_graph_code_hash(&_vs.graph)
			async_busy, _, _, _, _, _, _ := bodin_async_sync_status()
			if _vs.last_synced_graph_hash == 0 {
				_vs.last_synced_graph_hash = cur_g_hash
			} else if cur_g_hash != _vs.last_synced_graph_hash && !cs.code_studio_is_actively_editing() && !async_busy {
				can_push_g2c := true
				if open_ram, sib_open := cs.get_open_tab_text(sib_odin, context.temp_allocator); sib_open {
					if _vs.last_g2c_written_hash != 0 && vg_hash_normalized_odin_src(open_ram) != _vs.last_g2c_written_hash {
						can_push_g2c = false
					}
				}
				if can_push_g2c {
					_vs.last_synced_graph_hash = cur_g_hash
					_, _ = sync_graph_to_open_clean_odin_tab(&_vs.graph, _vs.graph_rel_path, force_replace = false)
				}
			}
		}
	}

	im.Separator()
	cs.draw_sandbox_fault_banner()
	if _vs.lift_diag_summary != "" {
		im.PushStyleColorImVec4(.ChildBg, thm.with_alpha(p.status_warning, 0.14))
		if im.BeginChild("##vs_lift_hint_banner", {0, 30}, {.Borders}) {
			im.TextColored(p.status_warning, "%s", fmt.ctprintf("%s %s", icons.ICON_MD_WARNING, _vs.lift_diag_summary))
			im.SameLine(0, 8)
			if im.SmallButton("Dismiss##lift_dis") {
				prev_a := context.allocator
				context.allocator = runtime.default_allocator()
				delete(_vs.lift_diag_summary)
				_vs.lift_diag_summary = ""
				context.allocator = prev_a
			}
		}
		im.EndChild()
		im.PopStyleColor()
	}
	miss_banner_msg, graph_vars_ok := vg_validate_graph_for_compile(&_vs.graph, context.temp_allocator)
	is_persistent_err := strings.has_prefix(_vs.compile_block_err, "Save blocked") ||
		strings.has_prefix(_vs.compile_block_err, "Compile blocked") ||
		strings.has_prefix(_vs.compile_block_err, "Failed to write")
	if graph_vars_ok && _vs.compile_block_err != "" && !is_persistent_err {
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		delete(_vs.compile_block_err)
		_vs.compile_block_err = ""
		context.allocator = prev_alloc
	}
	if show_var_err := _vs.compile_block_err != "" ? _vs.compile_block_err : miss_banner_msg; show_var_err != "" {
		im.PushStyleColorImVec4(.ChildBg, thm.with_alpha(p.status_error, 0.16))
		if im.BeginChild("##vs_missing_var_banner", {0, 32}, {.Borders}) {
			im.TextColored(p.status_error, "%s", fmt.ctprintf("%s %s", icons.ICON_MD_ERROR, show_var_err))
			if strings.has_prefix(show_var_err, "Save blocked") && !strings.contains(show_var_err, "outside the active project folder") {
				im.SameLine(0, 8)
				if im.SmallButton("Save Anyway (Force)") {
					_ = compile_and_save_v2(true)
				}
			}
			if _vs.compile_block_err != "" {
				im.SameLine(0, 8)
				if im.SmallButton("Dismiss##vs_err_dis") {
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					delete(_vs.compile_block_err)
					_vs.compile_block_err = ""
					context.allocator = prev_alloc
				}
			}
			for &bn in _vs.graph.nodes {
				if _, bmiss := vg_node_missing_var_name(&_vs.graph, &bn); bmiss {
					im.SameLine(0, 8)
					if im.SmallButton("Focus Broken Node") {
						if _vs.view_mode == .Full_Odin_Script {
							_vs.view_mode = .Blueprint_Graph
						}
						_focus_canvas_on_node(&bn)
					}
					break
				}
			}
		}
		im.EndChild()
		im.PopStyleColor()
	}

	// Maximized Clean `.odin` Script View (`F12`)
	if _vs.view_mode == .Full_Odin_Script {
		if im.Button(fmt.ctprintf("%s <- Return to Blueprint Studio (F12)", icons.ICON_MD_ACCOUNT_TREE)) {
			_sync_open_bodin_ast_to_graph_on_return()
			_vs.view_mode = .Blueprint_Graph
		}
		im.SameLine(0, 8)
		if im.Button(fmt.ctprintf("%s Save & Sync Blueprint (Ctrl+S)", icons.ICON_MD_SAVE)) {
			_ = compile_and_save_v2(false)
		}
		im.SameLine(0, 10)
		if _vs.graph_rel_path == "" {
			im.TextDisabled("Unsaved scratch Blueprint — click Save & Sync Blueprint (Ctrl+S) first to create its Clean .odin file.")
			return
		}
		sib_rel := engine.vg_bodin_sibling_odin_path(_vs.graph_rel_path, context.temp_allocator)
		sib_abs := sib_rel != "" ? _vs_resolve_graph_path(sib_rel, context.temp_allocator) : ""
		edit_target := (sib_abs != "" && os.exists(sib_abs)) ? sib_rel : _vs.graph_rel_path
		im.TextDisabled("%s", fmt.ctprintf("Editing Clean Odin File: %s", edit_target))
		req_save, req_hs := cs.draw_embedded_script_panel(edit_target, im.GetContentRegionAvail(), true)
		if req_save {
			_ = compile_and_save_v2(false)
		} else if req_hs {
			// F7 inside F12 must stay strictly RAM-only: sync edited tab text into `_vs.graph`
			// and compile in RAM without writing `.bodin` to disk or clearing `dirty_unbaked`!
			abs_p := _vs_resolve_graph_path(edit_target, context.temp_allocator)
			if open_ram, is_open := cs.get_open_tab_text(abs_p, context.temp_allocator); is_open && !strings.contains(open_ram, engine.BODIN_GENERATED_BEGIN) {
				if sync_bodin_source_into_graph(&_vs.graph, open_ram) {
					_vs.dirty_unbaked = true
				}
				_vs.f12_entry_tab_hash = vg_hash_normalized_odin_src(open_ram)
			}
			_ = compile_in_ram_only()
		}
		return
	}

	// INCEPTION NESTED DOCKSPACE:
	// Freely rip out & dock `My Blueprint`, `Graph Canvas`, `Details`, and `Odin Code`
	// Left / Right / Top / Bottom inside Blueprint Studio, persisted via `imgui.ini`
	// with animated 4-edge collapse drawers saved in `editor_settings.bp_dock_drawers`!
	avail := im.GetContentRegionAvail()
	host_vp := im.GetWindowViewport()
	host_vp_id: im.ID = host_vp != nil ? host_vp.ID_ : 0
	bp_dock_id := im.GetID("##BP_Studio_Inner_DockSpace")
	bp_class := im.WindowClass{
		ClassId               = im.GetID("##BP_Studio_Inner_Class"),
		DockingAllowUnclassed = false,
	}
	if im.DockBuilderGetNode(bp_dock_id) == nil || _vs.reset_inner_layout {
		_vs.reset_inner_layout = false
		wnd.dock_drawer_reset_states(&wnd.bp_studio_dock_drawers)
		_build_bp_studio_default_dock_layout(bp_dock_id, avail, _vs.code_dock_preset)
	}
	im.DockSpace(bp_dock_id, avail, {}, &bp_class)

	// Sub-Window 1: My Blueprint (Variables / Structs / Enums / Events)
	if _vs.show_my_bp_panel {
		im.SetNextWindowClass(&bp_class)
		if im.Begin("My Blueprint###bp_inner_my_graph", &_vs.show_my_bp_panel) {
			pa := im.GetContentRegionAvail()
			_draw_left_my_blueprint_dock(max(pa.x, 120.0), max(pa.y, 80.0))
		}
		im.End()
	}

	// Sub-Window 2: Details Inspector
	if _vs.show_details_panel {
		im.SetNextWindowClass(&bp_class)
		if im.Begin("Details###bp_inner_details", &_vs.show_details_panel) {
			pa := im.GetContentRegionAvail()
			_draw_right_details_inspector(max(pa.x, 120.0), max(pa.y, 80.0))
		}
		im.End()
	}

	// Sub-Window 3: Dockable Odin Code Drawer (Clean `.odin` | Scoped Node | Inspect ABI)
	if _vs.show_code_panel {
		im.SetNextWindowClass(&bp_class)
		if im.Begin("Odin Code###bp_inner_code", &_vs.show_code_panel) {
			_draw_bp_odin_code_panel()
		}
		im.End()
	}

	// Sub-Window 4: Central Graph Canvas
	im.SetNextWindowClass(&bp_class)
	{
		center_open := im.Begin("Graph Canvas###bp_inner_graph", nil, {.NoCollapse})
		if center_open {
			pure_proc_entry := _draw_subgraph_tab_bar_and_header()
			im.Separator()

			rem_avail := im.GetContentRegionAvail()
			if pure_proc_entry != nil {
				_draw_embedded_scoped_node_or_proc(pure_proc_entry, rem_avail)
			} else {
				canvas_h := max(rem_avail.y, 120.0)
				if im.BeginChild("##bp_canvas_split_top", {0, canvas_h}) {
					if _vs.canvas_needs_auto_frame {
						c_avail := im.GetContentRegionAvail()
						if c_avail.x > 64.0 && c_avail.y > 64.0 {
							min_x := f32(1e9)
							min_y := f32(1e9)
							max_x := f32(-1e9)
							max_y := f32(-1e9)
							vis_cnt := 0
							for &n, ni in _vs.graph.nodes {
								if !_is_node_visible_in_subgraph(&n) do continue
								sz := nc.canvas_get_node_size(&_vs.canvas, ni, {280, 100})
								if n.pos.x < min_x do min_x = n.pos.x
								if n.pos.y < min_y do min_y = n.pos.y
								if n.pos.x + sz.x > max_x do max_x = n.pos.x + sz.x
								if n.pos.y + sz.y > max_y do max_y = n.pos.y + sz.y
								vis_cnt += 1
							}
							if vis_cnt > 0 {
								cx := (min_x + max_x) * 0.5
								cy := (min_y + max_y) * 0.5
								zm_f := clamp(_vs.canvas.zoom, 0.35, 2.5)
								_vs.canvas.zoom = zm_f
								_vs.canvas.pan = im.Vec2{c_avail.x * 0.5, c_avail.y * 0.5} / zm_f - im.Vec2{cx, cy}
							}
							_vs.canvas_needs_auto_frame = false
						}
					}
					_vs.canvas.wire_style = nc.global_wire_style
					if nc.canvas_begin(&_vs.canvas, "##haati_visual_script_canvas") {
						dl             := im.GetWindowDrawList()
						zm             := _vs.canvas.zoom
						canvas_hovered := im.IsWindowHovered(im.HoveredFlags_ChildWindows)
						hot_st_cv, _, _, _, hot_stderr_cv := engine.hot_cartridge_status()
						if !im.IsMouseDown(.Left) {
							_vs.drag_undo_armed = false
						}

						pos_arr := make([]im.Vec2, len(_vs.graph.nodes), context.temp_allocator)
						for &n, i in _vs.graph.nodes {
							if _is_node_visible_in_subgraph(&n) {
								pos_arr[i] = {n.pos.x, n.pos.y}
							} else {
								pos_arr[i] = {-1e6, -1e6}
								nc.canvas_set_selected(&_vs.canvas, i, false)
							}
						}

						// Interactive Comment Boxes (`C` shortcut)
						nc.canvas_update_and_draw_comments(&_vs.canvas, pos_arr, 0)
						if _sync_canvas_to_graph_comments(&_vs.graph) {
							if _vs.pure_odin_mode {
								_vs.layout_cache_dirty       = true
								_vs.layout_cache_dirty_since = im.GetTime()
							} else {
								_vs.dirty_unbaked = true
							}
						}
						comment_moved := false
						for &n, i in _vs.graph.nodes {
							if _is_node_visible_in_subgraph(&n) && (abs(pos_arr[i].x - n.pos.x) > 0.001 || abs(pos_arr[i].y - n.pos.y) > 0.001) {
								comment_moved = true
								break
							}
						}
						if comment_moved {
							if !_vs.drag_undo_armed {
								vs_push_undo()
								_vs.drag_undo_armed = true
							}
							if _vs.pure_odin_mode {
								_vs.layout_cache_dirty       = true
								_vs.layout_cache_dirty_since = im.GetTime()
							} else {
								_vs.dirty_unbaked = true
							}
						}
						for &n, i in _vs.graph.nodes {
							if _is_node_visible_in_subgraph(&n) {
								n.pos = {pos_arr[i].x, pos_arr[i].y}
							}
						}

						endpoints := make([dynamic]_Pin_Endpoint, 0, 96, context.temp_allocator)

						// Build O(1) per-frame lookup maps for node UIDs & wired pin membership
						uid_to_idx := make(map[int]int, max(len(_vs.graph.nodes), 1), context.temp_allocator)
						for &nd, ni in _vs.graph.nodes {
							uid_to_idx[nd.uid] = ni
						}
						_Pin_Key :: struct { uid: int, pin: int }
						wired_inputs  := make(map[_Pin_Key]bool, max(len(_vs.graph.wires), 1), context.temp_allocator)
						wired_outputs := make(map[_Pin_Key]bool, max(len(_vs.graph.wires), 1), context.temp_allocator)
						for w in _vs.graph.wires {
							wired_outputs[_Pin_Key{w.from_uid, w.from_pin}] = true
							wired_inputs[_Pin_Key{w.to_uid, w.to_pin}]     = true
						}

						// Option C Hybrid A+B: Render ALL visible In-Place Comment-Bubble Compound Frames
						// (sorted outer-to-inner by nesting depth so nested sub-bubbles sit cleanly inside parent frames!)
						active_sub          := _active_subgraph_str()
						collapse_bubble_uid := 0
						pop_out_proc        := ""
						bubble_rects        := make(map[int][4]f32, 8, context.temp_allocator)
						measured_sizes      := _vs_collect_measured_node_sizes(context.temp_allocator)
						is_ro_graph         := _vs.graph_rel_path != "" && cs.is_protected_readonly_script_path(_vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator))

						_Bubble_Draw_Item :: struct {
							host_uid:     int,
							target_uid:   int,
							depth:        int,
							proc_nm:      string,
							is_pure:      bool,
							is_odin_body: bool,
							is_subtab:    bool,
							has_tether:   bool,
							tether_from:  im.Vec2,
						}
						bubbles_to_draw := make([dynamic]_Bubble_Draw_Item, 0, 8, context.temp_allocator)
						seen_bubbles    := make(map[int]bool, 8, context.temp_allocator)

						// Helper: compute nesting depth and whether a bubble host belongs to the active view
						_bubble_depth_and_vis :: proc(g: ^engine.Visual_Graph, host: ^engine.VG_Node, active_sub: string, show_all: bool) -> (depth: int, visible: bool) {
							if host == nil || !host.inline_expanded do return 0, false
							cur := host
							d   := 0
							matched_sub := false
							for _ in 0 ..< 24 {
								hnm := cur.hot_proc_target != "" ? cur.hot_proc_target : cur.title
								if active_sub != "" && (hnm == active_sub || cur.owner_proc == active_sub) {
									matched_sub = true
								}
								if cur.inline_parent_uid == 0 do break
								anc := engine.vg_find_node(g, cur.inline_parent_uid)
								if anc == nil || !anc.inline_expanded do return 0, false
								d += 1
								cur = anc
							}
							if show_all do return d, true
							if active_sub == "" {
								if cur.owner_proc == "" || cur.kind == .Custom_Proc_Entry do return d, true
								if en := engine.vg_find_custom_proc_node(g, cur.owner_proc); en != nil && en.inline_expanded {
									return d + 1, true
								}
								return 0, false
							}
							return d, matched_sub
						}

						// Collect all inline-expanded bubbles (both top-level & recursive nested sub-bubbles!)
						for &nd in _vs.graph.nodes {
							if !nd.inline_expanded do continue
							b_depth, b_vis := _bubble_depth_and_vis(&_vs.graph, &nd, active_sub, _vs.show_all_subgraph_nodes)
							if !b_vis do continue
							pnm := nd.hot_proc_target != "" ? nd.hot_proc_target : nd.title
							if pnm == "" do pnm = "Proc"
							tgt_u := nd.uid
							tgt_pure := nd.is_pure
							tgt_odin := nd.kind == .Odin_Function_Node || nd.proc_use_odin_body
							if nd.kind == .Call_Blueprint_Proc || nd.kind == .Call_Proc {
								if loc := engine.vg_find_local_proc_node(&_vs.graph, pnm); loc != nil {
									tgt_u    = loc.uid
									tgt_pure = loc.is_pure
									tgt_odin = loc.kind == .Odin_Function_Node || loc.proc_use_odin_body
								}
							}
							has_teth := nd.inline_tether_origin_uid != 0 && nd.kind != .Custom_Proc_Entry
							teth_p   := im.Vec2{nd.pos.x + 160.0, nd.pos.y + 44.0}
							if has_teth {
								if csz, ok_cs := measured_sizes[nd.uid]; ok_cs {
									teth_p = {nd.pos.x + csz.x, nd.pos.y + csz.y * 0.5}
								}
							}
							seen_bubbles[nd.uid] = true
							append(&bubbles_to_draw, _Bubble_Draw_Item{
								host_uid     = nd.uid,
								target_uid   = tgt_u,
								depth        = b_depth,
								proc_nm      = pnm,
								is_pure      = tgt_pure,
								is_odin_body = tgt_odin,
								is_subtab    = (active_sub != "" && active_sub == pnm && b_depth == 0),
								has_tether   = has_teth,
								tether_from  = teth_p,
							})
						}

						// Also render the dedicated Sub-Tab Tunnel Frame when viewing a collapsed Custom_Proc_Entry tab
						if active_sub != "" && !_vs.show_all_subgraph_nodes {
							if tunnel_entry := engine.vg_find_custom_proc_node(&_vs.graph, active_sub); tunnel_entry != nil && !seen_bubbles[tunnel_entry.uid] {
								seen_bubbles[tunnel_entry.uid] = true
								append(&bubbles_to_draw, _Bubble_Draw_Item{
									host_uid     = tunnel_entry.uid,
									target_uid   = tunnel_entry.uid,
									depth        = 0,
									proc_nm      = tunnel_entry.hot_proc_target,
									is_pure      = tunnel_entry.is_pure,
									is_odin_body = tunnel_entry.proc_use_odin_body,
									is_subtab    = true,
								})
							}
						}

						// Sort outer-to-inner (`depth` ascending, then `host_uid` ascending)
						slice.sort_by(bubbles_to_draw[:], proc(a, b: _Bubble_Draw_Item) -> bool {
							if a.depth != b.depth do return a.depth < b.depth
							return a.host_uid < b.host_uid
						})

						for bi_item in bubbles_to_draw {
							bmin_v, bmax_v, bok := engine.vg_compute_inline_bubble_bounds(&_vs.graph, bi_item.host_uid, measured_sizes)
							if !bok do continue
							bubble_rects[bi_item.host_uid] = {bmin_v.x, bmin_v.y, bmax_v.x, bmax_v.y}

							t_act := nc.canvas_draw_tunnel_frame(&_vs.canvas, {bmin_v.x, bmin_v.y}, {bmax_v.x, bmax_v.y}, nc.Tunnel_Frame_Spec{
								id           = i32(bi_item.host_uid),
								title        = fmt.ctprintf("%s", bi_item.proc_nm),
								signature    = fmt.ctprintf("%s", bi_item.proc_nm),
								is_pure      = bi_item.is_pure,
								is_odin_body = bi_item.is_odin_body,
								is_read_only = is_ro_graph,
								show_pop_out = !bi_item.is_subtab,
								depth        = bi_item.depth,
								has_tether   = bi_item.has_tether,
								tether_from  = bi_item.tether_from,
								accent_color = bi_item.is_odin_body ? p.status_info : thm.studio_pin_color(.Delegate),
								entry_label  = "IN",
								exit_label   = "OUT",
							})
							if abs(t_act.dragged_delta.x) > 0.001 || abs(t_act.dragged_delta.y) > 0.001 {
								if !_vs.drag_undo_armed {
									vs_push_undo()
									_vs.drag_undo_armed = true
								}
								d_vec := [2]f32{t_act.dragged_delta.x, t_act.dragged_delta.y}
								if hnd := engine.vg_find_node(&_vs.graph, bi_item.host_uid); hnd != nil {
									// Keep tethered Option B callsite card anchored while dragging its free-space pocket!
									if hnd.inline_tether_origin_uid == 0 {
										hnd.pos += d_vec
									}
									engine.vg_shift_inline_bubble_subtree(&_vs.graph, bi_item.host_uid, d_vec)
								}
								for &nd, ni in _vs.graph.nodes {
									pos_arr[ni] = {nd.pos.x, nd.pos.y}
								}
								if _vs.pure_odin_mode {
									_vs.layout_cache_dirty       = true
									_vs.layout_cache_dirty_since = im.GetTime()
								} else {
									_vs.dirty_unbaked = true
								}
							}
							if t_act.collapse_clicked {
								if bi_item.is_subtab {
									_navigate_to_subgraph("")
								} else {
									collapse_bubble_uid = bi_item.host_uid
								}
							}
							if t_act.pop_out_clicked {
								pop_out_proc = strings.clone(bi_item.proc_nm, context.temp_allocator)
							}
							if t_act.code_clicked {
								if tgt_n := engine.vg_find_node(&_vs.graph, bi_item.target_uid); tgt_n != nil {
									_open_odin_node_in_popup_ide(tgt_n)
								}
							}
						}

						// 1. Collect Visible Node Card Obstacles for 2D Obstacle-Avoiding Wire Routing & Draw Wires Underneath
						obs_rects := make([dynamic]nc.Canvas_Obstacle_Rect, 0, len(_vs.graph.nodes), context.temp_allocator)
						for &nd, ni in _vs.graph.nodes {
							if !_is_node_visible_in_subgraph(&nd) || nd.kind == .Reroute_Knot do continue
							csz := nc.canvas_get_node_size(&_vs.canvas, ni, {248.0, 90.0})
							cmin := nc.canvas_to_screen(&_vs.canvas, {nd.pos.x, nd.pos.y})
							cmax := nc.canvas_to_screen(&_vs.canvas, {nd.pos.x + csz.x, nd.pos.y + csz.y})
							append(&obs_rects, nc.Canvas_Obstacle_Rect{min = cmin, max = cmax, node_id = nd.uid})
						}

						dbg_bb, dbg_ent := _active_debug_bb()
						_Drawn_Wire :: struct {
							wire_idx: int,
							from_uid: int,
							to_uid:   int,
							p0, p1:   im.Vec2,
						}
						drawn_wires := make([dynamic]_Drawn_Wire, 0, len(_vs.graph.wires), context.temp_allocator)
						wire_reqs   := make([dynamic]nc.Canvas_Wire_Route_Req, 0, len(_vs.graph.wires), context.temp_allocator)

						// Viewport frustum culling rect (with generous routing detour margin so wires curving
						// around node cards near the viewport border never pop out early).
						cull_pad := max(240.0 * _vs.canvas.zoom, 120.0)
						vp_min   := _vs.canvas.origin - {cull_pad, cull_pad}
						vp_max   := _vs.canvas.origin + _vs.canvas.size + {cull_pad, cull_pad}

						for wire, wire_idx in _vs.graph.wires {
							src_idx, src_ok := uid_to_idx[wire.from_uid]
							dst_idx, dst_ok := uid_to_idx[wire.to_uid]
							if !src_ok || !dst_ok do continue
							src_n := &_vs.graph.nodes[src_idx]
							dst_n := &_vs.graph.nodes[dst_idx]
							src_bub, src_is_bub := bubble_rects[src_n.uid]
							dst_bub, dst_is_bub := bubble_rects[dst_n.uid]
							src_vis := _is_node_visible_in_subgraph(src_n) || (src_is_bub && src_n.inline_tether_origin_uid == 0)
							dst_vis := _is_node_visible_in_subgraph(dst_n) || (dst_is_bub && dst_n.inline_tether_origin_uid == 0)
							if !src_vis || !dst_vis do continue
							if wire.from_pin < 0 || wire.from_pin >= len(src_n.outputs) do continue
							if wire.to_pin   < 0 || wire.to_pin   >= len(dst_n.inputs)  do continue

							p0: im.Vec2
							if !_is_node_visible_in_subgraph(src_n) && src_is_bub {
								pin_y := src_bub[1] + 54.0 + f32(wire.from_pin) * 24.0
								p0 = nc.canvas_to_screen(&_vs.canvas, {src_bub[2], clamp(pin_y, src_bub[1] + 40.0, src_bub[3] - 18.0)})
							} else {
								p0 = _pin_pos_out(src_n, src_idx, wire.from_pin)
							}
							p1: im.Vec2
							if !_is_node_visible_in_subgraph(dst_n) && dst_is_bub {
								pin_y := dst_bub[1] + 54.0 + f32(wire.to_pin) * 24.0
								p1 = nc.canvas_to_screen(&_vs.canvas, {dst_bub[0], clamp(pin_y, dst_bub[1] + 40.0, dst_bub[3] - 18.0)})
							} else {
								p1 = _pin_pos_in(dst_n, wire.to_pin)
							}
							// Cull wires completely outside the visible canvas viewport before routing or emitting beads!
							if max(p0.x, p1.x) < vp_min.x || min(p0.x, p1.x) > vp_max.x ||
							   max(p0.y, p1.y) < vp_min.y || min(p0.y, p1.y) > vp_max.y {
								continue
							}
							append(&drawn_wires, _Drawn_Wire{wire_idx = wire_idx, from_uid = src_n.uid, to_uid = dst_n.uid, p0 = p0, p1 = p1})
							append(&wire_reqs, nc.Canvas_Wire_Route_Req{from = p0, to = p1, ignore_a = src_n.uid, ignore_b = dst_n.uid})
						}

						// Precompute obstacle-avoiding wire routes across the multi-core worker pool in parallel!
						wire_routes := make([]nc.Canvas_Wire_Route, len(wire_reqs), context.temp_allocator)
						if len(wire_reqs) > 0 {
							nc.canvas_route_wires_batch_parallel(wire_reqs[:], wire_routes, _vs.canvas.wire_style, _vs.canvas.zoom, obs_rects[:])
						}

						// Adaptive crowd LOD: keep large graphs (100–500+ wires) buttery smooth by
						// prioritizing animated beads on Exec/Delegate/Hot/Selected wires and trimming
						// redundant halo passes when dozens of wires fill the screen at once.
						vis_wire_cnt := len(drawn_wires)
						wire_draw_halo := vis_wire_cnt <= 160
						wire_max_beads := 8 if vis_wire_cnt <= 48 else (4 if vis_wire_cnt <= 140 else 2)

						for dw, di in drawn_wires {
							wire  := _vs.graph.wires[dw.wire_idx]
							src_n := &_vs.graph.nodes[uid_to_idx[dw.from_uid]]
							dst_n := &_vs.graph.nodes[uid_to_idx[dw.to_uid]]
							pdef  := src_n.outputs[wire.from_pin]
							wcol  := _pin_color(pdef)
							is_ref_wire := dst_n.inputs[wire.to_pin].pass_mode == .By_Reference
							is_del_wire := pdef.pin_type == .Delegate
							is_exec_wire := pdef.pin_type == .Exec
							is_hot_exec := is_exec_wire && _is_exec_wire_hot(dbg_bb, src_n.uid, dst_n.uid)
							if is_hot_exec {
								wcol = thm.studio_exec_pulse_color(f32(im.GetTime()))
							}
							is_sel_wire := _vs.selected_node_uid != 0 && (dw.from_uid == _vs.selected_node_uid || dw.to_uid == _vs.selected_node_uid)
							flow_val: f32 = 0.0
							if is_hot_exec {
								flow_val = 2.2
							} else if is_exec_wire || is_del_wire || is_sel_wire {
								flow_val = 0.9
							} else if vis_wire_cnt <= 64 {
								flow_val = 0.35
							}
							ck  := thm.studio_resolve_container(pdef.pin_type, pdef.is_array, false, is_ref_wire)
							lbl := thm.STUDIO_CONTAINER_TABLE[ck].wire_badge
							pre_r := &wire_routes[di] if wire_routes[di].count >= 2 else nil
							nc.canvas_link(
								&_vs.canvas,
								dw.p0,
								dw.p1,
								im.GetColorU32ImVec4(wcol),
								is_hot_exec ? 3.5 : ((is_ref_wire || is_del_wire) ? 2.6 : 2.1),
								flow_val,
								lbl,
								is_exec_wire,
								obs_rects[:],
								src_n.uid,
								dst_n.uid,
								pre_r,
								wire_draw_halo || is_hot_exec || is_sel_wire,
								is_hot_exec ? 8 : wire_max_beads,
							)
						}

						// 2. Draw Visible Graph BP_Nodes as Auto-Sizing Namespace-Styled Module Blocks!
						delete_node_uid      := 0
						recreate_var_uid     := 0
						expand_fn_uid        := 0
						expand_prefer_pocket := false
						create_evt_for_uid    := 0
						create_proc_str_uid   := 0
						create_proc_str_pin   := -1
						promote_bind_uid      := 0
						promote_bind_pin      := -1
						promote_bind_var      := ""
						hovered_doc_uid       := 0
						hovered_doc_txt       := ""
						hovered_hdr_drag      := false
						all_actions           := _merged_input_actions(context.temp_allocator)

						for &n, ni in _vs.graph.nodes {
							if !_is_node_visible_in_subgraph(&n) do continue

							hint := n.kind == .Call_Proc ? (n.call_import_alias != "" ? n.call_import_alias : "local") : (n.hot_proc_target != "" ? n.hot_proc_target : n.title)
							cat, col := _node_category_and_color(n.kind, hint)
							miss_vn, is_miss_var := vg_node_missing_var_name(&_vs.graph, &n)
							if is_miss_var {
								cat = "MISSING VAR"
								col = p.status_error
							}
							// Read from `pos_arr[ni]` so multi-selected sibling nodes moved by an earlier dragged node
							// render at their updated position on the exact same frame (zero 1-frame tear or snap-back!).
							prev_npos := pos_arr[ni]
							npos      := prev_npos

							min_card_w: f32 = 248.0
							lbl_col_w:  f32 = 96.0
							ctrl_col_w: f32 = 132.0
							if n.kind == .Odin_Function_Node do min_card_w = 328.0
							if n.kind == .Math_Expr {
								cur_e := n.math_expr != "" ? n.math_expr : "a + b"
								meas_box_c := clamp(im.CalcTextSize(fmt.ctprintf("%s", cur_e)).x / max(zm, 0.25) + 22.0, 76.0, 340.0)
								lbl_col_w  = 40.0
								ctrl_col_w = meas_box_c
								min_card_w = max(218.0, lbl_col_w + meas_box_c + 28.0)
							}
							if n.kind == .Bind_Input_Action || n.kind == .Bind_Input_Vector || n.kind == .Bind_Debug_Key || n.kind == .Delegate_Bind || n.kind == .EQS_Run_Query {
								min_card_w = 296.0
							}
							if n.kind == .Auto_Cast || n.kind == .Reroute_Knot || n.kind == .Break_Loop || n.kind == .Continue_Loop {
								min_card_w = 156.0
								lbl_col_w  = 54.0
								ctrl_col_w = 72.0
							}

							b, open := nc.canvas_bp_node_begin(&_vs.canvas, &npos, {
								id                  = ni,
								title               = fmt.ctprintf("%s", n.title),
								header_icon         = vg_node_kind_icon(n.kind),
								category            = cat,
								step_badge          = _vs.show_debug_node_uids ? fmt.ctprintf("#%d", n.uid) : nil,
								color               = col,
								min_width           = min_card_w,
								label_col_width     = lbl_col_w,
								ctrl_col_width      = ctrl_col_w,
								enabled_ptr         = nil,
								is_muted            = !n.enabled,
								suppress_title_text = _vs.proc_rename_uid == n.uid,
								has_code_btn        = n.kind == .Odin_Function_Node || n.kind == .Call_Hot_Proc,
								all_node_positions  = pos_arr,
								base_node_id        = 0,
							})
							if abs(npos.x - prev_npos.x) > 0.001 || abs(npos.y - prev_npos.y) > 0.001 {
								if !_vs.drag_undo_armed {
									vs_push_undo()
									_vs.drag_undo_armed = true
								}
								if _vs.pure_odin_mode {
									_vs.layout_cache_dirty       = true
									_vs.layout_cache_dirty_since = im.GetTime()
								} else {
									_vs.dirty_unbaked = true
								}
							}
							n.pos       = {npos.x, npos.y}
							pos_arr[ni] = npos

							if b.selected && im.IsMouseClicked(.Left) {
								_vs.selected_node_uid         = n.uid
								_vs.selected_var_idx          = -1
								_vs.selected_struct_idx       = -1
								_vs.selected_struct_field_idx = -1
							}

							if open {
								allow_inline_inputs := n.kind != .Odin_Function_Node && n.kind != .Auto_Cast && n.kind != .Reroute_Knot &&
								                       n.kind != .Break_Loop && n.kind != .Continue_Loop && n.kind != .Custom_Proc_Entry &&
								                       n.kind != .Event_Init && n.kind != .Event_Tick && n.kind != .Event_Destroy && n.kind != .Event_On_Trigger &&
								                       n.kind != .Event_On_Hit && n.kind != .Event_On_Overlap_Enter && n.kind != .Event_On_Overlap_Exit && n.kind != .Event_On_Gameplay_Event && n.kind != .Event_Rig_Eval
								max_pins := max(len(n.inputs), len(n.outputs))
								for pi in 0 ..< max_pins {
									in_lbl:  cstring = nil
									in_c := im.Vec4{}
									out_lbl: cstring = nil
									out_c := im.Vec4{}

									has_inline_ctrl := false
									inline_ctrl_w   := f32(0.0)
									if pi < len(n.inputs) {
										ip := n.inputs[pi]
										is_wired := wired_inputs[_Pin_Key{n.uid, pi}]
										is_rgb_u8_pin := ip.custom_type_name == "[3]u8"
										if allow_inline_inputs && !is_wired &&
										   !ip.split_expanded && ip.pin_type != .Exec && ip.pin_type != .Delegate &&
										   ip.pin_type != .Struct_Val && ip.pass_mode != .By_Reference && (!ip.is_array || is_rgb_u8_pin) &&
										   !(n.kind == .Set_Time_Scale && pi == 1) &&
										   !(n.kind == .Anim_Blend_Layered && pi == 2) &&
										   !(n.kind == .VFX_Emitter_Spawn && pi == 1) {
											has_inline_ctrl = true
											if ip.bound_expr != "" {
												primary_st_nm := engine.vg_primary_state_name(&_vs.graph)
												disp_b := ip.bound_expr
												if ip.bound_expr == "self" || ip.bound_expr == "hot.self()" {
													disp_b = "This.Entity"
												} else if bvn, ok_bv := engine.vg_pin_bound_var_name(&_vs.graph, ip.bound_expr); ok_bv {
													disp_b = fmt.tprintf("This.%s.%s", primary_st_nm, bvn)
												} else if strings.has_prefix(ip.bound_expr, "st.") {
													disp_b = fmt.tprintf("This.%s.%s", primary_st_nm, ip.bound_expr[3:])
												}
												bw := im.CalcTextSize(fmt.ctprintf("%s", disp_b)).x + 28.0 * zm
												inline_ctrl_w = clamp(bw, 88.0 * zm, 240.0 * zm)
											} else if is_rgb_u8_pin {
												inline_ctrl_w = 50.0 * zm
											} else if ip.pin_type == .Bool {
												inline_ctrl_w = 48.0 * zm
											} else if ip.pin_type == .String || ip.pin_type == .Asset {
												sv := ip.default_str != "" ? ip.default_str : "<Action>"
												sw := im.CalcTextSize(fmt.ctprintf("%s", sv)).x + 54.0 * zm
												inline_ctrl_w = clamp(sw, 128.0 * zm, 240.0 * zm)
											} else if ip.pin_type == .Enum_U8 || ip.pin_type == .BitSet_U8 {
												ev_s := ip.default_str != "" ? ip.default_str : "Pressed"
												if ip.enum_variants != "" {
													parts := strings.split(ip.enum_variants, ",", context.temp_allocator)
													idx_e := clamp(int(ip.default_int), 0, max(len(parts) - 1, 0))
													if idx_e < len(parts) do ev_s = strings.trim_space(parts[idx_e])
												}
												ew := im.CalcTextSize(fmt.ctprintf("%s", ev_s)).x + 54.0 * zm
												inline_ctrl_w = clamp(ew, 114.0 * zm, 210.0 * zm)
											} else if ip.pin_type == .Float || ip.pin_type == .F64 || ip.pin_type == .Int || ip.pin_type == .Int64 || ip.pin_type == .U8 || ip.pin_type == .U16 || ip.pin_type == .U32 || ip.pin_type == .U64 {
												inline_ctrl_w = 96.0 * zm
											} else if ip.pin_type == .Entity {
												inline_ctrl_w = 96.0 * zm
											} else if ip.pin_type == .Vec3 || ip.pin_type == .Quat {
												inline_ctrl_w = 140.0 * zm
											} else {
												inline_ctrl_w = 112.0 * zm
											}
										}
										clean_in := strings.trim_space(strings.trim_prefix(ip.name, "\u25c7"))
										if clean_in == "self" && ip.pin_type == .Entity {
											clean_in = "Entity"
										}
										if ip.split_expanded {
											in_lbl = fmt.ctprintf("%s %s (Split)", icons.ICON_MD_EXPAND_MORE, clean_in)
										} else {
											ip_ck := engine.vg_pin_container_kind(ip)
											badge := ip.pin_type == .Exec \
												? icons.ICON_MD_LINE_END_ARROW_NOTCH \
												: (ip_ck == .Slice ? icons.ICON_MD_VIEW_ARRAY \
												: (ip_ck == .Dynamic_Array ? icons.ICON_MD_STACKS_LAYERS \
												: (ip_ck != .Single ? icons.ICON_MD_GRID_3X3 \
												: (ip.pin_type == .Delegate ? icons.ICON_MD_MEDIATION \
												: (ip.pass_mode == .By_Reference ? icons.ICON_MD_LINE_END_DIAMOND : thm.STUDIO_PIN_TABLE[ip.pin_type].type_icon)))))
											if ip.pin_type == .Delegate || ip.pin_type == .Exec || has_inline_ctrl {
												// Clean Unreal-style label when inline widget/pill sits on the same row (full type in hover tooltip!)
												in_lbl = fmt.ctprintf("%s %s", badge, clean_in)
											} else if ip.pass_mode == .By_Reference {
												in_type_nm := ip.custom_type_name != "" ? ip.custom_type_name : engine.vg_pin_odin_type(ip.pin_type, ip.is_array)
												in_lbl = fmt.ctprintf("%s ^%s (%s)", badge, clean_in, in_type_nm)
											} else {
												in_lbl = fmt.ctprintf("%s %s", badge, clean_in)
											}
										}
										if ip.pin_type == .Exec || ip.pin_type == .Delegate {
											in_c = _pin_color(ip)
										} else {
											in_c = p.text_primary
										}
									}
									is_ce_param_row := false
									if pi < len(n.outputs) {
										op := n.outputs[pi]
										clean_out := strings.trim_space(strings.trim_prefix(op.name, "\u25c7"))
										if op.split_expanded {
											out_lbl = fmt.ctprintf("%s %s (Split)", icons.ICON_MD_EXPAND_MORE, clean_out)
										} else {
											op_ck := engine.vg_pin_container_kind(op)
											badge := op.pin_type == .Exec \
												? icons.ICON_MD_LINE_END_ARROW_NOTCH \
												: (op_ck == .Slice ? icons.ICON_MD_VIEW_ARRAY \
												: (op_ck == .Dynamic_Array ? icons.ICON_MD_STACKS_LAYERS \
												: (op_ck != .Single ? icons.ICON_MD_GRID_3X3 \
												: (op.pin_type == .Delegate ? icons.ICON_MD_MEDIATION \
												: (op.is_addressable ? icons.ICON_MD_LINE_END_DIAMOND : thm.STUDIO_PIN_TABLE[op.pin_type].type_icon)))))
											if n.kind == .Custom_Proc_Entry && pi >= 2 && op.pin_type != .Exec && op.pin_type != .Delegate && op.split_parent_name == "" {
												is_ce_param_row = true
												pt_disp := engine.vg_format_param_type(op, &_vs.graph, context.temp_allocator)
												out_lbl = fmt.ctprintf("%s %s : %s", badge, clean_out, pt_disp)
											} else {
												out_lbl = fmt.ctprintf("%s %s", badge, clean_out)
											}
										}
										out_c = _pin_color(op)
									}
									if is_ce_param_row && !has_inline_ctrl {
										has_inline_ctrl = true
										inline_ctrl_w   = 22.0 * zm
									}

									row_center_y: f32
									if n.kind == .Odin_Function_Node && pi < len(n.inputs) && n.inputs[pi].pin_type != .Exec && n.inputs[pi].pin_type != .Delegate && !n.inputs[pi].split_expanded {
										ip_ptr := &n.inputs[pi]
										is_ref := ip_ptr.pass_mode == .By_Reference
										sw_id  := fmt.ctprintf("##pm_sw_%d_%d", n.uid, pi)
										sw_col := thm.studio_pin_color(.Delegate)
										row_y0 := im.GetCursorScreenPos().y
										toggled, sw_hov := nc.canvas_bp_node_kv_with_switch(&b, in_lbl, sw_id, is_ref, sw_col, out_lbl, out_c)
										row_center_y = row_y0 + (im.GetFontSize() + 3.0 * zm) * 0.5
										if sw_hov {
											widgets.tooltip(is_ref ? "Pass Mode: Mutable Reference (`^T`) — click switch for Value Copy (`T`)" : "Pass Mode: Value Copy (`T`) — click switch for Mutable Reference (`^T`)")
										}
										if toggled {
											vs_push_undo()
											ip_ptr.pass_mode = is_ref ? .Copy_Value : .By_Reference
											if ip_ptr.pass_mode == .By_Reference {
												// Pure Odin nodes cannot carry mutable `^Ref` pins; auto-restore Exec if needed
												wire_pin := pi
												if n.is_pure {
													prev_a := context.allocator
													context.allocator = runtime.default_allocator()
													engine.vg_set_odin_node_pure(&_vs.graph, &n, false)
													context.allocator = prev_a
													wire_pin += 1
												}
												for wi := len(_vs.graph.wires) - 1; wi >= 0; wi -= 1 {
													w := _vs.graph.wires[wi]
													if w.to_uid == n.uid && w.to_pin == wire_pin {
														src_n := engine.vg_find_node(&_vs.graph, w.from_uid)
														if src_n == nil || w.from_pin < 0 || w.from_pin >= len(src_n.outputs) || !src_n.outputs[w.from_pin].is_addressable {
															ordered_remove(&_vs.graph.wires, wi)
														}
													}
												}
											}
											_vs.dirty_unbaked = true
										}
									} else {
										// Unified Single-Row Pin + Inline Control (eliminates duplicated bottom parameter block!)
										pin_row := nc.canvas_bp_node_pin_row_begin(&b, in_lbl, in_c, has_inline_ctrl, inline_ctrl_w, out_lbl, out_c, pi)
										if is_ce_param_row && pi < len(n.outputs) {
											op_ce := n.outputs[pi]
											im.PushStyleColorImVec4(.Button, {0, 0, 0, 0})
											im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(out_c, 0.28))
											im.PushStyleColorImVec4(.ButtonActive, thm.with_alpha(out_c, 0.45))
											im.PushStyleColorImVec4(.Text, thm.with_alpha(p.text_muted, 0.85))
											if im.SmallButton(fmt.ctprintf("%s##ce_pedit_%d_%d", icons.ICON_MD_EDIT, n.uid, pi)) {
												_open_custom_event_param_editor(n.uid, pi)
											}
											im.PopStyleColor(4)
											if im.IsItemHovered() {
												im.SetTooltip("Edit parameter '%s : %s'\nRename, change type/container/^Ref, reorder, or remove", fmt.ctprintf("%s", op_ce.name), fmt.ctprintf("%s", engine.vg_format_param_type(op_ce, &_vs.graph, context.temp_allocator)))
											}
										} else if has_inline_ctrl && pi < len(n.inputs) {
											ip := &n.inputs[pi]
											bind_pop_id := fmt.ctprintf("##pin_bind_pop_%d_%d", n.uid, pi)
											if ip.bound_expr != "" {
												// Stylized color-tinted inline bound pill (`This.State.var ▾` or `param ▾`)!
												primary_st_nm := engine.vg_primary_state_name(&_vs.graph)
												disp_bind := ip.bound_expr
												if ip.bound_expr == "self" || ip.bound_expr == "hot.self()" {
													disp_bind = "This.Entity"
												} else if bvn, ok_bv := engine.vg_pin_bound_var_name(&_vs.graph, ip.bound_expr); ok_bv {
													disp_bind = fmt.tprintf("This.%s.%s", primary_st_nm, bvn)
												} else if strings.has_prefix(ip.bound_expr, "st.") {
													disp_bind = fmt.tprintf("This.%s.%s", primary_st_nm, ip.bound_expr[3:])
												}
												pcol := thm.studio_pin_color(ip.pin_type)
												im.PushStyleColorImVec4(.Button, thm.with_alpha(pcol, 0.24))
												im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(pcol, 0.42))
												im.PushStyleColorImVec4(.ButtonActive, thm.with_alpha(pcol, 0.58))
												im.PushStyleColorImVec4(.Text, p.text_primary)
												if im.SmallButton(fmt.ctprintf("%s %s##bpill_%d_%d", disp_bind, icons.ICON_MD_ARROW_DROP_DOWN, n.uid, pi)) {
													im.OpenPopup(bind_pop_id)
												}
												im.PopStyleColor(4)
												if im.IsItemHovered() {
													im.SetTooltip("Bound inline to `%s` (`%s`)\nClick ▾ to rebind, Promote to Get Node, or Unbind", fmt.ctprintf("%s", disp_bind), fmt.ctprintf("%s", ip.bound_expr))
												}
											} else {
												inline_ce := false
												val_w := max(inline_ctrl_w - 22.0 * zm, 24.0 * zm)
												is_rgb_u8 := ip.custom_type_name == "[3]u8"
												if is_rgb_u8 {
													// Compact RGB-only `[3]u8` swatch + hue wheel (zero alpha!)
													rgb_f := [3]f32{
														clamp(ip.default_vec3.x, 0.0, 1.0),
														clamp(ip.default_vec3.y, 0.0, 1.0),
														clamp(ip.default_vec3.z, 0.0, 1.0),
													}
													if im.ColorEdit3(fmt.ctprintf("##rgb8_%d_%d", n.uid, pi), &rgb_f, {.NoInputs, .Uint8, .PickerHueWheel}) {
														_record_undo_on_widget_activate()
														ip.default_vec3 = rgb_f
														_vs.dirty_unbaked = true
													}
												} else if ip.pin_type != .Entity {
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
														&_vs.graph, fmt.tprintf("inl_%d_%d", n.uid, pi), ip.pin_type, ip.custom_type_name,
														&ip.default_bool, &ip.default_int, &ip.default_i64, &ip.default_u64,
														&ip.default_f32, &ip.default_f64, &ip.default_vec2, &ip.default_vec3, &ip.default_vec4,
														&ip.default_str, "", val_w, compact = true,
														pin_name = ip.name, enum_variants = ip.enum_variants, create_event_clicked = &inline_ce,
														sibling_comp_name = sib_comp,
													) {
														_vs.dirty_unbaked = true
													}
												} else {
													im.TextColored(thm.with_alpha(thm.studio_pin_color(.Entity), 0.85), "This.Entity")
												}
												if inline_ce {
													create_proc_str_uid = n.uid
													create_proc_str_pin = pi
												}
												// Unified subtle Quick-Bind Link button (`ICON_MD_LINK`, eliminates double `▾ ▾` arrows!)
												im.SameLine(0, 3.0 * zm)
												pcol := thm.studio_pin_color(ip.pin_type)
												im.PushStyleColorImVec4(.Button, {0, 0, 0, 0})
												im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(pcol, 0.30))
												im.PushStyleColorImVec4(.ButtonActive, thm.with_alpha(pcol, 0.48))
												im.PushStyleColorImVec4(.Text, thm.with_alpha(p.text_muted, 0.72))
												if im.SmallButton(fmt.ctprintf("%s##bindbtn_%d_%d", icons.ICON_MD_LINK, n.uid, pi)) {
													im.OpenPopup(bind_pop_id)
												}
												im.PopStyleColor(4)
												if im.IsItemHovered() {
													widgets.tooltip(fmt.ctprintf("Quick-Bind '%s' to an in-scope variable, field, or parameter (no wire dragging needed!)", ip.name))
												}
											}
											if im.BeginPopup(bind_pop_id) {
												primary_st_nm := engine.vg_primary_state_name(&_vs.graph)
												widgets.text_coloredf(thm.studio_pin_color(ip.pin_type), "%s Quick-Bind '%s'", icons.ICON_MD_ARROW_DROP_DOWN, ip.name)
												im.Separator()
												if ip.bound_expr != "" {
													if im.MenuItem(fmt.ctprintf("%s Unbind (Use Inline Value)", icons.ICON_MD_LINK_OFF)) {
														vs_push_undo()
														_vs_pin_set_bound_expr(ip, "")
														_vs.dirty_unbaked = true
													}
													if bvn, ok_bv := engine.vg_pin_bound_var_name(&_vs.graph, ip.bound_expr); ok_bv {
														if im.MenuItem(fmt.ctprintf("%s Spawn Get Node for '%s'", icons.ICON_MD_CALL_SPLIT, bvn)) {
															promote_bind_uid = n.uid
															promote_bind_pin = pi
															promote_bind_var = strings.clone(bvn, context.temp_allocator)
														}
													}
													im.Separator()
												}
												any_opt := false
												if ip.pin_type == .Entity {
													any_opt = true
													if im.MenuItem("This.Entity (Current Entity)", nil, ip.bound_expr == "self" || ip.bound_expr == "hot.self()") {
														vs_push_undo()
														_vs_pin_set_bound_expr(ip, "self")
														_vs.dirty_unbaked = true
													}
												}
												// 1. Enclosing Procedure / Event Parameters in Scope
												if n.owner_proc != "" {
													if owner_en := engine.vg_find_custom_proc_node(&_vs.graph, n.owner_proc); owner_en != nil {
														for oi in 2 ..< len(owner_en.outputs) {
															ep := owner_en.outputs[oi]
															if ep.pin_type != ip.pin_type || engine.vg_pin_container_kind(ep) != engine.vg_pin_container_kind(ip^) do continue
															// Value params cannot bind to `By_Reference` (`^T`) pins (Odin params are immutable).
															if ip.pass_mode == .By_Reference && ep.pass_mode != .By_Reference do continue
															if (ip.pin_type == .Struct_Val || ip.pin_type == .Enum_U8 || ip.pin_type == .BitSet_U8 || ip.custom_type_name == "[3]u8" || ep.custom_type_name == "[3]u8") &&
															   ip.custom_type_name != "" && ep.custom_type_name != "" && ip.custom_type_name != ep.custom_type_name {
																continue
															}
															if !any_opt {
																im.TextDisabled("In-Scope Parameters:")
															}
															any_opt = true
															if im.MenuItem(fmt.ctprintf("Param: %s (%s)##bp_prm_%d", ep.name, engine.vg_pin_odin_type(ep.pin_type, ep.is_array), oi), nil, ip.bound_expr == ep.name) {
																vs_push_undo()
																_vs_pin_set_bound_expr(ip, ep.name)
																_vs.dirty_unbaked = true
															}
														}
													}
												}
												// 2. Compatible `This.<PrimaryStruct>.<field>` & nested struct / bit_field members!
												for vv in _vs.graph.variables {
													if engine.vg_pin_can_bind_var(ip^, vv) {
														any_opt = true
														st_expr := fmt.tprintf("st.%s", vv.name)
														if im.MenuItem(fmt.ctprintf("This.%s.%s  (%s)", primary_st_nm, vv.name, engine.vg_pin_odin_type(vv.pin_type, vv.is_array)), nil, ip.bound_expr == st_expr) {
															vs_push_undo()
															_vs_pin_set_bound_expr(ip, st_expr)
															_vs.dirty_unbaked = true
														}
													} else if vv.pin_type == .Struct_Val && vv.custom_type_name != "" && engine.vg_resolve_container_kind(vv) == .Single {
														// Check nested struct fields (flattened via `vg_struct_layout` so `using_parent_name` fields are offered cleanly too)
														if engine.vg_find_struct_decl(&_vs.graph, vv.custom_type_name) != nil {
															fl_q, _, _ := engine.vg_struct_layout(&_vs.graph, vv.custom_type_name, context.temp_allocator)
															for sf in fl_q {
																if ip.pass_mode == .By_Reference && sf.bit_width > 0 do continue
																if sf.pin_type != ip.pin_type || sf.container_kind != engine.vg_pin_container_kind(ip^) do continue
																if (ip.pin_type == .Struct_Val || ip.pin_type == .Enum_U8 || ip.pin_type == .BitSet_U8 || ip.custom_type_name == "[3]u8" || sf.custom_type == "[3]u8") &&
																   ip.custom_type_name != "" && sf.custom_type != "" && ip.custom_type_name != sf.custom_type {
																	continue
																}
																any_opt = true
																sub_expr := fmt.tprintf("st.%s.%s", vv.name, sf.name)
																if im.MenuItem(fmt.ctprintf("This.%s.%s.%s  (%s)", vv.custom_type_name, vv.name, sf.name, engine.vg_pin_odin_type(sf.pin_type, sf.container_kind != .Single)), nil, ip.bound_expr == sub_expr) {
																	vs_push_undo()
																	_vs_pin_set_bound_expr(ip, sub_expr)
																	_vs.dirty_unbaked = true
																}
															}
														}
														// Check nested `bit_field` members (`bool`/`b8..b64`, integer widths, or enums; value-pass single pins only)
														if ip.pass_mode != .By_Reference && engine.vg_pin_container_kind(ip^) == .Single {
															for &bf in _vs.graph.bit_fields {
																if bf.name != vv.custom_type_name do continue
																for bm in bf.fields {
																	bm_pt, bm_ct := engine.vg_bitfield_member_pin_type(&_vs.graph, bm.type_name)
																	is_match := false
																	if bm_pt == .Bool {
																		is_match = ip.pin_type == .Bool
																	} else if bm_pt == .Enum_U8 {
																		is_match = ip.pin_type == .Enum_U8 && (ip.custom_type_name == "" || ip.custom_type_name == bm_ct)
																	} else {
																		is_match = ip.pin_type == .Int || ip.pin_type == .Int64 || ip.pin_type == .U8 || ip.pin_type == .U16 || ip.pin_type == .U32 || ip.pin_type == .U64 || ip.pin_type == .I8 || ip.pin_type == .I16 || ip.pin_type == .Float || ip.pin_type == .F64
																	}
																	if !is_match do continue
																	any_opt = true
																	bf_expr := fmt.tprintf("st.%s.%s", vv.name, bm.name)
																	if im.MenuItem(fmt.ctprintf("This.%s.%s  (%s | %db)", bf.name, bm.name, bm.type_name, bm.bit_width), nil, ip.bound_expr == bf_expr) {
																		vs_push_undo()
																		_vs_pin_set_bound_expr(ip, bf_expr)
																		_vs.dirty_unbaked = true
																	}
																}
															}
														}
													}
												}
												if !any_opt {
													im.TextDisabled("(No matching fields in scope yet)")
												}
												// 3. One-click Promote Pin -> New Field on `This.<PrimaryStruct>`!
												if ip.pin_type != .Entity && ip.pin_type != .Exec && ip.pin_type != .Delegate && ip.custom_type_name != "[3]u8" {
													im.Separator()
													prom_base := sanitize_odin_ident(ip.name != "" ? ip.name : "value", context.temp_allocator)
													if prom_base == "" do prom_base = "value"
													if im.MenuItem(fmt.ctprintf("%s + Promote to This.%s.%s", icons.ICON_MD_ADD, primary_st_nm, prom_base)) {
														vs_push_undo()
														prev_a := context.allocator
														context.allocator = runtime.default_allocator()
														cand := prom_base
														for sfx := 2; engine.vg_find_var_index(&_vs.graph, cand) >= 0 && sfx < 1000; sfx += 1 {
															cand = fmt.tprintf("%s_%d", prom_base, sfx)
														}
														append(&_vs.graph.variables, engine.VG_Var_Decl{
															name              = strings.clone(cand),
															pin_type          = ip.pin_type,
															is_array          = ip.is_array,
															container_kind    = engine.vg_pin_container_kind(ip^),
															custom_type_name  = ip.custom_type_name != "" ? strings.clone(ip.custom_type_name) : "",
															default_bool      = ip.default_bool,
															default_int       = ip.default_int,
															default_i64       = ip.default_i64,
															default_u64       = ip.default_u64,
															default_f32       = ip.default_f32,
															default_f64       = ip.default_f64,
															default_vec2      = ip.default_vec2,
															default_vec3      = ip.default_vec3,
															default_vec4      = ip.default_vec4,
															default_str       = ip.default_str != "" ? strings.clone(ip.default_str) : "",
															instance_editable = true,
														})
														engine.vg_pin_set_bound_expr(ip, fmt.tprintf("st.%s", cand))
														context.allocator = prev_a
														_vs.dirty_unbaked = true
														_sync_ide_blueprint_context()
													}
												}
												im.EndPopup()
											}
										}
										row_center_y = nc.canvas_bp_node_pin_row_end(&b, &pin_row)
									}

									if pi < len(n.inputs) {
										_record_pin_row_y(n.uid, pi, false, b.rmin.y, row_center_y, zm)
									}
									if pi < len(n.outputs) {
										_record_pin_row_y(n.uid, pi, true, b.rmin.y, row_center_y, zm)
									}
								}

								// Inline `+ Param` quick input right on Custom Event nodes (type `b: f32` OR bare name + visual Type picker!)
								if n.kind == .Custom_Proc_Entry {
									if _vs.inline_param_open_uid == n.uid {
										if _vs.inline_param_type <= 0 do _vs.inline_param_type = i32(hot.Hot_Pin_Type.Float)
										im.SetNextItemWidth(max(106.0 * zm, b.visual_inner_w - 118.0 * zm))
										if _vs.inline_param_focus {
											im.SetKeyboardFocusHere()
											_vs.inline_param_focus = false
										}
										submitted := im.InputTextWithHint(
											fmt.ctprintf("##ce_inl_p_%d", n.uid),
											"name or b: f32",
											cstring(raw_data(_vs.inline_param_buf[:])),
											len(_vs.inline_param_buf),
											{.EnterReturnsTrue},
										)
										im.SameLine(0, 3.0 * zm)
										_draw_pin_type_combo(fmt.ctprintf("##ce_inl_pt_%d", n.uid), &_vs.inline_param_type, 68.0 * zm)
										im.SameLine(0, 3.0 * zm)
										if im.SmallButton(fmt.ctprintf("+##ce_inl_add_%d", n.uid)) || submitted {
											if _try_add_custom_event_param_with_fallback(n.uid, widgets.buf_str(_vs.inline_param_buf[:]), hot.Hot_Pin_Type(_vs.inline_param_type)) {
												_vs.inline_param_buf[0] = 0
												_vs.inline_param_open_uid = 0
											}
										}
										im.SameLine(0, 2.0 * zm)
										if im.SmallButton(fmt.ctprintf("%s##ce_inl_cls_%d", icons.ICON_MD_CLOSE, n.uid)) || im.IsKeyPressed(.Escape, false) {
											_vs.inline_param_open_uid = 0
										}
										nc.canvas_bp_node_note_body_width(&b, 232.0 * zm)
									} else {
										add_p_lbl := fmt.ctprintf("+ Param##ce_open_p_%d", n.uid)
										im.PushStyleColorImVec4(.Button, thm.with_alpha(col, 0.18))
										im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(col, 0.34))
										im.PushStyleColorImVec4(.Text, p.text_secondary)
										if im.SmallButton(add_p_lbl) {
											_vs.inline_param_open_uid = n.uid
											_vs.inline_param_focus    = true
											_vs.inline_param_buf[0]   = 0
											if _vs.inline_param_type <= 0 do _vs.inline_param_type = i32(hot.Hot_Pin_Type.Float)
										}
										im.PopStyleColor(3)
										if im.IsItemHovered() {
											im.SetTooltip("Add a parameter (type `b: f32`, `pos: [3]f32`, OR pick a type visually)")
										}
									}
								}

								if is_miss_var {
									nc.canvas_bp_node_text(&b, fmt.ctprintf("%s Missing var: '%s'", icons.ICON_MD_ERROR, miss_vn != "" ? miss_vn : "<none>"), p.status_error)
								}

								// Inline Interactive BP_Node Controls (using zoom-safe `nc.canvas_bp_node_text`)
								#partial switch n.kind {
								case .Bind_Input_Action:
									nc.canvas_bp_node_param(&b, "Action")
									if act, ok := _pick_action_combo(fmt.ctprintf("##inl_act_%d", n.uid), n.action_name, all_actions); ok {
										vs_push_undo()
										_vs_replace_str(&n.action_name, act)
										_vs_replace_str(&n.title, fmt.tprintf("Bind Input Action (%s)", act))
										_vs.dirty_unbaked = true
									}

									edge_lbls := [4]cstring{"Pressed", "Released", "Both", "Held"}
									edge_i    := i32(n.trigger_edge)
									nc.canvas_bp_node_param(&b, "Trigger Edge")
									if im.ComboChar(fmt.ctprintf("##inl_edge_%d", n.uid), &edge_i, raw_data(edge_lbls[:]), 4) {
										vs_push_undo()
										n.trigger_edge    = hot.Hot_Trigger_Edge(edge_i)
										_vs.dirty_unbaked = true
									}

									_draw_inline_priority_param(&b, &n, fmt.ctprintf("##inl_pri_%d", n.uid))
									_draw_inline_bool_field(fmt.ctprintf("Consume Input##inl_con_%d", n.uid), &n.consume_input)
									_draw_inline_target_proc_combo(&b, &n, &create_evt_for_uid)

								case .Unbind_Input_Action:
									nc.canvas_bp_node_param(&b, "Unbind Action")
									if act, ok := _pick_action_combo(fmt.ctprintf("##inl_uact_%d", n.uid), n.action_name, all_actions); ok {
										vs_push_undo()
										_vs_replace_str(&n.action_name, act)
										_vs_replace_str(&n.title, fmt.tprintf("Unbind Input Action (%s)", act))
										_vs.dirty_unbaked = true
									}

								case .Make_Array:
									cur_et := n.target_var_or_type != "" ? n.target_var_or_type : "f32"
									nc.canvas_bp_node_param(&b, "Element Type")
									elem_types := [?]string{"f32", "i32", "bool", "string", "[2]f32", "[3]f32", "[4]f32", "hot.Hot_Input_Desc"}
									if im.BeginCombo(fmt.ctprintf("##inl_maet_%d", n.uid), fmt.ctprintf("%s", cur_et)) {
										for et_opt in elem_types {
											if im.Selectable(fmt.ctprintf("%s", et_opt), cur_et == et_opt) {
												_apply_make_array_elem_type(&n, et_opt)
												cur_et = n.target_var_or_type != "" ? n.target_var_or_type : "f32"
											}
										}
										for sd in _vs.graph.structs {
											if sd.name != "" && im.Selectable(fmt.ctprintf("%s", sd.name), cur_et == sd.name) {
												_apply_make_array_elem_type(&n, sd.name)
												cur_et = n.target_var_or_type != "" ? n.target_var_or_type : "f32"
											}
										}
										im.EndCombo()
									}
									if cur_et == "hot.Hot_Input_Desc" || cur_et == "Hot_Input_Desc" {
										for &ip, ri in n.inputs {
											act_s, tp_s, ed_v, pri_v, msk_v, pt_v := engine.vg_parse_input_desc_row(ip.default_str)
											row_dirty := false
											nc.canvas_bp_node_param(&b, fmt.ctprintf("[%d]", ri))
											im.SetNextItemWidth(76)
											if picked_act, ok := _pick_action_combo(fmt.ctprintf("##ma_act_%d_%d", n.uid, ri), act_s, all_actions, "Action"); ok {
												act_s = picked_act
												row_dirty = true
											}
											im.SameLine(0, 3)
											im.SetNextItemWidth(92)
											if im.BeginCombo(fmt.ctprintf("##ma_tp_%d_%d", n.uid, ri), fmt.ctprintf("%s", tp_s != "" ? tp_s : "Event")) {
												for cn in _vs.graph.nodes {
													if cn.kind == .Custom_Proc_Entry && cn.inline_parent_uid == 0 && cn.hot_proc_target != "" {
														if im.Selectable(fmt.ctprintf("%s", cn.hot_proc_target), tp_s == cn.hot_proc_target) {
															tp_s = cn.hot_proc_target
															row_dirty = true
														}
													}
												}
												im.EndCombo()
											}
											im.SameLine(0, 3)
											im.SetNextItemWidth(34)
											pri_i := i32(pri_v)
											if im.DragInt(fmt.ctprintf("##ma_pri_%d_%d", n.uid, ri), &pri_i, 0.25, 0, 63) {
												pri_v = u8(clamp(pri_i, 0, 63))
												row_dirty = true
											}
											if row_dirty {
												vs_push_undo()
												msk_expr_keep := strings.clone(engine.vg_parse_input_desc_row_mask_expr(ip.default_str), context.temp_allocator)
												prev_a := context.allocator
												context.allocator = runtime.default_allocator()
												new_row := engine.vg_format_input_desc_row(act_s, tp_s, ed_v, pri_v, msk_v, pt_v, runtime.default_allocator(), mask_expr = msk_expr_keep)
												if ip.default_str != "" do delete(ip.default_str)
												ip.default_str = new_row
												context.allocator = prev_a
												_vs.dirty_unbaked = true
											}
										}
									}
									if im.SmallButton(fmt.ctprintf("+ Element##ma_add_%d", n.uid)) {
										vs_push_undo()
										prev_a := context.allocator
										context.allocator = runtime.default_allocator()
										engine.vg_make_array_add_element(&_vs.graph, &n)
										context.allocator = prev_a
										_vs.dirty_unbaked = true
									}
									if len(n.inputs) > 0 {
										im.SameLine(0, 4)
										if im.SmallButton(fmt.ctprintf("- Last##ma_rem_%d", n.uid)) {
											vs_push_undo()
											prev_a := context.allocator
											context.allocator = runtime.default_allocator()
											engine.vg_make_array_remove_element(&_vs.graph, &n, len(n.inputs) - 1)
											context.allocator = prev_a
											_vs.dirty_unbaked = true
										}
									}

								case .Bind_Input_Vector:
									chan_lbls := [2]cstring{"Move [2]f32", "Look [2]f32"}
									chan_i: i32 = n.is_look_vector ? 1 : 0
									nc.canvas_bp_node_param(&b, "Channel")
									if im.ComboChar(fmt.ctprintf("##inl_vch_%d", n.uid), &chan_i, raw_data(chan_lbls[:]), 2) {
										vs_push_undo()
										n.is_look_vector = chan_i == 1
										_vs_replace_str(&n.title, fmt.tprintf("Bind Input Vector (%s)", n.is_look_vector ? "Look" : "Move"))
										_vs.dirty_unbaked = true
									}
									_draw_inline_priority_param(&b, &n, fmt.ctprintf("##inl_vpri_%d", n.uid))
									_draw_inline_target_proc_combo(&b, &n, &create_evt_for_uid)

								case .Bind_Debug_Key:
									nc.canvas_bp_node_param(&b, "Debug Key")
									if im.BeginCombo(fmt.ctprintf("##inl_dk_%d", n.uid), _debug_key_label(n.debug_key_code)) {
										for preset in _DEBUG_KEY_PRESETS {
											if im.Selectable(preset.label, n.debug_key_code == preset.code) {
												vs_push_undo()
												n.debug_key_code = preset.code
												_vs_replace_str(&n.title, fmt.tprintf("[DEV] Bind Debug Key (%s)", string(preset.label)))
												_vs.dirty_unbaked = true
											}
										}
										im.EndCombo()
									}
									_draw_inline_priority_param(&b, &n, fmt.ctprintf("##inl_dkpri_%d", n.uid))
									_draw_inline_target_proc_combo(&b, &n, &create_evt_for_uid)

								case .Delegate_Bind:
									nc.canvas_bp_node_text(&b, fmt.ctprintf("  Delegate: %s %s", icons.ICON_MD_DIAMOND, n.delegate_name), thm.studio_pin_color(.Delegate))
									_draw_inline_target_proc_combo(&b, &n, &create_evt_for_uid)

								case .Delegate_Unbind, .Delegate_Broadcast:
									nc.canvas_bp_node_text(&b, fmt.ctprintf("  Delegate: %s %s", icons.ICON_MD_DIAMOND, n.delegate_name), thm.studio_pin_color(.Delegate))

								case .Call_Blueprint_Proc:
									nc.canvas_bp_node_text(&b, fmt.ctprintf("  Call: %s %s()", icons.ICON_MD_DIAMOND, n.hot_proc_target), st.sig_call_fg)
									_draw_inline_target_proc_combo(&b, &n, &create_evt_for_uid)
									if n.hot_proc_target != "" && engine.vg_find_local_proc_node(&_vs.graph, n.hot_proc_target) != nil {
										if n.inline_expanded && n.inline_tether_origin_uid != 0 {
											if im.SmallButton(fmt.ctprintf("%s Collapse Bubble##cbp_col_%d", icons.ICON_MD_CLOSE_FULLSCREEN, n.uid)) {
												collapse_bubble_uid = n.uid
											}
										} else {
											if im.SmallButton(fmt.ctprintf("%s Expand Inline##cbp_exp_%d", icons.ICON_MD_OPEN_IN_FULL, n.uid)) {
												expand_fn_uid        = n.uid
												expand_prefer_pocket = io.KeyShift
											}
											widgets.tooltip("Expand this procedure inline as a nested Comment Bubble (Shift+Click: expand into Free-Space Pocket with tether wire)")
										}
									}

								case .Call_Proc:
									if n.call_import_alias == "" {
										tgt_p := n.hot_proc_target != "" ? n.hot_proc_target : n.title
										if tgt_p != "" && engine.vg_find_local_proc_node(&_vs.graph, tgt_p) != nil {
											if n.inline_expanded && n.inline_tether_origin_uid != 0 {
												if im.SmallButton(fmt.ctprintf("%s Collapse Bubble##lcp_col_%d", icons.ICON_MD_CLOSE_FULLSCREEN, n.uid)) {
													collapse_bubble_uid = n.uid
												}
											} else {
												if im.SmallButton(fmt.ctprintf("%s Expand Inline##lcp_exp_%d", icons.ICON_MD_OPEN_IN_FULL, n.uid)) {
													expand_fn_uid        = n.uid
													expand_prefer_pocket = io.KeyShift
												}
												widgets.tooltip("Recursively expand local procedure inline inside a nested Comment Bubble (Shift+Click: expand into Free-Space Pocket with tether wire)")
											}
										}
									}

								case .Sequence:
									add_lbl := fmt.ctprintf("+ Add Pin##seq_add_%d", n.uid)
									nc.canvas_bp_node_note_body_width(&b, im.CalcTextSize(add_lbl).x + 24.0 * zm)
									if im.SmallButton(add_lbl) {
										vs_push_undo()
										prev_a := context.allocator
										context.allocator = _vs_alloc()
										engine.vg_sequence_add_pin(&n)
										context.allocator = prev_a
										_vs.dirty_unbaked = true
									}

								case .Math_Float:
									op_names := [6]cstring{"Add (A + B)", "Sub (A - B)", "Mul (A * B)", "Div (A / B)", "Sin Wave", "Exp Damp"}
									op_idx := i32(n.math_op)
									nc.canvas_bp_node_param(&b, "Math Op")
									if im.ComboChar("##mop", &op_idx, raw_data(op_names[:]), 6) {
										vs_push_undo()
										n.math_op = engine.VG_Math_Op(op_idx)
										_vs.dirty_unbaked = true
									}

								case .Set_Time_Scale:
									_draw_inline_bool_field("Per-Object TimeScale##ts_mode", &n.per_object_ts)
									_draw_inline_pin_f32_param(&b, &n, 1, "Time Scale", "##ts_val", 0, 0.0, 2.0, "%.2fx")

								case .Anim_Blend_Layered:
									_draw_inline_pin_f32_param(&b, &n, 2, "Layer Alpha", "##an_alpha", 0, 0.0, 1.0, "%.2f")

								case .VFX_Emitter_Spawn:
									_draw_inline_pin_f32_param(&b, &n, 1, "Spawn Rate", "##vfx_rate", 1.0, 0.0, 5000.0, "%.1f /s", is_drag = true)

								case .VFX_GPU_Curl_Force:
									nc.canvas_bp_node_text(&b, fmt.ctprintf("  %s On-GPU / SIMD Curl Field", icons.ICON_MD_BLUR_ON), st.node_meta_fg)

								case .For_Loop:
									mode_tag := "Range ..="
									switch n.for_mode {
									case .Range_Inclusive: mode_tag = "Range ..="
									case .Range_Half_Open: mode_tag = "Range ..<"
									case .For_In_Value:    mode_tag = "for elem in"
									case .For_In_Ref:      mode_tag = "for &elem in"
									case .Condition:       mode_tag = "for cond"
									}
									nc.canvas_bp_node_text(&b, fmt.ctprintf("  %s %s", mode_tag, n.target_var_or_type), st.node_meta_fg)
									rev_i := n.loop_reverse
									if im.Checkbox(fmt.ctprintf("#reverse##inl_rev_%d", n.uid), &rev_i) {
										vs_push_undo()
										n.loop_reverse    = rev_i
										_vs.dirty_unbaked = true
									}

								case .Array_Op, .BitSet_Op, .Switch_Value, .Make_Struct, .Break_Struct:
									if n.target_var_or_type != "" {
										nc.canvas_bp_node_text(&b, fmt.ctprintf("  Target: %s", n.target_var_or_type), st.node_meta_fg)
									}

								case .Math_Expr:
									expr_buf: [256]byte
									cur_expr := n.math_expr != "" ? n.math_expr : "a + b"
									ncp := min(len(cur_expr), len(expr_buf) - 1)
									if ncp > 0 do copy(expr_buf[:ncp], cur_expr[:ncp])
									expr_buf[ncp] = 0
									desired_box_w := clamp(im.CalcTextSize(fmt.ctprintf("%s", cur_expr)).x + 22.0 * zm, 76.0 * zm, 340.0 * zm)
									expr_lbl_w := max(b.label_col_w_screen, im.CalcTextSize("Expr").x + 10.0 * zm)
									nc.canvas_bp_node_note_body_width(&b, expr_lbl_w + desired_box_w)
									_ = nc.canvas_bp_node_param(&b, "Expr")
									max_safe_box_w := max(b.visual_inner_w - expr_lbl_w, 48.0 * zm)
									im.SetNextItemWidth(min(desired_box_w, max_safe_box_w))
									if im.InputText(fmt.ctprintf("##mexpr_%d", n.uid), cstring(&expr_buf[0]), len(expr_buf)) {
										vs_push_undo()
										_, old_card_w := engine.vg_math_expr_layout_metrics(cur_expr)
										prev_a := context.allocator
										context.allocator = runtime.default_allocator()
										if n.math_expr != "" do delete(n.math_expr)
										n.math_expr = strings.clone(string(cstring(&expr_buf[0])))
										engine.vg_sync_math_expr_pins(&_vs.graph, &n)
										context.allocator = prev_a
										_, new_card_w := engine.vg_math_expr_layout_metrics(n.math_expr)
										vs_nudge_siblings_after_node_grow(&_vs.graph, n.uid, old_card_w, new_card_w)
										_vs.dirty_unbaked = true
										cur_expr = n.math_expr
									}
									if im.IsItemHovered() {
										plain_en := engine.vg_math_expr_describe_plain_english(cur_expr, context.temp_allocator)
										widgets.tooltip(fmt.ctprintf(
											"%s\n\nWildcard Odin Expression — free names become input pins that adopt any wired type.\nOperators:  == equals  |  != not equal  |  < > <= >= compare  |  && and  |  || or  |  ! not",
											plain_en,
										))
									}

									// Compact clickable Odin operator chips (teaches real Odin syntax to non-coders!)
									_Op_Chip :: struct { lbl, ins, tip: cstring }
									op_chips := [?]_Op_Chip{
										{"==", " == ", "Equals (==): true when left and right values match"},
										{"!=", " != ", "Not Equal (!=): true when left and right values differ"},
										{"<",  " < ",  "Less Than (<): true when left is smaller than right"},
										{">",  " > ",  "Greater Than (>): true when left is larger than right"},
										{"&&", " && ", "AND (&&): true only when BOTH sides are true"},
										{"||", " || ", "OR (||): true when EITHER side is true"},
										{"!",  "!",    "NOT (!): flips true to false, or false to true"},
									}
									im.PushStyleVarImVec2(.FramePadding, {3.0 * zm, 1.0 * zm})
									im.PushStyleVarImVec2(.ItemSpacing, {2.5 * zm, 2.0 * zm})
									im.PushStyleColorImVec4(.Button, thm.with_alpha(p.bg_elevated, 0.90))
									for chip, ci in op_chips {
										if ci > 0 do im.SameLine()
										if im.SmallButton(fmt.ctprintf("%s##mopc_%d_%d", chip.lbl, n.uid, ci)) {
											vs_push_undo()
											_, old_card_w := engine.vg_math_expr_layout_metrics(cur_expr)
											prev_a := context.allocator
											context.allocator = runtime.default_allocator()
											trimmed_cur := strings.trim_right_space(cur_expr)
											next_expr := fmt.tprintf("%s%s", trimmed_cur, string(chip.ins))
											if n.math_expr != "" do delete(n.math_expr)
											n.math_expr = strings.clone(next_expr)
											engine.vg_sync_math_expr_pins(&_vs.graph, &n)
											context.allocator = prev_a
											_, new_card_w := engine.vg_math_expr_layout_metrics(n.math_expr)
											vs_nudge_siblings_after_node_grow(&_vs.graph, n.uid, old_card_w, new_card_w)
											_vs.dirty_unbaked = true
											cur_expr = n.math_expr
										}
										widgets.tooltip(chip.tip)
									}
									im.PopStyleColor()
									im.PopStyleVar(2)

									// Friendly beginner mistake hint (`a = b`, `and`, `or`, `not`, `if ...`) + 1-click Fix
									if has_h, h_msg, h_fix := engine.vg_math_expr_lint_beginner_syntax(cur_expr, context.temp_allocator); has_h {
										im.PushStyleColorImVec4(.Button, thm.with_alpha(p.status_warning, 0.28))
										im.PushStyleColorImVec4(.Text, p.status_warning)
										if im.SmallButton(fmt.ctprintf("%s Fix -> %s##mfix_%d", icons.ICON_MD_BOLT, h_fix, n.uid)) {
											vs_push_undo()
											prev_a := context.allocator
											context.allocator = runtime.default_allocator()
											if n.math_expr != "" do delete(n.math_expr)
											n.math_expr = strings.clone(h_fix)
											engine.vg_sync_math_expr_pins(&_vs.graph, &n)
											context.allocator = prev_a
											_vs.dirty_unbaked = true
										}
										im.PopStyleColor(2)
										widgets.tooltip(fmt.ctprintf("%s\nClick to convert to valid Odin: `%s`", h_msg, h_fix))
									}

								case .Odin_Function_Node:
									can_be_pure := engine.vg_infer_odin_body_is_pure(n.odin_body, n.inputs[:], n.outputs[:])
									pure_lbl := n.is_pure \
										? fmt.ctprintf("%s Pure (No Exec)##pure_tog_%d", icons.ICON_MD_FUNCTIONS, n.uid) \
										: fmt.ctprintf("%s Exec Mode##pure_tog_%d", icons.ICON_MD_PLAY_ARROW, n.uid)
									if n.is_pure {
										im.PushStyleColorImVec4(.Button, thm.with_alpha(p.status_success, 0.28))
									}
									if im.SmallButton(pure_lbl) {
										vs_push_undo()
										prev_a := context.allocator
										context.allocator = runtime.default_allocator()
										engine.vg_set_odin_node_pure(&_vs.graph, &n, !n.is_pure)
										context.allocator = prev_a
										_vs.dirty_unbaked = true
									}
									if n.is_pure {
										im.PopStyleColor()
									}
									widgets.tooltip(n.is_pure \
										? "Pure Function (exec-less, evaluated on-demand on the Bytecode VM). Click to restore Exec pins." \
										: (can_be_pure \
											? "Side-effect-free body detected! Click to switch to Pure Function (removes white Exec pins)." \
											: "Exec Mode (runs in execution flow). Remove `^Ref` pins & side effects to enable Pure mode."))

									// Sleek muted Odin Body Preview well (replaces loud uppercase purple label)
									nc.canvas_bp_node_section(&b, "Odin Body")
									lines := strings.split_lines(n.odin_body, context.temp_allocator)
									for li in 0 ..< min(len(lines), 3) {
										nc.canvas_bp_node_text(&b, fmt.ctprintf("  %s", lines[li]), st.node_code_preview_fg)
									}
									is_inline_stmt := engine.vg_is_inline_odin_stmt_node(&n)
									btn_lbl := fmt.ctprintf("%s Edit Code##ed_%d", icons.ICON_MD_CODE, n.uid)
									if is_inline_stmt {
										nc.canvas_bp_node_note_body_width(&b, im.CalcTextSize(btn_lbl).x + 28.0 * zm)
										if im.Button(btn_lbl, {max(b.visual_inner_w, 96.0), 0}) {
											_vs.selected_node_uid = n.uid
											_vs.selected_var_idx  = -1
											_open_odin_node_in_popup_ide(&n)
										}
									} else {
										is_pocket_open := n.inline_expanded && n.inline_tether_origin_uid != 0
										exp_lbl := is_pocket_open \
											? fmt.ctprintf("%s Collapse Pocket##exp_%d", icons.ICON_MD_CLOSE_FULLSCREEN, n.uid) \
											: fmt.ctprintf("%s Expand Inline##exp_%d", icons.ICON_MD_OPEN_IN_FULL, n.uid)
										nc.canvas_bp_node_note_body_width(&b, im.CalcTextSize(btn_lbl).x + im.CalcTextSize(exp_lbl).x + 36.0 * zm)
										half_w := max((b.visual_inner_w - 6.0 * zm) * 0.5, 64.0)
										if im.Button(btn_lbl, {half_w, 0}) {
											_vs.selected_node_uid = n.uid
											_vs.selected_var_idx  = -1
											_open_odin_node_in_popup_ide(&n)
										}
										im.SameLine(0, 6.0 * zm)
										if im.Button(exp_lbl, {half_w, 0}) {
											if is_pocket_open {
												collapse_bubble_uid = n.uid
											} else {
												expand_fn_uid        = n.uid
												expand_prefer_pocket = io.KeyShift
											}
										}
										widgets.tooltip(is_pocket_open \
											? "Collapse this Free-Space Pocket Comment Bubble back into this compact node." \
											: "Lift this procedure's Odin body into real visual nodes inside a collapsible in-place Comment Bubble (Shift+Click: place in Free-Space Pocket with tether wire).")
									}
								}
							} else {
								// Collapsed node: anchor all input/output wires & sockets cleanly onto the header bar center!
								hdr_mid_y := b.rmin.y + nc.NODE_HEADER_H * 0.5 * zm
								for ipi in 0 ..< len(n.inputs)  do _record_pin_row_y(n.uid, ipi, false, b.rmin.y, hdr_mid_y, zm)
								for opi in 0 ..< len(n.outputs) do _record_pin_row_y(n.uid, opi, true,  b.rmin.y, hdr_mid_y, zm)
							}

							// Unreal-Style Header Double-Click:
							// - Double-click directly on a Custom Event / Odin Function Node TITLE -> Inline Rename!
							// - Double-click elsewhere on header or click `</>` -> Sub-Graph Drill-In / Code Popup!
							if b.double_clicked_title && !b.clicked_code && (n.kind == .Custom_Proc_Entry || n.kind == .Odin_Function_Node) {
								_vs.selected_node_uid = n.uid
								_vs.selected_var_idx  = -1
								_ = vs_start_inline_rename_for_node(n.uid)
							} else if b.clicked_code || b.double_clicked_header {
								_vs.selected_node_uid = n.uid
								_vs.selected_var_idx  = -1
								if n.kind == .Odin_Function_Node {
									if _vs.view_mode != .Split_Graph_And_Fn {
										_open_odin_node_in_popup_ide(&n)
									}
								} else if n.kind == .Call_Hot_Proc && n.hot_proc_target != "" {
									if z1_line := _find_bodin_proc_line(n.hot_proc_target); z1_line > 0 {
										_jump_to_bodin_line(z1_line)
									} else {
										src_file := "haati/hot_scripts/builtin_hot_scripts.odin"
										proc_nm  := n.hot_proc_target
										if sm, ok := engine.hot_proc_find_sig_meta(n.hot_proc_target); ok && sm.source_proc_name != "" {
											proc_nm = sm.source_proc_name
										}
										if he, hok := cs.resolve_hot_proc_info(n.hot_proc_target); hok && he.source_file != "" {
											src_file = he.source_file
										} else if he2, hok2 := cs.resolve_hot_proc_info(proc_nm); hok2 && he2.source_file != "" {
											src_file = he2.source_file
										}
										cs.open_scoped_proc_popup(n.hot_proc_target, src_file, proc_nm, _clone_readonly_proc_to_bodin_cb, nil)
									}
								} else if n.kind == .Custom_Proc_Entry && n.hot_proc_target != "" {
									_navigate_to_subgraph(n.hot_proc_target)
								} else if n.kind == .Bind_Input_Action || n.kind == .Bind_Input_Vector || n.kind == .Bind_Debug_Key || n.kind == .Delegate_Bind || n.kind == .Call_Blueprint_Proc || n.kind == .EQS_Run_Query {
									tgt := n.hot_proc_target
									del_pin := n.kind == .EQS_Run_Query ? 5 : 1
									for w in _vs.graph.wires {
										if w.to_uid == n.uid && w.to_pin == del_pin {
											if sp := engine.vg_find_node(&_vs.graph, w.from_uid); sp != nil && sp.kind == .Custom_Proc_Entry {
												tgt = sp.hot_proc_target
											}
											break
										}
									}
									if tgt != "" && engine.vg_find_custom_proc_node(&_vs.graph, tgt) != nil {
										_navigate_to_subgraph(tgt)
									}
								} else {
									snippet := format_builtin_node_readonly_odin(&n, &_vs.graph, context.temp_allocator)
									cs.open_readonly_snippet_popup(n.title, snippet, _clone_builtin_snippet_as_odin_node_cb, nil)
								}
							}

							nc.canvas_bp_node_end(&b)

							// Hit-test node card rect & highlight runtime loop-fuse / compile / syntax error borders!
							card_sz_c := nc.canvas_get_node_size(&_vs.canvas, ni, {min_card_w, 90.0})
							card_min  := nc.canvas_to_screen(&_vs.canvas, npos)
							card_max  := card_min + card_sz_c * zm
							if (n.kind == .Custom_Proc_Entry || n.kind == .Odin_Function_Node) && _vs.proc_rename_uid == n.uid {
								_draw_stylized_inline_proc_rename_overlay(&n, card_min, card_sz_c.x * zm, nc.BP_NODE_HEADER_H * zm, zm)
							}
							if (dbg_bb != nil && dbg_bb.loop_fuse_tripped_uid == n.uid) || _vs_node_has_error(&n, hot_st_cv, hot_stderr_cv) {
								im.DrawList_AddRect(dl, card_min - {3, 3}, card_max + {3, 3}, im.GetColorU32ImVec4(p.status_error), 6.0 * zm, 3.0 * zm)
							}
							if canvas_hovered && !_vs.dragging_wire && !im.IsMouseDown(.Left) &&
							   io.MousePos.x >= card_min.x && io.MousePos.x <= card_max.x &&
							   io.MousePos.y >= card_min.y && io.MousePos.y <= card_max.y {
								hovered_doc_uid  = n.uid
								hovered_doc_txt  = _resolve_node_doc_tooltip(&n, context.temp_allocator)
								hovered_hdr_drag = b.header_drag_hovered
							}

							for ip, ipi in n.inputs {
								sp := _pin_pos_in(&n, ipi)
								append(&endpoints, _Pin_Endpoint{node_uid = n.uid, pin_idx = ipi, is_out = false, screen_p = sp, pin_def = ip})
							}
							for op, opi in n.outputs {
								sp := _pin_pos_out(&n, ni, opi)
								append(&endpoints, _Pin_Endpoint{node_uid = n.uid, pin_idx = opi, is_out = true, screen_p = sp, pin_def = op})
							}
						}

						// One-shot post-measure re-layout for freshly expanded bubbles so real rendered ImGui widths
						// (at the user's live UI scale & font) guarantee ZERO card overlaps inside expanded frames!
						if len(_vs.pending_relayout_bubbles) > 0 {
							live_measured := _vs_collect_measured_node_sizes(context.temp_allocator)
							for buid in _vs.pending_relayout_bubbles {
								if hnd := engine.vg_find_node(&_vs.graph, buid); hnd != nil && hnd.inline_expanded {
									b_anchor := hnd.pos
									if hnd.inline_tether_origin_uid != 0 {
										if cur_min, _, ok_b := engine.vg_compute_inline_bubble_bounds(&_vs.graph, buid, live_measured); ok_b {
											b_anchor = cur_min
										}
									}
									_, _, _ = engine.vg_layout_inline_bubble(&_vs.graph, buid, b_anchor, live_measured)
								}
							}
							clear(&_vs.pending_relayout_bubbles)
						}

						multi_moved := false
						for &n, ni in _vs.graph.nodes {
							if _is_node_visible_in_subgraph(&n) && (abs(pos_arr[ni].x - n.pos.x) > 0.001 || abs(pos_arr[ni].y - n.pos.y) > 0.001) {
								multi_moved = true
								break
							}
						}
						if multi_moved {
							if !_vs.drag_undo_armed {
								vs_push_undo()
								_vs.drag_undo_armed = true
							}
							if _vs.pure_odin_mode {
								_vs.layout_cache_dirty       = true
								_vs.layout_cache_dirty_since = im.GetTime()
							} else {
								_vs.dirty_unbaked = true
							}
						}
						for &n, ni in _vs.graph.nodes {
							if _is_node_visible_in_subgraph(&n) {
								n.pos = {pos_arr[ni].x, pos_arr[ni].y}
							}
						}
						if create_evt_for_uid != 0 {
							if dn := engine.vg_find_node(&_vs.graph, create_evt_for_uid); dn != nil {
								_create_and_wire_custom_event_for_node(create_evt_for_uid, 1, {max(dn.pos.x - 320.0, 20.0), dn.pos.y + 180.0})
							}
						}
						if promote_bind_uid != 0 && promote_bind_pin >= 0 && promote_bind_var != "" {
							if dn := engine.vg_find_node(&_vs.graph, promote_bind_uid); dn != nil && promote_bind_pin < len(dn.inputs) {
								vs_push_undo()
								dpos := dn.pos
								downer := dn.owner_proc != "" ? strings.clone(dn.owner_proc, context.temp_allocator) : ""
								prev_a := context.allocator
								context.allocator = runtime.default_allocator()
								engine.vg_pin_set_bound_expr(&dn.inputs[promote_bind_pin], "")
								get_uid := _spawn_graph_node(.Get_Variable, {max(dpos.x - 240.0, 20.0), dpos.y + f32(promote_bind_pin) * 24.0}, promote_bind_var)
								if gn := engine.vg_find_node(&_vs.graph, get_uid); gn != nil && downer != "" {
									if gn.owner_proc != "" do delete(gn.owner_proc)
									gn.owner_proc = strings.clone(downer)
								}
								for wi := len(_vs.graph.wires) - 1; wi >= 0; wi -= 1 {
									if _vs.graph.wires[wi].to_uid == promote_bind_uid && _vs.graph.wires[wi].to_pin == promote_bind_pin {
										ordered_remove(&_vs.graph.wires, wi)
									}
								}
								append(&_vs.graph.wires, engine.VG_Wire{from_uid = get_uid, from_pin = 0, to_uid = promote_bind_uid, to_pin = promote_bind_pin})
								context.allocator = prev_a
								_vs.dirty_unbaked = true
							}
						}
						if create_proc_str_uid != 0 && create_proc_str_pin >= 0 {
							if dn := engine.vg_find_node(&_vs.graph, create_proc_str_uid); dn != nil {
								ev_nm := _next_unique_custom_event_name("On_Custom_Event", context.temp_allocator)
								_ = _spawn_graph_node(.Custom_Proc_Entry, {max(dn.pos.x - 320.0, 20.0), dn.pos.y + 180.0}, ev_nm)
								if dn2 := engine.vg_find_node(&_vs.graph, create_proc_str_uid); dn2 != nil && create_proc_str_pin < len(dn2.inputs) {
									prev_alloc := context.allocator
									context.allocator = runtime.default_allocator()
									if dn2.inputs[create_proc_str_pin].default_str != "" do delete(dn2.inputs[create_proc_str_pin].default_str)
									dn2.inputs[create_proc_str_pin].default_str = strings.clone(ev_nm)
									context.allocator = prev_alloc
									_vs.dirty_unbaked = true
								}
							}
						}

						// Keep `_vs.selected_node_uid` synced with marquee / click selection in `_vs.canvas`
						if _vs.canvas.sel >= 0 && _vs.canvas.sel < len(_vs.graph.nodes) && _is_node_visible_in_subgraph(&_vs.graph.nodes[_vs.canvas.sel]) {
							_vs.selected_node_uid = _vs.graph.nodes[_vs.canvas.sel].uid
						}

						// 3. Pin Hit-Testing & Wire Dragging
						hovered_ep := -1
						best_d: f32 = 13.0 * clamp(zm, 0.45, 2.5)
						for ep, epi in endpoints {
							d := linalg.length(io.MousePos - ep.screen_p)
							if d < best_d {
								best_d     = d
								hovered_ep = epi
							}
						}
						_vs.canvas.suppress_node_drag = hovered_ep >= 0 || _vs.dragging_wire

						// Render Stationary Idle-Delay Tooltip strictly when resting calmly on card background/header
						hovered_doc_unsafe: cstring = nil
						if hovered_doc_uid > 0 {
							if hn := engine.vg_find_node(&_vs.graph, hovered_doc_uid); hn != nil {
								hck := engine.VG_Container_Kind.Single
								hpt := hot.Hot_Pin_Type.Float
								if hn.var_name != "" {
									if hvi := engine.vg_find_var_index(&_vs.graph, hn.var_name); hvi >= 0 {
										hck = engine.vg_resolve_container_kind(_vs.graph.variables[hvi])
										hpt = _vs.graph.variables[hvi].pin_type
									}
								}
								hovered_doc_unsafe = bp_unsafe_tooltip_warning(hpt, hck, false, hn.kind, hn.sub_op)
							}
						}
						if hovered_doc_uid > 0 && hovered_ep < 0 && hovered_doc_txt != "" &&
						   (!im.IsAnyItemHovered() || hovered_hdr_drag) &&
						   !im.IsPopupOpen("", im.PopupFlags_AnyPopup) {
							widgets.tooltip_unchecked_unsafe_delayed(u64(hovered_doc_uid) ~ 0x517cc1b727220a95, fmt.ctprintf("%s", hovered_doc_txt), hovered_doc_unsafe)
						}
						if hovered_ep >= 0 && !_vs.dragging_wire && !im.IsPopupOpen("", im.PopupFlags_AnyPopup) {
							hep := endpoints[hovered_ep]
							hep_ck := engine.vg_pin_container_kind(hep.pin_def)
							hep_unsafe := bp_unsafe_tooltip_warning(hep.pin_def.pin_type, hep_ck, hep.pin_def.pass_mode == .By_Reference)
							tname := hep.pin_def.custom_type_name != "" ? hep.pin_def.custom_type_name : engine.vg_pin_odin_type(hep.pin_def.pin_type, hep.pin_def.is_array)
							if hep_ck == .Slice {
								tname = fmt.tprintf("[]%s", hep.pin_def.custom_type_name != "" ? hep.pin_def.custom_type_name : engine.vg_pin_odin_type(hep.pin_def.pin_type, false))
							}
							if dbg_bb != nil && hep.is_out && hep.pin_def.pin_type != .Exec {
								if lslot, lok := engine.visual_script_get_live_pin_value(dbg_ent, hep.node_uid, hep.pin_idx); lok {
									widgets.tooltip_unchecked_unsafe_delayed(
										(u64(hep.node_uid) << 16) | u64(hep.pin_idx),
										fmt.ctprintf("%s : %s\nLive: %s", hep.pin_def.name, tname, _format_live_slot(lslot)),
										hep_unsafe,
										0.05,
									)
								}
							} else if hep_unsafe != nil {
								widgets.tooltip_unchecked_unsafe_delayed(
									(u64(hep.node_uid) << 16) | u64(hep.pin_idx),
									fmt.ctprintf("%s : %s", hep.pin_def.name, tname),
									hep_unsafe,
									0.20,
								)
							} else if hep.pin_def.pin_type != .Exec {
								tip_s := hep.pin_def.bound_expr != "" \
									? fmt.ctprintf("%s : %s\nBound -> `%s`", hep.pin_def.name, tname, hep.pin_def.bound_expr) \
									: fmt.ctprintf("%s : %s", hep.pin_def.name, tname)
								widgets.tooltip_unchecked_unsafe_delayed(
									(u64(hep.node_uid) << 16) | u64(hep.pin_idx) | (hep.is_out ? u64(1 << 48) : 0),
									tip_s,
									nil,
									0.25,
								)
							}
						}

						for ep, epi in endpoints {
							// Fill pin socket for BOTH wired inputs AND AnimGraph inline-bound inputs (`bound_expr != ""`)!
							is_conn := ep.is_out \
								? wired_outputs[_Pin_Key{ep.node_uid, ep.pin_idx}] \
								: (wired_inputs[_Pin_Key{ep.node_uid, ep.pin_idx}] || ep.pin_def.bound_expr != "")
							// Compatible-pin pulsing glow while dragging a wire (highlights valid targets including Delegate -> target_proc!)
							if _vs.dragging_wire && ep.is_out != _vs.drag_from_out && ep.node_uid != _vs.drag_node_uid {
								if live_drag_def, ok_ld := _vs_live_pin_def(_vs.drag_node_uid, _vs.drag_pin_idx, _vs.drag_from_out); ok_ld {
									src_d := _vs.drag_from_out ? live_drag_def : ep.pin_def
									dst_d := _vs.drag_from_out ? ep.pin_def    : live_drag_def
									dst_uid_chk := _vs.drag_from_out ? ep.node_uid : _vs.drag_node_uid
									dst_n_chk := engine.vg_find_node(&_vs.graph, dst_uid_chk)
									ok_d, ok_c := false, false
									if dst_n_chk != nil && dst_n_chk.kind == .Math_Expr {
										ok_d, _ = engine.vg_can_connect_math_expr_wildcard(src_d)
									} else {
										ok_d, ok_c, _ = engine.vg_can_connect_or_autocast_pins(src_d, dst_d)
									}
									if ok_d || ok_c {
										pulse    := 0.5 + 0.5 * math.sin(f32(im.GetTime()) * 7.5)
										ring_col := ok_d ? ((src_d.pin_type == .Delegate && engine.vg_pin_accepts_delegate(dst_d)) ? p.status_info : _pin_color(ep.pin_def)) : p.status_warning
										ring_r   := (8.2 + 2.0 * pulse) * zm
										im.DrawList_AddCircleFilled(dl, ep.screen_p, ring_r + 2.0 * zm, im.GetColorU32ImVec4(thm.with_alpha(ring_col, 0.14 + 0.12 * pulse)))
										im.DrawList_AddCircle(dl, ep.screen_p, ring_r, im.GetColorU32ImVec4(thm.with_alpha(ring_col, 0.55 + 0.35 * pulse)), 0, 1.5 * zm)
									}
								}
							}
							_draw_typed_pin(dl, ep.screen_p, ep.pin_def, hovered_ep == epi, is_conn, zm)
						}

						start_btn      := im.MouseButton.Left
						start_pin_drag := false
						if hovered_ep >= 0 {
							if io.KeyAlt && im.IsMouseClicked(.Left) {
								ep := endpoints[hovered_ep]
								_sever_wires_on_pin(ep.node_uid, ep.pin_idx, ep.is_out, push_undo = true)
							} else if im.IsMouseClicked(.Left) {
								start_btn      = .Left
								start_pin_drag = true
							} else if im.IsMouseClicked(.Right) {
								start_btn      = .Right
								start_pin_drag = true
								_vs.canvas.rmb_pressed_in_canvas = false
								_vs.canvas.rmb_pressed_node_id   = -1
								_vs.canvas.rmb_pan_travel        = 0
							}
						}
						if start_pin_drag {
							ep := endpoints[hovered_ep]
							_vs.drag_mouse_btn    = start_btn
							_vs.drag_start_screen = io.MousePos
							_vs.pin_drop_pending  = false
							if !ep.is_out && start_btn == .Left {
								detached := false
								for wi := len(_vs.graph.wires) - 1; wi >= 0; wi -= 1 {
									w := _vs.graph.wires[wi]
									if w.to_uid == ep.node_uid && w.to_pin == ep.pin_idx {
										if src_n := engine.vg_find_node(&_vs.graph, w.from_uid); src_n != nil && w.from_pin >= 0 && w.from_pin < len(src_n.outputs) {
											vs_push_undo()
											_vs.dragging_wire = true
											_vs.drag_from_out = true
											_vs.drag_node_uid = w.from_uid
											_vs.drag_pin_idx  = w.from_pin
											ordered_remove(&_vs.graph.wires, wi)
											_vs.dirty_unbaked = true
											detached = true
											break
										}
									}
								}
								if !detached {
									_vs.dragging_wire = true
									_vs.drag_from_out = false
									_vs.drag_node_uid = ep.node_uid
									_vs.drag_pin_idx  = ep.pin_idx
								}
							} else if ep.is_out && start_btn == .Left && io.KeyCtrl {
								transplanted := false
								for wi := len(_vs.graph.wires) - 1; wi >= 0; wi -= 1 {
									w := _vs.graph.wires[wi]
									if w.from_uid == ep.node_uid && w.from_pin == ep.pin_idx {
										if dst_n := engine.vg_find_node(&_vs.graph, w.to_uid); dst_n != nil && w.to_pin >= 0 && w.to_pin < len(dst_n.inputs) {
											vs_push_undo()
											_vs.dragging_wire = true
											_vs.drag_from_out = false
											_vs.drag_node_uid = w.to_uid
											_vs.drag_pin_idx  = w.to_pin
											ordered_remove(&_vs.graph.wires, wi)
											_vs.dirty_unbaked = true
											transplanted = true
											break
										}
									}
								}
								if !transplanted {
									_vs.dragging_wire = true
									_vs.drag_from_out = true
									_vs.drag_node_uid = ep.node_uid
									_vs.drag_pin_idx  = ep.pin_idx
								}
							} else {
								_vs.dragging_wire = true
								_vs.drag_from_out = ep.is_out
								_vs.drag_node_uid = ep.node_uid
								_vs.drag_pin_idx  = ep.pin_idx
							}
						}

						just_finished_pin_drag := false
						if _vs.dragging_wire {
							drag_pin_def, ok_drag_pin := _vs_live_pin_def(_vs.drag_node_uid, _vs.drag_pin_idx, _vs.drag_from_out)
							if !ok_drag_pin {
								_vs_cancel_wire_and_pin_drop()
							} else {
								if _vs.drag_mouse_btn == .Right {
									_vs.canvas.rmb_pressed_in_canvas = false
									_vs.canvas.rmb_pan_travel        = 0
								}

								start_pt := io.MousePos
								for ep in endpoints {
									if ep.node_uid == _vs.drag_node_uid && ep.pin_idx == _vs.drag_pin_idx && ep.is_out == _vs.drag_from_out {
										start_pt = ep.screen_p
										break
									}
								}

								wire_lbl: cstring = drag_pin_def.pin_type == .Delegate \
									? fmt.ctprintf("Drag %s Delegate (drop on canvas for Custom Event / Bind)", icons.ICON_MD_DIAMOND) \
									: "Drag to pin (or drop on canvas -> Context BP_Node Menu)"
								wire_col := _pin_color(drag_pin_def)
								end_pt   := io.MousePos

								if hovered_ep >= 0 {
									cand := endpoints[hovered_ep]
									if cand.is_out != _vs.drag_from_out && cand.node_uid != _vs.drag_node_uid {
										src_def := _vs.drag_from_out ? drag_pin_def : cand.pin_def
										dst_def := _vs.drag_from_out ? cand.pin_def : drag_pin_def
										dst_uid_h := _vs.drag_from_out ? cand.node_uid : _vs.drag_node_uid
										dst_n_h := engine.vg_find_node(&_vs.graph, dst_uid_h)
										is_expr_wc := dst_n_h != nil && dst_n_h.kind == .Math_Expr
										direct_ok, needs_cast := false, false
										reject_why := ""
										if is_expr_wc {
											direct_ok, reject_why = engine.vg_can_connect_math_expr_wildcard(src_def)
										} else {
											direct_ok, needs_cast, reject_why = engine.vg_can_connect_or_autocast_pins(src_def, dst_def)
										}
										if direct_ok || needs_cast {
											end_pt = cand.screen_p
											if is_expr_wc {
												src_tl := src_def.custom_type_name != "" ? src_def.custom_type_name : engine.vg_pin_odin_type(src_def.pin_type, false)
												wire_lbl = fmt.ctprintf("%s Connect Wildcard (%s)", icons.ICON_MD_CHECK, src_tl)
											} else if needs_cast && !direct_ok {
												wire_col = p.status_warning
												src_l := src_def.custom_type_name != "" ? src_def.custom_type_name : engine.vg_pin_odin_type(src_def.pin_type, false)
												dst_l := dst_def.custom_type_name != "" ? dst_def.custom_type_name : (dst_def.pin_type == .String ? "string" : engine.vg_pin_odin_type(dst_def.pin_type, false))
												if dst_def.pin_type == .String && dst_def.custom_type_name != "cstring" {
													wire_lbl = fmt.ctprintf("%s ToString (%s -> %s)", icons.ICON_MD_BOLT, src_l, dst_l)
												} else {
													wire_lbl = fmt.ctprintf("%s Auto-Cast (%s -> %s)", icons.ICON_MD_BOLT, src_l, dst_l)
												}
											} else if dst_def.pin_type == .Delegate || (src_def.pin_type == .Delegate && engine.vg_pin_accepts_delegate(dst_def)) {
												wire_lbl = fmt.ctprintf("%s Bind Odin Delegate Procedure", icons.ICON_MD_CHECK)
											} else if dst_def.pass_mode == .By_Reference {
												wire_lbl = fmt.ctprintf("%s Bind ^Ref Pointer", icons.ICON_MD_CHECK)
											} else {
												wire_lbl = fmt.ctprintf("%s Connect Wire", icons.ICON_MD_CHECK)
											}
										} else {
											wire_col = p.status_error
											wire_lbl = fmt.ctprintf("%s %s", icons.ICON_MD_CLOSE, reject_why)
										}
									}
								}

								p_a := _vs.drag_from_out ? start_pt : end_pt
								p_b := _vs.drag_from_out ? end_pt   : start_pt
								drag_ign_a := _vs.drag_from_out ? _vs.drag_node_uid : (hovered_ep >= 0 ? endpoints[hovered_ep].node_uid : -1)
								drag_ign_b := _vs.drag_from_out ? (hovered_ep >= 0 ? endpoints[hovered_ep].node_uid : -1) : _vs.drag_node_uid
								nc.canvas_draw_wire(dl, p_a, p_b, im.GetColorU32ImVec4(wire_col), _vs.canvas.wire_style, 2.5, 0.9, zm, wire_lbl, true, obs_rects[:], drag_ign_a, drag_ign_b)

								if !im.IsMouseDown(_vs.drag_mouse_btn) {
									just_finished_pin_drag = true
									if hovered_ep >= 0 {
										cand := endpoints[hovered_ep]
										if cand.is_out != _vs.drag_from_out && cand.node_uid != _vs.drag_node_uid {
											from_uid := _vs.drag_from_out ? _vs.drag_node_uid : cand.node_uid
											from_pin := _vs.drag_from_out ? _vs.drag_pin_idx  : cand.pin_idx
											to_uid   := _vs.drag_from_out ? cand.node_uid     : _vs.drag_node_uid
											to_pin   := _vs.drag_from_out ? cand.pin_idx      : _vs.drag_pin_idx
											_connect_vg_wire_checked(from_uid, from_pin, to_uid, to_pin, push_undo = true)
										}
									} else if drag_d2 := linalg.length2(io.MousePos - _vs.drag_start_screen); _vs.drag_mouse_btn == .Right && drag_d2 < 25.0 {
										_vs.pin_ctx_uid    = _vs.drag_node_uid
										_vs.pin_ctx_idx    = _vs.drag_pin_idx
										_vs.pin_ctx_is_out = _vs.drag_from_out
										im.OpenPopup("##vs_pin_context_popup")
									} else if drag_d2 >= 25.0 {
										drop_c := (io.MousePos - _vs.canvas.origin) / max(_vs.canvas.zoom, nc.CANVAS_ZOOM_MIN) - _vs.canvas.pan
										_vs.pin_drop_pending       = true
										_vs.pin_drop_from_uid      = _vs.drag_node_uid
										_vs.pin_drop_from_pin      = _vs.drag_pin_idx
										_vs.pin_drop_from_out      = _vs.drag_from_out
										_vs.pin_drop_canvas        = drop_c
										_vs.pin_drop_screen        = io.MousePos
										_vs.pin_drop_search_buf[0] = 0
										_vs.pin_drop_focus_search  = true
										im.OpenPopup("##vs_pin_drop_popup")
									}
									_vs.dragging_wire = false
								}
							}
						} else if im.IsPopupOpen("##vs_pin_drop_popup") {
							if drop_pin_def, ok_drop := _vs_live_pin_def(_vs.pin_drop_from_uid, _vs.pin_drop_from_pin, _vs.pin_drop_from_out); ok_drop {
								start_pt := _vs.pin_drop_screen
								for ep in endpoints {
									if ep.node_uid == _vs.pin_drop_from_uid && ep.pin_idx == _vs.pin_drop_from_pin && ep.is_out == _vs.pin_drop_from_out {
										start_pt = ep.screen_p
										break
									}
								}
								p_a := _vs.pin_drop_from_out ? start_pt            : _vs.pin_drop_screen
								p_b := _vs.pin_drop_from_out ? _vs.pin_drop_screen : start_pt
								nc.canvas_draw_wire(dl, p_a, p_b, im.GetColorU32ImVec4(_pin_color(drop_pin_def)), _vs.canvas.wire_style, 2.4, 0.85, zm, "Select compatible BP_Node...", true)
							} else {
								_vs_cancel_wire_and_pin_drop()
							}
						}

						// 3a. Double-Click Existing Wire -> Insert Reroute Knot
						if canvas_hovered && hovered_ep < 0 && !hovered_hdr_drag && !_vs.dragging_wire && !just_finished_pin_drag &&
						   !im.IsAnyItemHovered() && !im.IsPopupOpen("", im.PopupFlags_AnyPopup) && im.IsMouseDoubleClicked(.Left) {
							best_wi := -1
							best_wd := f32(10.0 * clamp(zm, 0.45, 2.5))
							for dw in drawn_wires {
								d := nc.canvas_dist_point_to_wire(io.MousePos, dw.p0, dw.p1, _vs.canvas.wire_style, zm, obs_rects[:], dw.from_uid, dw.to_uid)
								if d < best_wd {
									best_wd = d
									best_wi = dw.wire_idx
								}
							}
							if best_wi >= 0 {
								drop_c := (io.MousePos - _vs.canvas.origin) / max(_vs.canvas.zoom, nc.CANVAS_ZOOM_MIN) - _vs.canvas.pan
								_insert_reroute_knot_on_wire(best_wi, {drop_c.x - 45.0, drop_c.y - 22.0})
							}
						}

						// 3b. Unreal-Style Chord + Click Quick Spawning (`B`, `S`, `F`, `O`, `G` + Left Click)
						chord_spawned := false
						if canvas_hovered && hovered_ep < 0 && !hovered_hdr_drag && !im.IsAnyItemHovered() && !io.WantTextInput && !im.IsPopupOpen("", im.PopupFlags_AnyPopup) && im.IsMouseClicked(.Left) {
							click_c := (io.MousePos - _vs.canvas.origin) / max(_vs.canvas.zoom, nc.CANVAS_ZOOM_MIN) - _vs.canvas.pan
							c_pos := [2]f32{click_c.x, click_c.y}
							if im.IsKeyDown(.B) {
								_spawn_graph_node(.Branch_If, c_pos)
								chord_spawned = true
							} else if im.IsKeyDown(.S) {
								_spawn_graph_node(.Sequence, c_pos)
								chord_spawned = true
							} else if im.IsKeyDown(.F) {
								_spawn_graph_node(.For_Loop, c_pos)
								chord_spawned = true
							} else if im.IsKeyDown(.O) {
								_spawn_graph_node(.Odin_Function_Node, c_pos)
								chord_spawned = true
							} else if im.IsKeyDown(.G) && len(_vs.graph.variables) > 0 {
								v_idx := (_vs.selected_var_idx >= 0 && _vs.selected_var_idx < len(_vs.graph.variables)) ? _vs.selected_var_idx : 0
								_spawn_graph_node(.Get_Variable, c_pos, _vs.graph.variables[v_idx].name)
								chord_spawned = true
							}
						}

						// 4. `Delete` / `Backspace` Key Deletes Selected Graph Node(s) (requires window focus)
						if _vs.window_focused &&
						   !io.WantTextInput &&
						   !im.IsAnyItemActive() &&
						   !im.IsPopupOpen("", im.PopupFlags_AnyPopupId) &&
						   (im.IsKeyPressed(.Delete, false) || im.IsKeyPressed(.Backspace, false)) {
							_delete_selected_graph_nodes()
						}

						// 5. Namespace-Grouped Right-Click Context Search Menu + Context-Sensitive Pin-Drop Spawner!
						suppress_ctx := _vs.dragging_wire || chord_spawned || _vs.pin_drop_pending || just_finished_pin_drag || im.IsPopupOpen("##vs_pin_drop_popup")
						if nc.canvas_begin_context_menu(&_vs.canvas, pos_arr, 0, suppress_ctx) {
							ctx_ni := _vs.canvas.ctx_hovered_id
							if ctx_ni >= 0 && ctx_ni < len(_vs.graph.nodes) && _is_node_visible_in_subgraph(&_vs.graph.nodes[ctx_ni]) {
								cn := &_vs.graph.nodes[ctx_ni]
								im.TextColored(p.accent, "%s", fmt.ctprintf("%s", cn.title))
								im.Separator()
								if im.MenuItem("Inspect in Right Details Panel") {
									_vs.selected_node_uid = cn.uid
									_vs.selected_var_idx  = -1
								}
								if cn.kind == .Custom_Proc_Entry {
									if _vs.ctx_param_node_uid != cn.uid {
										_vs.ctx_param_node_uid = cn.uid
										_vs.ctx_param_buf[0]   = 0
										if _vs.ctx_param_type <= 0 do _vs.ctx_param_type = i32(hot.Hot_Pin_Type.Float)
									}
									if _vs.ctx_rename_ev_uid != cn.uid {
										_vs.ctx_rename_ev_uid = cn.uid
										widgets.buf_set(_vs.ctx_rename_ev_buf[:], cn.hot_proc_target)
									}
									im.TextDisabled("Rename Event:")
									im.SetNextItemWidth(206)
									ren_sub := im.InputText("##ctx_ce_ren", cstring(raw_data(_vs.ctx_rename_ev_buf[:])), len(_vs.ctx_rename_ev_buf), {.EnterReturnsTrue})
									im.SameLine(0, 4)
									if im.SmallButton("Rename##ctx_ce_rengo") || ren_sub {
										new_p := sanitize_odin_ident(strings.trim_space(widgets.buf_str(_vs.ctx_rename_ev_buf[:])), context.temp_allocator)
										old_p := strings.clone(cn.hot_proc_target, context.temp_allocator)
										if new_p != "" && new_p != old_p {
											vs_push_undo()
											prev_a := context.allocator
											context.allocator = runtime.default_allocator()
											renamed := engine.vg_rename_custom_proc(&_vs.graph, cn.uid, new_p)
											context.allocator = prev_a
											if renamed {
												if _active_subgraph_str() == old_p {
													widgets.buf_set(_vs.active_subgraph[:], new_p)
												}
												_vs.dirty_unbaked = true
												_sync_ide_blueprint_context()
												im.CloseCurrentPopup()
											}
										}
									}

									im.TextDisabled("Add Parameter (name or b: f32):")
									im.SetNextItemWidth(148)
									ctx_sub := im.InputTextWithHint("##ctx_ce_param", "name or b: f32", cstring(raw_data(_vs.ctx_param_buf[:])), len(_vs.ctx_param_buf), {.EnterReturnsTrue})
									im.SameLine(0, 4)
									_draw_pin_type_combo("##ctx_ce_pt", &_vs.ctx_param_type, 76.0)
									im.SameLine(0, 4)
									if im.SmallButton("+ Add##ctx_ce_padd") || ctx_sub {
										if _try_add_custom_event_param_with_fallback(cn.uid, widgets.buf_str(_vs.ctx_param_buf[:]), hot.Hot_Pin_Type(_vs.ctx_param_type)) {
											_vs.ctx_param_buf[0] = 0
											im.CloseCurrentPopup()
										}
									}
									if len(cn.outputs) > 2 {
										if im.BeginMenu(fmt.ctprintf("%s Edit Parameter", icons.ICON_MD_EDIT)) {
											for pi in 2 ..< len(cn.outputs) {
												op := cn.outputs[pi]
												if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
												pt_s := engine.vg_format_param_type(op, &_vs.graph, context.temp_allocator)
												if im.MenuItem(fmt.ctprintf("%s : %s##ed_cep_%d", op.name, pt_s, pi)) {
													_open_custom_event_param_editor(cn.uid, pi)
													im.CloseCurrentPopup()
													break
												}
											}
											im.EndMenu()
										}
										if im.BeginMenu(fmt.ctprintf("%s Remove Parameter", icons.ICON_MD_DELETE)) {
											for pi in 2 ..< len(cn.outputs) {
												op := cn.outputs[pi]
												if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
												pt_s := engine.vg_format_param_type(op, &_vs.graph, context.temp_allocator)
												if im.MenuItem(fmt.ctprintf("%s : %s##rem_cep_%d", op.name, pt_s, pi)) {
													vs_push_undo()
													prev_a := context.allocator
													context.allocator = runtime.default_allocator()
													if engine.vg_custom_proc_remove_param(&_vs.graph, cn.uid, op.name) {
														_vs.dirty_unbaked = true
														_sync_ide_blueprint_context()
													}
													context.allocator = prev_a
													break
												}
											}
											im.EndMenu()
										}
									}
									im.Separator()
								}
								if cn.kind == .Odin_Function_Node {
									if !engine.vg_is_inline_odin_stmt_node(cn) {
										if cn.inline_expanded {
											if im.MenuItem(fmt.ctprintf("%s Collapse Inline Comment Bubble", icons.ICON_MD_CLOSE_FULLSCREEN)) {
												collapse_bubble_uid = cn.uid
											}
										} else {
											if im.MenuItem(fmt.ctprintf("%s Expand Inline (Comment Bubble)", icons.ICON_MD_OPEN_IN_FULL)) {
												expand_fn_uid        = cn.uid
												expand_prefer_pocket = false
											}
											if im.MenuItem(fmt.ctprintf("%s Expand into Free-Space Pocket (Tethered)", icons.ICON_MD_OPEN_IN_NEW)) {
												expand_fn_uid        = cn.uid
												expand_prefer_pocket = true
											}
										}
									}
									if im.MenuItem("Edit Scoped Odin Code (Popup IDE)...") {
										_open_odin_node_in_popup_ide(cn)
									}
									if im.MenuItem("View in Full .bodin Script...") {
										clean_nm := sanitize_odin_ident(_vs.graph.name != "" ? _vs.graph.name : "custom_graph", context.temp_allocator)
										_jump_to_bodin_line(_find_bodin_proc_line(fmt.tprintf("_node_%s_%d_body", clean_nm, cn.uid)))
									}
								} else if cn.kind == .Call_Blueprint_Proc || (cn.kind == .Call_Proc && cn.call_import_alias == "") {
									tgt_c := cn.hot_proc_target != "" ? cn.hot_proc_target : cn.title
									if tgt_c != "" && engine.vg_find_local_proc_node(&_vs.graph, tgt_c) != nil {
										if cn.inline_expanded {
											if im.MenuItem(fmt.ctprintf("%s Collapse Inline Comment Bubble", icons.ICON_MD_CLOSE_FULLSCREEN)) {
												collapse_bubble_uid = cn.uid
											}
										} else {
											if im.MenuItem(fmt.ctprintf("%s Expand Inline (Nested Comment Bubble)", icons.ICON_MD_OPEN_IN_FULL)) {
												expand_fn_uid        = cn.uid
												expand_prefer_pocket = false
											}
											if im.MenuItem(fmt.ctprintf("%s Expand into Free-Space Pocket (Tethered)", icons.ICON_MD_OPEN_IN_NEW)) {
												expand_fn_uid        = cn.uid
												expand_prefer_pocket = true
											}
										}
										if im.MenuItem(fmt.ctprintf("%s Pop Out '%s' to Sub-Tab", icons.ICON_MD_OPEN_IN_NEW, tgt_c)) {
											pop_out_proc = strings.clone(tgt_c, context.temp_allocator)
										}
										im.Separator()
									}
								} else if cn.kind == .Custom_Proc_Entry && cn.inline_parent_uid == 0 {
									if cn.inline_expanded {
										if im.MenuItem(fmt.ctprintf("%s Collapse Inline Comment Bubble", icons.ICON_MD_CLOSE_FULLSCREEN)) {
											collapse_bubble_uid = cn.uid
										}
									} else {
										if im.MenuItem(fmt.ctprintf("%s Expand Inline (Comment Bubble)", icons.ICON_MD_OPEN_IN_FULL)) {
											expand_fn_uid        = cn.uid
											expand_prefer_pocket = false
										}
									}
								}
								if miss_vn, is_miss := vg_node_missing_var_name(&_vs.graph, cn); is_miss && miss_vn != "" {
									im.PushStyleColorImVec4(.Text, p.status_warning)
									if im.MenuItem(fmt.ctprintf("%s Create Missing Variable '%s'", icons.ICON_MD_ADD_CIRCLE_OUTLINE, miss_vn)) {
										recreate_var_uid = cn.uid
									}
									im.PopStyleColor()
								}
								cn_uid := cn.uid
								if cn.kind != .Custom_Proc_Entry {
									if im.MenuItem("Duplicate Selected BP_Node(s) (Ctrl+D)") {
										if !nc.canvas_is_selected(&_vs.canvas, ctx_ni) && _vs.selected_node_uid != cn_uid {
											nc.canvas_clear_selection(&_vs.canvas)
											nc.canvas_set_selected(&_vs.canvas, ctx_ni, true)
											_vs.selected_node_uid = cn_uid
										}
										_ = vs_duplicate_selected_nodes()
										cn = engine.vg_find_node(&_vs.graph, cn_uid)
									}
								}
								if cn != nil && (cn.kind == .Custom_Proc_Entry || cn.kind == .Odin_Function_Node) {
									if im.MenuItem(fmt.ctprintf("%s Rename '%s' (F2)", icons.ICON_MD_EDIT, cn.title)) {
										_ = vs_start_inline_rename_for_node(cn.uid)
									}
								}
								if cn != nil && im.MenuItem(fmt.ctprintf("%s %s (M)", cn.enabled ? icons.ICON_MD_VISIBILITY_OFF : icons.ICON_MD_VISIBILITY, cn.enabled ? "Mute / Bypass Node" : "Unmute Node")) {
									vs_push_undo()
									cn.enabled = !cn.enabled
									_vs.dirty_unbaked    = true
									_vs.last_edit_origin = .Visual_Graph
								}
								if cn != nil && im.MenuItem("Collapse Selected to Scoped Odin BP_Node") {
									_collapse_selected_to_odin_node()
									cn = engine.vg_find_node(&_vs.graph, cn_uid)
								}
								if cn != nil && im.MenuItem("Delete BP_Node (Del)") {
									delete_node_uid = cn.uid
								}
								im.Separator()
							} else if nc.canvas_selected_count(&_vs.canvas) >= 1 {
								if vs_has_duplicable_selection() {
									if im.MenuItem("Duplicate Selected BP_Node(s) (Ctrl+D)") {
										_ = vs_duplicate_selected_nodes()
									}
								}
								if im.MenuItem(fmt.ctprintf("%s Mute / Unmute Selected (M)", icons.ICON_MD_VISIBILITY_OFF)) {
									vs_push_undo()
									for &sn, sni in _vs.graph.nodes {
										if _is_node_visible_in_subgraph(&sn) && nc.canvas_is_selected(&_vs.canvas, sni) {
											sn.enabled = !sn.enabled
										}
									}
									_vs.dirty_unbaked    = true
									_vs.last_edit_origin = .Visual_Graph
								}
								if im.MenuItem("Collapse Selected to Scoped Odin BP_Node") {
									_collapse_selected_to_odin_node()
								}
								im.Separator()
							}

							_vs.ctx_spawn_canvas = (io.MousePos - _vs.canvas.origin) / max(_vs.canvas.zoom, nc.CANVAS_ZOOM_MIN) - _vs.canvas.pan
							im.TextColored(p.accent, "%s", fmt.ctprintf("%s Add BP_Node or `::` Write Odin in RAM", icons.ICON_MD_SEARCH))
							sr := widgets.search_bar(_vs.ctx_search_buf[:], widgets.Search_Bar_Opts{
								id         = "##vg_ctx_q",
								hint       = "Search BP_Nodes, :: to write Odin in RAM...",
								mode       = .Popup,
								width      = 340,
								auto_focus = im.IsWindowAppearing() && !(ctx_ni >= 0 && ctx_ni < len(_vs.graph.nodes) && _vs.graph.nodes[ctx_ni].kind == .Custom_Proc_Entry),
							})
							if sr.escape_close {
								im.CloseCurrentPopup()
							} else {
								spawn_pos := [2]f32{_vs.ctx_spawn_canvas.x, _vs.ctx_spawn_canvas.y}
								if !_draw_colon_colon_ram_scratchpad(sr.query, spawn_pos, _vs.ctx_search_buf[:], false) {
									if im.BeginChild("##vg_palette_scroll", {360, 280}) {
										_draw_namespace_node_palette(spawn_pos, sr.query)
									}
									im.EndChild()
									im.Separator()
									nc.canvas_draw_default_context_menu_items(&_vs.canvas, pos_arr, 0)
									_draw_picker_side_node_preview(im.GetWindowPos(), im.GetWindowSize())
								}
							}
							im.EndPopup()
							// Immediately persist any Comment Box spawned via `+ Wrap N Selected Node(s) in Comment Box`
							// on the exact same frame so async sync can NEVER wipe it before next frame!
							if _sync_canvas_to_graph_comments(&_vs.graph) {
								if _vs.pure_odin_mode {
									_vs.layout_cache_dirty       = true
									_vs.layout_cache_dirty_since = im.GetTime()
								} else {
									_vs.dirty_unbaked = true
								}
							}
						}

						_draw_pin_drop_context_popup()
						_draw_pin_right_click_popup()
						_draw_custom_event_param_editor_popup()

						if delete_node_uid != 0 {
							_delete_node_by_uid(delete_node_uid)
						}
						if recreate_var_uid != 0 {
							if rn := engine.vg_find_node(&_vs.graph, recreate_var_uid); rn != nil {
								_ = _recreate_missing_var_from_node(rn)
							}
						}
						if expand_fn_uid != 0 {
							_ = _expand_node_inline_compound(expand_fn_uid, expand_prefer_pocket)
						}
						if collapse_bubble_uid != 0 {
							_ = _collapse_node_inline_compound(collapse_bubble_uid)
						}
						if pop_out_proc != "" {
							_vs.show_all_subgraph_nodes = false
							_navigate_to_subgraph(pop_out_proc)
						}
						if _vs.bubble_notice_until > im.GetTime() {
							msg_s := widgets.buf_str(_vs.bubble_notice_buf[:])
							if msg_s != "" {
								mcs := fmt.ctprintf("%s %s", icons.ICON_MD_INFO, msg_s)
								tsz := im.CalcTextSize(mcs)
								bx  := _vs.canvas.origin.x + (_vs.canvas.size.x - tsz.x - 24.0) * 0.5
								by  := _vs.canvas.origin.y + 12.0
								im.DrawList_AddRectFilled(dl, {bx, by}, {bx + tsz.x + 24.0, by + tsz.y + 12.0}, im.GetColorU32ImVec4(thm.with_alpha(p.bg_elevated, 0.96)), 6.0)
								im.DrawList_AddRect(dl, {bx, by}, {bx + tsz.x + 24.0, by + tsz.y + 12.0}, im.GetColorU32ImVec4(p.status_warning), 6.0, 1.5)
								im.DrawList_AddText(dl, {bx + 12.0, by + 6.0}, im.GetColorU32ImVec4(p.status_warning), mcs)
							}
						}

						// 6. Unreal-Style `"MH_BP_VAR"` Drag-Drop onto Inner Canvas (`Ctrl`=Get, `Alt`=Set, plain=menu)
						if im.GetDragDropPayload() != nil {
							im.SetCursorScreenPos(_vs.canvas.origin)
							im.Dummy(_vs.canvas.size)
							if im.BeginDragDropTarget() {
								if pay := im.AcceptDragDropPayload("MH_BP_VAR", {}); pay != nil && pay.Data != nil && pay.DataSize > 0 {
									vnm := strings.trim_right_null(string(([^]byte)(pay.Data)[:pay.DataSize]))
									drop_c := (io.MousePos - _vs.canvas.origin) / max(_vs.canvas.zoom, nc.CANVAS_ZOOM_MIN) - _vs.canvas.pan
									d_pos := [2]f32{drop_c.x, drop_c.y}
									if io.KeyCtrl {
										_spawn_graph_node(.Get_Variable, d_pos, vnm)
									} else if io.KeyAlt {
										_spawn_graph_node(.Set_Variable, d_pos, vnm)
									} else {
										widgets.buf_set(_vs.pending_var_drop_name[:], vnm)
										_vs.pending_var_drop_pos = d_pos
										im.OpenPopup("##bp_var_drop_menu")
									}
								}
								if pay := im.AcceptDragDropPayload("MH_BP_PROC", {}); pay != nil && pay.Data != nil && pay.DataSize > 0 {
									pnm := strings.trim_right_null(string(([^]byte)(pay.Data)[:pay.DataSize]))
									drop_c := (io.MousePos - _vs.canvas.origin) / max(_vs.canvas.zoom, nc.CANVAS_ZOOM_MIN) - _vs.canvas.pan
									_spawn_graph_node(.Call_Blueprint_Proc, {drop_c.x, drop_c.y}, pnm)
								}
								if pay := im.AcceptDragDropPayload("MH_BP_INPUT_ACT", {}); pay != nil && pay.Data != nil && pay.DataSize > 0 {
									anm := strings.trim_right_null(string(([^]byte)(pay.Data)[:pay.DataSize]))
									drop_c := (io.MousePos - _vs.canvas.origin) / max(_vs.canvas.zoom, nc.CANVAS_ZOOM_MIN) - _vs.canvas.pan
									_ = _spawn_hot_bind_input_node({drop_c.x, drop_c.y}, anm)
								}
								if pay := im.AcceptDragDropPayload("MH_CODE_SYMBOL", {}); pay != nil && pay.Data != nil && pay.DataSize > 0 {
									raw_sym := strings.trim_right_null(string(([^]byte)(pay.Data)[:pay.DataSize]))
									drop_c := (io.MousePos - _vs.canvas.origin) / max(_vs.canvas.zoom, nc.CANVAS_ZOOM_MIN) - _vs.canvas.pan
									_spawn_node_from_code_symbol(raw_sym, {drop_c.x, drop_c.y}, io.KeyCtrl, io.KeyAlt, io.KeyShift)
								}
								im.EndDragDropTarget()
							}
						}
						if im.BeginPopup("##bp_var_drop_menu") {
							dv := widgets.buf_str(_vs.pending_var_drop_name[:])
							if im.MenuItem(fmt.ctprintf("Get `%s` (Copy & ^Ref) [Ctrl+Drag]", dv)) {
								_spawn_graph_node(.Get_Variable, _vs.pending_var_drop_pos, dv)
								im.CloseCurrentPopup()
							}
							if im.MenuItem(fmt.ctprintf("Set `%s` [Alt+Drag]", dv)) {
								_spawn_graph_node(.Set_Variable, _vs.pending_var_drop_pos, dv)
								im.CloseCurrentPopup()
							}
							im.EndPopup()
						}
					}
					nc.canvas_end(&_vs.canvas, nil, 0)
					if jmp_ln := draw_bodin_async_sync_overlay(_vs.canvas.origin, _vs.canvas.origin + _vs.canvas.size); jmp_ln > 0 {
						_jump_to_bodin_line(jmp_ln)
					}
				}
				im.EndChild()
			}
		}
		im.End()
	}

	// Shared animated 4-edge collapsible drawer handles for Blueprint Studio's nested DockSpace!
	// `bring_to_front = true` keeps pull-tabs crisply above Blueprint Studio's focused inner panels (yielding automatically to popups).
	wnd.dock_draw_drawer_handles(bp_dock_id, avail, &wnd.bp_studio_dock_drawers, "bp_studio", host_vp_id, bring_to_front = true)
}

@(private = "file")
_is_valid_odin_ident :: proc(s: string) -> bool {
	if len(s) == 0 do return false
	c0 := s[0]
	if !((c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z') || c0 == '_') do return false
	for i in 1 ..< len(s) {
		ch := s[i]
		if !((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_') {
			return false
		}
	}
	return true
}

// Resolves a highlighted code symbol dragged from Code Studio (`"MH_CODE_SYMBOL"`) into the
// most idiomatic Blueprint visual node (Variable Get/Set, Custom Proc Call, Struct/Bit-Field Break/Make, or Call_Proc).
@(private = "file")
_spawn_node_from_code_symbol :: proc(raw_sym: string, d_pos: [2]f32, key_ctrl, key_alt, key_shift: bool) {
	sym := strings.trim_space(raw_sym)
	if nl := strings.index_byte(sym, '\n'); nl >= 0 {
		sym = strings.trim_space(sym[:nl])
	}
	// Strip common Odin punctuation / call suffixes (`foo()`, `hp: f32,`, `st.hp`)
	if col := strings.index_byte(sym, ':'); col > 0 {
		sym = strings.trim_space(sym[:col])
	}
	if par := strings.index_byte(sym, '('); par > 0 {
		sym = strings.trim_space(sym[:par])
	}
	sym = strings.trim_right(sym, ",; \t")
	if sym == "" do return

	// Normalize `st.var` / `self.var` / `bp.var` -> `var` when checking Blueprint state variables
	bare := sym
	pkg_hint := ""
	if dot := strings.last_index_byte(sym, '.'); dot > 0 && dot + 1 < len(sym) {
		lhs := strings.trim_space(sym[:dot])
		rhs := strings.trim_space(sym[dot + 1:])
		if lhs == "st" || lhs == "self" || lhs == "state" || lhs == "bp" {
			bare = rhs
		} else {
			pkg_hint = lhs
			bare = rhs
		}
	}
	// Reject non-identifier expressions (e.g. `st.hp += 1` or multi-token statements)
	if !_is_valid_odin_ident(bare) do return
	if pkg_hint != "" && !_is_valid_odin_ident(pkg_hint) do return

	// 1. Blueprint Variable -> Get_Variable / Set_Variable (or Var drop menu)
	if pkg_hint == "" {
		for v in _vs.graph.variables {
			if v.name == bare {
				if key_alt {
					_spawn_graph_node(.Set_Variable, d_pos, bare)
				} else if key_ctrl {
					_spawn_graph_node(.Get_Variable, d_pos, bare)
				} else {
					widgets.buf_set(_vs.pending_var_drop_name[:], bare)
					_vs.pending_var_drop_pos = d_pos
					im.OpenPopup("##bp_var_drop_menu")
				}
				return
			}
		}
		// 2. Blueprint Custom Procedure / Event -> Call_Blueprint_Proc
		for n in _vs.graph.nodes {
			if n.kind == .Custom_Proc_Entry && n.hot_proc_target == bare {
				_spawn_graph_node(.Call_Blueprint_Proc, d_pos, bare)
				return
			}
		}
		// 3. Blueprint Struct or Bit-Field -> Break_Struct (Shift -> Make_Struct)
		for sd in _vs.graph.structs {
			if sd.name == bare {
				_spawn_graph_node(key_shift ? .Make_Struct : .Break_Struct, d_pos, bare)
				return
			}
		}
		for bf in _vs.graph.bit_fields {
			if bf.name == bare {
				_spawn_graph_node(key_shift ? .Make_Struct : .Break_Struct, d_pos, bare)
				return
			}
		}
	}

	// 4. Registered Hot API / Proc Catalog entry (`hot.foo`, `pkg.foo`, or `foo`)
	imp_lookup := pkg_hint == "hot" ? "haati:engine/hot_api" : pkg_hint
	if ent, ok_e := engine.proc_catalog_find_entry_readonly(imp_lookup, bare, context.temp_allocator); ok_e {
		if ent.kind == .Procedure || ent.kind == .Proc_Group {
			_ = _spawn_call_proc_node(ent, d_pos)
			return
		}
		if ent.kind == .Struct {
			_spawn_graph_node(key_shift ? .Make_Struct : .Break_Struct, d_pos, bare)
			return
		}
		if pkg_hint != "" do return
	}
	if pkg_hint == "" {
		if ent_h, ok_h := engine.proc_catalog_find_entry_readonly("haati:engine/hot_api", bare, context.temp_allocator); ok_h {
			if ent_h.kind == .Procedure || ent_h.kind == .Proc_Group {
				_ = _spawn_call_proc_node(ent_h, d_pos)
				return
			}
			if ent_h.kind == .Struct {
				_spawn_graph_node(key_shift ? .Make_Struct : .Break_Struct, d_pos, bare)
				return
			}
		}
	}
	if pkg_hint != "" do return

	// 5. Fallback for local/state identifier: Get/Set variable node
	if key_alt {
		_spawn_graph_node(.Set_Variable, d_pos, bare)
	} else {
		_spawn_graph_node(.Get_Variable, d_pos, bare)
	}
}
