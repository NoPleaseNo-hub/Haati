package code_studio

// =============================================================================
// NATIVE PIECE-TABLE CODE CANVAS BRIDGE (`studio_canvas_bridge.odin`)
// =============================================================================
// Connects all 4 Code Studio surfaces (`draw_micro_studio_window`,
// `draw_embedded_script_panel`, `draw_scoped_node_popup`, `Scratchpad_Surface`)
// to the L3 `haati/editor/code_canvas` Piece Table engine — eliminating
// `im.InputTextMultiline`, preserving literal `\t`, enabling true multi-cursor
// across every edit operation, and keeping all 42 `cs.*` contracts 100% intact!

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:strings"
import cc "haati:editor/code_canvas"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import im "haati:external/odin-imgui"

// =============================================================================
// TEXT IDE DRUM-ROLL FOCUS MODE GEOMETRY (O(1) per row, ZERO horizontal shrink!)
// =============================================================================
// Active caret line magnifies smoothly by `boost` (1.00x..1.50x) while surrounding
// rows within +-5 visual rows taper via a C1 cosine bell. Outer rows keep uniform
// full horizontal width (`w_scale == 1.0`) and gently reduced vertical height (`0.88x`)
// so you see more surrounding context while the active line reads effortlessly.
// Completely decoupled from `Ctrl + MouseWheel` base code zoom!

@(private = "package")
_scoped_byte_bounds :: proc(c: ^cc.Canvas) -> (lo, hi: int, active: bool) {
	if c == nil || !c.folds.scoped_active do return 0, cc.pt_len(&c.pt), false
	n_ln := max(cc.pt_line_count(&c.pt), 1)
	s_ln := clamp(c.folds.scoped_min_line, 1, n_ln)
	e_ln := clamp(c.folds.scoped_max_line, s_ln, n_ln)
	lo, _ = cc.pt_line_bounds(&c.pt, s_ln)
	_, hi = cc.pt_line_bounds(&c.pt, e_ln)
	return lo, hi, true
}

// Re-anchors `[scoped_min_line ..= scoped_max_line]` accurately after ANY edit, undo/redo,
// restore, auto-import insertion above the proc, or callback stub append at EOF.
@(private = "package")
_resync_scoped_viewport_bounds :: proc(ide: ^_Surface_IDE_State, prev_total_log: int) {
	if ide == nil || !ide.canvas_init || !ide.canvas.folds.scoped_active do return
	c := &ide.canvas
	new_tot := max(cc.pt_line_count(&c.pt), 1)
	reanchored := false
	if ide == &_scoped.ide {
		target_proc := _scoped.orig_proc_name != "" ? _scoped.orig_proc_name : _scoped.backing_proc_name
		if target_proc != "" {
			if sl, sok := extract_full_odin_procedure_decl(cc.canvas_text(c), target_proc, context.temp_allocator); sok && sl.decl_start_line >= 1 {
				defer destroy_proc_full_decl_slice(&sl, context.temp_allocator)
				end_ln := sl.decl_start_line + strings.count(sl.full_decl_text, "\n")
				c.folds.scoped_min_line = clamp(sl.decl_start_line, 1, new_tot)
				c.folds.scoped_max_line = clamp(max(end_ln, sl.decl_start_line), c.folds.scoped_min_line, new_tot)
				reanchored = true
			}
		}
	}
	if !reanchored && new_tot != prev_total_log {
		c.folds.scoped_max_line = clamp(c.folds.scoped_max_line + (new_tot - prev_total_log), c.folds.scoped_min_line, new_tot)
	}
	c.folds.scoped_min_line = clamp(c.folds.scoped_min_line, 1, new_tot)
	c.folds.scoped_max_line = clamp(c.folds.scoped_max_line, c.folds.scoped_min_line, new_tot)
	cc.fold_map_rebuild(&c.folds, new_tot)
	if ide == &_scoped.ide {
		_scoped.scoped_min_line    = c.folds.scoped_min_line
		_scoped.scoped_max_line    = c.folds.scoped_max_line
		_scoped.scoped_total_lines = new_tot
	}
}

CODE_DRUM_RADIUS_ROWS  :: 5
CODE_DRUM_FAR_H_SCALE  :: f32(0.88)
CODE_DRUM_FAR_F_SCALE  :: f32(0.86)
CODE_DRUM_FAR_ALPHA    :: f32(0.72)

Code_Drum_Row_Geom :: struct {
	y_offset:   f32, // relative to `origin.y + pad_y`
	row_h:      f32,
	font_scale: f32, // multiplier on top of base `code_zoom` font (NEVER mutates `code_zoom`)
	alpha:      f32,
}

@(private = "file")
_code_drum_row_scales :: #force_inline proc(vis_r: int, focus_vr: f32, boost: f32, radius: f32 = f32(CODE_DRUM_RADIUS_ROWS)) -> (h_scale, f_scale, alpha: f32) {
	b := clamp(boost, 1.00, 3.00)
	r := clamp(radius, 2.0, 28.0)
	d := abs(f32(vis_r) - focus_vr)
	if d >= r {
		return CODE_DRUM_FAR_H_SCALE, CODE_DRUM_FAR_F_SCALE, CODE_DRUM_FAR_ALPHA
	}
	t := clamp(d / r, 0.0, 1.0)
	w := 0.5 * (1.0 + math.cos(t * math.PI))
	h_scale = math.lerp(CODE_DRUM_FAR_H_SCALE, b * 1.04, w)
	f_scale = math.lerp(CODE_DRUM_FAR_F_SCALE, b, w)
	alpha   = math.lerp(CODE_DRUM_FAR_ALPHA, f32(1.0), w)
	return
}

// O(1) exact visual row geometry (bounded band rows summed around `focus_vr`).
compute_code_drum_row :: proc(
	vis_r:        int,
	focus_vr:     f32,
	base_line_h:  f32,
	drum_enabled: bool,
	boost:        f32,
	radius:       f32 = f32(CODE_DRUM_RADIUS_ROWS),
) -> Code_Drum_Row_Geom {
	lh := max(base_line_h, 1.0)
	vr := max(vis_r, 0)
	if !drum_enabled {
		return Code_Drum_Row_Geom{
			y_offset   = f32(vr) * lh,
			row_h      = lh,
			font_scale = 1.0,
			alpha      = 1.0,
		}
	}
	r_clamped := clamp(radius, 2.0, 28.0)
	r_int     := int(math.ceil(r_clamped))
	far_h     := lh * CODE_DRUM_FAR_H_SCALE
	hs, fs, al := _code_drum_row_scales(vr, focus_vr, boost, r_clamped)

	band_lo := max(int(math.floor(focus_vr)) - r_int, 0)
	band_hi := int(math.ceil(focus_vr)) + r_int

	y := f32(vr) * far_h
	if vr > band_lo {
		end_i := min(vr - 1, band_hi)
		for i := band_lo; i <= end_i; i += 1 {
			ihs, _, _ := _code_drum_row_scales(i, focus_vr, boost, r_clamped)
			y += (ihs - CODE_DRUM_FAR_H_SCALE) * lh
		}
	}
	return Code_Drum_Row_Geom{
		y_offset   = y,
		row_h      = lh * hs,
		font_scale = fs,
		alpha      = al,
	}
}

compute_code_drum_total_h :: proc(vis_count: int, focus_vr: f32, base_line_h: f32, drum_enabled: bool, boost: f32, radius: f32 = f32(CODE_DRUM_RADIUS_ROWS)) -> f32 {
	vc := max(vis_count, 0)
	if !drum_enabled do return f32(vc) * max(base_line_h, 1.0)
	end_g := compute_code_drum_row(vc, focus_vr, base_line_h, true, boost, radius)
	return end_g.y_offset
}

