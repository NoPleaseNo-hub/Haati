package interactive_guide_editor

// =============================================================================
// INTERACTIVE BEGINNER BUILDER GUIDE UI (`interactive_guide_editor.odin`)
// =============================================================================
// Layer-clean L4 editor plugin implementing:
//   - 3-Tier Nested Search ("Search Bar for a Search Bar" -> Scopes -> In-Lesson Steps)
//   - Inline hoverable/clickable acronym & jargon tooltips (`Heap`, `CSG`, `SDF/FSD`, etc.)
//   - Hands-on DIY Character Controller track (user wires everything; zero prebuilt controller)
//   - Live Scene & System Readiness Audit + Undoable bare-rig starter helpers

import "core:encoding/uuid"
import "core:fmt"
import "core:strings"
import im "haati:external/odin-imgui"
import "haati:engine"
import icons "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:editor/undo"
import "haati:editor/widgets"
import wnd "haati:editor/window"
import essentials "haati:packages/essentials"
import ig "haati:packages/interactive_guide"

@(private = "file")
_MAX_TRACKED_STEPS :: 256

@(private = "file")
_guide_ui: struct {
	outer_search_buf:        [128]u8,
	inner_search_bufs:       [ig.Guide_Scope_ID][128]u8,
	step_filter_buf:         [128]u8,
	active_scope:            ig.Guide_Scope_ID,
	active_subtag:           [ig.Guide_Scope_ID]int,
	selected_lesson:         [ig.Guide_Scope_ID]int,
	selected_term_idx:       int,
	selected_audit_idx:      int,
	glossary_domain_filter:  int, // -1 = All
	has_back_nav:            bool,
	back_scope:              ig.Guide_Scope_ID,
	focus_inner_search_next: bool,
	completed_steps:         [_MAX_TRACKED_STEPS]bool,
	status_banner:           string,
	status_until:            f64,
}

@(init)
_init_guide_ui :: proc "contextless" () {
	_guide_ui.glossary_domain_filter = -1
}

@(menu_item={path="Help/Interactive Builder Guide (Beginner)", order=1, shortcut="Shift+F1"})
menu_open_interactive_guide :: proc() {
	wnd.open("interactive_guide")
}

@(menu_item={path="Window/Interactive Builder Guide", order=-9})
menu_window_interactive_guide :: proc() {
	wnd.open("interactive_guide")
}

@(private = "file")
_set_status :: proc(msg: string) {
	_guide_ui.status_banner = msg
	_guide_ui.status_until = im.GetTime() + 4.5
}

@(private = "file")
_scope_icon :: proc(id: ig.Guide_Scope_ID) -> string {
	switch id {
	case .Start_Zero:     return icons.ICON_MD_LIGHTBULB
	case .Character_DIY:  return icons.ICON_MD_DIRECTIONS_RUN
	case .Worlds_CSG_SDF: return icons.ICON_MD_JOIN_FULL
	case .Physics:        return icons.ICON_MD_BUILD
	case .Input:          return icons.ICON_MD_GAMEPAD
	case .Scripting:      return icons.ICON_MD_ACCOUNT_TREE
	case .Any_Program:    return icons.ICON_MD_EXTENSION
	case .Glossary:       return icons.ICON_MD_MENU_BOOK
	case .Live_Audit:     return icons.ICON_MD_CHECK
	}
	return icons.ICON_MD_HELP
}

@(private = "file")
_jump_to_glossary_term :: proc(term_id: string) {
	for gt, idx in ig.GLOSSARY_TERMS {
		if gt.id == term_id {
			if _guide_ui.active_scope != .Glossary {
				_guide_ui.back_scope = _guide_ui.active_scope
				_guide_ui.has_back_nav = true
			}
			_guide_ui.active_scope = .Glossary
			_guide_ui.glossary_domain_filter = -1
			_guide_ui.inner_search_bufs[.Glossary][0] = 0
			_guide_ui.selected_term_idx = idx
			return
		}
	}
}

@(private = "file")
_draw_term_tooltip :: proc(gt: ig.Glossary_Term) {
	p := thm.palette()
	if !im.BeginTooltip() do return
	defer im.EndTooltip()

	im.PushTextWrapPos(im.GetCursorPosX() + 380.0)
	defer im.PopTextWrapPos()

	widgets.text_coloredf(p.accent, "%s  %s", icons.ICON_MD_MENU_BOOK, gt.term)
	if gt.stands_for != "" {
		widgets.text_colored(p.status_warning, gt.stands_for)
	}
	im.Separator()
	widgets.text_wrapped(gt.plain_english)
	if gt.analogy != "" {
		im.Spacing()
		widgets.text_coloredf(p.text_secondary, "Analogy: %s", gt.analogy)
	}
	if gt.in_haati != "" {
		im.Spacing()
		widgets.text_coloredf(p.status_success, "In Haati: %s", gt.in_haati)
	}
	im.Spacing()
	widgets.text_disabled("Click underlined term to inspect in Terms & Acronyms Glossary")
}

