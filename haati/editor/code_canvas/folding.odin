package code_canvas

// =============================================================================
// REAL VISUAL-LINE <-> LOGICAL-LINE FOLDING & SCOPED VIEWPORT (`folding.odin`)
// =============================================================================
// Unlike Dear ImGui's InputTextMultiline (which could only draw decorative chevrons),
// `Fold_Map` maps every visible row 1:1 to a logical line, truly hiding collapsed
// AST/brace bodies AND powering **Scoped Full-File Viewport Mode** (hiding lines
// outside `[scoped_min_line, scoped_max_line]` so Blueprint scoped proc editing runs
// natively on the REAL full `.odin` file without ever slicing or detaching buffers!).

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"

Fold_Region :: struct {
	start_line:    int, // 1-based header line (remains visible with `{{ ... N lines }}` badge)
	end_line:      int, // 1-based closing line (hidden when collapsed)
	collapsed:     bool,
	pinned_open:   bool, // true when user expanded via gutter chevron arrow (stays open!)
	temp_expanded: bool, // true when temporarily expanded by clicking a collapsed header line (auto-collapses on leave unless pinned)
	placeholder:   string,
	header_key:    string, // stable trimmed header signature for preserving fold state across line shifts
}

Fold_Map :: struct {
	allocator:             runtime.Allocator,
	regions:               [dynamic]Fold_Region,
	fold_by_start:         map[int]int, // 1-based start_line -> index in `regions`
	vis_to_log:            [dynamic]int, // 0-based visual row -> 1-based logical line
	log_to_vis:            [dynamic]int, // 0-based (log_line - 1) -> 0-based visual row
	scoped_active:         bool,
	scoped_min_line:       int, // 1-based inclusive
	scoped_max_line:       int, // 1-based inclusive
	cached_lines:          int,
	smart_auto_collapse:   bool, // Smart Fold: auto-expand clicked/focused block, auto-collapse on leave unless `pinned_open`
	smart_focus_last_line: int,
}

fold_map_init :: proc(fm: ^Fold_Map, allocator := context.allocator) {
	if fm == nil do return
	fm.allocator     = allocator
	fm.regions       = make([dynamic]Fold_Region, 0, 32, allocator)
	fm.fold_by_start = make(map[int]int, 32, allocator)
	fm.vis_to_log    = make([dynamic]int, 0, 128, allocator)
	fm.log_to_vis    = make([dynamic]int, 0, 128, allocator)
}

fold_map_destroy :: proc(fm: ^Fold_Map) {
	if fm == nil do return
	alloc := fm.allocator
	if alloc.procedure == nil do return
	for r in fm.regions {
		if r.placeholder != "" do delete(r.placeholder, alloc)
		if r.header_key != ""  do delete(r.header_key, alloc)
	}
	delete(fm.regions)
	delete(fm.fold_by_start)
	delete(fm.vis_to_log)
	delete(fm.log_to_vis)
	fm^ = {}
}

// Updates fold regions while preserving `collapsed`, `pinned_open`, and `temp_expanded`
// by exact `start_line` first and falling back to stable `header_key` across line shifts!
fold_map_set_regions :: proc(fm: ^Fold_Map, new_regions: []Fold_Region, total_lines: int) {
	if fm == nil do return
	// Guard against transient broken parses (e.g. mid-edit deleted `}`) nuking every fold in the file.
	if len(new_regions) == 0 && len(fm.regions) > 0 && total_lines > 5 {
		for &r in fm.regions {
			r.start_line = clamp(r.start_line, 1, max(total_lines, 1))
			r.end_line   = clamp(r.end_line, r.start_line, max(total_lines, 1))
		}
		fold_map_rebuild(fm, total_lines)
		return
	}
	alloc := fm.allocator
	_Saved_Fold_State :: struct {
		collapsed:     bool,
		pinned_open:   bool,
		temp_expanded: bool,
	}
	by_line := make(map[int]_Saved_Fold_State, len(fm.regions) + 4, context.temp_allocator)
	by_key  := make(map[string]_Saved_Fold_State, len(fm.regions) + 4, context.temp_allocator)
	for r in fm.regions {
		st := _Saved_Fold_State{r.collapsed, r.pinned_open, r.temp_expanded}
		by_line[r.start_line] = st
		if r.header_key != "" {
			by_key[strings.clone(r.header_key, context.temp_allocator)] = st
		}
		if r.placeholder != "" do delete(r.placeholder, alloc)
		if r.header_key != ""  do delete(r.header_key, alloc)
	}
	clear(&fm.regions)
	clear(&fm.fold_by_start)

	for r in new_regions {
		if r.end_line <= r.start_line do continue
		if r.start_line in fm.fold_by_start do continue
		ph := r.placeholder != "" \
			? strings.clone(r.placeholder, alloc) \
			: fmt.aprintf("... %d lines", r.end_line - r.start_line, allocator = alloc)
		hk := r.header_key != "" ? strings.clone(r.header_key, alloc) : ""

		prev_st, has_prev := by_line[r.start_line]
		if !has_prev && r.header_key != "" {
			prev_st, has_prev = by_key[r.header_key]
		}
		idx := len(fm.regions)
		append(&fm.regions, Fold_Region{
			start_line    = r.start_line,
			end_line      = r.end_line,
			collapsed     = r.collapsed || (has_prev && prev_st.collapsed),
			pinned_open   = r.pinned_open || (has_prev && prev_st.pinned_open),
			temp_expanded = r.temp_expanded || (has_prev && prev_st.temp_expanded),
			placeholder   = ph,
			header_key    = hk,
		})
		fm.fold_by_start[r.start_line] = idx
	}
	fold_map_rebuild(fm, total_lines)
}

