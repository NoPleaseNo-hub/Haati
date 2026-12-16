package adversarial_tests

import "core:fmt"
import "core:math/rand"
import "core:strings"
import "core:testing"
import "core:time"
import cc "haati:editor/code_canvas"

@(test)
test_m4_piece_table_10k_fuzz_oracle_and_undo_redo :: proc(t: ^testing.T) {
	c: cc.Canvas
	cc.canvas_init(&c, "package fuzz\n\tinitial_tab := \"a\tb\"\n", context.allocator)
	defer cc.canvas_destroy(&c)

	oracle := strings.clone(cc.canvas_text(&c), context.allocator)
	defer delete(oracle)

	rng_state := rand.create(0xC0DE_CAFE_1337)
	rng := rand.default_random_generator(&rng_state)
	pool := [?]string{"a", "xyz", "\n\t", "{}", "\tfoo\t", "1234", "// cmt\n", "hello_world"}

	for step in 0 ..< 10_000 {
		op := rand.int_max(10, rng)
		cur_len := len(oracle)
		if op < 5 || cur_len == 0 {
			// Insert at random offset
			off := cur_len > 0 ? rand.int_max(cur_len + 1, rng) : 0
			ins := pool[rand.int_max(len(pool), rng)]
			cc.pt_insert(&c.pt, off, ins)
			next := strings.concatenate({oracle[:off], ins, oracle[off:]}, context.allocator)
			delete(oracle)
			oracle = next
		} else if op < 9 {
			// Delete random range
			a := rand.int_max(cur_len, rng)
			b := min(a + 1 + rand.int_max(16, rng), cur_len)
			cc.pt_delete(&c.pt, a, b)
			next := strings.concatenate({oracle[:a], oracle[b:]}, context.allocator)
			delete(oracle)
			oracle = next
		} else {
			// Replace random range
			a := rand.int_max(cur_len, rng)
			b := min(a + rand.int_max(12, rng), cur_len)
			ins := pool[rand.int_max(len(pool), rng)]
			cc.pt_replace(&c.pt, a, b, ins)
			next := strings.concatenate({oracle[:a], ins, oracle[b:]}, context.allocator)
			delete(oracle)
			oracle = next
		}

		// Periodically verify full text & line indexing match oracle 100%!
		if step % 250 == 0 || step == 9_999 {
			got := cc.canvas_text(&c)
			testing.expect_value(t, got, oracle)
			expected_lines := 1
			for i in 0 ..< len(oracle) {
				if oracle[i] == '\n' do expected_lines += 1
			}
			testing.expect_value(t, cc.pt_line_count(&c.pt), expected_lines)
		}
	}

	// Verify discrete Undo / Redo round-trip cleanly
	before_edit := strings.clone(cc.canvas_text(&c), context.temp_allocator)
	cc.canvas_set_cursor(&c, 0)
	cc.canvas_insert_text(&c, "// HEADER\n", 10.0, true)
	after_edit := strings.clone(cc.canvas_text(&c), context.temp_allocator)
	testing.expect(t, strings.has_prefix(after_edit, "// HEADER\n"), "Header inserted")
	testing.expect(t, cc.canvas_undo(&c), "Undo must succeed")
	testing.expect_value(t, cc.canvas_text(&c), before_edit)
	testing.expect(t, cc.canvas_redo(&c), "Redo must succeed")
	testing.expect_value(t, cc.canvas_text(&c), after_edit)
}