// Word-wrapped paragraph renderer with inline underlined interactive `{term:id|Display}` chips.
@(private = "file")
_draw_rich_text :: proc(id_prefix: string, rich: string, base_color: im.Vec4) {
	if rich == "" do return
	p := thm.palette()
	dl := im.GetWindowDrawList()
	segs := ig.guide_tokenize_rich_text(rich, context.temp_allocator)
	if len(segs) == 0 do return

	line_start_x := im.GetCursorPosX()
	avail_w := max(im.GetContentRegionAvail().x, 120.0)
	line_max_x := line_start_x + avail_w
	cur_x := line_start_x
	cur_y := im.GetCursorPosY()
	line_h := im.GetTextLineHeightWithSpacing()
	space_w := im.CalcTextSize(" ").x
	used_line := false
	token_uid := 0

	_emit_newline :: proc(line_start_x: f32, line_h: f32, cur_x: ^f32, cur_y: ^f32, used_line: ^bool) {
		cur_x^ = line_start_x
		cur_y^ += line_h
		used_line^ = false
	}

	_emit_word :: proc(
		id_prefix: string,
		uid: ^int,
		word: string,
		term_id: string,
		base_col, accent_col, hover_col: im.Vec4,
		dl: ^im.DrawList,
		line_start_x, line_max_x, line_h, space_w: f32,
		cur_x, cur_y: ^f32,
		used_line: ^bool,
	) {
		if word == "" do return
		cstr := strings.clone_to_cstring(word, context.temp_allocator)
		sz := im.CalcTextSize(cstr)
		need_pad := used_line^ ? space_w : f32(0.0)
		if used_line^ && (cur_x^ + need_pad + sz.x > line_max_x) {
			cur_x^ = line_start_x
			cur_y^ += line_h
			used_line^ = false
			need_pad = 0.0
		}
		cur_x^ += need_pad
		im.SetCursorPos({cur_x^, cur_y^})

		if term_id != "" {
			uid^ += 1
			btn_id := fmt.ctprintf("##%s_t_%d", id_prefix, uid^)
			clicked := im.InvisibleButton(btn_id, {max(sz.x, 4.0), max(sz.y, line_h * 0.92)})
			rmin := im.GetItemRectMin()
			hovered := im.IsItemHovered()
			col := hovered ? hover_col : accent_col
			im.DrawList_AddText(dl, rmin, im.GetColorU32ImVec4(col), cstr)
			ul_y := rmin.y + sz.y + 1.0
			im.DrawList_AddLine(
				dl,
				{rmin.x, ul_y},
				{rmin.x + sz.x, ul_y},
				im.GetColorU32ImVec4(thm.with_alpha(col, hovered ? 1.0 : 0.72)),
				hovered ? 1.5 : 1.0,
			)
			if hovered {
				if gt, ok := ig.guide_find_term_by_id(term_id); ok {
					_draw_term_tooltip(gt)
				}
			}
			if clicked {
				_jump_to_glossary_term(term_id)
			}
		} else {
			im.PushStyleColorImVec4(.Text, base_col)
			im.TextUnformatted(cstr)
			im.PopStyleColor()
		}

		cur_x^ += sz.x
		used_line^ = true
	}

	for seg in segs {
		if seg.term_id != "" {
			// Keep multi-word term labels intact on one line where possible
			_emit_word(
				id_prefix, &token_uid, seg.text, seg.term_id,
				base_color, p.accent, p.status_warning, dl,
				line_start_x, line_max_x, line_h, space_w,
				&cur_x, &cur_y, &used_line,
			)
			continue
		}

		// Plain segment: respect '\n' and word spacing cleanly
		lines := strings.split(seg.text, "\n", context.temp_allocator)
		for ln, li in lines {
			if li > 0 {
				_emit_newline(line_start_x, line_h, &cur_x, &cur_y, &used_line)
			}
			// Preserve explicit leading/trailing boundary space across plain <-> term boundaries
			has_lead_space := len(ln) > 0 && ln[0] == ' '
			has_tail_space := len(ln) > 0 && ln[len(ln) - 1] == ' '
			words := strings.fields(ln, context.temp_allocator)
			for w, wi in words {
				if wi == 0 && !has_lead_space && used_line {
					// Flush cleanly next to preceding term without inserting extra gap
					cstr := strings.clone_to_cstring(w, context.temp_allocator)
					sz := im.CalcTextSize(cstr)
					if cur_x + sz.x <= line_max_x {
						im.SetCursorPos({cur_x, cur_y})
						im.PushStyleColorImVec4(.Text, base_color)
						im.TextUnformatted(cstr)
						im.PopStyleColor()
						cur_x += sz.x
						used_line = true
						continue
					}
				}
				_emit_word(
					id_prefix, &token_uid, w, "",
					base_color, p.accent, p.status_warning, dl,
					line_start_x, line_max_x, line_h, space_w,
					&cur_x, &cur_y, &used_line,
				)
			}
			if has_tail_space && used_line {
				cur_x += space_w * 0.15
			}
		}
	}

	end_y := cur_y + (used_line ? line_h : f32(2.0))
	im.SetCursorPos({line_start_x, end_y})
	im.Dummy({1.0, 2.0})
}