fold_map_set_scope :: proc(fm: ^Fold_Map, active: bool, min_line, max_line, total_lines: int) {
	if fm == nil do return
	n := max(total_lines, 1)
	lo := clamp(min_line, 1, n)
	hi := clamp(max_line, lo, n)
	fm.scoped_active   = active && max_line >= min_line && min_line >= 1
	fm.scoped_min_line = lo
	fm.scoped_max_line = hi
	fold_map_rebuild(fm, n)
}

@(private = "file")
_fold_region_is_top_level :: proc(fm: ^Fold_Map, idx: int) -> bool {
	if fm == nil || idx < 0 || idx >= len(fm.regions) do return false
	r := fm.regions[idx]
	for o, oi in fm.regions {
		if oi == idx do continue
		if (o.start_line < r.start_line && o.end_line >= r.end_line) ||
		   (o.start_line <= r.start_line && o.end_line > r.end_line) {
			return false
		}
	}
	return true
}

fold_map_toggle :: proc(fm: ^Fold_Map, start_line: int, total_lines: int) -> bool {
	if fm == nil do return false
	idx, has := fm.fold_by_start[start_line]
	if !has || idx < 0 || idx >= len(fm.regions) do return false
	fm.regions[idx].collapsed     = !fm.regions[idx].collapsed
	fm.regions[idx].temp_expanded = false
	if fm.regions[idx].collapsed {
		fm.regions[idx].pinned_open = false
	}
	fold_map_rebuild(fm, total_lines)
	return true
}

// Explicit gutter-arrow toggle: expanding via the chevron pins the block open (`pinned_open = true`)
// so leaving it keeps it expanded; collapsing unpins it and clears any temporary expansion.
fold_map_toggle_pin :: proc(fm: ^Fold_Map, start_line: int, total_lines: int) -> bool {
	if fm == nil do return false
	idx, has := fm.fold_by_start[start_line]
	if !has || idx < 0 || idx >= len(fm.regions) do return false
	if fm.regions[idx].collapsed {
		fm.regions[idx].collapsed     = false
		fm.regions[idx].pinned_open   = true
		fm.regions[idx].temp_expanded = false
	} else {
		fm.regions[idx].collapsed     = true
		fm.regions[idx].pinned_open   = false
		fm.regions[idx].temp_expanded = false
	}
	fold_map_rebuild(fm, total_lines)
	return true
}

// If `log_line` falls inside the hidden body `(start_line, end_line]` of any collapsed fold,
// returns the outermost collapsed fold's visible `start_line` so cursors can be cleanly evicted.
fold_map_evict_line_from_collapsed :: proc(fm: ^Fold_Map, log_line: int) -> (evicted_line: int, evicted: bool) {
	if fm == nil do return log_line, false
	best := log_line
	for r in fm.regions {
		if r.collapsed && log_line > r.start_line && log_line <= r.end_line {
			if !evicted || r.start_line < best {
				best = r.start_line
				evicted = true
			}
		}
	}
	return best, evicted
}

