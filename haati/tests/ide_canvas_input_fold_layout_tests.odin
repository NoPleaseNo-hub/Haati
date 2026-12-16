package tests

import "core:math"
import "core:strings"
import "core:testing"
import cc "haati:editor/code_canvas"
import cs "haati:editor/code_studio"
import "haati:editor/widgets"
import intel "haati:editor/odin_intel"

@(test)
test_p0_code_folding_ast_and_fold_map_navigation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	src := `package fold_test

My_Flags :: bit_field u32 {
	active: bool | 1,
	tier:   u8   | 3,
}

Player_State :: struct {
	hp:    f32,
	alive: bool,
}

update_player :: proc(s: ^Player_State) {
	if s.alive {
		s.hp += 1.0
	}
}
`
	ast_folds := cs.compute_ast_fold_regions(src, context.temp_allocator)
	saw_bf, saw_st, saw_proc, saw_if := false, false, false, false
	for fr in ast_folds {
		if fr.kind == "bit_field" do saw_bf   = true
		if fr.kind == "struct"    do saw_st   = true
		if fr.kind == "proc"      do saw_proc = true
		if fr.kind == "if"        do saw_if   = true
	}
	testing.expectf(t, saw_bf && saw_st && saw_proc && saw_if,
		"AST folding must cover bit_field(%v), struct(%v), proc(%v), and nested if block(%v)", saw_bf, saw_st, saw_proc, saw_if)

	// Wire into `cc.Fold_Map` and verify visual <-> logical mapping, enclosing fold, and fold/unfold all
	fm: cc.Fold_Map
	cc.fold_map_init(&fm, context.allocator)
	defer cc.fold_map_destroy(&fm)

	lines := strings.split_lines(src, context.temp_allocator)
	total_lines := len(lines)
	cc_regs := make([]cc.Fold_Region, len(ast_folds), context.temp_allocator)
	for fr, i in ast_folds {
		cc_regs[i] = cc.Fold_Region{start_line = fr.start_line, end_line = fr.end_line}
	}
	cc.fold_map_set_regions(&fm, cc_regs, total_lines)
	testing.expectf(t, cc.fold_map_visual_count(&fm) == total_lines, "unfolded visual count must equal logical line count")

	// Fold all -> visual line count shrinks strictly!
	testing.expect(t, cc.fold_map_set_all_collapsed(&fm, true, total_lines), "fold_map_set_all_collapsed(true) must collapse blocks")
	collapsed_vis := cc.fold_map_visual_count(&fm)
	testing.expectf(t, collapsed_vis < total_lines, "folding all blocks must shrink visual rows (%d < %d)", collapsed_vis, total_lines)

	// Jumping to a hidden line inside `update_player` auto-expands its enclosing fold!
	testing.expect(t, cc.fold_map_is_line_hidden(&fm, 15), "line 15 inside update_player must be hidden when folded")
	testing.expect(t, cc.fold_map_expand_line(&fm, 15, total_lines), "fold_map_expand_line(15) must expand enclosing regions")
	testing.expect(t, !cc.fold_map_is_line_hidden(&fm, 15), "line 15 must be visible after auto-expand")

	// `Ctrl+Shift+[` enclosing fold on line 15 folds the innermost `if` block first!
	st_ln, ok_enc := cc.fold_map_set_enclosing(&fm, 15, true, total_lines)
	testing.expectf(t, ok_enc && st_ln == 14, "enclosing fold from line 15 must fold innermost if block at line 14 (got ok=%v ln=%d)", ok_enc, st_ln)
	testing.expect(t, cc.fold_map_is_line_hidden(&fm, 15), "line 15 must be hidden after folding enclosing if block")

	// Unfold all restores exact logical count
	testing.expect(t, cc.fold_map_set_all_collapsed(&fm, false, total_lines), "unfold all must expand remaining blocks")
	testing.expectf(t, cc.fold_map_visual_count(&fm) == total_lines, "unfold all must restore visual count == %d", total_lines)
}