// =============================================================================
// Undoable Bare Starter Helpers (ZERO prebuilt character controller attached!)
// =============================================================================

@(private = "file")
_record_comp :: proc(tH: engine.Transform_Handle, comp_handle: engine.Handle) {
	w := engine.ctx_world()
	if w == nil do return
	t := engine.pool_get(&w.transforms, engine.Handle(tH))
	if t == nil do return
	undo.record_add_component(tH, comp_handle, len(t.components) - 1)
}

@(private = "file")
_spawn_bare_floor :: proc() {
	sc := engine.sm_scene_get_active()
	w := engine.ctx_world()
	if sc == nil || w == nil {
		_set_status("No active scene loaded.")
		return
	}
	root := engine.Transform_Handle(sc.root.handle)

	g := undo.group_begin("Guide: Spawn Bare Floor (20x1x20)")
	defer undo.group_end(&g)

	floor_h := undo.record_create_child("Floor", root)
	if floor_h == {} do return
	if tr := engine.pool_get(&w.transforms, engine.Handle(floor_h)); tr != nil {
		tr.position = {0, -0.5, 0}
		tr.scale    = {20, 1, 20}
	}

	mf_owned, mf_ptr := engine.transform_add_comp(floor_h, .MeshFilter)
	if mf := cast(^engine.MeshFilter)mf_ptr; mf != nil {
		if gid, err := uuid.read(essentials.CUBE_MESH_GUID); err == nil {
			mf.mesh = engine.PPtr{guid = engine.Asset_GUID(gid)}
		}
		_record_comp(floor_h, mf_owned.handle)
	}

	mr_owned, mr_ptr := engine.transform_add_comp(floor_h, .MeshRenderer)
	if mr := cast(^engine.MeshRenderer)mr_ptr; mr != nil {
		if gid, err := uuid.read(essentials.DEFAULT_MATERIAL_GUID); err == nil {
			append(&mr.materials, engine.Asset_GUID(gid))
		}
		_record_comp(floor_h, mr_owned.handle)
	}

	bc_owned, bc_ptr := engine.transform_add_comp(floor_h, .BoxCollider)
	if bc_ptr != nil {
		_record_comp(floor_h, bc_owned.handle)
	}

	undo.group_commit(&g)
	sc.dirty = true
	engine.inspector_request_select(floor_h)
	_set_status("Spawned bare 20x1x20 'Floor' with BoxCollider.")
}

@(private = "file")
_spawn_bare_body_pawn :: proc() {
	sc := engine.sm_scene_get_active()
	w := engine.ctx_world()
	if sc == nil || w == nil {
		_set_status("No active scene loaded.")
		return
	}
	root := engine.Transform_Handle(sc.root.handle)

	g := undo.group_begin("Guide: Spawn Bare Body Pawn (No Camera, No Script)")
	defer undo.group_end(&g)

	body_h := undo.record_create_child("BodyPawn", root)
	if body_h == {} do return
	if ptr := engine.pool_get(&w.transforms, engine.Handle(body_h)); ptr != nil {
		ptr.position = {0, 1.2, 0}
	}

	cc_owned, cc_ptr := engine.transform_add_comp(body_h, .CharacterController3D)
	if cc_ptr != nil {
		_record_comp(body_h, cc_owned.handle)
	}

	undo.group_commit(&g)
	sc.dirty = true
	engine.inspector_request_select(body_h)
	_set_status("Spawned unscripted 'BodyPawn' (CharacterController3D only — zero camera, zero script)!")
}

@(private = "file")
_spawn_bare_camera_pawn :: proc() {
	sc := engine.sm_scene_get_active()
	w := engine.ctx_world()
	if sc == nil || w == nil {
		_set_status("No active scene loaded.")
		return
	}
	root := engine.Transform_Handle(sc.root.handle)

	g := undo.group_begin("Guide: Spawn Bare Camera Pawn (Independent Root Camera)")
	defer undo.group_end(&g)

	cam_h := undo.record_create_child("CameraPawn", root)
	if cam_h == {} do return
	if ctr := engine.pool_get(&w.transforms, engine.Handle(cam_h)); ctr != nil {
		ctr.position = {0, 1.9, 3.0}
	}
	cam_owned, cam_ptr := engine.transform_add_comp(cam_h, .Camera)
	if cam_ptr != nil {
		_record_comp(cam_h, cam_owned.handle)
	}

	undo.group_commit(&g)
	sc.dirty = true
	engine.inspector_request_select(cam_h)
	_set_status("Spawned independent 'CameraPawn' at root. Wire or possess BodyPawn on it!")
}