fold_map_expand_line :: proc(fm: ^Fold_Map, log_line: int, total_lines: int) -> bool {
	if fm == nil do return false
	changed := false
	for &r in fm.regions {
		if r.collapsed && log_line > r.start_line && log_line <= r.end_line {
			r.collapsed = false
			changed = true
		}
	}
	if changed do fold_map_rebuild(fm, total_lines)
	return changed
}

// Collapses or expands every fold region in one shot (VS Code Fold All / Unfold All).
fold_map_set_all_collapsed :: proc(fm: ^Fold_Map, collapsed: bool, total_lines: int) -> bool {
	if fm == nil || len(fm.regions) == 0 do return false
	changed := false
	for &r in fm.regions {
		r.pinned_open   = false
		r.temp_expanded = false
		if r.collapsed != collapsed {
			r.collapsed = collapsed
			changed = true
		}
	}
	if !collapsed {
		fm.smart_auto_collapse   = false
		fm.smart_focus_last_line = -1
	}
	if changed do fold_map_rebuild(fm, total_lines)
	return changed
}

// Smart Collapse All: collapses all top-level blocks (`import`, `struct`, `bit_field`, `enum`,
// `union`, `proc`, etc.), clears pins, and enables Smart Auto-Collapse so clicking any block
// temporarily expands it and moving away auto-collapses it (unless pinned via its gutter arrow!).
fold_map_collapse_all_smart :: proc(fm: ^Fold_Map, total_lines: int) -> bool {
	if fm == nil do return false
	fm.smart_auto_collapse   = true
	fm.smart_focus_last_line = -1
	if len(fm.regions) == 0 do return false
	changed := false
	for &r, ri in fm.regions {
		r.pinned_open   = false
		r.temp_expanded = false
		want := _fold_region_is_top_level(fm, ri)
		if r.collapsed != want {
			r.collapsed = want
			changed = true
		}
	}
	if changed do fold_map_rebuild(fm, total_lines)
	return changed
}

// Toggles Smart Auto-Collapse mode on/off. When turning ON, immediately collapses unpinned
// top-level blocks other than the one containing `caret_line` (if `caret_line > 0`).
fold_map_set_smart_mode :: proc(fm: ^Fold_Map, enabled: bool, caret_line: int, total_lines: int) -> bool {
	if fm == nil do return false
	fm.smart_auto_collapse   = enabled
	fm.smart_focus_last_line = caret_line
	if !enabled {
		for &r in fm.regions {
			r.pinned_open = false
		}
		return false
	}
	return fold_map_sync_smart_focus(fm, caret_line, total_lines)
}

// Smart Focus Auto-Collapse sync: keeps every top-level block collapsed UNLESS the caret is inside it
// (`start_line <= caret_line <= end_line`) OR the user explicitly pinned it open via its gutter arrow!
fold_map_sync_smart_focus :: proc(fm: ^Fold_Map, caret_line: int, total_lines: int) -> bool {
	if fm == nil || !fm.smart_auto_collapse || len(fm.regions) == 0 do return false
	fm.smart_focus_last_line = caret_line
	changed := false
	for &r, ri in fm.regions {
		if _fold_region_is_top_level(fm, ri) {
			inside := caret_line >= r.start_line && caret_line <= r.end_line
			want_collapsed := !r.pinned_open && !inside
			if r.collapsed != want_collapsed {
				r.collapsed = want_collapsed
				changed = true
			}
			r.temp_expanded = !r.collapsed && !r.pinned_open
		} else if r.collapsed && caret_line >= r.start_line && caret_line <= r.end_line {
			r.collapsed     = false
			r.temp_expanded = !r.pinned_open
			changed = true
		} else if !r.collapsed && r.temp_expanded && !r.pinned_open && (caret_line < r.start_line || caret_line > r.end_line) {
			r.collapsed     = true
			r.temp_expanded = false
			changed = true
		}
	}
	if changed do fold_map_rebuild(fm, total_lines)
	return changed
}

