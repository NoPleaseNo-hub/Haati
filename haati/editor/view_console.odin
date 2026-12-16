package editor

import "core:fmt"
import "core:strings"
import "core:path/filepath"
import "core:time"
import im "haati:external/odin-imgui"
import "menu"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import "../engine/log"
import "haati:editor/icons"
import wnd "haati:editor/window"

_console_last_count: int
_console_show_info:    bool = true
_console_show_warning: bool = true
_console_show_error:   bool = true
_console_clear_on_play: bool = true
_console_filter: [256]u8
_console_selected_id: u64 // log.Entry.id of the row shown in the detail pane
_console_scroll_to_sel: bool // scroll the selected row into view next frame
_console_split_ratio: f32 = 0.72 // rows pane share of the rows/detail split

// Semantic console text colors adapted to the active dark or light theme.
_console_level_color :: proc(level: log.Level) -> im.Vec4 {
	p := thm.palette()
	switch level {
	case .Info:    return p.text_secondary
	case .Warning: return p.status_warning
	case .Error:   return p.status_error
	}
	return p.text_primary
}

_console_level_icon :: proc(level: log.Level) -> string {
	switch level {
	case .Info:    return icons.ICON_MD_INFO
	case .Warning: return icons.ICON_MD_WARNING
	case .Error:   return icons.ICON_MD_ERROR
	}
	return icons.ICON_MD_INFO
}

// The raw codepoint of each level icon, for per-glyph metric lookups.
_console_level_codepoint :: proc(level: log.Level) -> rune {
	for r in _console_level_icon(level) do return r // single-rune icon strings
	return 0
}

// Unity-style source line: "procedure (at path/to/file.odin:42)".
_console_loc_line :: proc(entry: log.Entry) -> cstring {
	name := entry.loc.procedure
	if name == "" do name = filepath.base(entry.loc.file_path)
	return fmt.ctprintf("%s (at %s:%d)", name, entry.loc.file_path, entry.loc.line)
}

// Local wall-clock "[hh:mm:ss]" prefix for a log entry.
_console_time_str :: proc(t: time.Time) -> string {
	h, m, s := time.clock_from_time(t)
	return fmt.tprintf("[%02d:%02d:%02d]", h, m, s)
}

draw_status_bar :: proc() {
	// Publish app-process log entries queued by the play pipe reader. The
	// status bar draws every frame (the console window may be hidden), so
	// this is the reliable once-per-frame drain point.
	log.drain()

	style := im.GetStyle()
	p := thm.palette()
	height := im.GetFrameHeight() + 4
	im.PushStyleColorImVec4(.WindowBg, p.bg_canvas)
	im.PushStyleVarImVec2(.WindowPadding, {style.WindowPadding.x, 3})
	opened := im.BeginViewportSideBar("##StatusBar", im.GetMainViewport(), .Down, height, {.NoScrollbar, .NoSavedSettings, .NoScrollWithMouse})
	im.PopStyleVar()
	im.PopStyleColor()
	if !opened {
		im.End()
		return
	}
	defer im.End()

	// Right-aligned live WolfGuard V4 Shield pill + clean theme badge in status bar
	shield_lbl, _ := wolf_guard_shield_pill_label()
	shield_w := im.CalcTextSize(shield_lbl).x + 18
	theme_badge := thm.display_name(thm.active())
	badge_w := im.CalcTextSize(theme_badge).x + 24
	right_w := shield_w + badge_w + style.ItemSpacing.x + 10

	n := len(log.entries)
	if n > 0 {
		last := log.entries[n - 1]
		im.PushClipRect(im.GetCursorScreenPos(), {im.GetWindowPos().x + im.GetWindowWidth() - right_w - 8, im.GetWindowPos().y + height}, true)
		widgets.text_coloredf(_console_level_color(last.level), "%s %s  %s", _console_level_icon(last.level), _console_time_str(last.time), last.message)
		im.PopClipRect()
		im.SameLine()
	}
	im.SetCursorPosX(max(im.GetCursorPosX(), im.GetWindowWidth() - right_w - style.WindowPadding.x))
	wolf_guard_draw_shield_pill()
	im.SameLine(0, 10)
	widgets.text_coloredf(p.text_muted, "%s %s", icons.ICON_MD_PALETTE, theme_badge)
}