@(private = "file")
_draw_action_button :: proc(kind: ig.Guide_Action_Kind) {
	switch kind {
	case .None:
	case .Open_Blueprint_Studio:
		if im.Button(fmt.ctprintf("%s Open Blueprint Studio", icons.ICON_MD_ACCOUNT_TREE)) {
			wnd.open("mh_visual_script")
		}
		widgets.tooltip("Open .bodin Visual Script editor")
	case .Open_Odin_Studio:
		if im.Button(fmt.ctprintf("%s Open Odin Micro-Studio", icons.ICON_MD_CODE)) {
			wnd.open("odin_micro_studio")
		}
		widgets.tooltip("Open pure .odin script editor")
	case .Open_Input_Manager:
		if im.Button(fmt.ctprintf("%s Open Input Manager", icons.ICON_MD_GAMEPAD)) {
			wnd.open("input_manager")
		}
		widgets.tooltip("Configure Jump, Move, Look, and custom actions")
	case .Open_CAD_CSG:
		if im.Button(fmt.ctprintf("%s Open CAD & CSG", icons.ICON_MD_JOIN_FULL)) {
			wnd.open("cad_csg_panel")
		}
		widgets.tooltip("Open CAD blockout & destructive CSG panel")
	case .Open_Inspector:
		if im.Button(fmt.ctprintf("%s Open Inspector", icons.ICON_MD_TUNE)) {
			wnd.open("inspector")
		}
		widgets.tooltip("Open Entity & Component Inspector")
	case .Open_Scene_Settings:
		if im.Button(fmt.ctprintf("%s Open Settings", icons.ICON_MD_TUNE)) {
			wnd.open("project_settings")
		}
		widgets.tooltip("Open Engine & Project Settings")
	case .Spawn_Bare_Floor:
		if im.Button(fmt.ctprintf("%s Spawn Bare Floor", icons.ICON_MD_BUILD)) {
			_spawn_bare_floor()
		}
		widgets.tooltip("Undoably adds a static 20x1x20 Floor with BoxCollider")
	case .Spawn_Bare_Body_Pawn:
		if im.Button(fmt.ctprintf("%s Spawn Bare Body Pawn", icons.ICON_MD_DIRECTIONS_RUN)) {
			_spawn_bare_body_pawn()
		}
		widgets.tooltip("Undoably adds unscripted 'BodyPawn' (CharacterController3D only, no camera) so YOU control possession")
	case .Spawn_Bare_Camera_Pawn:
		if im.Button(fmt.ctprintf("%s Spawn Bare Camera Pawn", icons.ICON_MD_VIDEOCAM)) {
			_spawn_bare_camera_pawn()
		}
		widgets.tooltip("Undoably adds independent 'CameraPawn' at root so you possess BodyPawn separately")
	}
}

// =============================================================================
// Reader Panes (Lessons / Glossary / Live Audit)
// =============================================================================

@(private = "file")
_draw_badge :: proc(label: string, bg, fg: im.Vec4) {
	if label == "" do return
	cstr := strings.clone_to_cstring(label, context.temp_allocator)
	sz := im.CalcTextSize(cstr)
	pad_x: f32 = 7.0
	pad_y: f32 = 2.0
	w := sz.x + pad_x * 2.0
	h := sz.y + pad_y * 2.0
	pos := im.GetCursorScreenPos()
	dl := im.GetWindowDrawList()
	im.DrawList_AddRectFilled(dl, pos, {pos.x + w, pos.y + h}, im.GetColorU32ImVec4(bg), 4.0)
	im.DrawList_AddText(dl, {pos.x + pad_x, pos.y + pad_y}, im.GetColorU32ImVec4(fg), cstr)
	im.Dummy({w, h})
}