@(test)
test_p5_flip_flop_switch_and_text_ide_drum_focus_math :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Flip-Flop Switch animation converges smoothly 0 -> 1 and settles cleanly to 0-spin idle
	t_val := f32(0.0)
	settled := false
	for _ in 0 ..< 60 {
		next_t, act := widgets.flip_flop_step_anim(t_val, 1.0, 1.0 / 60.0)
		testing.expect(t, next_t >= t_val && next_t <= 1.0, "flip-flop animation must be monotonic in [0, 1]")
		t_val = next_t
		if !act {
			settled = true
			break
		}
	}
	testing.expectf(t, settled && abs(t_val - 1.0) < 1e-5, "flip-flop switch must settle cleanly at 1.0 (settled=%v val=%.5f)", settled, t_val)

	// 2. Text IDE Drum-Roll Focus Mode defaults to ON and stays strictly decoupled from `code_zoom`!
	prev_en    := cs.studio_drum_focus_enabled()
	prev_boost := cs.studio_drum_focus_boost()
	prev_zoom  := cs.studio_code_zoom()
	defer {
		cs.set_studio_drum_focus(prev_en)
		cs.set_studio_drum_focus_boost(prev_boost)
		cs.set_studio_code_zoom(prev_zoom)
	}
	testing.expect(t, prev_en, "Text IDE Drum-Roll Focus Mode MUST default to ON")

	cs.set_studio_code_zoom(1.40)
	cs.set_studio_drum_focus(true)
	cs.set_studio_drum_focus_boost(1.35)
	testing.expectf(t, abs(cs.studio_code_zoom() - 1.40) < 1e-4, "changing drum focus boost MUST NOT alter Ctrl+MouseWheel code_zoom")
	cs.set_studio_code_zoom(1.80)
	testing.expectf(t, abs(cs.studio_drum_focus_boost() - 1.35) < 1e-4, "changing Ctrl+MouseWheel code_zoom MUST NOT alter drum focus boost")

	// 3. Exact O(1) row geometry, active-line magnification, and inverse hit-test round-trip
	lh :: f32(20.0)
	vis_n :: 60
	focus_vr :: f32(20.0)
	boost :: f32(1.35)

	g_off := cs.compute_code_drum_row(20, focus_vr, lh, false, boost)
	testing.expectf(t, abs(g_off.row_h - lh) < 1e-5 && abs(g_off.font_scale - 1.0) < 1e-5 && abs(g_off.y_offset - 400.0) < 1e-4,
		"when drum focus is OFF, layout must be strictly uniform (got %v)", g_off)

	g_focal := cs.compute_code_drum_row(20, focus_vr, lh, true, boost)
	g_near  := cs.compute_code_drum_row(22, focus_vr, lh, true, boost)
	g_far   := cs.compute_code_drum_row(35, focus_vr, lh, true, boost)
	testing.expectf(t, abs(g_focal.font_scale - boost) < 1e-4 && g_focal.row_h > g_near.row_h && g_near.row_h > g_far.row_h,
		"drum focus must magnify focal row (%.2f) > near (%.2f) > far (%.2f)", g_focal.row_h, g_near.row_h, g_far.row_h)

	// Every visual row center MUST round-trip identically through `hit_test_code_drum_vis_row`!
	prev_end := f32(0.0)
	for vr in 0 ..< vis_n {
		rg := cs.compute_code_drum_row(vr, focus_vr, lh, true, boost)
		testing.expectf(t, abs(rg.y_offset - prev_end) < 1e-3,
			"row %d y_offset (%.3f) must match previous row bottom (%.3f) with zero gap/overlap", vr, rg.y_offset, prev_end)
		mid_y := rg.y_offset + rg.row_h * 0.5
		hit := cs.hit_test_code_drum_vis_row(mid_y, vis_n, focus_vr, lh, true, boost)
		testing.expectf(t, hit == vr, "hit_test_code_drum_vis_row(mid of row %d) returned %d", vr, hit)
		prev_end = rg.y_offset + rg.row_h
	}
	tot_h := cs.compute_code_drum_total_h(vis_n, focus_vr, lh, true, boost)
	testing.expectf(t, abs(tot_h - prev_end) < 1e-2, "total_h (%.2f) must match exact sum of all rows (%.2f)", tot_h, prev_end)
}