// Exact O(1) inverse mapping from `rel_y = screen_y - (origin.y + pad_y)` to visual row index.
hit_test_code_drum_vis_row :: proc(
	rel_y:        f32,
	vis_count:    int,
	focus_vr:     f32,
	base_line_h:  f32,
	drum_enabled: bool,
	boost:        f32,
	radius:       f32 = f32(CODE_DRUM_RADIUS_ROWS),
) -> int {
	vc := max(vis_count, 1)
	lh := max(base_line_h, 1.0)
	if rel_y <= 0.0 do return 0
	if !drum_enabled {
		return clamp(int(math.floor(rel_y / lh)), 0, vc - 1)
	}
	r_clamped := clamp(radius, 2.0, 28.0)
	r_int     := int(math.ceil(r_clamped))
	far_h   := lh * CODE_DRUM_FAR_H_SCALE
	band_lo := clamp(int(math.floor(focus_vr)) - r_int, 0, vc - 1)
	band_hi := clamp(int(math.ceil(focus_vr)) + r_int, band_lo, vc - 1)

	band_start_y := f32(band_lo) * far_h
	if rel_y < band_start_y {
		return clamp(int(math.floor(rel_y / max(far_h, 1.0))), 0, band_lo)
	}
	cur_y := band_start_y
	for i := band_lo; i <= band_hi; i += 1 {
		hs, _, _ := _code_drum_row_scales(i, focus_vr, boost, r_clamped)
		rh := lh * hs
		if rel_y < cur_y + rh {
			return i
		}
		cur_y += rh
	}
	after_r := band_hi + 1 + int(math.floor((rel_y - cur_y) / max(far_h, 1.0)))
	return clamp(after_r, band_hi, vc - 1)
}

// Monotonic write generation bumped on every external buffer funnel write
// (`_copy_to_c_buf_grow` / `handle_ide_buf_resize`). Allows `_ensure_ide_canvas_ready`,
// outline caching, and scratchpad caching to stay strictly O(1) on idle frames with
// zero per-frame `strlen` or `FNV1a` full-buffer scans!
@(private = "package")
_g_studio_buf_write_gen: u64 = 1

// O(1) text view for a buffer that is already synced with `ide.canvas`, avoiding per-frame
// NUL-terminated `strlen` scans while falling back safely before init or after external writes.
@(private = "package")
_ide_synced_src :: #force_inline proc(ide: ^_Surface_IDE_State, buf: []byte) -> string {
	if ide != nil && ide.canvas_init &&
	   raw_data(buf) == ide.canvas_sync_buf_ptr &&
	   len(buf) == ide.canvas_sync_buf_cap &&
	   _g_studio_buf_write_gen == ide.canvas_sync_write_gen {
		return cc.canvas_text(&ide.canvas)
	}
	return _c_buf_string(buf)
}

@(private = "package")
_ensure_ide_canvas_ready :: proc(ide: ^_Surface_IDE_State, buf: ^[]byte, read_only: bool, tab_id: u64 = 0) {
	if ide == nil || buf == nil do return
	buf_ptr := raw_data(buf^)
	buf_cap := len(buf^)
	eff_tab_id := tab_id != 0 ? tab_id : u64(uintptr(ide))
	if !ide.canvas_init {
		cur_src := _c_buf_string(buf^)
		cc.canvas_init(&ide.canvas, cur_src, runtime.default_allocator())
		ide.canvas_init           = true
		ide.canvas_sync_tab_id    = eff_tab_id
		ide.canvas_sync_buf_ptr   = buf_ptr
		ide.canvas_sync_buf_cap   = buf_cap
		ide.canvas_sync_write_gen = _g_studio_buf_write_gen
	}
	ide.canvas.read_only = read_only

	// Apply any pending restore text (`cmd_restore_active`) as ONE discrete undoable Piece-Table transaction
	// (so Replace/Format/Rename/Quick-Fix NEVER wipe Ctrl+Z history!).
	if ide.cmd_restore_active {
		tab_switched_r := eff_tab_id != ide.canvas_sync_tab_id
		if tab_switched_r {
			cc.canvas_reset_text(&ide.canvas, ide.cmd_restore_text, false)
			cc.canvas_set_cursor(&ide.canvas, ide.cmd_restore_cursor)
			_copy_to_c_buf_grow(buf, ide.cmd_restore_text, STUDIO_MIN_BUF_CAP)
		} else if !ide.canvas.read_only {
			prev_tot_r := max(cc.pt_line_count(&ide.canvas.pt), 1)
			if cc.canvas_replace_all_text(&ide.canvas, ide.cmd_restore_text, ide.cmd_restore_cursor, im.GetTime()) {
				_copy_to_c_buf_grow(buf, ide.cmd_restore_text, STUDIO_MIN_BUF_CAP)
				if ide.canvas.folds.scoped_active {
					_resync_scoped_viewport_bounds(ide, prev_tot_r)
				}
			}
		}
		ide.canvas_sync_tab_id    = eff_tab_id
		ide.canvas_sync_buf_ptr   = raw_data(buf^)
		ide.canvas_sync_buf_cap   = len(buf^)
		ide.canvas_sync_write_gen = _g_studio_buf_write_gen
		ide.cmd_restore_applied   = true
		return
	}

	// O(1) idle-frame fast path: same tab, same backing slice, and no external buffer write since last sync!
	if eff_tab_id == ide.canvas_sync_tab_id &&
	   buf_ptr == ide.canvas_sync_buf_ptr &&
	   buf_cap == ide.canvas_sync_buf_cap &&
	   _g_studio_buf_write_gen == ide.canvas_sync_write_gen {
		return
	}

	// Slow path (ONLY on tab switch or external buffer write: Blueprint sync, format, rename, reload)
	tab_switched := eff_tab_id != ide.canvas_sync_tab_id
	cur_src := _c_buf_string(buf^)
	if tab_switched {
		cc.canvas_reset_text(&ide.canvas, cur_src, true)
	} else if cur_src != cc.canvas_text(&ide.canvas) {
		if ide.canvas.read_only {
			cc.canvas_reset_text(&ide.canvas, cur_src, true)
		} else {
			// Same tab edited programmatically (Format / Quick-Fix / Organize-Imports / Blueprint sync):
			// push an undoable Piece-Table frame instead of wiping Ctrl+Z history!
			_ = cc.canvas_replace_all_text(&ide.canvas, cur_src, -1, im.GetTime())
		}
	}
	ide.canvas_sync_tab_id    = eff_tab_id
	ide.canvas_sync_buf_ptr   = buf_ptr
	ide.canvas_sync_buf_cap   = buf_cap
	ide.canvas_sync_write_gen = _g_studio_buf_write_gen
}

@(private = "package")
_sync_canvas_back_to_ide_and_buf :: proc(ide: ^_Surface_IDE_State, buf: ^[]byte, min_cap: int, edited: bool) {
	if ide == nil || buf == nil || !ide.canvas_init do return
	if edited {
		txt := cc.canvas_text(&ide.canvas)
		_copy_to_c_buf_grow(buf, txt, min_cap)
		ide.canvas_sync_buf_ptr   = raw_data(buf^)
		ide.canvas_sync_buf_cap   = len(buf^)
		ide.canvas_sync_write_gen = _g_studio_buf_write_gen
	}
	prim := cc.canvas_primary_cursor(&ide.canvas)
	ide.cursor_pos = prim.pos
	ide.sel_start, ide.sel_end = cc.cursor_sel_range(prim)
	ln, col := cc.pt_offset_to_line_col(&ide.canvas.pt, prim.pos)
	ide.caret_line = ln
	ide.caret_col  = col + 1
}