@(private = "file")
_draw_lesson_reader :: proc(lesson_idx: int) {
	if lesson_idx < 0 || lesson_idx >= len(ig.GUIDE_LESSONS) do return
	l := ig.GUIDE_LESSONS[lesson_idx]
	p := thm.palette()

	// Header + difficulty pill
	widgets.text_colored(p.accent, l.title)
	im.SameLine(0, 10.0)
	if l.difficulty != "" {
		_draw_badge(l.difficulty, thm.with_alpha(p.accent, 0.18), p.accent)
	}
	if l.subtag != "" {
		im.SameLine(0, 6.0)
		_draw_badge(l.subtag, thm.with_alpha(p.text_secondary, 0.14), p.text_secondary)
	}
	im.Separator()
	im.Spacing()

	_draw_rich_text(fmt.tprintf("ov_%d", lesson_idx), l.overview, p.text_primary)
	im.Spacing()

	// Tier 3 Search Bar: Filter steps inside the open lesson
	step_res := widgets.search_bar(_guide_ui.step_filter_buf[:], widgets.Search_Bar_Opts{
		id            = "##guide_step_filter",
		hint          = "Tier 3 — Filter steps inside this lesson (e.g. jump, eye, stack, yaw)...",
		mode          = .Toolbar,
		clear_tooltip = "Clear step filter",
	})
	im.Separator()
	im.Spacing()

	shown_steps := 0
	for step, si in l.steps {
		if !ig.guide_step_matches_filter(step, step_res.query) do continue
		shown_steps += 1
		global_bit := clamp(lesson_idx * 12 + si, 0, _MAX_TRACKED_STEPS - 1)

		im.PushID(fmt.ctprintf("step_%d_%d", lesson_idx, si))
		done := _guide_ui.completed_steps[global_bit]
		if im.Checkbox("##done", &done) {
			_guide_ui.completed_steps[global_bit] = done
		}
		widgets.tooltip("Mark this step completed in your personal progress checklist")
		im.SameLine(0, 8.0)
		title_col := done ? p.status_success : p.text_primary
		_draw_rich_text(fmt.tprintf("st_%d_%d", lesson_idx, si), step.title, title_col)

		im.Indent(24.0)
		_draw_rich_text(fmt.tprintf("sd_%d_%d", lesson_idx, si), step.detail, p.text_secondary)
		if step.action_hint != "" {
			_draw_rich_text(fmt.tprintf("sh_%d_%d", lesson_idx, si), fmt.tprintf("Next: %s", step.action_hint), p.status_warning)
		}
		im.Unindent(24.0)
		im.Spacing()
		im.PopID()
	}

	if shown_steps == 0 {
		widgets.text_disabled("No steps inside this lesson match the Tier-3 filter.")
		im.Spacing()
	}

	if l.code != "" {
		im.Separator()
		im.Spacing()
		_ = widgets.copyable_code_block(fmt.tprintf("guide_code_%d", lesson_idx), l.code, l.code_title)
		im.Spacing()
	}

	if l.tip != "" {
		im.Separator()
		im.Spacing()
		_draw_rich_text(fmt.tprintf("tip_%d", lesson_idx), fmt.tprintf("Tip: %s", l.tip), p.status_success)
	}

	if len(l.actions) > 0 {
		im.Spacing()
		im.Separator()
		widgets.text_disabled("Quick Actions:")
		for ak, ai in l.actions {
			if ai > 0 do im.SameLine(0, 8.0)
			_draw_action_button(ak)
		}
	}
}

@(private = "file")
_draw_glossary_reader :: proc(term_idx: int) {
	if term_idx < 0 || term_idx >= len(ig.GLOSSARY_TERMS) do return
	gt := ig.GLOSSARY_TERMS[term_idx]
	p := thm.palette()

	widgets.text_coloredf(p.accent, "%s  %s", icons.ICON_MD_MENU_BOOK, gt.term)
	if gt.stands_for != "" {
		widgets.text_colored(p.status_warning, gt.stands_for)
	}
	_draw_badge(ig.GLOSSARY_DOMAIN_LABELS[gt.domain], thm.with_alpha(p.accent, 0.16), p.accent)
	im.Separator()
	im.Spacing()

	widgets.text_colored(p.text_primary, "Plain English:")
	im.Indent(12.0)
	widgets.text_wrapped(gt.plain_english)
	im.Unindent(12.0)
	im.Spacing()

	if gt.analogy != "" {
		widgets.text_colored(p.text_primary, "Real-World Analogy:")
		im.Indent(12.0)
		widgets.text_wrapped(gt.analogy)
		im.Unindent(12.0)
		im.Spacing()
	}

	if gt.in_haati != "" {
		widgets.text_colored(p.status_success, "Inside Haati:")
		im.Indent(12.0)
		widgets.text_wrapped(gt.in_haati)
		im.Unindent(12.0)
		im.Spacing()
	}

	if gt.aliases != "" {
		im.Separator()
		widgets.text_disabledf("Matches searches for: %s", gt.aliases)
	}

	if len(gt.related_ids) > 0 {
		im.Spacing()
		widgets.text_disabled("Related Terms (Hover or Click):")
		for rid, ri in gt.related_ids {
			if rel_t, ok := ig.guide_find_term_by_id(rid); ok {
				if ri > 0 do im.SameLine(0, 8.0)
				im.PushID(fmt.ctprintf("rel_%s_%d", gt.id, ri))
				if im.SmallButton(strings.clone_to_cstring(rel_t.term, context.temp_allocator)) {
					_jump_to_glossary_term(rel_t.id)
				}
				if im.IsItemHovered() {
					_draw_term_tooltip(rel_t)
				}
				im.PopID()
			}
		}
	}
}