@(test)
test_p5_odin_intel_struct_size_alignment_padding_and_pack_quick_fix :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	src := `package layout_test

Padded_Entity :: struct {
	alive:  bool,
	id:     u64,
	team:   u8,
	damage: f32,
}

Packed_Header :: struct #packed {
	flag:  bool,
	magic: u64,
	ver:   u8,
}

Status_Bits :: bit_field u32 {
	grounded: bool | 1,
	stamina:  u8   | 7,
	team_id:  u16  | 8,
}
`
	reps := intel.compute_struct_layouts_from_source(src, nil, context.temp_allocator)
	testing.expectf(t, len(reps) == 3, "expected 3 layout reports (2 structs + 1 bit_field), got %d", len(reps))
	if len(reps) != 3 do return

	// 1. `Padded_Entity`: bool(1) + pad(7) + u64(8) + u8(1) + pad(3) + f32(4) = 24 B, align 8, 10 B internal pad, 0 tail pad; optimal = 16 B!
	pe := reps[0]
	testing.expectf(t, pe.name == "Padded_Entity" && pe.total_size == 24 && pe.alignment == 8,
		"Padded_Entity expected 24 B align 8, got %d B align %d", pe.total_size, pe.alignment)
	testing.expectf(t, pe.data_bytes == 14 && pe.internal_pad_bytes == 10 && pe.tail_pad_bytes == 0 && pe.total_pad_bytes == 10,
		"Padded_Entity expected data=14 int_pad=10 tail_pad=0, got data=%d int=%d tail=%d",
		pe.data_bytes, pe.internal_pad_bytes, pe.tail_pad_bytes)
	testing.expectf(t, pe.optimal_reordered_size == 16,
		"Padded_Entity optimal reordered size expected 16 B, got %d B", pe.optimal_reordered_size)
	pill := intel.format_struct_layout_pill(pe, context.temp_allocator)
	testing.expectf(t, strings.contains(pill, "24 bytes") && strings.contains(pill, "10 bytes pad") && strings.contains(pill, "16 bytes"),
		"Padded_Entity pill must show size, pad & savings, got %q", pill)

	// 2. `Packed_Header` (#packed): 1 + 8 + 1 = 10 B, align 1, 0 B pad
	ph := reps[1]
	testing.expectf(t, ph.name == "Packed_Header" && ph.is_packed && ph.total_size == 10 && ph.alignment == 1 && ph.total_pad_bytes == 0,
		"Packed_Header expected 10 B align 1 pad 0, got %d B align %d pad %d", ph.total_size, ph.alignment, ph.total_pad_bytes)

	// 3. `Status_Bits` (`bit_field u32`): 4 B, 16/32 bits used
	sb := reps[2]
	testing.expectf(t, sb.name == "Status_Bits" && sb.is_bit_field && sb.total_size == 4 && sb.used_bits == 16 && sb.capacity_bits == 32,
		"Status_Bits expected 4 B 16/32 bits, got %d B %d/%d bits", sb.total_size, sb.used_bits, sb.capacity_bits)

	// 4. `Alt+Enter` Pack_Struct_Fields Quick Fix reorders `Padded_Entity` -> 16 B (saves 8 B)!
	qfs := cs.build_line_quick_fixes(src, pe.line, "", false, context.temp_allocator)
	found_pack := false
	pack_act: cs.Quick_Fix_Action
	for qf in qfs {
		if qf.kind == .Pack_Struct_Fields {
			found_pack = true
			pack_act   = qf
			break
		}
	}
	testing.expect(t, found_pack, "Alt+Enter on padded struct header must offer Pack_Struct_Fields Quick Fix")
	if found_pack {
		patched, ok_p := cs.apply_line_quick_fix(src, pack_act, context.temp_allocator)
		testing.expect(t, ok_p && patched != "", "applying Pack_Struct_Fields must produce valid patched Odin source")
		reps2 := intel.compute_struct_layouts_from_source(patched, nil, context.temp_allocator)
		testing.expectf(t, len(reps2) == 3 && reps2[0].total_size == 16 && reps2[0].total_pad_bytes == 2,
			"after Pack_Struct_Fields, Padded_Entity must shrink from 24 B to 16 B (got size=%d pad=%d)\nPatched:\n%s",
			len(reps2) > 0 ? reps2[0].total_size : -1, len(reps2) > 0 ? reps2[0].total_pad_bytes : -1, patched)
	}
	_ = math.abs(f32(0))
}