// Synchronizes AST `ide.fold_regions` (or lexical fallback) into `ide.canvas.folds`
// while preserving collapsed states, so every visual row maps 1:1 to a real logical line!
@(private = "package")
_sync_ide_folds_to_canvas :: proc(ide: ^_Surface_IDE_State) {
	if ide == nil || !ide.canvas_init do return
	c := &ide.canvas
	total_log := cc.pt_line_count(&c.pt)
	if len(ide.fold_regions) > 0 {
		need_sync := len(c.folds.regions) != len(ide.fold_regions) || c.folds.cached_lines != total_log
		if !need_sync {
			for fr, i in ide.fold_regions {
				cr := c.folds.regions[i]
				if cr.start_line != fr.start_line || cr.end_line != fr.end_line || cr.collapsed != fr.collapsed || cr.pinned_open != fr.pinned_open || cr.temp_expanded != fr.temp_expanded {
					need_sync = true
					break
				}
			}
		}
		if need_sync {
			tmp := make([]cc.Fold_Region, len(ide.fold_regions), context.temp_allocator)
			for fr, i in ide.fold_regions {
				tmp[i] = cc.Fold_Region{
					start_line    = fr.start_line,
					end_line      = fr.end_line,
					collapsed     = fr.collapsed,
					pinned_open   = fr.pinned_open,
					temp_expanded = fr.temp_expanded,
					header_key    = fr.header_text,
				}
			}
			cc.fold_map_set_regions(&c.folds, tmp, total_log)
			// Mirror explicit collapsed, pinned & temp-expanded flags from `ide.fold_regions` authoritatively
			for fr in ide.fold_regions {
				if idx, ok := c.folds.fold_by_start[fr.start_line]; ok && idx >= 0 && idx < len(c.folds.regions) {
					c.folds.regions[idx].collapsed     = fr.collapsed
					c.folds.regions[idx].pinned_open   = fr.pinned_open
					c.folds.regions[idx].temp_expanded = fr.temp_expanded
				}
			}
			cc.fold_map_rebuild(&c.folds, total_log)
		}
		c.fold_rev = c.pt.revision
		c.fold_profile_fn = rawptr(cc.detect_odin_fold_regions)
	} else {
		// Before async AST finishes, keep `Fold_Map` synced with fast lexical fold regions
		if c.folds.cached_lines != total_log || len(c.folds.vis_to_log) == 0 {
			lex := cc.detect_odin_fold_regions(cc.canvas_text(c), context.temp_allocator)
			cc.fold_map_set_regions(&c.folds, lex, total_log)
			c.fold_rev = c.pt.revision
			c.fold_profile_fn = rawptr(cc.detect_odin_fold_regions)
		}
	}
}

@(private = "package")
_mirror_canvas_folds_to_ide :: proc(ide: ^_Surface_IDE_State) {
	if ide == nil || !ide.canvas_init do return
	for &fr in ide.fold_regions {
		if idx, ok := ide.canvas.folds.fold_by_start[fr.start_line]; ok && idx >= 0 && idx < len(ide.canvas.folds.regions) {
			fr.collapsed     = ide.canvas.folds.regions[idx].collapsed
			fr.pinned_open   = ide.canvas.folds.regions[idx].pinned_open
			fr.temp_expanded = ide.canvas.folds.regions[idx].temp_expanded
		}
	}
}

// Moves any cursor residing inside a freshly collapsed fold body out to that fold's visible
// header `start_line` so the hidden-line auto-expand guard never pops the block back open!
@(private = "file")
_evict_cursors_from_collapsed_folds :: proc(ide: ^_Surface_IDE_State) {
	if ide == nil || !ide.canvas_init do return
	c := &ide.canvas
	total_log := max(cc.pt_line_count(&c.pt), 1)
	any_evicted := false
	for &cr in c.cursors {
		cur_ln, _ := cc.pt_offset_to_line_col(&c.pt, cr.pos)
		if ev_ln, ev := cc.fold_map_evict_line_from_collapsed(&c.folds, cur_ln); ev {
			ls, _ := cc.pt_line_bounds(&c.pt, clamp(ev_ln, 1, total_log))
			cr.pos         = ls
			cr.anchor      = ls
			cr.desired_col = 0
			any_evicted = true
		}
	}
	if any_evicted && len(c.cursors) > 0 {
		prim := cc.canvas_primary_cursor(c)
		ide.cursor_pos = prim.pos
		ide.sel_start  = prim.pos
		ide.sel_end    = prim.pos
	}
}

// Toggles fold at `start_line`. When `pin_toggle == true` (gutter chevron arrow click),
// expanding explicitly pins the block open so leaving it keeps it open; collapsing evicts any
// cursor inside the hidden body to `start_line` so it stays collapsed cleanly!
@(private = "package")
_ide_toggle_fold_at_line :: proc(ide: ^_Surface_IDE_State, start_line: int, pin_toggle: bool = true) -> bool {
	if ide == nil || !ide.canvas_init do return false
	_sync_ide_folds_to_canvas(ide)
	total_log := cc.pt_line_count(&ide.canvas.pt)
	ok: bool
	if pin_toggle {
		ok = cc.fold_map_toggle_pin(&ide.canvas.folds, start_line, total_log)
	} else if !ide.canvas.folds.scoped_active {
		ls, _ := cc.pt_line_bounds(&ide.canvas.pt, clamp(start_line, 1, total_log))
		cc.canvas_set_cursor(&ide.canvas, ls)
		ok = cc.fold_map_handle_caret_move(&ide.canvas.folds, start_line, true, total_log)
	} else {
		ok = cc.fold_map_toggle(&ide.canvas.folds, start_line, total_log)
	}
	if ok {
		_evict_cursors_from_collapsed_folds(ide)
		_mirror_canvas_folds_to_ide(ide)
	}
	return ok
}

@(private = "package")
_ide_set_all_folds :: proc(ide: ^_Surface_IDE_State, collapsed: bool) -> bool {
	if ide == nil || !ide.canvas_init do return false
	_sync_ide_folds_to_canvas(ide)
	total_log := cc.pt_line_count(&ide.canvas.pt)
	ok := cc.fold_map_set_all_collapsed(&ide.canvas.folds, collapsed, total_log)
	if ok {
		if collapsed do _evict_cursors_from_collapsed_folds(ide)
		_mirror_canvas_folds_to_ide(ide)
	}
	return ok
}

// Collapses all top-level blocks (`import`, `struct`, `bit_field`, `enum`, `union`, `proc`)
// and enables Smart Fold (click any block to auto-expand it, leave to auto-collapse,
// click its gutter arrow to pin open!).
@(private = "package")
_ide_collapse_all_smart :: proc(ide: ^_Surface_IDE_State) -> bool {
	if ide == nil || !ide.canvas_init do return false
	_sync_ide_folds_to_canvas(ide)
	total_log := cc.pt_line_count(&ide.canvas.pt)
	ok := cc.fold_map_collapse_all_smart(&ide.canvas.folds, total_log)
	_evict_cursors_from_collapsed_folds(ide)
	_mirror_canvas_folds_to_ide(ide)
	return ok
}

@(private = "package")
_ide_toggle_smart_fold :: proc(ide: ^_Surface_IDE_State) -> bool {
	if ide == nil || !ide.canvas_init do return false
	_sync_ide_folds_to_canvas(ide)
	total_log := cc.pt_line_count(&ide.canvas.pt)
	next_on := !ide.canvas.folds.smart_auto_collapse
	cur_ln := 0
	if len(ide.canvas.cursors) > 0 {
		cur_ln, _ = cc.pt_offset_to_line_col(&ide.canvas.pt, cc.canvas_primary_cursor(&ide.canvas).pos)
	}
	ok := cc.fold_map_set_smart_mode(&ide.canvas.folds, next_on, cur_ln, total_log)
	if next_on do _evict_cursors_from_collapsed_folds(ide)
	_mirror_canvas_folds_to_ide(ide)
	return ok
}

// Synchronizes Smart Fold AND normal-mode click-header temporary expand / auto-collapse on leave,
// preserving the target line's screen-Y anchor when blocks above it auto-collapse!
@(private = "package")
_apply_smart_fold_for_caret :: proc(ide: ^_Surface_IDE_State, target_line: int, line_h: f32, anchor_scroll: bool = true, clicked_header: bool = false) -> bool {
	if ide == nil || !ide.canvas_init do return false
	c := &ide.canvas
	if c.folds.scoped_active do return false
	total_log := max(cc.pt_line_count(&c.pt), 1)
	ln := clamp(target_line, 1, total_log)
	old_vr := cc.fold_map_logical_to_visual(&c.folds, ln)
	if !cc.fold_map_handle_caret_move(&c.folds, ln, clicked_header, total_log) {
		return false
	}
	_mirror_canvas_folds_to_ide(ide)
	new_vr := cc.fold_map_logical_to_visual(&c.folds, ln)
	if anchor_scroll && new_vr != old_vr {
		delta_y := f32(new_vr - old_vr) * max(line_h, 1.0)
		ide.pending_scroll_y     = max(im.GetScrollY() + delta_y, 0.0)
		ide.has_pending_scroll_y = true
		if ide.drum_focus_init {
			ide.drum_focus_vr = f32(new_vr)
		}
	}
	return true
}