@(private = "file")
_draw_audit_reader :: proc(rep: ig.Scene_Audit_Report, filter_idx: int) {
	p := thm.palette()
	widgets.text_coloredf(p.accent, "%s  Live Scene & System Audit", icons.ICON_MD_CHECK)
	widgets.text_disabled("Inspects your currently open Scene, Camera, Physics colliders, CharacterController3D, and MHGUI controls.")
	im.Separator()
	im.Spacing()

	widgets.textf(
		"Entities: %d  |  Cameras: %d  |  Ground/CSG: %d  |  CharacterControllers: %d  |  UI Nodes: %d  |  Warnings: %d",
		rep.entity_count, rep.camera_count, rep.ground_count, rep.char_count, rep.ui_control_count, rep.warn_count,
	)
	im.Separator()
	im.Spacing()

	q_audit := engine.buf_str(_guide_ui.inner_search_bufs[.Live_Audit][:])
	terms := widgets.search_terms(q_audit)
	warn_only := _guide_ui.active_subtag[.Live_Audit] == 1

	shown := 0
	for item, idx in rep.items {
		if warn_only && item.status != .Warn do continue
		if len(terms) > 0 {
			combined := fmt.tprintf("%s %s %s", item.title, item.detail, item.fix_hint)
			if !widgets.search_match(combined, terms) do continue
		}
		shown += 1

		col := p.status_success
		ic  := icons.ICON_MD_CHECK
		switch item.status {
		case .Pass: col = p.status_success; ic = icons.ICON_MD_CHECK
		case .Warn: col = p.status_warning; ic = icons.ICON_MD_WARNING
		case .Info: col = p.accent;         ic = icons.ICON_MD_INFO
		}

		is_sel := (filter_idx == idx)
		im.PushID(fmt.ctprintf("aud_%d", idx))
		if is_sel {
			im.PushStyleColorImVec4(.Text, col)
		}
		widgets.text_coloredf(col, "%s  %s", ic, item.title)
		if is_sel do im.PopStyleColor()
		im.Indent(20.0)
		widgets.text_wrapped(item.detail)
		if item.fix_hint != "" {
			widgets.text_coloredf(p.status_warning, "Fix / Next: %s", item.fix_hint)
		}
		im.Unindent(20.0)
		im.Spacing()
		im.PopID()
	}
	if shown == 0 {
		widgets.text_disabled("No audit checks match your current filter.")
	}

	im.Separator()
	im.Spacing()
	widgets.text_disabled("Quick Scene Helpers (Undoable, Zero Prebuilt Script):")
	_spawn_floor_btn := fmt.ctprintf("%s Spawn Bare Floor", icons.ICON_MD_BUILD)
	if im.Button(_spawn_floor_btn) {
		_spawn_bare_floor()
	}
	im.SameLine(0, 8.0)
	_draw_action_button(.Spawn_Bare_Body_Pawn)
	im.SameLine(0, 8.0)
	_draw_action_button(.Spawn_Bare_Camera_Pawn)
	im.SameLine(0, 8.0)
	_draw_action_button(.Open_Blueprint_Studio)
}

// =============================================================================
// Main Registered Window (`@(editor_window)`)
// =============================================================================