draw_console_view :: proc() {
	if wnd.begin(icons.TITLE_CONSOLE, &menu.show_console, {.NoCollapse}) {
		wnd.scoped_window_zoom(icons.TITLE_CONSOLE)
		wnd.decorate_floating_window(icons.TITLE_CONSOLE, &menu.show_console)
		if im.Button("Clear") {
			log.clear()
			_console_last_count = 0
		}
		im.SameLine()
		widgets.filter_toggle_button("Clear on Play", &_console_clear_on_play)

		// Each level toggle carries how many entries it filters, so a hidden
		// level still says it has something. Counted per frame: the entry list is
		// small and a running tally would have to follow clear() and intake too.
		counts: [log.Level]int
		for entry in log.entries do counts[entry.level] += 1
		btn_labels := [3]cstring{
			_console_count_label(icons.ICON_MD_INFO, counts[.Info]),
			_console_count_label(icons.ICON_MD_WARNING, counts[.Warning]),
			_console_count_label(icons.ICON_MD_ERROR, counts[.Error]),
		}

		style := im.GetStyle()
		btn_width: f32
		for lbl in btn_labels {
			// hide_text_after_double_hash: the ### id suffix is not drawn.
			btn_width += im.CalcTextSize(lbl, nil, true, -1).x + style.FramePadding.x * 2
		}
		btn_width += style.ItemSpacing.x * 2

		im.SameLine()
		im.Dummy(im.Vec2{style.ItemSpacing.x * 8, 0})
		im.SameLine()
		avail_x := im.GetContentRegionAvail().x
		cursor_x := im.GetCursorPosX()
		filter_width := avail_x - btn_width - style.ItemSpacing.x
		_ = widgets.search_bar(_console_filter[:], widgets.Search_Bar_Opts{
			id    = "##filter",
			hint  = "Filter logs...",
			mode  = .Toolbar,
			width = max(60.0, filter_width),
		})
		im.SameLine()
		im.SetCursorPosX(cursor_x + avail_x - btn_width)

		p := thm.palette()
		widgets.filter_toggle_button(btn_labels[0], &_console_show_info)
		im.SameLine()
		widgets.filter_toggle_button(btn_labels[1], &_console_show_warning, thm.with_alpha(p.status_warning, 0.35))
		im.SameLine()
		widgets.filter_toggle_button(btn_labels[2], &_console_show_error, thm.with_alpha(p.status_error, 0.35))

		// Zero horizontal inner padding so rows sit flush against the left border
		// (keep the default vertical padding for top/bottom breathing room).
		child_pad := im.GetStyle().WindowPadding
		child_pad.x = 0
		im.PushStyleVarImVec2(.WindowPadding, child_pad)
		// Resizable split between the log rows and the detail pane below.
		avail := im.GetContentRegionAvail()
		split_total := max(avail.y - widgets.SPLITTER_SIZE, f32(2.0))
		MIN_PANE :: f32(60)
		eff_min := min(MIN_PANE, split_total * 0.5)
		scroll_h := clamp(split_total * _console_split_ratio, eff_min, split_total - eff_min)
		detail_h := max(split_total - scroll_h, eff_min)
		im.BeginChild("ConsoleScroll", im.Vec2{0, scroll_h}, {.Borders})
		widgets.apply_pending_scroll_zoom_if_hovered()
		im.PopStyleVar()

		filter_terms := widgets.search_terms(string(cstring(raw_data(_console_filter[:]))))

		// Pre-filter matching log indices once, then use ImGuiListClipper to lay out
		// and draw ONLY visible rows (O(visible) instead of O(N_logs) every frame).
		filtered_idx := make([dynamic]int, 0, len(log.entries), context.temp_allocator)
		visible_ids  := make([dynamic]u64, 0, len(log.entries), context.temp_allocator)
		sel_vis_idx  := -1
		for entry, ei in log.entries {
			switch entry.level {
			case .Info:
				if !_console_show_info do continue
			case .Warning:
				if !_console_show_warning do continue
			case .Error:
				if !_console_show_error do continue
			}
			if !widgets.search_match(entry.message, filter_terms) do continue
			if entry.id == _console_selected_id {
				sel_vis_idx = len(filtered_idx)
			}
			append(&filtered_idx, ei)
			append(&visible_ids, entry.id)
		}

		row_h := im.GetTextLineHeightWithSpacing() * 2
		row_step := row_h + im.GetStyle().ItemSpacing.y
		clipper := im.ListClipper{ItemsCount = -1}
		im.ListClipper_Begin(&clipper, i32(len(filtered_idx)), row_step)
		if _console_scroll_to_sel && sel_vis_idx >= 0 {
			im.ListClipper_IncludeItemByIndex(&clipper, i32(sel_vis_idx))
		}
		for im.ListClipper_Step(&clipper) {
			for visible_row in int(clipper.DisplayStart) ..< int(clipper.DisplayEnd) {
				entry := log.entries[filtered_idx[visible_row]]

				// Unity-style row: a large level icon spanning both text rows in a
				// left column, then "[hh:mm:ss] message" and a dimmed source line.
				// Alternate rows are the live window bg darkened by ALT_ROW_MUL,
				// keyed off the theme so it tracks whatever background is in use.
				row_start := im.GetCursorScreenPos()
				is_row_selected := entry.id == _console_selected_id
				if is_row_selected {
					sel := im.GetStyleColorVec4(.Header)^
					p_max := im.Vec2{row_start.x + im.GetContentRegionAvail().x, row_start.y + row_h}
					im.DrawList_AddRectFilled(im.GetWindowDrawList(), row_start, p_max, im.GetColorU32ImVec4(sel))
				} else if visible_row % 2 == 1 {
					ALT_ROW_MUL :: 0.98
					bg := im.GetStyleColorVec4(.WindowBg)^
					alt := im.Vec4{bg.x * ALT_ROW_MUL, bg.y * ALT_ROW_MUL, bg.z * ALT_ROW_MUL, 1}
					p_max := im.Vec2{row_start.x + im.GetContentRegionAvail().x, row_start.y + row_h}
					im.DrawList_AddRectFilled(im.GetWindowDrawList(), row_start, p_max, im.GetColorU32ImVec4(alt))
				}

				// Icon column: left pad, visible glyph, right pad.
				ICON_PAD_L :: f32(10)
				ICON_PAD_R :: f32(8)
				icon_c := strings.clone_to_cstring(_console_level_icon(entry.level), context.temp_allocator)
				im.PushFontFloat(editor_icon_font_lg, ICON_FONT_SIZE_LG)
				g := im.FontBaked_FindGlyph(im.GetFontBaked(), im.Wchar(_console_level_codepoint(entry.level)))
				icon_col_w: f32 = ICON_PAD_L + ICON_FONT_SIZE_LG + ICON_PAD_R
				icon_pos := im.Vec2{row_start.x + ICON_PAD_L, row_start.y + (row_h - ICON_FONT_SIZE_LG) * 0.5}
				if g != nil {
					icon_col_w = ICON_PAD_L + (g.X1 - g.X0) + ICON_PAD_R
					icon_pos = im.Vec2{
						row_start.x + ICON_PAD_L - g.X0,
						row_start.y + (row_h - (g.Y0 + g.Y1)) * 0.5,
					}
				}
				im.DrawList_AddText(im.GetWindowDrawList(), icon_pos, im.GetColorU32ImVec4(_console_level_color(entry.level)), icon_c)
				im.PopFont()

				row_w := im.GetContentRegionAvail().x

				// Text column to the right of the icon (single-line preview clipped strictly inside row bounds
				// so multi-line compiler errors / stack traces never bleed over lower ListClipper rows).
				row_dl := im.GetWindowDrawList()
				im.DrawList_PushClipRect(row_dl, row_start, im.Vec2{row_start.x + max(row_w, 1), row_start.y + row_h}, true)
				msg_preview := entry.message
				if nl := strings.index_any(msg_preview, "\r\n"); nl >= 0 {
					msg_preview = fmt.tprintf("%s ...", msg_preview[:nl])
				}
				im.SetCursorScreenPos(im.Vec2{row_start.x + icon_col_w, row_start.y})
				im.BeginGroup()
				widgets.text_coloredf(_console_level_color(entry.level), "%s  %s", _console_time_str(entry.time), msg_preview)
				im.TextColoredUnformatted(thm.palette().text_muted, _console_loc_line(entry))
				im.EndGroup()
				im.DrawList_PopClipRect(row_dl)

				// Reserve exactly row_h of vertical space via a real clickable item.
				im.SetCursorScreenPos(row_start)
				if im.InvisibleButton(fmt.ctprintf("##crow_%d", entry.id), im.Vec2{max(row_w, 1), row_h}) {
					_console_selected_id = entry.id
				}
				if im.BeginPopupContextItem(fmt.ctprintf("##crow_ctx_%d", entry.id)) {
					_console_selected_id = entry.id
					if im.MenuItem(fmt.ctprintf("%s  Copy Log Entry", icons.ICON_MD_CONTENT_COPY)) {
						im.SetClipboardText(strings.clone_to_cstring(entry.message, context.temp_allocator))
					}
					if im.MenuItem(fmt.ctprintf("%s  Copy Entry With Source", icons.ICON_MD_DESCRIPTION)) {
						full := fmt.ctprintf("%s  %s\n%s", _console_time_str(entry.time), entry.message, _console_loc_line(entry))
						im.SetClipboardText(full)
					}
					if im.MenuItem(fmt.ctprintf("%s  Copy All Visible", icons.ICON_MD_CONTENT_COPY)) {
						sb := strings.builder_make(context.temp_allocator)
						for fi in filtered_idx {
							ve := log.entries[fi]
							strings.write_string(&sb, fmt.tprintf("%s  %s (%s)\n", _console_time_str(ve.time), ve.message, string(_console_loc_line(ve))))
						}
						im.SetClipboardText(strings.clone_to_cstring(strings.to_string(sb), context.temp_allocator))
					}
					im.EndPopup()
				}
				if is_row_selected && _console_scroll_to_sel {
					im.SetScrollHereY()
					_console_scroll_to_sel = false
				}
			}
		}
		im.ListClipper_End(&clipper)

		sel_visible := sel_vis_idx >= 0

		// Follow new entries only while nothing is selected — otherwise the
		// auto-scroll fights keyboard navigation. Esc deselects to resume.
		n := len(log.entries)
		if n > _console_last_count && n > 0 && !sel_visible {
			im.SetScrollHereY(1)
		}
		_console_last_count = n

		im.EndChild()

		// Draggable splitter between rows and detail.
		if widgets.splitter("##console_split", false, &scroll_h, &detail_h, eff_min, eff_min) && split_total > 1.0 {
			_console_split_ratio = clamp(scroll_h / split_total, 0.05, 0.95)
		}

		// Up/Down select the previous/next visible row (nothing selected: both
		// start at the newest). Not while a text input owns the keyboard.
		if im.IsWindowFocused(im.FocusedFlags_RootAndChildWindows) && !im.IsAnyItemActive() && len(visible_ids) > 0 {
			if im.IsKeyPressed(im.Key.Escape) {
				_console_selected_id = 0
			}
			cur := -1
			for id, i in visible_ids {
				if id == _console_selected_id {
					cur = i
					break
				}
			}
			if im.IsKeyPressed(im.Key.DownArrow) {
				if cur == -1 {
					_console_selected_id = visible_ids[len(visible_ids) - 1]
				} else if cur + 1 < len(visible_ids) {
					_console_selected_id = visible_ids[cur + 1]
				}
				_console_scroll_to_sel = true
			}
			if im.IsKeyPressed(im.Key.UpArrow) {
				if cur == -1 {
					_console_selected_id = visible_ids[len(visible_ids) - 1]
				} else if cur - 1 >= 0 {
					_console_selected_id = visible_ids[cur - 1]
				}
				_console_scroll_to_sel = true
			}
		}

		// Bottom detail pane: full message + source + call stack of the
		// selected entry. No border and no child padding — the splitter gap
		// separates it from the rows above. The text's own breathing room is
		// the read-only input's FramePadding (_draw_console_detail).
		im.PushStyleVarImVec2(.WindowPadding, im.Vec2{0, 0})
		im.BeginChild("ConsoleDetail", im.Vec2{0, 0})
		widgets.apply_pending_scroll_zoom_if_hovered()
		im.PopStyleVar()
		_draw_console_detail()
		im.EndChild()
	}
	im.End()
}