@(test)
test_ide_drum_roll_unclamped_active_caret_and_engine_diag_filter :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Regression guard: Text IDE Drum-Roll Focus Mode MUST step with unclamped `focus_list_step_focus_y`
	//    so active caret on line 19 or line 120 magnifies that exact line (never clamped to [0..1]!).
	cur_vr := f32(0.0)
	for _ in 0 ..< 45 {
		cur_vr, _ = widgets.focus_list_step_focus_y(cur_vr, 19.0, 1.0 / 60.0)
	}
	testing.expectf(t, abs(cur_vr - 19.0) < 0.05,
		"Text IDE drum-roll focus row must converge to active caret line 19 (got %.3f â€” must NOT clamp to 1.0!)", cur_vr)

	for _ in 0 ..< 45 {
		cur_vr, _ = widgets.focus_list_step_focus_y(cur_vr, 120.0, 1.0 / 60.0)
	}
	testing.expectf(t, abs(cur_vr - 120.0) < 0.05,
		"Text IDE drum-roll focus row must converge to active caret line 120 (got %.3f)", cur_vr)

	// Magnified geometry at line 19 must actually enlarge row 19 (NOT row 0/1!)
	g0  := cs.compute_code_drum_row(1,  cur_vr, 20.0, true, 1.38)
	g19 := cs.compute_code_drum_row(19, 19.0,   20.0, true, 1.38)
	g1  := cs.compute_code_drum_row(1,  19.0,   20.0, true, 1.38)
	testing.expectf(t, abs(g19.font_scale - 1.38) < 1e-4 && g19.font_scale > g1.font_scale && g0.font_scale < 1.0,
		"active caret line 19 must receive full 1.38x boost while distant line 1 stays compact (g19=%.3f g1=%.3f)", g19.font_scale, g1.font_scale)

	// 2. Engine-internal warning banner filter: `overwatch_ipc.odin` warnings must NOT hijack a gameplay script banner,
	//    while sibling project files and engine-editing sessions remain visible.
	user_script := "C:/Proj/MyHaatiGame/assets/scripts/new_folder.odin"
	testing.expect(t, cs.diagnostic_is_engine_internal("C:/Repo/Haati_Engine/haati/engine/overwatch_ipc/overwatch_ipc.odin", user_script),
		"engine/overwatch_ipc diagnostics must be filtered as engine-internal when editing a user gameplay script")
	testing.expect(t, cs.diagnostic_is_engine_internal("haati/engine/core/pool.odin", user_script),
		"haati/engine/core diagnostics must be filtered as engine-internal for user gameplay scripts")
	testing.expect(t, !cs.diagnostic_is_engine_internal("C:/Proj/MyHaatiGame/assets/scripts/player.odin", user_script),
		"sibling project gameplay scripts must NOT be filtered out")
	testing.expect(t, !cs.diagnostic_is_engine_internal("C:/Repo/Haati_Engine/haati/engine/overwatch_ipc/overwatch_ipc.odin", "C:/Repo/Haati_Engine/haati/engine/overwatch_hooks.odin"),
		"engine developers actively editing Haati_Engine/haati/engine/* MUST still see engine diagnostics")
}
