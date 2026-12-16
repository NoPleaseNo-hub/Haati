package editor

import "core:fmt"
import "core:strings"
import "core:encoding/uuid"
import im "haati:external/odin-imgui"
import "menu"
import engine "../engine"
import "undo"
import "haati:editor/widgets"
import "haati:editor/icons"
import wnd "haati:editor/window"

@(private="file")
_history_selected: int = -1

@(private="file")
_history_last_count: int

@(private="file")
_history_split_ratio: f32 = 0.6

draw_history_view :: proc() {
	if !wnd.begin(icons.TITLE_HISTORY, &menu.show_history, {.NoCollapse}) {
		im.End()
		return
	}
	defer im.End()

	wnd.scoped_window_zoom(icons.TITLE_HISTORY)
	wnd.decorate_floating_window(icons.TITLE_HISTORY, &menu.show_history)

	s := undo.get()
	if s == nil {
		im.TextDisabled("Undo stack unavailable")
		return
	}

	if im.Button("Undo") {
		undo.apply_undo(s)
	}
	im.SameLine()
	if im.Button("Redo") {
		undo.apply_redo(s)
	}
	im.SameLine()
	if im.Button("Clear") {
		undo.clear(s)
		_history_selected = -1
	}

	items := undo.entries(s)
	top := undo.top_index(s)

	im.SameLine()
	im.Text("top=%d  entries=%d", i32(top), i32(len(items)))

	avail := im.GetContentRegionAvail()
	split_total := max(avail.y - widgets.SPLITTER_SIZE, f32(2.0))
	MIN_PANE :: f32(60)
	eff_min := min(MIN_PANE, split_total * 0.5)
	list_h := clamp(split_total * _history_split_ratio, eff_min, split_total - eff_min)
	details_h := max(split_total - list_h, eff_min)

	im.BeginChild("HistoryList", im.Vec2{0, list_h}, {.Borders})
	{
		max_index := len(items)

		if im.IsWindowFocused() {
			if im.IsKeyPressed(.UpArrow) {
				if _history_selected > 0 do _history_selected -= 1
				im.SetScrollHereY(0)
			}
			if im.IsKeyPressed(.DownArrow) {
				if _history_selected < max_index do _history_selected += 1
				im.SetScrollHereY(1)
			}
			if im.IsKeyPressed(.Enter) && _history_selected >= 0 {
				undo.jump_to(s, _history_selected)
			}
		}

		if im.Selectable("<initial>", _history_selected == 0, {.SpanAllColumns}) {
			_history_selected = 0
		}
		if im.IsItemHovered() && im.IsMouseDoubleClicked(.Left) {
			undo.jump_to(s, 0)
		}

		for entry, i in items {
			step_index := i + 1
			status: string
			// While playing, steps from before Play don't move (undo.play_begin).
			locked := s.playing && !entry.in_play
			if locked {
				status = "before Play"
			} else if step_index <= top {
				status = "done"
			} else {
				status = "redo"
			}
			is_current := step_index == top
			label := entry.label
			if label == "" do label = "(unlabeled)"
			safe_lbl := label
			if strings.contains(safe_lbl, "##") {
				safe_lbl, _ = strings.replace_all(safe_lbl, "##", "# #", context.temp_allocator)
			}
			row := fmt.tprintf("%s %2d. %s  [%s]##hist_%d", is_current ? ">" : " ", step_index, safe_lbl, status, step_index)
			crow := strings.clone_to_cstring(row, context.temp_allocator)

			text_col := im.GetStyleColorVec4(.Text)^
			if is_current {
				text_col = im.Vec4{0.9, 0.8, 0.3, 1}
			} else if step_index > top || locked {
				text_col = im.GetStyleColorVec4(.TextDisabled)^
			}
			im.PushStyleColorImVec4(.Text, text_col)

			if im.Selectable(crow, _history_selected == step_index, {.SpanAllColumns}) {
				_history_selected = step_index
			}
			im.PopStyleColor()

			if im.IsItemHovered() && im.IsMouseDoubleClicked(.Left) {
				undo.jump_to(s, step_index)
			}
		}

		if len(items) > _history_last_count {
			im.SetScrollHereY(1)
		}
		_history_last_count = len(items)
	}
	im.EndChild()

	if widgets.splitter("##hsplit", false, &list_h, &details_h, eff_min, eff_min) && split_total > 1.0 {
		_history_split_ratio = clamp(list_h / split_total, 0.05, 0.95)
	}

	im.BeginChild("HistoryDetails", im.Vec2{0, 0}, {.Borders})
	defer im.EndChild()

	if _history_selected < 0 {
		im.TextDisabled("Select an entry to see details")
		return
	}
	if _history_selected == 0 {
		im.Text("Initial state")
		im.TextDisabled("Double-click any row to jump to that step.")
		return
	}
	if _history_selected > len(items) {
		_history_selected = -1
		return
	}

	entry := items[_history_selected - 1]
	_draw_history_entry_details(&entry)
}