// Unified caret-focus fold handler (works in BOTH Smart Fold AND normal mode):
// - In Smart Fold mode: delegates to `fold_map_sync_smart_focus`.
// - In Normal mode: clicking the header line of any collapsed block temporarily expands it
//   (`temp_expanded = true`), and moving the caret outside that block auto-collapses it back
//   unless the user explicitly pinned it open via its gutter chevron arrow (`pinned_open = true`)!
fold_map_handle_caret_move :: proc(fm: ^Fold_Map, caret_line: int, clicked_header: bool, total_lines: int) -> bool {
	if fm == nil || len(fm.regions) == 0 do return false
	if fm.smart_auto_collapse {
		return fold_map_sync_smart_focus(fm, caret_line, total_lines)
	}
	changed := false
	// 1. Clicking a collapsed block's header/proc line temporarily peeks it open.
	if clicked_header {
		if idx, has := fm.fold_by_start[caret_line]; has && idx >= 0 && idx < len(fm.regions) {
			if fm.regions[idx].collapsed {
				fm.regions[idx].collapsed     = false
				fm.regions[idx].temp_expanded = true
				fm.regions[idx].pinned_open   = false
				changed = true
			}
		}
	}
	// 2. Auto-collapse any temporarily expanded block once the caret leaves its bounds.
	for &r in fm.regions {
		if !r.collapsed && r.temp_expanded && !r.pinned_open {
			if caret_line < r.start_line || caret_line > r.end_line {
				r.collapsed     = true
				r.temp_expanded = false
				changed = true
			}
		}
	}
	if changed do fold_map_rebuild(fm, total_lines)
	return changed
}

// Collapses (`collapse = true`) or expands (`collapse = false`) the innermost fold region
// containing `log_line` (VS Code `Ctrl+Shift+[` / `Ctrl+Shift+]`).
fold_map_set_enclosing :: proc(fm: ^Fold_Map, log_line: int, collapse: bool, total_lines: int) -> (toggled_start_line: int, changed: bool) {
	if fm == nil || len(fm.regions) == 0 do return 0, false
	best_idx := -1
	best_span := max(int)
	for r, ri in fm.regions {
		if log_line >= r.start_line && log_line <= r.end_line {
			if r.collapsed == collapse do continue
			sp := r.end_line - r.start_line
			if sp < best_span || (sp == best_span && r.start_line > fm.regions[best_idx].start_line) {
				best_span = sp
				best_idx  = ri
			}
		}
	}
	if best_idx < 0 do return 0, false
	fm.regions[best_idx].collapsed = collapse
	fold_map_rebuild(fm, total_lines)
	return fm.regions[best_idx].start_line, true
}

// Rebuilds exact O(1) `vis_to_log` and `log_to_vis` tables across `1..=total_lines`.
fold_map_rebuild :: proc(fm: ^Fold_Map, total_lines: int) {
	if fm == nil do return
	n := max(total_lines, 1)
	fm.cached_lines = n
	clear(&fm.vis_to_log)
	resize(&fm.log_to_vis, n)

	// Mark hidden lines via collapsed regions & optional scoped viewport clamping
	hidden := make([]bool, n + 1, context.temp_allocator)
	for r in fm.regions {
		if !r.collapsed || r.start_line >= n do continue
		// In scoped viewport mode, a collapsed fold starting BEFORE `scoped_min_line`
		// must NEVER swallow lines inside the active scoped window!
		if fm.scoped_active && r.start_line < fm.scoped_min_line do continue
		lo := clamp(r.start_line + 1, 1, n)
		hi := clamp(r.end_line, lo, n)
		for ln in lo ..= hi {
			hidden[ln] = true
		}
	}
	if fm.scoped_active {
		for ln in 1 ..= n {
			if ln < fm.scoped_min_line || ln > fm.scoped_max_line {
				hidden[ln] = true
			}
		}
	}

	last_vis := 0
	for ln in 1 ..= n {
		if !hidden[ln] {
			last_vis = len(fm.vis_to_log)
			append(&fm.vis_to_log, ln)
		}
		fm.log_to_vis[ln - 1] = last_vis
	}
	if len(fm.vis_to_log) == 0 {
		append(&fm.vis_to_log, clamp(fm.scoped_active ? fm.scoped_min_line : 1, 1, n))
		for ln in 1 ..= n do fm.log_to_vis[ln - 1] = 0
	}
}

fold_map_visual_count :: #force_inline proc(fm: ^Fold_Map) -> int {
	if fm == nil || len(fm.vis_to_log) == 0 do return 1
	return len(fm.vis_to_log)
}

fold_map_visual_to_logical :: #force_inline proc(fm: ^Fold_Map, vis_row: int) -> int {
	if fm == nil || len(fm.vis_to_log) == 0 do return max(vis_row + 1, 1)
	return fm.vis_to_log[clamp(vis_row, 0, len(fm.vis_to_log) - 1)]
}