@(test)
test_m4_tab_preservation_multicursor_and_electric_editing :: proc(t: ^testing.T) {
	src := "package demo\n\nfoo :: proc() {\n\ts := \"keep\tthis\ttab\"\n\tval := 1\n\tval += 2\n\tval += 3\n}\n"
	c: cc.Canvas
	cc.canvas_init(&c, src, context.allocator)
	defer cc.canvas_destroy(&c)

	// 1. Literal `\t` MUST be preserved untouched in buffer!
	testing.expect(t, strings.contains(cc.canvas_text(&c), "\"keep\tthis\ttab\""), "Literal tabs inside string must NEVER be destroyed")

	// 2. `Alt+J` multi-cursor selection + wrap-around from offset 0!
	// Place cursor on the SECOND `val` (`val += 2`) so Alt+J selects 2nd, adds 3rd, then WRAPS to 1st!
	second_val := strings.index(src, "val += 2")
	cc.canvas_set_cursor(&c, second_val)
	testing.expect(t, cc.canvas_add_next_occurrence(&c), "1st Alt+J selects word under cursor")
	testing.expect(t, cc.canvas_add_next_occurrence(&c), "2nd Alt+J adds 3rd occurrence")
	testing.expect(t, cc.canvas_add_next_occurrence(&c), "3rd Alt+J wraps around to 1st occurrence!")
	testing.expect_value(t, len(c.cursors), 3)

	// Replace ALL 3 occurrences simultaneously via typing!
	testing.expect(t, cc.canvas_insert_text(&c, "score", 1.0, true), "Multi-cursor typing replaces all 3 selections")
	txt1 := cc.canvas_text(&c)
	testing.expect(t, strings.contains(txt1, "\tscore := 1\n\tscore += 2\n\tscore += 3"), "All 3 occurrences renamed atomically")
	testing.expect(t, strings.contains(txt1, "\"keep\tthis\ttab\""), "Literal tabs inside strings still intact after multi-cursor edit")

	// 3. Multi-cursor Paste (3 lines -> 3 cursors!)
	cc.canvas_undo(&c) // Restores all 3 selections on `val`!
	testing.expect_value(t, len(c.cursors), 3)
	testing.expect(t, cc.canvas_paste(&c, "alpha\nbeta\ngamma", 2.0), "Multi-cursor 3-line paste")
	txt_p := cc.canvas_text(&c)
	testing.expect(t, strings.contains(txt_p, "\talpha := 1\n\tbeta += 2\n\tgamma += 3"), "Each cursor receives its own line")

	// 4. Electric Enter splitting `{|}` cleanly with preserved `\t` indent!
	cc.canvas_reset_text(&c, "fn :: proc() {}")
	brace_mid := strings.index(cc.canvas_text(&c), "{}") + 1
	cc.canvas_set_cursor(&c, brace_mid)
	testing.expect(t, cc.canvas_enter(&c, 3.0), "Electric Enter inside {}")
	testing.expect_value(t, cc.canvas_text(&c), "fn :: proc() {\n\t\n}")

	// 5. `Ctrl+/` multi-line comment toggle + uncomment round-trip
	cc.canvas_reset_text(&c, "\ta := 1\n\tb := 2\n")
	cc.canvas_select_all(&c)
	testing.expect(t, cc.canvas_toggle_line_comment(&c, 4.0), "Comment all lines")
	testing.expect(t, strings.contains(cc.canvas_text(&c), "\t// a := 1\n\t// b := 2"), "Commented preserving leading tab")
	testing.expect(t, cc.canvas_toggle_line_comment(&c, 5.0), "Uncomment all lines")
	testing.expect_value(t, cc.canvas_text(&c), "\ta := 1\n\tb := 2\n")

	// 6. `Ctrl+D` duplicate line & `Alt+Up`/`Alt+Down` move lines
	cc.canvas_reset_text(&c, "line1\nline2\nline3")
	cc.canvas_set_cursor(&c, 6) // line2
	testing.expect(t, cc.canvas_move_lines(&c, -1, 6.0), "Alt+Up swaps line2 above line1")
	testing.expect_value(t, cc.canvas_text(&c), "line2\nline1\nline3")
	testing.expect(t, cc.canvas_move_lines(&c, +1, 7.0), "Alt+Down swaps back")
	testing.expect_value(t, cc.canvas_text(&c), "line1\nline2\nline3")
	testing.expect(t, cc.canvas_duplicate_lines(&c, 8.0), "Ctrl+D duplicates line2")
	testing.expect_value(t, cc.canvas_text(&c), "line1\nline2\nline2\nline3")
}