@(private="file")
// The details pane, as ONE read-only text field so it can be selected and
// copied — the same treatment the console's detail pane gets, and for the same
// reason: these are values you want to paste into a bug report or diff against
// what you expected.
_draw_history_entry_details :: proc(entry: ^undo.Entry) {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "Label: %s\n", entry.label)
	_append_command_details(&b, &entry.cmd, 0)

	text := strings.to_string(b)
	widgets.readonly_multiline("##history_detail_text", text, {-1, -1}, word_wrap = true)
}

@(private="file")
_append_command_details :: proc(b: ^strings.Builder, cmd: ^undo.Command, depth: int) {
	switch v in cmd {
	case undo.Value_Command:
		_append_value_details(b, v, depth)
	case undo.Structural_Command:
		_append_structural_details(b, v, depth)
	case undo.Group_Command:
		fmt.sbprintf(b, "%sGroup (%d sub-commands)\n", _indent(depth), len(v.subs))
		for i in 0 ..< len(v.subs) {
			sub := v.subs[i]
			_append_command_details(b, &sub, depth + 1)
		}
	case undo.Selection_Command:
		fmt.sbprintf(b, "%sSelection change\n", _indent(depth))
		_append_selection_state(b, "before", v.before, depth + 1)
		_append_selection_state(b, "after", v.after, depth + 1)
	case undo.Dropdown_Revert_Command:
		fmt.sbprintf(b, "%sOverride reverted (%v): %q\n",
			_indent(depth), v.kind, v.property_path)
	case undo.Record_Override_Command:
		fmt.sbprintf(b, "%sPrefab override created: lid %v %q\n",
			_indent(depth), v.target_lid, v.property_path)
	case undo.Prefab_Apply_Command:
		fmt.sbprintf(b, "%sOverrides applied to %d prefab file(s), instance lid %v\n",
			_indent(depth), len(v.files), v.host_local_id)
	}
}

@(private="file")
_append_selection_state :: proc(b: ^strings.Builder, name: string, st: undo.Selection_State, depth: int) {
	indent := _indent(depth)
	fmt.sbprintf(b, "%s%s: %d scene, %d project\n", indent, name, len(st.scene), len(st.proj))
	for it in st.scene {
		resolved := "unresolved"
		if sc := undo.resolve_scene(it.scene); sc != nil {
			if tH, ok := engine.scene_find_selectable_transform_local_id(sc, it.local_id); ok {
				w := engine.ctx_world()
				if t := engine.pool_get(&w.transforms, engine.Handle(tH)); t != nil do resolved = t.name
			}
		}
		fmt.sbprintf(b, "%s  local_id=%d  %s\n", indent, i64(it.local_id), resolved)
	}
	for r in st.proj {
		path := "(deleted)"
		if p, ok := engine.asset_db_get_path(uuid.Identifier(r.guid)); ok do path = p
		if r.local_id != 0 {
			fmt.sbprintf(b, "%s  %s : sub %d\n", indent, path, i64(r.local_id))
		} else {
			fmt.sbprintf(b, "%s  %s\n", indent, path)
		}
	}
}

@(private="file")
_append_value_details :: proc(b: ^strings.Builder, v: undo.Value_Command, depth: int) {
	indent := _indent(depth)
	fmt.sbprintf(b, "%sValue edit\n", indent)
	_append_target(b, v.target, depth + 1)
	fmt.sbprintf(b, "%s  old: %s\n", indent, history_format_value_payload(v.old_json, 512, context.temp_allocator))
	fmt.sbprintf(b, "%s  new: %s\n", indent, history_format_value_payload(v.new_json, 512, context.temp_allocator))
}