// Gap between the pane edge and the detail text. The pane itself has no
// padding, so this is set on whatever draws the text.
@(private = "file") DETAIL_TEXT_PAD :: im.Vec2{8, 8}

_draw_console_detail :: proc() {
	sel: ^log.Entry
	for &e in log.entries {
		if e.id == _console_selected_id {
			sel = &e
			break
		}
	}
	if sel == nil {
		im.SetCursorPos(im.GetCursorPos() + DETAIL_TEXT_PAD)
		im.TextDisabled("Select a log entry to see details")
		return
	}

	// Plain im.Text can't be mouse-selected — render the details as a
	// read-only, frameless multiline input instead so they're copyable.
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, fmt.tprintf("%s  %s\n", _console_time_str(sel.time), sel.message))
	strings.write_string(&b, fmt.tprintf("%s\n\n", string(_console_loc_line(sel^))))
	if len(sel.stack) > 0 {
		for line in sel.stack {
			strings.write_string(&b, line)
			strings.write_byte(&b, '\n')
		}
	} else if sel.owns_loc {
		strings.write_string(&b, "Call stack: available in debug app builds only (run app with -debug).")
	} else if !ODIN_DEBUG {
		strings.write_string(&b, "Call stack: available in debug editor builds only (build with -debug).")
	} else {
		strings.write_string(&b, "No call stack captured.")
	}
	text := strings.to_string(b)

	// The pane has no padding of its own, so the gap around this text is
	// this input's frame padding.
	widgets.readonly_multiline(
		"##console_detail_text",
		text,
		{-1, -1},
		word_wrap = true,
		frame_pad = DETAIL_TEXT_PAD,
		bg_col = im.Vec4{0, 0, 0, 0},
		text_col = _console_level_color(sel.level),
	)
}

// Clears the log when "Clear on Play" is on. Both ways of playing call it:
// a build-and-run from the toolbar, and Simulate as it leaves edit mode.
// Simulate fires that AFTER its own checks pass, so a start that fails with
// "no sim host" leaves the error where it can be read.
console_clear_on_play :: proc() {
	if !_console_clear_on_play do return
	log.clear()
	_console_last_count = 0
}

// "<icon> 12" for a level toggle. Capped at 999+ so the toggles keep one width
// once the log is long. The ### id keeps the button's id stable while the
// count changes, so a press is not lost on the frame a new entry lands.
_console_count_label :: proc(icon: cstring, n: int) -> cstring {
	if n > 999 do return fmt.ctprintf("%s 999+###%s", icon, icon)
	return fmt.ctprintf("%s %d###%s", icon, n, icon)
}