// Replaces `im.InputTextMultiline` inside `_draw_odin_code_surface` with our native L3 Piece-Table
// `code_canvas.Canvas` (zero `InputTextMultiline`, preserves literal `\t`, full multi-cursor!).
@(private = "file")
_has_snippet_tabstop :: proc(s: string) -> bool {
	for i := 0; i + 1 < len(s); i += 1 {
		if s[i] != '$' do continue
		nxt := s[i + 1]
		if nxt >= '0' && nxt <= '9' do return true
		if nxt == '{' && i + 2 < len(s) && s[i + 2] >= '0' && s[i + 2] <= '9' do return true
	}
	return false
}

@(private = "package")
_run_ide_canvas_input_surface :: proc(
	ide:           ^_Surface_IDE_State,
	buf:           ^[]byte,
	min_cap:       int,
	origin:        im.Vec2,
	surf_size:     im.Vec2,
	line_h:        f32,
	pad_x:         f32,
	pad_y:         f32,
	read_only:     bool,
	base_font_px:  f32,
	drum_enabled:  bool,
	drum_focus_vr: f32,
	drum_boost:    f32,
	drum_range:    f32 = f32(CODE_DRUM_RADIUS_ROWS),
	first_vis_r:   int = 0,
	last_vis_r:    int = -1,
	tab_id:        u64 = 0,
	gutter_min:    im.Vec2 = {},
	gutter_max:    im.Vec2 = {},
) -> (edited: bool, input_active: bool, was_undo_redo: bool) {
	_ensure_ide_canvas_ready(ide, buf, read_only, tab_id)
	_sync_ide_folds_to_canvas(ide)
	c := &ide.canvas
	io := im.GetIO()
	dl := im.GetWindowDrawList()
	p  := thm.palette()
	now_sec := im.GetTime()
	space_w := max(im.CalcTextSize(" ").x, 5.0)
	c.last_line_h = line_h
	c.last_char_w = space_w
	total_log := cc.pt_line_count(&c.pt)
	total_vis := cc.fold_map_visual_count(&c.folds)
	prev_total_log := total_log

	// Execute pending IDE commands cleanly on `cc.Canvas`
	jumped_this_frame := false
	if ide.cmd_jump_offset >= 0 {
		cc.canvas_set_cursor(c, ide.cmd_jump_offset)
		jln, _ := cc.pt_offset_to_line_col(&c.pt, ide.cmd_jump_offset)
		if c.folds.smart_auto_collapse && !c.folds.scoped_active {
			if _apply_smart_fold_for_caret(ide, jln, line_h, anchor_scroll = false) {
				total_vis = cc.fold_map_visual_count(&c.folds)
			}
		} else if cc.fold_map_expand_line(&c.folds, jln, total_log) {
			_mirror_canvas_folds_to_ide(ide)
			total_vis = cc.fold_map_visual_count(&c.folds)
		}
		ide.cmd_jump_offset = -1
		jumped_this_frame   = true
	}
	if ide.cmd_set_sel_active {
		cc.canvas_set_cursor(c, ide.cmd_set_sel_e, ide.cmd_set_sel_s)
		ide.cmd_set_sel_active = false
	}
	if ide.ac_refocus_input {
		c.focused = true
		ide.ac_refocus_input = false
	}
	ac_accepted_this_frame := false
	if read_only {
		ide.ac_pending_accept = false
	} else {
		// Consume pending autocomplete accept (mouse click OR Tab/Enter from `studio_code_surface.odin`)
		if ide.ac_pending_accept {
			ac_accepted_this_frame   = true
			ide.ac_pending_accept    = false
			ide.ac_open              = false
			ide.ac_force_open        = false
			ide.ac_user_selected     = false
			ide.ac_popup_interacting = false
			ins_len := clamp(ide.ac_accept_len, 0, len(ide.ac_accept_text))
			if ins_len > 0 {
				ins_txt := string(ide.ac_accept_text[:ins_len])
				pt_n := cc.pt_len(&c.pt)
				rs := clamp(ide.ac_replace_start, 0, pt_n)
				re := clamp(ide.ac_replace_end, rs, pt_n)
				is_snip := _has_snippet_tabstop(ins_txt)
				if is_snip {
					if cc.canvas_insert_snippet(c, rs, re, ins_txt, now_sec) do edited = true
				} else {
					cc.canvas_set_cursor(c, re, rs)
					if cc.canvas_insert_text(c, ins_txt, now_sec, false) do edited = true
				}
				if edited {
					ide.ac_just_accepted = true
					// Auto-import missing package via shared `insert_odin_import_at_top` inside the SAME undo frame,
					// preserving active snippet tabstop selection and shifting cursor/tabstop offsets cleanly!
					if ide.ac_accept_auto_import[0] != 0 {
						imp_spec := string(cstring(raw_data(ide.ac_accept_auto_import[:])))
						cur_txt  := cc.canvas_text(c)
						if upd_src, delta, inserted := insert_odin_import_at_top(cur_txt, imp_spec, context.temp_allocator); inserted && delta > 0 {
							ins_at := 0
							lim := min(len(cur_txt), len(upd_src))
							for ins_at < lim && cur_txt[ins_at] == upd_src[ins_at] {
								ins_at += 1
							}
							if ins_at + delta <= len(upd_src) && (ins_at == len(cur_txt) || (cur_txt[ins_at] & 0xC0) != 0x80) {
								_, added := cc.pt_replace(&c.pt, ins_at, ins_at, upd_src[ins_at : ins_at + delta])
								if added > 0 {
									cc.tabstop_shift_on_edit(&c.tabstops, ins_at, 0, added)
									for &cur in c.cursors {
										if cur.pos >= ins_at    do cur.pos += added
										if cur.anchor >= ins_at do cur.anchor += added
									}
								}
							}
						}
					}
					// Append accompanying declaration at EOF inside the SAME undo frame (zero cursor/tabstop clobber!)
					if ide.ac_accept_append_decl[0] != 0 {
						decl_txt := string(cstring(raw_data(ide.ac_accept_append_decl[:])))
						if decl_txt != "" {
							eof := cc.pt_len(&c.pt)
							_, _ = cc.pt_replace(&c.pt, eof, eof, strings.concatenate({"\n\n", decl_txt, "\n"}, context.temp_allocator))
						}
					}
					// Keep popup dismissed at post-accept caret unless plain completion ends with a chaining trigger (`.`, `(`, `,`).
					last_ch := ins_txt[len(ins_txt) - 1]
					if !is_snip && (last_ch == '.' || last_ch == '(' || last_ch == ',') {
						ide.ac_dismissed_pos = -1
					} else if len(c.cursors) > 0 {
						ide.ac_dismissed_pos = cc.canvas_primary_cursor(c).pos
					}
				}
			}
			ide.ac_accept_len = 0
			ide.ac_accept_auto_import[0] = 0
			ide.ac_accept_append_decl[0] = 0
		}
		if ide.cmd_toggle_comment {
			ide.cmd_toggle_comment = false
			if cc.canvas_toggle_line_comment(c, now_sec) do edited = true
		}
		if ide.cmd_dup_line {
			ide.cmd_dup_line = false
			if cc.canvas_duplicate_lines(c, now_sec) do edited = true
		}
		if ide.cmd_paste_pending {
			if cc.canvas_paste(c, ide.cmd_paste_text, now_sec) do edited = true
			_clear_ide_pending_paste(ide)
		}
	}

	// Interactive hit target covering the full code surface
	im.SetCursorScreenPos(origin)
	im.InvisibleButton("##odin_code_canvas_input", {max(surf_size.x, 1.0), max(surf_size.y, 1.0)})
	btn_hov := im.IsItemHovered()
	btn_act := im.IsItemActive()
	cwin_pos := im.GetWindowPos()
	cwin_sz  := im.GetWindowSize()

	// Track cursor movement / edits so the caret stays solid while actively navigating or typing.
	prev_prim_pos := len(c.cursors) > 0 ? cc.canvas_primary_cursor(c).pos : -1
	prev_prim_ln  := 0
	if prev_prim_pos >= 0 {
		prev_prim_ln, _ = cc.pt_offset_to_line_col(&c.pt, prev_prim_pos)
	}
	clicked_code_line := false
	clicked_ln        := 0
	in_left_gutter := (gutter_max.x > gutter_min.x) \
		? (io.MousePos.x >= gutter_min.x && io.MousePos.x < gutter_max.x && io.MousePos.y >= gutter_min.y && io.MousePos.y <= gutter_max.y) \
		: (io.MousePos.x >= origin.x - 104.0 && io.MousePos.x < origin.x && io.MousePos.y >= origin.y && io.MousePos.y <= origin.y + surf_size.y)
	in_ac_popup := ide.ac_popup_interacting || (ide.ac_open && ide.ac_popup_max.x > ide.ac_popup_min.x &&
		io.MousePos.x >= ide.ac_popup_min.x && io.MousePos.x <= ide.ac_popup_max.x &&
		io.MousePos.y >= ide.ac_popup_min.y && io.MousePos.y <= ide.ac_popup_max.y)
	// Geometric containment inside the visible code pane — stays accurate even while ImGui's
	// `.SourceExtern` DragDropSource forces `im.IsItemHovered()` (`btn_hov`) to false!
	mouse_in_code_rect := !in_ac_popup &&
		io.MousePos.x >= cwin_pos.x && io.MousePos.x <= cwin_pos.x + cwin_sz.x &&
		io.MousePos.y >= cwin_pos.y && io.MousePos.y <= cwin_pos.y + cwin_sz.y
	if im.IsItemClicked(.Left) {
		c.focused = true
		c.blink_reset_time = now_sec
		if !in_ac_popup && ide.ac_open {
			ide.ac_open              = false
			ide.ac_force_open        = false
			ide.ac_user_selected     = false
			ide.ac_pending_accept    = false
			ide.ac_popup_interacting = false
			ide.ac_popup_dragging    = false
			ide.ac_popup_min         = {}
			ide.ac_popup_max         = {}
		}
	} else if im.IsMouseClicked(.Left) && !btn_hov && !in_left_gutter && !in_ac_popup {
		// Clicking inside the pinned left gutter (fold chevrons / lightbulbs) keeps editor focus alive
		c.focused = false
	}

	// Mouse hit-testing mapped strictly through `c.folds` + Drum-Roll Focus row geometry!
	// Continue active drag selection or highlight-drag text move even when the mouse leaves the editor rect.
	drag_continuing := c.drag_selecting && (btn_act || im.IsMouseDown(.Left)) && im.IsMouseDragging(.Left, 1.0) && len(c.cursors) > 0
	drag_move_held  := c.drag_move_armed && im.IsMouseDown(.Left) && len(c.cursors) > 0
	if (btn_hov || drag_continuing || drag_move_held) && !in_ac_popup {
		mpos  := io.MousePos
		vis_r := hit_test_code_drum_vis_row(mpos.y - origin.y - pad_y, total_vis, drum_focus_vr, line_h, drum_enabled, drum_boost, drum_range)
		ln    := cc.fold_map_visual_to_logical(&c.folds, vis_r)
		ln_txt := cc.pt_line_text(&c.pt, ln)
		ls, le := cc.pt_line_bounds(&c.pt, ln)
		bcol: int
		if drum_enabled {
			rg := compute_code_drum_row(vis_r, drum_focus_vr, line_h, true, drum_boost, drum_range)
			rf_px := max(widgets.focus_list_quantize_font_size(base_font_px, rg.font_scale), 9.0)
			im.PushFontFloat(widgets.mono_font, rf_px)
			rsp_w := max(im.CalcTextSize(" ").x, 4.0)
			bcol = cc.hit_test_line_byte_col(ln_txt, mpos.x - (origin.x + pad_x), c.tab_width, rsp_w)
			im.PopFont()
		} else {
			bcol = cc.hit_test_line_byte_col(ln_txt, mpos.x - (origin.x + pad_x), c.tab_width, space_w)
		}
		hit_off := ls + bcol
		vcol := cc.pt_offset_to_visual_col(&c.pt, hit_off, c.tab_width)

		// Detect whether pointer sits over the active primary selection (for drag-move / cross-panel Blueprint drop!)
		prim_sel_lo, prim_sel_hi := 0, 0
		if len(c.cursors) > 0 {
			prim_sel_lo, prim_sel_hi = cc.cursor_sel_range(cc.canvas_primary_cursor(c))
		}
		over_active_sel := prim_sel_hi > prim_sel_lo && hit_off >= prim_sel_lo && hit_off < prim_sel_hi
		if btn_hov || (c.drag_move_active && mouse_in_code_rect) {
			if c.drag_move_active || over_active_sel {
				im.SetMouseCursor(.Arrow)
			} else {
				im.SetMouseCursor(io.KeyCtrl ? .Hand : .TextInput)
			}
		}

		if btn_hov && im.IsMouseClicked(.Left) && !(io.KeyCtrl && !io.KeyAlt && !io.KeyShift && !over_active_sel) {
			if io.KeyAlt {
				append(&c.cursors, cc.Cursor{pos = hit_off, anchor = hit_off, desired_col = vcol})
				cc.cursors_normalize(c)
				clicked_code_line = true
				clicked_ln        = ln
			} else {
				is_multi_click := (now_sec - c.last_click_time) < 0.35 && abs(hit_off - c.last_click_off) <= 2
				if !is_multi_click && !io.KeyShift && over_active_sel {
					// Arm highlight-drag (move/copy text inside editor, or drag symbol onto Blueprint Graph!)
					c.drag_move_armed     = true
					c.drag_move_active    = false
					c.drag_move_sel_lo    = prim_sel_lo
					c.drag_move_sel_hi    = prim_sel_hi
					c.drag_move_drop_off  = hit_off
					c.drag_move_origin_xy = {mpos.x, mpos.y}
					c.click_streak        = 1
					c.last_click_time     = now_sec
					c.last_click_off      = hit_off
				} else {
					clicked_code_line = true
					clicked_ln        = ln
					if is_multi_click {
						c.click_streak += 1
					} else {
						c.click_streak = 1
					}
					c.last_click_time = now_sec
					c.last_click_off  = hit_off

					if c.click_streak == 2 {
						src_all := cc.canvas_text(c)
						ws, we := _studio_word_bounds(src_all, hit_off)
						cc.canvas_set_cursor(c, we, ws)
					} else if c.click_streak >= 3 {
						cc.canvas_set_cursor(c, min(le + 1, cc.pt_len(&c.pt)), ls)
					} else if io.KeyShift && len(c.cursors) > 0 {
						pidx := clamp(c.primary_idx, 0, len(c.cursors) - 1)
						c.cursors[pidx].pos = hit_off
						c.cursors[pidx].desired_col = vcol
						cc.cursors_normalize(c)
					} else {
						cc.canvas_set_cursor(c, hit_off)
					}
					c.drag_selecting = true
				}
			}
		} else if drag_move_held {
			dx := mpos.x - c.drag_move_origin_xy.x
			dy := mpos.y - c.drag_move_origin_xy.y
			if !c.drag_move_active && (dx * dx + dy * dy) > 16.0 {
				c.drag_move_active = true
			}
			if c.drag_move_active {
				c.drag_move_drop_off = hit_off
				// Gentle edge auto-scroll when dragging text near top/bottom of the code pane
				if mouse_in_code_rect {
					edge_band := max(line_h * 1.5, 22.0)
					cur_sy := im.GetScrollY()
					if mpos.y < cwin_pos.y + edge_band && cur_sy > 0.0 {
						im.SetScrollY(max(cur_sy - line_h * 0.45, 0.0))
					} else if mpos.y > cwin_pos.y + cwin_sz.y - edge_band {
						im.SetScrollY(min(cur_sy + line_h * 0.45, im.GetScrollMaxY()))
					}
				}
				// Render crisp drop insertion caret when dragging inside the code surface!
				if mouse_in_code_rect && total_vis > 0 {
					dln, _ := cc.pt_offset_to_line_col(&c.pt, hit_off)
					dvr := cc.fold_map_logical_to_visual(&c.folds, dln)
					dls, _ := cc.pt_line_bounds(&c.pt, dln)
					dltxt := cc.pt_line_text(&c.pt, dln)
					drg := compute_code_drum_row(dvr, drum_focus_vr, line_h, drum_enabled, drum_boost, drum_range)
					dx_px: f32
					if drum_enabled {
						rf_px := max(widgets.focus_list_quantize_font_size(base_font_px, drg.font_scale), 9.0)
						im.PushFontFloat(widgets.mono_font, rf_px)
						dsp_w := max(im.CalcTextSize(" ").x, 4.0)
						dx_px = cc.measure_line_prefix_px(dltxt, hit_off - dls, c.tab_width, dsp_w)
						im.PopFont()
					} else {
						dx_px = cc.measure_line_prefix_px(dltxt, hit_off - dls, c.tab_width, space_w)
					}
					d_x := origin.x + pad_x + dx_px
					d_y := origin.y + pad_y + drg.y_offset
					drop_col := io.KeyCtrl ? p.status_success : p.accent
					drop_u32 := im.GetColorU32ImVec4(drop_col)
					im.DrawList_AddRectFilled(dl, {d_x - 1.4, d_y}, {d_x + 1.8, d_y + drg.row_h}, drop_u32, 1.0)
					im.DrawList_AddRectFilled(dl, {d_x - 4.0, d_y - 1.0}, {d_x + 4.4, d_y + 2.0}, drop_u32, 1.0)
					im.DrawList_AddRectFilled(dl, {d_x - 4.0, d_y + drg.row_h - 2.0}, {d_x + 4.4, d_y + drg.row_h + 1.0}, drop_u32, 1.0)
				}
				// Publish cross-panel ImGui drag-drop payload so dropping onto Blueprint Studio spawns a node!
				src_grab := cc.canvas_text(c)
				glo := clamp(c.drag_move_sel_lo, 0, len(src_grab))
				ghi := clamp(c.drag_move_sel_hi, glo, len(src_grab))
				if ghi > glo {
					grab_trim := strings.trim_space(src_grab[glo:ghi])
					if grab_trim != "" && im.BeginDragDropSource({.SourceExtern}) {
						var_pay: [256]byte
						safe_grab := widgets.utf8_safe_prefix(grab_trim, len(var_pay) - 1)
						np := len(safe_grab)
						if np > 0 do copy(var_pay[:np], safe_grab)
						var_pay[np] = 0
						im.SetDragDropPayload("MH_CODE_SYMBOL", &var_pay[0], uint(np + 1))
						ui_f := widgets.base_font != nil ? widgets.base_font : im.GetFont()
						im.PushFontFloat(ui_f, im.GetStyle().FontSizeBase)
						prev_txt := grab_trim
						if nl_idx := strings.index_byte(prev_txt, '\n'); nl_idx >= 0 {
							prev_txt = fmt.tprintf("%s ...", strings.trim_right_space(prev_txt[:nl_idx]))
						}
						prev_txt = widgets.utf8_safe_prefix(prev_txt, 42)
						if mouse_in_code_rect {
							im.TextColored(io.KeyCtrl ? p.status_success : p.accent, "%s: %s",
								io.KeyCtrl ? cstring("Copy text") : cstring("Move text (Ctrl to copy)"),
								fmt.ctprintf("%s", prev_txt))
						} else {
							im.TextColored(p.accent, "Drop on Blueprint Graph -> Node: %s", fmt.ctprintf("%s", prev_txt))
						}
						im.PopFont()
						im.EndDragDropSource()
					}
				}
			}
		} else if drag_continuing {
			pidx := clamp(c.primary_idx, 0, len(c.cursors) - 1)
			c.cursors[pidx].pos = hit_off
			c.cursors[pidx].desired_col = vcol
			cc.cursors_normalize(c)
		}
	}
	if !im.IsMouseDown(.Left) {
		if c.drag_move_armed {
			if !c.drag_move_active {
				// Simple click inside selection without dragging -> collapse caret normally
				cc.canvas_set_cursor(c, c.drag_move_drop_off)
			} else if mouse_in_code_rect && !read_only {
				// Recompute drop offset on exact release coordinates for crisp flick-drops
				rel_vr := hit_test_code_drum_vis_row(io.MousePos.y - origin.y - pad_y, total_vis, drum_focus_vr, line_h, drum_enabled, drum_boost, drum_range)
				rel_ln := cc.fold_map_visual_to_logical(&c.folds, rel_vr)
				rel_txt := cc.pt_line_text(&c.pt, rel_ln)
				rel_ls, _ := cc.pt_line_bounds(&c.pt, rel_ln)
				rel_col: int
				if drum_enabled {
					rrg := compute_code_drum_row(rel_vr, drum_focus_vr, line_h, true, drum_boost, drum_range)
					rf_px := max(widgets.focus_list_quantize_font_size(base_font_px, rrg.font_scale), 9.0)
					im.PushFontFloat(widgets.mono_font, rf_px)
					rsp_w := max(im.CalcTextSize(" ").x, 4.0)
					rel_col = cc.hit_test_line_byte_col(rel_txt, io.MousePos.x - (origin.x + pad_x), c.tab_width, rsp_w)
					im.PopFont()
				} else {
					rel_col = cc.hit_test_line_byte_col(rel_txt, io.MousePos.x - (origin.x + pad_x), c.tab_width, space_w)
				}
				drop_off := rel_ls + rel_col
				// Dropped inside Code Studio -> move (or Ctrl-copy) selected text!
				if cc.canvas_move_or_copy_range(c, c.drag_move_sel_lo, c.drag_move_sel_hi, drop_off, io.KeyCtrl, now_sec) {
					edited = true
				}
			}
			c.drag_move_armed  = false
			c.drag_move_active = false
		}
		c.drag_selecting = false
	}

	// Keyboard editing & multi-cursor navigation when focused — MUST activate SDL3/ImGui WantTextInput!
	if c.focused {
		ime_pos := im.Vec2{origin.x + pad_x, origin.y + pad_y}
		ime_h   := line_h
		if len(c.cursors) > 0 {
			prim_i := cc.canvas_primary_cursor(c)
			pln_i, _ := cc.pt_offset_to_line_col(&c.pt, prim_i.pos)
			pvr_i := cc.fold_map_logical_to_visual(&c.folds, pln_i)
			ls_i, _ := cc.pt_line_bounds(&c.pt, pln_i)
			rg_i := compute_code_drum_row(pvr_i, drum_focus_vr, line_h, drum_enabled, drum_boost, drum_range)
			cx_i: f32
			if drum_enabled {
				rf_px := max(widgets.focus_list_quantize_font_size(base_font_px, rg_i.font_scale), 9.0)
				im.PushFontFloat(widgets.mono_font, rf_px)
				rsp_w := max(im.CalcTextSize(" ").x, 4.0)
				cx_i = cc.measure_line_prefix_px(cc.pt_line_text(&c.pt, pln_i), prim_i.pos - ls_i, c.tab_width, rsp_w)
				im.PopFont()
			} else {
				cx_i = cc.measure_line_prefix_px(cc.pt_line_text(&c.pt, pln_i), prim_i.pos - ls_i, c.tab_width, space_w)
			}
			ime_pos = {origin.x + pad_x + cx_i, origin.y + pad_y + rg_i.y_offset}
			ime_h   = rg_i.row_h
		}
		cc.canvas_activate_text_input(ime_pos, ime_h)

		ctrl  := io.KeyCtrl
		shift := io.KeyShift
		alt   := io.KeyAlt

		// VS Code code-folding shortcuts: Ctrl+Shift+[ / ] (fold/unfold enclosing), Ctrl+Alt+[ / ] (fold/unfold all)
		if ctrl && shift && !alt {
			if im.IsKeyPressed(.LeftBracket, false) && len(c.cursors) > 0 {
				cln, _ := cc.pt_offset_to_line_col(&c.pt, cc.canvas_primary_cursor(c).pos)
				if st_ln, ok_f := cc.fold_map_set_enclosing(&c.folds, cln, true, total_log); ok_f {
					_mirror_canvas_folds_to_ide(ide)
					ls_f, _ := cc.pt_line_bounds(&c.pt, st_ln)
					cc.canvas_set_cursor(c, ls_f)
					total_vis = cc.fold_map_visual_count(&c.folds)
				}
			} else if im.IsKeyPressed(.RightBracket, false) && len(c.cursors) > 0 {
				cln, _ := cc.pt_offset_to_line_col(&c.pt, cc.canvas_primary_cursor(c).pos)
				if _, ok_f := cc.fold_map_set_enclosing(&c.folds, cln, false, total_log); ok_f {
					_mirror_canvas_folds_to_ide(ide)
					total_vis = cc.fold_map_visual_count(&c.folds)
				}
			}
		}
		if ctrl && alt && !shift {
			if im.IsKeyPressed(.LeftBracket, false) {
				if _ide_collapse_all_smart(ide) {
					total_vis = cc.fold_map_visual_count(&c.folds)
				}
			} else if im.IsKeyPressed(.RightBracket, false) {
				if _ide_set_all_folds(ide, false) {
					total_vis = cc.fold_map_visual_count(&c.folds)
				}
			} else if im.IsKeyPressed(.UpArrow, true) && !read_only {
				_ = cc.canvas_add_vertical_cursor(c, -1)
			} else if im.IsKeyPressed(.DownArrow, true) && !read_only {
				_ = cc.canvas_add_vertical_cursor(c, +1)
			}
		}

		if ctrl && !alt {
			cur_frame := im.GetFrameCount()
			if shift && im.IsKeyPressed(.L, false) && !read_only {
				_ = cc.canvas_add_all_occurrences(c)
			}
			if cur_frame != c.last_undo_redo_frame && cur_frame != _studio.last_undo_redo_frame && im.IsKeyPressed(.Z, true) {
				if (shift ? cc.canvas_redo(c) : cc.canvas_undo(c)) {
					c.last_undo_redo_frame = cur_frame
					_studio.last_undo_redo_frame = cur_frame
					edited = true
					was_undo_redo = true
				}
			}
			if cur_frame != c.last_undo_redo_frame && cur_frame != _studio.last_undo_redo_frame && im.IsKeyPressed(.Y, true) {
				if cc.canvas_redo(c) {
					c.last_undo_redo_frame = cur_frame
					_studio.last_undo_redo_frame = cur_frame
					edited = true
					was_undo_redo = true
				}
			}
			if im.IsKeyPressed(.A, false) {
				if slo_s, shi_s, is_sc := _scoped_byte_bounds(c); is_sc {
					cc.canvas_set_cursor(c, shi_s, slo_s)
				} else {
					cc.canvas_select_all(c)
				}
			}
			if im.IsKeyPressed(.C, false) {
				if txt := cc.canvas_copy(c, context.temp_allocator); txt != "" {
					im.SetClipboardText(fmt.ctprintf("%s", txt))
				}
			}
			if im.IsKeyPressed(.X, false) && !read_only {
				if txt := cc.canvas_cut(c, now_sec, context.temp_allocator); txt != "" {
					im.SetClipboardText(fmt.ctprintf("%s", txt))
					edited = true
				}
			}
			if im.IsKeyPressed(.V, false) && !read_only {
				if raw := im.GetClipboardText(); raw != nil {
					if cc.canvas_paste(c, string(raw), now_sec) do edited = true
				}
			}
			if im.IsKeyPressed(.Slash, false) && !read_only {
				if cc.canvas_toggle_line_comment(c, now_sec) do edited = true
			}
			if im.IsKeyPressed(.D, false) && !read_only {
				if cc.canvas_duplicate_lines(c, now_sec) do edited = true
			}
			if im.IsKeyPressed(.Home, false) {
				if slo_s, _, is_sc := _scoped_byte_bounds(c); is_sc {
					anc := shift && len(c.cursors) > 0 ? cc.canvas_primary_cursor(c).anchor : slo_s
					cc.canvas_set_cursor(c, slo_s, anc)
				} else {
					cc.canvas_move_cursors(c, .Doc_Start, false, shift)
				}
			}
			if im.IsKeyPressed(.End, false) {
				if _, shi_s, is_sc := _scoped_byte_bounds(c); is_sc {
					anc := shift && len(c.cursors) > 0 ? cc.canvas_primary_cursor(c).anchor : shi_s
					cc.canvas_set_cursor(c, shi_s, anc)
				} else {
					cc.canvas_move_cursors(c, .Doc_End, false, shift)
				}
			}
		}

		if alt && !ctrl {
			if im.IsKeyPressed(.UpArrow, true) && !read_only   { if cc.canvas_move_lines(c, -1, now_sec) do edited = true }
			if im.IsKeyPressed(.DownArrow, true) && !read_only { if cc.canvas_move_lines(c, +1, now_sec) do edited = true }
			if im.IsKeyPressed(.J, false)                      { _ = cc.canvas_add_next_occurrence(c) }
		}

		if im.IsKeyPressed(.Escape, false) {
			if c.drag_move_armed || c.drag_move_active {
				c.drag_move_armed  = false
				c.drag_move_active = false
			}
			if !ide.ac_open {
				if len(c.cursors) > 1 {
					prim_esc := cc.canvas_primary_cursor(c)
					clear(&c.cursors)
					append(&c.cursors, prim_esc)
					c.primary_idx = 0
				}
				cc.tabstop_clear(&c.tabstops)
			}
		}

		if !alt {
			if im.IsKeyPressed(.LeftArrow, true)  do cc.canvas_move_cursors(c, .Left, ctrl, shift)
			if im.IsKeyPressed(.RightArrow, true) do cc.canvas_move_cursors(c, .Right, ctrl, shift)
			if !ctrl {
				if !ide.ac_open {
					if im.IsKeyPressed(.UpArrow, true)   do cc.canvas_move_cursors(c, .Up, false, shift)
					if im.IsKeyPressed(.DownArrow, true) do cc.canvas_move_cursors(c, .Down, false, shift)
				}
				if im.IsKeyPressed(.Home, true)     do cc.canvas_move_cursors(c, .Line_Home, false, shift)
				if im.IsKeyPressed(.End, true)      do cc.canvas_move_cursors(c, .Line_End, false, shift)
				if im.IsKeyPressed(.PageUp, true)   do cc.canvas_move_cursors(c, .Page_Up, false, shift)
				if im.IsKeyPressed(.PageDown, true) do cc.canvas_move_cursors(c, .Page_Down, false, shift)
			}
		}

		if !read_only {
			if im.IsKeyPressed(.Backspace, true) {
				allow_bs := true
				if slo_s, _, is_sc := _scoped_byte_bounds(c); is_sc && len(c.cursors) > 0 {
					pc := cc.canvas_primary_cursor(c)
					if pc.pos == pc.anchor && pc.pos <= slo_s {
						allow_bs = false
					}
				}
				if allow_bs && cc.canvas_backspace(c, ctrl, now_sec) do edited = true
			}
			if im.IsKeyPressed(.Delete, true) {
				allow_del := true
				if _, shi_s, is_sc := _scoped_byte_bounds(c); is_sc && len(c.cursors) > 0 {
					pc := cc.canvas_primary_cursor(c)
					if pc.pos == pc.anchor && pc.pos >= shi_s {
						allow_del = false
					}
				}
				if allow_del && cc.canvas_delete_forward(c, ctrl, now_sec) do edited = true
			}
			if !ide.ac_open && !ac_accepted_this_frame && (im.IsKeyPressed(.Enter, true) || im.IsKeyPressed(.KeypadEnter, true)) {
				if cc.canvas_enter(c, now_sec) do edited = true
			}
			if !ide.ac_open && !ac_accepted_this_frame && im.IsKeyPressed(.Tab, true) {
				if cc.canvas_tab(c, shift, now_sec) do edited = true
			}
			// Allow plain typing AND AltGr (`ctrl && alt` on European keyboards for `{`, `}`, `[`, `]`, `@`, `\`)!
			// Combine UTF-16 surrogate pairs so codepoints > U+FFFF insert cleanly as valid UTF-8 runes.
			allow_text_chars := (!ctrl && !alt) || (ctrl && alt)
			if allow_text_chars && io.InputQueueCharacters.Size > 0 && io.InputQueueCharacters.Data != nil {
				sb := strings.builder_make(0, 16, context.temp_allocator)
				q_data := ([^]u16)(io.InputQueueCharacters.Data)
				q_len  := int(io.InputQueueCharacters.Size)
				for qi := 0; qi < q_len; qi += 1 {
					cu := q_data[qi]
					r: rune
					if cu >= 0xD800 && cu <= 0xDBFF && qi + 1 < q_len {
						lo := q_data[qi + 1]
						if lo >= 0xDC00 && lo <= 0xDFFF {
							r = rune(0x10000 + ((u32(cu - 0xD800) << 10) | u32(lo - 0xDC00)))
							qi += 1
						} else {
							continue
						}
					} else if cu >= 0xDC00 && cu <= 0xDFFF {
						continue
					} else {
						r = rune(cu)
					}
					if r >= 0x20 && r != 0x7F {
						strings.write_rune(&sb, r)
					}
				}
				if typed := strings.to_string(sb); len(typed) > 0 {
					if cc.canvas_insert_text(c, typed, now_sec, false) do edited = true
				}
			}
		}

		// Auto-expand any collapsed fold if cursor moved or edited inside hidden lines
		if len(c.cursors) > 0 {
			new_tot := cc.pt_line_count(&c.pt)
			cur_ln, _ := cc.pt_offset_to_line_col(&c.pt, cc.canvas_primary_cursor(c).pos)
			if cc.fold_map_is_line_hidden(&c.folds, cur_ln) {
				if cc.fold_map_expand_line(&c.folds, cur_ln, new_tot) {
					_mirror_canvas_folds_to_ide(ide)
					total_vis = cc.fold_map_visual_count(&c.folds)
				}
			}
		}
		if edited && (c.drag_move_armed || c.drag_move_active) {
			c.drag_move_armed  = false
			c.drag_move_active = false
		}
	}

	// Keep scoped viewport bounds & cursors clamped even on unfocused programmatic edits
	// (Snippets, Quick-Fixes, Format, Drag-Drop, or Restore).
	if c.folds.scoped_active {
		new_tot := max(cc.pt_line_count(&c.pt), 1)
		if edited && new_tot != prev_total_log {
			_resync_scoped_viewport_bounds(ide, prev_total_log)
			total_vis = cc.fold_map_visual_count(&c.folds)
		}
		slo_s, shi_s, _ := _scoped_byte_bounds(c)
		for &cr in c.cursors {
			cr.pos    = clamp(cr.pos, slo_s, shi_s)
			cr.anchor = clamp(cr.anchor, slo_s, shi_s)
		}
	}

	// Unified Smart Fold & Normal-mode Peek-on-Header-Click:
	// - Clicking a collapsed proc/struct/import header line temporarily expands it (even when Smart Fold is OFF).
	// - Moving the caret outside a temporarily expanded block auto-collapses it unless pinned via its gutter chevron!
	if !c.folds.scoped_active && !edited && len(c.cursors) > 0 {
		cur_pos := cc.canvas_primary_cursor(c).pos
		cur_ln, _ := cc.pt_offset_to_line_col(&c.pt, cur_pos)
		should_sync := (clicked_code_line && !c.drag_move_armed) ||
		               (cur_pos != prev_prim_pos && cur_ln != prev_prim_ln && !c.drag_selecting) ||
		               jumped_this_frame
		if should_sync {
			focus_ln := clicked_code_line && clicked_ln > 0 ? clicked_ln : cur_ln
			if _apply_smart_fold_for_caret(ide, focus_ln, line_h, anchor_scroll = !jumped_this_frame, clicked_header = clicked_code_line && !c.drag_move_armed) {
				total_vis = cc.fold_map_visual_count(&c.folds)
				// Prevent accidental drag-select across newly expanded lines on click-to-expand
				if clicked_code_line {
					c.drag_selecting = false
				}
			}
		}
	}

	if len(c.cursors) > 0 && (edited || cc.canvas_primary_cursor(c).pos != prev_prim_pos) {
		c.blink_reset_time = now_sec
	}

	// Render primary selection box cleanly via DrawList mapped through `c.folds`, strictly clamped to visible rows!
	// (Primary & secondary carets are drawn AFTER syntax text in `code_studio.odin` so they never hide under glyphs.)
	if len(c.cursors) > 0 && total_vis > 0 {
		prim := cc.canvas_primary_cursor(c)
		slo, shi := cc.cursor_sel_range(prim)
		if shi > slo {
			l1, _ := cc.pt_offset_to_line_col(&c.pt, slo)
			l2, _ := cc.pt_offset_to_line_col(&c.pt, shi)
			vis_lo := clamp(first_vis_r, 0, total_vis - 1)
			vis_hi := last_vis_r >= 0 ? clamp(last_vis_r, vis_lo, total_vis - 1) : (total_vis - 1)
			v1 := max(cc.fold_map_logical_to_visual(&c.folds, l1), vis_lo)
			v2 := min(cc.fold_map_logical_to_visual(&c.folds, l2), vis_hi)
			sel_u32 := im.GetColorU32ImVec4(thm.with_alpha(p.accent, 0.28))
			if v1 <= v2 do for vr in v1 ..= v2 {
				ln := cc.fold_map_visual_to_logical(&c.folds, vr)
				if ln < l1 || ln > l2 do continue
				ls, le := cc.pt_line_bounds(&c.pt, ln)
				ltxt := cc.pt_line_text(&c.pt, ln)
				c0 := max(slo - ls, 0)
				c1 := min(shi - ls, len(ltxt))
				rg := compute_code_drum_row(vr, drum_focus_vr, line_h, drum_enabled, drum_boost, drum_range)
				sx0, sx1: f32
				if drum_enabled {
					rf_px := max(widgets.focus_list_quantize_font_size(base_font_px, rg.font_scale), 9.0)
					im.PushFontFloat(widgets.mono_font, rf_px)
					rsp_w := max(im.CalcTextSize(" ").x, 4.0)
					sx0 = cc.measure_line_prefix_px(ltxt, c0, c.tab_width, rsp_w)
					sx1 = cc.measure_line_prefix_px(ltxt, c1, c.tab_width, rsp_w)
					if shi > le do sx1 += rsp_w * 0.65
					im.PopFont()
				} else {
					sx0 = cc.measure_line_prefix_px(ltxt, c0, c.tab_width, space_w)
					sx1 = cc.measure_line_prefix_px(ltxt, c1, c.tab_width, space_w)
					if shi > le do sx1 += space_w * 0.65
				}
				ly := origin.y + pad_y + rg.y_offset
				im.DrawList_AddRectFilled(dl, {origin.x + pad_x + sx0, ly}, {origin.x + pad_x + sx1, ly + rg.row_h}, sel_u32, 2.0)
			}
		}
	}

	_sync_canvas_back_to_ide_and_buf(ide, buf, min_cap, edited)
	return edited, c.focused, was_undo_redo
}

@(private = "file")
_studio_word_bounds :: proc(src: string, off: int) -> (int, int) {
	is_w :: #force_inline proc(b: byte) -> bool {
		return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b >= 0x80
	}
	p := clamp(off, 0, len(src))
	if p >= len(src) || !is_w(src[p]) {
		if p > 0 && is_w(src[p - 1]) do p -= 1
		else do return p, p
	}
	s := p
	for s > 0 && is_w(src[s - 1]) do s -= 1
	e := p + 1
	for e < len(src) && is_w(src[e]) do e += 1
	return s, e
}