@(private="file")
_append_target :: proc(b: ^strings.Builder, t: undo.Property_Target, depth: int) {
	indent := _indent(depth)
	kind_str: string
	switch t.kind {
	case .None:   kind_str = "None"
	case .Pooled: kind_str = t.handle.type_key == .Transform ? "Transform" : "Component"
	case .Raw:    kind_str = "Raw"
	case .Asset:  kind_str = "Asset"
	case .Scene:  kind_str = "Scene"
	}
	fmt.sbprintf(b, "%starget: kind=%s local_id=%d handle=%d:%d:%d offset=%d type=%v\n",
		indent, kind_str, i64(t.local_id),
		t.handle.index, t.handle.generation, t.handle.type_key,
		t.offset, t.type_id)

	w := engine.ctx_world()
	resolved := "unresolved"
	if w != nil {
		switch t.kind {
		case .None:
		case .Raw:
			if t.raw_ptr != nil do resolved = "raw"
		case .Asset:
			if path, ok := engine.asset_db_get_path(uuid.Identifier(t.asset_guid)); ok {
				resolved = path
			}
		case .Scene:
			if sc := undo.resolve_scene(t.scene); sc != nil {
				resolved = sc.path != "" ? sc.path : "Scene"
			}
		case .Pooled:
			// resolve_pooled_base falls back to a scene local_id scan, so
			// entries stay resolvable after undo/redo recreated the object
			// under a fresh handle.
			if base, h, ok := undo.resolve_pooled_base(t); ok {
				if h.type_key == .Transform {
					tr := cast(^engine.Transform)base
					resolved = tr.name
				} else {
					c := cast(^engine.CompData)base
					if ot := engine.pool_get(&w.transforms, engine.Handle(c.owner)); ot != nil {
						resolved = ot.name
					}
				}
			}
		}
	}
	fmt.sbprintf(b, "%s  resolved: %s\n", indent, resolved)
}

@(private="file")
_append_structural_details :: proc(b: ^strings.Builder, sc: undo.Structural_Command, depth: int) {
	indent := _indent(depth)
	switch v in sc {
	case undo.Reparent_Command:
		fmt.sbprintf(b, "%sReparent: node=%d  old_parent=%d -> new_parent=%d  (idx %d -> %d)" + "\n",
			indent,
			i64(v.node_local_id),
			i64(v.old_parent_local_id),
			i64(v.new_parent_local_id),
			v.old_index,
			v.new_index)
	case undo.Create_Subtree_Command:
		fmt.sbprintf(b, "%sCreate: parent=%d  root=%d  idx=%d  payload=%d bytes" + "\n",
			indent,
			i64(v.parent_local_id),
			i64(v.root_local_id),
			v.sibling_index,
			len(v.payload))
	case undo.Delete_Subtree_Command:
		fmt.sbprintf(b, "%sDelete: parent=%d  root=%d  idx=%d  payload=%d bytes" + "\n",
			indent,
			i64(v.parent_local_id),
			i64(v.root_local_id),
			v.sibling_index,
			len(v.payload))
	case undo.Add_Component_Command:
		fmt.sbprintf(b, "%sAdd Component: owner=%d  type=%v  comp_local_id=%d  idx=%d  payload=%d bytes" + "\n",
			indent,
			i64(v.owner_local_id),
			v.type_key,
			i64(v.comp_local_id),
			v.list_index,
			len(v.payload))
	case undo.Remove_Component_Command:
		fmt.sbprintf(b, "%sRemove Component: owner=%d  type=%v  comp_local_id=%d  idx=%d  payload=%d bytes" + "\n",
			indent,
			i64(v.owner_local_id),
			v.type_key,
			i64(v.comp_local_id),
			v.list_index,
			len(v.payload))
	case undo.Reorder_Components_Command:
		fmt.sbprintf(b, "%sReorder Components: owner=%d  %d -> %d" + "\n",
			indent,
			i64(v.owner_local_id),
			v.old_index,
			v.new_index)
	case undo.Remove_Unknown_Component_Command:
		fmt.sbprintf(b, "%sRemove Missing Component: owner=%d  comp_local_id=%d  idx=%d  payload=%d bytes" + "\n",
			indent,
			i64(v.owner_local_id),
			i64(v.comp_local_id),
			v.list_index,
			len(v.payload))
	}
}

@(private="file")
_indent :: proc(depth: int) -> string {
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	for _ in 0 ..< depth {
		strings.write_string(&b, "  ")
	}
	return strings.to_string(b)
}

// Formats an undo value payload cleanly for human-readable History inspection:
// binary `HTSNP001` snapshots (or payloads containing NUL bytes) render as a
// compact byte-size summary instead of truncating ImGui text at `\x00`, and
// text payloads truncate strictly on UTF-8 rune boundaries.
history_format_value_payload :: proc(raw: []byte, max_chars := 512, allocator := context.temp_allocator) -> string {
	if len(raw) == 0 do return strings.clone("<empty>", allocator)
	if len(raw) >= 8 && string(raw[:8]) == "HTSNP001" {
		return fmt.aprintf("<binary snapshot: %d bytes>", len(raw), allocator = allocator)
	}
	for b in raw {
		if b == 0 {
			return fmt.aprintf("<binary payload: %d bytes>", len(raw), allocator = allocator)
		}
	}
	s := string(raw)
	if len(s) <= max_chars do return strings.clone(s, allocator)
	prefix := widgets.utf8_safe_prefix(s, max_chars)
	return fmt.aprintf("%s ...(%d bytes)", prefix, len(s), allocator = allocator)
}