@(editor_window={id="interactive_guide", title="Interactive Builder Guide", icon="LIGHTBULB", width=1160, height=740})
interactive_guide_window_draw :: proc() {
	p := thm.palette()

	// Top Header Bar
	widgets.text_coloredf(p.accent, "%s  Haati Interactive Builder Guide", icons.ICON_MD_LIGHTBULB)
	im.SameLine(0, 14.0)
	widgets.text_disabled("Zero-coding friendly • Hover any underlined term (like Heap, CSG, SDF/FSD) • Nested search")
	if _guide_ui.status_banner != "" && im.GetTime() < _guide_ui.status_until {
		im.SameLine(0, 14.0)
		widgets.text_colored(p.status_success, _guide_ui.status_banner)
	}
	im.Separator()

	if im.BeginTable("##ig_3col", 3, im.TableFlags_Resizable | im.TableFlags_BordersInnerV) {
		im.TableSetupColumn("1. Search Areas", {.WidthFixed}, 250.0)
		im.TableSetupColumn("2. Topic Filter", {.WidthFixed}, 290.0)
		im.TableSetupColumn("3. Interactive Guide", {.WidthStretch})
		im.TableNextRow()

		// -----------------------------------------------------------------
		// TIER 1 (Left Column): Search Bar FOR the Search Areas ("Outer Search")
		// -----------------------------------------------------------------
		im.TableSetColumnIndex(0)
		if im.BeginChild("##ig_col_outer", {0, 0}, {}) {
			widgets.text_colored(p.accent, "Tier 1: Search Areas")
			outer_res := widgets.search_bar(_guide_ui.outer_search_buf[:], widgets.Search_Bar_Opts{
				id            = "##ig_outer_search",
				hint          = "Search areas (character, csg, app, terms)...",
				mode          = .Toolbar,
				enter_returns = true,
				clear_tooltip = "Clear search area filter",
			})
			if outer_res.submitted {
				_guide_ui.focus_inner_search_next = true
			}
			im.Separator()

			matching_scopes := ig.guide_search_scopes(outer_res.query, context.temp_allocator)
			active_still_visible := false
			for sid in matching_scopes {
				if sid == _guide_ui.active_scope {
					active_still_visible = true
					break
				}
			}
			if !active_still_visible && len(matching_scopes) > 0 {
				_guide_ui.active_scope = matching_scopes[0]
			}

			for sid in matching_scopes {
				sc := ig.GUIDE_SCOPES[sid]
				is_sel := (_guide_ui.active_scope == sid)
				im.PushID(fmt.ctprintf("scope_%d", int(sid)))
				lbl := fmt.ctprintf("%s  %s", _scope_icon(sid), sc.title)
				if im.Selectable(lbl, is_sel) {
					_guide_ui.active_scope = sid
					_guide_ui.has_back_nav = false
				}
				if im.IsItemHovered() {
					im.BeginTooltip()
					im.PushTextWrapPos(im.GetCursorPosX() + 280.0)
					widgets.text_colored(p.accent, sc.title)
					widgets.text_wrapped(sc.short_desc)
					im.PopTextWrapPos()
					im.EndTooltip()
				}
				widgets.text_disabledf("   %s", sc.short_desc)
				im.Spacing()
				im.PopID()
			}
			if len(matching_scopes) == 0 {
				widgets.text_disabled("No search area matches that query.")
			}
		}
		im.EndChild()

		// -----------------------------------------------------------------
		// TIER 2 (Middle Column): Scoped Inner Search Bar + Chips + Topic List
		// -----------------------------------------------------------------
		cur_scope_id := _guide_ui.active_scope
		cur_scope := ig.GUIDE_SCOPES[cur_scope_id]

		im.TableSetColumnIndex(1)
		if im.BeginChild("##ig_col_inner", {0, 0}, {}) {
			widgets.text_coloredf(p.accent, "Tier 2: Inside %s", cur_scope.title)
			if _guide_ui.focus_inner_search_next {
				im.SetKeyboardFocusHere(0)
				_guide_ui.focus_inner_search_next = false
			}
			inner_res := widgets.search_bar(_guide_ui.inner_search_bufs[cur_scope_id][:], widgets.Search_Bar_Opts{
				id            = fmt.ctprintf("##ig_inner_%d", int(cur_scope_id)),
				hint          = strings.clone_to_cstring(cur_scope.inner_hint, context.temp_allocator),
				mode          = .Toolbar,
				clear_tooltip = "Clear scoped topic search",
			})

			// Subtag chips (`All` + scope subtags)
			if len(cur_scope.subtags) > 0 {
				if cur_scope_id == .Glossary {
					all_sel := (_guide_ui.glossary_domain_filter < 0)
					if im.SmallButton(all_sel ? "[All]" : "All") {
						_guide_ui.glossary_domain_filter = -1
					}
					for dlbl, d in ig.GLOSSARY_DOMAIN_LABELS {
						im.SameLine(0, 4.0)
						di := int(d)
						// Keep compact row wrapping cleanly
						if im.GetContentRegionAvail().x < 110.0 {
							im.NewLine()
						}
						txt := (_guide_ui.glossary_domain_filter == di) ? fmt.ctprintf("[%s]", dlbl) : strings.clone_to_cstring(dlbl, context.temp_allocator)
						if im.SmallButton(txt) {
							_guide_ui.glossary_domain_filter = di
						}
					}
				} else {
					all_sel := (_guide_ui.active_subtag[cur_scope_id] == 0)
					if im.SmallButton(all_sel ? "[All]" : "All") {
						_guide_ui.active_subtag[cur_scope_id] = 0
					}
					for st, si in cur_scope.subtags {
						im.SameLine(0, 4.0)
						chip_idx := si + 1
						if im.GetContentRegionAvail().x < 95.0 {
							im.NewLine()
						}
						txt := (_guide_ui.active_subtag[cur_scope_id] == chip_idx) ? fmt.ctprintf("[%s]", st) : strings.clone_to_cstring(st, context.temp_allocator)
						if im.SmallButton(txt) {
							_guide_ui.active_subtag[cur_scope_id] = chip_idx
						}
					}
				}
			}
			im.Separator()

			match_count := 0
			if cur_scope_id == .Glossary {
				term_indices := ig.guide_search_glossary(inner_res.query, _guide_ui.glossary_domain_filter, context.temp_allocator)
				match_count = len(term_indices)
				if match_count > 0 {
					sel_found := false
					for ti in term_indices {
						if ti == _guide_ui.selected_term_idx {
							sel_found = true
							break
						}
					}
					if !sel_found do _guide_ui.selected_term_idx = term_indices[0]
				}
				for ti in term_indices {
					gt := ig.GLOSSARY_TERMS[ti]
					is_sel := (_guide_ui.selected_term_idx == ti)
					im.PushID(fmt.ctprintf("gl_%d", ti))
					if im.Selectable(fmt.ctprintf("%s  —  %s", gt.term, gt.stands_for), is_sel) {
						_guide_ui.selected_term_idx = ti
					}
					if im.IsItemHovered() {
						_draw_term_tooltip(gt)
					}
					im.PopID()
				}
			} else if cur_scope_id == .Live_Audit {
				rep := ig.guide_audit_active_scene(context.temp_allocator)
				match_count = len(rep.items)
				for item, idx in rep.items {
					is_sel := (_guide_ui.selected_audit_idx == idx)
					ic := icons.ICON_MD_CHECK
					if item.status == .Warn do ic = icons.ICON_MD_WARNING
					else if item.status == .Info do ic = icons.ICON_MD_INFO
					im.PushID(fmt.ctprintf("au_nav_%d", idx))
					if im.Selectable(fmt.ctprintf("%s  %s", ic, item.title), is_sel) {
						_guide_ui.selected_audit_idx = idx
					}
					im.PopID()
				}
			} else {
				chip := _guide_ui.active_subtag[cur_scope_id]
				subtag_str := ""
				if chip > 0 && (chip - 1) < len(cur_scope.subtags) {
					subtag_str = cur_scope.subtags[chip - 1]
				}
				lesson_indices := ig.guide_search_lessons_in_scope(cur_scope_id, inner_res.query, subtag_str, context.temp_allocator)
				match_count = len(lesson_indices)
				if match_count > 0 {
					sel_ok := false
					for li in lesson_indices {
						if li == _guide_ui.selected_lesson[cur_scope_id] {
							sel_ok = true
							break
						}
					}
					if !sel_ok do _guide_ui.selected_lesson[cur_scope_id] = lesson_indices[0]
				}
				for li in lesson_indices {
					l := ig.GUIDE_LESSONS[li]
					is_sel := (_guide_ui.selected_lesson[cur_scope_id] == li)
					im.PushID(fmt.ctprintf("les_%d", li))
					if im.Selectable(strings.clone_to_cstring(l.title, context.temp_allocator), is_sel) {
						_guide_ui.selected_lesson[cur_scope_id] = li
					}
					widgets.text_disabledf("   [%s] %s", l.difficulty, l.subtag)
					im.Spacing()
					im.PopID()
				}
			}

			// Cross-scope rescue pill when narrowed search misses inside the current area
			if match_count == 0 && inner_res.query != "" {
				widgets.text_disabled("No matches in this area.")
				best_s, best_cnt, _ := ig.guide_count_cross_scope_matches(cur_scope_id, inner_res.query)
				if best_cnt > 0 {
					im.Spacing()
					best_title := ig.GUIDE_SCOPES[best_s].title
					if im.Button(fmt.ctprintf("Found %d in '%s' -> Switch", best_cnt, best_title)) {
						saved_q := inner_res.query
						buf := _guide_ui.inner_search_bufs[best_s][:]
						n := min(len(saved_q), len(buf) - 1)
						if n > 0 do copy(buf[:n], saved_q[:n])
						buf[n] = 0
						_guide_ui.active_scope = best_s
						_guide_ui.active_subtag[best_s] = 0
						if best_s == .Glossary do _guide_ui.glossary_domain_filter = -1
					}
				}
			}
		}
		im.EndChild()

		// -----------------------------------------------------------------
		// TIER 3 (Right Column): Interactive Reader + In-Lesson Step Filter
		// -----------------------------------------------------------------
		im.TableSetColumnIndex(2)
		if im.BeginChild("##ig_col_reader", {0, 0}, {}) {
			if _guide_ui.has_back_nav && cur_scope_id == .Glossary {
				back_lbl := ig.GUIDE_SCOPES[_guide_ui.back_scope].title
				if im.SmallButton(fmt.ctprintf("%s Back to %s", icons.ICON_MD_ARROW_LEFT, back_lbl)) {
					_guide_ui.active_scope = _guide_ui.back_scope
					_guide_ui.has_back_nav = false
				}
				im.Separator()
			}

			switch cur_scope_id {
			case .Glossary:
				_draw_glossary_reader(_guide_ui.selected_term_idx)
			case .Live_Audit:
				rep := ig.guide_audit_active_scene(context.temp_allocator)
				_draw_audit_reader(rep, _guide_ui.selected_audit_idx)
			case .Start_Zero, .Character_DIY, .Worlds_CSG_SDF, .Physics, .Input, .Scripting, .Any_Program:
				lesson_indices := ig.guide_search_lessons_in_scope(cur_scope_id, "", "", context.temp_allocator)
				sel_li := _guide_ui.selected_lesson[cur_scope_id]
				valid_sel := sel_li >= 0 && sel_li < len(ig.GUIDE_LESSONS) && ig.GUIDE_LESSONS[sel_li].scope == cur_scope_id
				if !valid_sel && len(lesson_indices) > 0 {
					sel_li = lesson_indices[0]
					_guide_ui.selected_lesson[cur_scope_id] = sel_li
					valid_sel = true
				}
				if valid_sel {
					_draw_lesson_reader(sel_li)
				} else {
					widgets.text_disabled("Select a topic from the middle column.")
				}
			}
		}
		im.EndChild()

		im.EndTable()
	}
}