@(test)
test_m4_real_folding_scoped_viewport_and_live_tabstops :: proc(t: ^testing.T) {
	src := `package fold_test

proc_one :: proc() {
	a := 1
	b := 2
	c := 3
}

proc_two :: proc() {
	x := 10
	y := 20
}
`
	c: cc.Canvas
	cc.canvas_init(&c, src, context.allocator)
	defer cc.canvas_destroy(&c)

	total_lines := cc.pt_line_count(&c.pt)
	testing.expect_value(t, cc.fold_map_visual_count(&c.folds), total_lines)

	// 1. Collapse `proc_one` (line 3..7 -> hides 4 lines!)
	testing.expect(t, cc.fold_map_toggle(&c.folds, 3, total_lines), "Should collapse proc_one at line 3")
	testing.expect_value(t, cc.fold_map_visual_count(&c.folds), total_lines - 4)
	testing.expect(t, cc.fold_map_is_line_hidden(&c.folds, 4), "Line 4 inside collapsed proc must be hidden")
	testing.expect(t, !cc.fold_map_is_line_hidden(&c.folds, 3), "Header line 3 stays visible")
	testing.expect(t, !cc.fold_map_is_line_hidden(&c.folds, 9), "proc_two header line 9 stays visible")

	// Down arrow from line 3 must jump cleanly over hidden lines 4..7 straight to line 8!
	ln3_off := cc.pt_line_col_to_offset(&c.pt, 3, 0)
	cc.canvas_set_cursor(&c, ln3_off)
	cc.canvas_move_cursors(&c, .Down, false, false)
	cur_ln, _ := cc.pt_offset_to_line_col(&c.pt, cc.canvas_primary_cursor(&c).pos)
	testing.expect_value(t, cur_ln, 8)

	// Expand again -> restores exact visual row count
	testing.expect(t, cc.fold_map_toggle(&c.folds, 3, total_lines), "Should expand proc_one")
	testing.expect_value(t, cc.fold_map_visual_count(&c.folds), total_lines)

	// 2. Scoped Full-File Viewport Mode (Blueprint scoped proc view on real full file!)
	cc.fold_map_set_scope(&c.folds, true, 9, 12, total_lines)
	testing.expect_value(t, cc.fold_map_visual_count(&c.folds), 4)
	testing.expect_value(t, cc.fold_map_visual_to_logical(&c.folds, 0), 9)
	testing.expect_value(t, cc.fold_map_visual_to_logical(&c.folds, 3), 12)
	cc.fold_map_set_scope(&c.folds, false, 0, 0, total_lines)

	// 3. Live-shifting Snippet Tabstops: editing stop 1 with longer text shifts stop 2 & $0 accurately!
	cc.canvas_reset_text(&c, "")
	testing.expect(t, cc.canvas_insert_snippet(&c, 0, 0, "for ${1:item}, ${2:idx} in ${3:list} {\n\t$0\n}", 1.0), "Insert snippet")
	testing.expect_value(t, cc.canvas_text(&c), "for item, idx in list {\n\t\n}")
	// Stop 1 (`item`) is selected; type much longer replacement `enemy_unit`!
	cc.canvas_insert_text(&c, "enemy_unit", 2.0, true)
	// Tab -> Stop 2 (`idx`) must still be exact!
	testing.expect(t, cc.canvas_tab(&c, false, 3.0), "Tab advances to stop 2")
	cc.canvas_insert_text(&c, "slot_i", 4.0, true)
	// Tab -> Stop 3 (`list`)
	testing.expect(t, cc.canvas_tab(&c, false, 5.0), "Tab advances to stop 3")
	cc.canvas_insert_text(&c, "all_enemies", 6.0, true)
	// Tab -> `$0` inside body!
	testing.expect(t, cc.canvas_tab(&c, false, 7.0), "Tab advances to $0")
	cc.canvas_insert_text(&c, "_ = enemy_unit", 8.0, true)
	testing.expect_value(t, cc.canvas_text(&c), "for enemy_unit, slot_i in all_enemies {\n\t_ = enemy_unit\n}")
}

@(test)
test_m4_100k_line_scaling_gate :: proc(t: ^testing.T) {
	sb := strings.builder_make(0, 100_000 * 22, context.temp_allocator)
	strings.write_string(&sb, "package big_file\n")
	for i in 0 ..< 100_000 {
		fmt.sbprintf(&sb, "v_%d :: %d\n", i, i)
	}
	big_src := strings.to_string(sb)

	c: cc.Canvas
	cc.canvas_init(&c, big_src, context.allocator)
	defer cc.canvas_destroy(&c)

	testing.expect_value(t, cc.pt_line_count(&c.pt), 100_002)

	// Measure 100 consecutive typing edits in the middle of a 100,000-line file!
	mid_off := len(big_src) / 2
	t0 := time.tick_now()
	for k in 0 ..< 100 {
		cc.pt_insert(&c.pt, mid_off + k, "x")
	}
	edit_ms := time.duration_milliseconds(time.tick_since(t0))
	testing.expect(t, edit_ms < 50.0, fmt.tprintf("100 Piece-Table edits in 100k-line file took %.2f ms (must be < 50 ms)", edit_ms))
	testing.expect_value(t, cc.pt_len(&c.pt), len(big_src) + 100)
}