fold_map_logical_to_visual :: #force_inline proc(fm: ^Fold_Map, log_line: int) -> int {
	if fm == nil || len(fm.log_to_vis) == 0 do return max(log_line - 1, 0)
	return fm.log_to_vis[clamp(log_line - 1, 0, len(fm.log_to_vis) - 1)]
}

fold_map_is_line_hidden :: proc(fm: ^Fold_Map, log_line: int) -> bool {
	if fm == nil || len(fm.vis_to_log) == 0 do return false
	v := fold_map_logical_to_visual(fm, log_line)
	return fold_map_visual_to_logical(fm, v) != log_line
}

// Fast lexical Odin fold detector (brace blocks `{ ... }`, multi-line imports, block comments `/* ... */`)
// that skips strings, raw strings, runes, and line comments accurately!
detect_odin_fold_regions :: proc(src: string, allocator := context.temp_allocator) -> []Fold_Region {
	out := make([dynamic]Fold_Region, 0, 32, allocator)
	if len(src) == 0 do return out[:]

	brace_stack := make([dynamic]int, 0, 32, context.temp_allocator)
	line := 1
	in_dq, in_sq, in_bt, esc := false, false, false, false
	in_line_comment := false
	block_depth := 0
	block_start_line := 0

	for i := 0; i < len(src); i += 1 {
		c := src[i]
		nxt := i + 1 < len(src) ? src[i + 1] : byte(0)
		if c == '\n' {
			line += 1
			in_line_comment = false
			in_dq = false
			in_sq = false
			esc = false
			continue
		}
		if in_line_comment do continue
		if block_depth > 0 {
			if c == '/' && nxt == '*' {
				block_depth += 1
				i += 1
			} else if c == '*' && nxt == '/' {
				block_depth -= 1
				i += 1
				if block_depth == 0 && line > block_start_line {
					append(&out, Fold_Region{start_line = block_start_line, end_line = line})
				}
			}
			continue
		}
		if in_bt { if c == '`' { in_bt = false }; continue }
		if in_dq { if esc { esc = false; continue }; if c == '\\' { esc = true; continue }; if c == '"' { in_dq = false }; continue }
		if in_sq { if esc { esc = false; continue }; if c == '\\' { esc = true; continue }; if c == '\'' { in_sq = false }; continue }

		if c == '/' && nxt == '/' { in_line_comment = true; i += 1; continue }
		if c == '/' && nxt == '*' { block_depth = 1; block_start_line = line; i += 1; continue }
		switch c {
		case '"':  in_dq = true
		case '\'': in_sq = true
		case '`':  in_bt = true
		case '{':
			append(&brace_stack, line)
		case '}':
			if len(brace_stack) > 0 {
				sl := pop(&brace_stack)
				if line > sl {
					append(&out, Fold_Region{start_line = sl, end_line = line})
				}
			}
		}
	}

	// Also detect consecutive top-level `import` blocks (2+ `import` statements, tolerating blank/comment lines)
	imp_start := 0
	imp_end   := 0
	imp_count := 0
	cur_ln    := 1
	pos       := 0
	for pos <= len(src) {
		nl := pos
		for nl < len(src) && src[nl] != '\n' do nl += 1
		line_s := strings.trim_space(src[pos:nl])
		is_imp := strings.has_prefix(line_s, "import ") || strings.has_prefix(line_s, "import\t") || strings.has_prefix(line_s, "import\"")
		if is_imp {
			if imp_start == 0 {
				imp_start = cur_ln
			}
			imp_end = cur_ln
			imp_count += 1
		} else if imp_start > 0 {
			if line_s != "" && !strings.has_prefix(line_s, "//") {
				if imp_end > imp_start {
					append(&out, Fold_Region{
						start_line  = imp_start,
						end_line    = imp_end,
						placeholder = fmt.aprintf("... %d imports", imp_count, allocator = allocator),
					})
				}
				imp_start = 0
				imp_end   = 0
				imp_count = 0
			}
		}
		if nl >= len(src) do break
		pos = nl + 1
		cur_ln += 1
	}
	if imp_start > 0 && imp_end > imp_start {
		append(&out, Fold_Region{
			start_line  = imp_start,
			end_line    = imp_end,
			placeholder = fmt.aprintf("... %d imports", imp_count, allocator = allocator),
		})
	}

	slice.sort_by(out[:], proc(a, b: Fold_Region) -> bool {
		if a.start_line != b.start_line do return a.start_line < b.start_line
		return a.end_line > b.end_line
	})
	return out[:]
}
