package tests

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "../engine"
import cs "haati:editor/code_studio"
import nc "haati:editor/node_canvas"
import vs "haati:editor/visual_script"
import im "haati:external/odin-imgui"

// =============================================================================
// PHASE 6 — ADVERSARIAL RED-TEAM QA SUITE FOR THE 7 LIVE-EDITOR RESCUE FIXES
// & VISUAL NODE REMAKE
// =============================================================================

@(private = "file")
_redteam_delete_node_by_uid :: proc(g: ^engine.Visual_Graph, uid: int) {
	for wi := len(g.wires) - 1; wi >= 0; wi -= 1 {
		if g.wires[wi].from_uid == uid || g.wires[wi].to_uid == uid {
			ordered_remove(&g.wires, wi)
		}
	}
	for ni := len(g.nodes) - 1; ni >= 0; ni -= 1 {
		if g.nodes[ni].uid == uid {
			engine.vg_destroy_node(&g.nodes[ni])
			ordered_remove(&g.nodes, ni)
			break
		}
	}
}

// 1. Code Studio `normalize_tabs_preserving_cursor`:
//    Trailing tabs/CRLFs AFTER caret must NEVER advance caret; tabs/CRLFs strictly
//    BEFORE caret adjust cursor accurately; UTF-8 multi-byte chars around caret and
//    boundary/out-of-bounds cursor indices clamp cleanly onto valid UTF-8 boundaries.
@(test)
test_redteam_normalize_tabs_preserving_cursor_edge_cases :: proc(t: ^testing.T) {
	// 1a. Trailing `\t` AFTER caret must NOT advance caret
	{
		src := "abc\tdef\t\t"
		norm, c := cs.normalize_tabs_preserving_cursor(src, 3, context.temp_allocator)
		testing.expectf(t, norm == "abc    def        ", "expected 4-space expansion, got %q", norm)
		testing.expectf(t, c == 3, "trailing tabs after caret at 3 must NOT move caret (got %d)", c)

		// Caret right after first `\t` (index 4): +3 delta from 1 tab before caret, trailing 2 tabs ignored
		_, c4 := cs.normalize_tabs_preserving_cursor(src, 4, context.temp_allocator)
		testing.expectf(t, c4 == 7, "1 tab before caret at 4 must yield 7 (got %d)", c4)

		// Caret at index 7 (after "def", before trailing `\t\t`): still only 1 tab before caret
		_, c7 := cs.normalize_tabs_preserving_cursor(src, 7, context.temp_allocator)
		testing.expectf(t, c7 == 10, "caret before trailing tabs must yield 10 (got %d)", c7)

		// Caret at EOF (len == 9): all 3 tabs before caret -> 3*4 + 6 = 18
		_, ceof := cs.normalize_tabs_preserving_cursor(src, len(src), context.temp_allocator)
		testing.expectf(t, ceof == len(norm), "caret at EOF must land at len(norm)=%d (got %d)", len(norm), ceof)
	}

	// 1b. CRLF `\r\n` before & after caret, including caret strictly between `\r` and `\n`
	{
		src := "line1\r\n\tline2\r\n\tline3\r\n"
		// Caret at index 5 (right before `\r\n`): 0 CRs before caret
		norm, c5 := cs.normalize_tabs_preserving_cursor(src, 5, context.temp_allocator)
		testing.expectf(t, norm == "line1\n    line2\n    line3\n", "CRLF+tab normalization mismatch: %q", norm)
		testing.expectf(t, c5 == 5, "CRLF after caret at 5 must not shift caret (got %d)", c5)

		// Caret at index 6 (between `\r` at 5 and `\n` at 6): `\r` skipped -> lands at 5 (right before `\n`)
		_, c6 := cs.normalize_tabs_preserving_cursor(src, 6, context.temp_allocator)
		testing.expectf(t, c6 == 5, "caret between CR and LF must land cleanly at 5 (got %d)", c6)

		// Caret at index 7 (right after `\r\n`, before `\t`): `\r` dropped so 7 -> 6
		_, c7 := cs.normalize_tabs_preserving_cursor(src, 7, context.temp_allocator)
		testing.expectf(t, c7 == 6, "caret right after CRLF must land at 6 (got %d)", c7)

		// Caret at index 8 (right after `\r\n\t`, on `'l'` of line2): 6 + 4 = 10
		_, c8 := cs.normalize_tabs_preserving_cursor(src, 8, context.temp_allocator)
		testing.expectf(t, c8 == 10 && norm[c8] == 'l', "caret after CRLF+tab must point at 'l' at 10 (got %d)", c8)

		// Caret at index 16 (after second `\r\n\t`, on `'l'` of line3): "line1\n    line2\n    " = 20 bytes
		_, c16 := cs.normalize_tabs_preserving_cursor(src, 16, context.temp_allocator)
		testing.expectf(t, c16 == 20 && norm[c16] == 'l', "caret after 2 CRLFs + 2 tabs must land at 20 on 'l' (got %d)", c16)
	}

	// 1c. UTF-8 multi-byte chars around caret (`é` 2B, `→` 3B, `🔥` 4B) + mid-codepoint clamping
	{
		// "\t" (1B) + "é" (2B) + "→" (3B) + "\r\n" (2B) + "🔥" (4B) + "\t" (1B)
		src := "\té→\r\n🔥\t"
		// Caret right before `🔥` = index 1 + 2 + 3 + 2 = 8
		// Normalized before `🔥`: "    " (4B) + "é" (2B) + "→" (3B) + "\n" (1B) = 10
		norm, c8 := cs.normalize_tabs_preserving_cursor(src, 8, context.temp_allocator)
		testing.expectf(t, norm == "    é→\n🔥    ", "UTF-8 norm mismatch: %q", norm)
		testing.expectf(t, c8 == 10 && strings.has_prefix(norm[c8:], "🔥"), "caret before 🔥 must land at 10 (got %d)", c8)

		// Caret right after `🔥` = index 12 (before trailing `\t`) -> 10 + 4 = 14
		_, c12 := cs.normalize_tabs_preserving_cursor(src, 12, context.temp_allocator)
		testing.expectf(t, c12 == 14 && norm[c12:] == "    ", "caret after 🔥 before trailing tab must land at 14 (got %d)", c12)

		// Mid-codepoint cursor inside `🔥` (byte 10 of src = 2 bytes into 🔥): must clamp back to valid UTF-8 boundary (10)
		_, c_mid := cs.normalize_tabs_preserving_cursor(src, 10, context.temp_allocator)
		testing.expectf(t, c_mid == 10 && (norm[c_mid] & 0xC0) != 0x80, "mid-UTF8 cursor must clamp to leading byte boundary 10 (got %d)", c_mid)
	}

	// 1d. Cursor boundaries: 0, negative, far out-of-bounds, empty string
	{
		norm_e, c_e0 := cs.normalize_tabs_preserving_cursor("", 0, context.temp_allocator)
		testing.expect(t, norm_e == "" && c_e0 == 0, "empty string cursor 0 must return \"\", 0")

		_, c_neg := cs.normalize_tabs_preserving_cursor("\tabc\t", -99, context.temp_allocator)
		testing.expectf(t, c_neg == 0, "negative cursor must clamp to 0 (got %d)", c_neg)

		norm_hi, c_hi := cs.normalize_tabs_preserving_cursor("\tabc\t", 9999, context.temp_allocator)
		testing.expectf(t, c_hi == len(norm_hi), "out-of-bounds cursor must clamp to len(norm)=%d (got %d)", len(norm_hi), c_hi)

		_, c_zero := cs.normalize_tabs_preserving_cursor("\t\t\r\nfoo", 0, context.temp_allocator)
		testing.expectf(t, c_zero == 0, "cursor at 0 before leading tabs/CRLF must remain 0 (got %d)", c_zero)
	}
}

// 2. Code Studio balance-aware `should_auto_close_delim` & `should_overtype_closing_delim`:
//    Repairing a broken header whose `}` already exists must NOT duplicate `}`;
//    comments/strings containing stray `{`/`}`/`(`/`]` must NOT confuse balance;
//    smart over-type consumes redundant `)`/`}`/`]` only when closers > openers.
@(test)
test_redteam_delim_autoclose_and_smart_overtype :: proc(t: ^testing.T) {
	// 2a. Repairing broken `On_jumpPressed :: proc(st: ^State, b: f32 {\n    hot.print("hello")\n}`
	//     where closing `}` ALREADY exists: open `{` == 1, close `}` == 1 -> MUST NOT auto-close!
	repair_brace := "On_jumpPressed :: proc(st: ^State, b: f32 {\n    hot.print(\"hello\")\n}"
	brace_cpos := strings.index_byte(repair_brace, '{') + 1
	testing.expect(
		t,
		!cs.should_auto_close_delim(repair_brace, brace_cpos, '{', '}'),
		"typing '{' when matching '}' already exists later in file must NOT insert duplicate '}'",
	)

	// 2b. Fresh `{` in balanced file where open > close -> MUST auto-close
	fresh_brace := "foo :: proc() {\n    if ok {\n}"
	fresh_cpos := strings.last_index_byte(fresh_brace, '{') + 1
	testing.expect(
		t,
		cs.should_auto_close_delim(fresh_brace, fresh_cpos, '{', '}'),
		"typing fresh '{' with open_cnt > close_cnt at line boundary MUST auto-close",
	)

	// 2c. Non-boundary character right after `{` (e.g. `{foo`) -> MUST NOT auto-close
	mid_ident := "x := {foo"
	testing.expect(
		t,
		!cs.should_auto_close_delim(mid_ident, 6, '{', '}'),
		"typing '{' immediately before identifier 'foo' must NOT auto-close",
	)

	// 2d. Stray `{`/`}`/`(`/`)/`[`/`]` inside line comments, nested block comments, raw strings,
	//     escaped double-quoted strings, and rune literals must NOT confuse delimiter balance!
	noisy_balanced := `package p
// stray } } ) ) ]
/* outer { /* nested } } ) */ still comment } */
foo :: proc() {
    s1 := "escaped \" } } ) )"
    s2 := ` + "`raw } } { (`" + `
    r  := '}'
    if ok {
}
`
	// In noisy_balanced, real code has 2 `{` and 1 `}` (plus the one just typed on `if ok {`), so open > close -> MUST auto-close!
	noisy_cpos := strings.last_index_byte(noisy_balanced, '{') + 1
	testing.expect(
		t,
		cs.should_auto_close_delim(noisy_balanced, noisy_cpos, '{', '}'),
		"stray '}' in comments, nested block comments, raw/escaped strings, and rune literals must NOT suppress auto-close",
	)

	// Opposite case: stray `{` in comments/strings must NOT falsely trigger auto-close when code braces are already balanced!
	noisy_repair := `package p
// stray { { {
/* nested /* { { */ { */
foo :: proc() {
    s := "stray { {"
    r := '{'
}
`
	noisy_rep_cpos := strings.index(noisy_repair, "proc() {") + len("proc() {")
	testing.expect(
		t,
		!cs.should_auto_close_delim(noisy_repair, noisy_rep_cpos, '{', '}'),
		"stray '{' in comments/strings must NOT trick auto-close into duplicating an existing '}'",
	)

	// 2e. Smart over-type `should_overtype_closing_delim`:
	//     Typing `)` right before an existing redundant `)` (`foo())`, caret at 5 -> 1 `(`, 2 `)`) -> MUST over-type!
	over_dup := "foo())"
	testing.expect(
		t,
		cs.should_overtype_closing_delim(over_dup, 5, ')'),
		"typing ')' before redundant ')' when close_cnt > open_cnt MUST over-type cleanly",
	)

	//     Typing `)` right before a NEEDED outer `)` (`foo(bar())`, caret at 9 -> 2 `(`, 2 `)`) -> MUST NOT eat outer `)`!
	over_needed := "foo(bar())"
	testing.expect(
		t,
		!cs.should_overtype_closing_delim(over_needed, 9, ')'),
		"typing ')' before needed outer ')' when balanced (open==close) must NOT eat existing ')'",
	)

	//     Typing `)` before `)` when STILL unbalanced (more `(` than `)`) -> MUST NOT eat existing `)`!
	over_unbal := "foo(bar(baz())"
	testing.expect(
		t,
		!cs.should_overtype_closing_delim(over_unbal, len(over_unbal) - 1, ')'),
		"typing ')' when still missing closers (open > close) must NOT over-type",
	)

	//     Stray `(` in a comment must NOT prevent over-typing a redundant `)`!
	over_noisy := "// stray ( (\nfoo())"
	testing.expect(
		t,
		cs.should_overtype_closing_delim(over_noisy, len(over_noisy) - 1, ')'),
		"stray '(' in comment must NOT block smart over-type on redundant ')'",
	)

	//     Works for `}` and `]` and rejects EOF / non-matching next char / non-closer byte
	testing.expect(t, cs.should_overtype_closing_delim("arr[0]]", 6, ']'), "redundant ']' must over-type")
	testing.expect(t, cs.should_overtype_closing_delim("foo :: proc() {}}", 16, '}'), "redundant '}' must over-type")
	testing.expect(t, !cs.should_overtype_closing_delim("foo()", 5, ')'), "caret at EOF must return false")
	testing.expect(t, !cs.should_overtype_closing_delim("foo() ", 4, ']'), "mismatched next char must return false")
}

// 3. ADVERSARIAL DEFECT PROBE (`code_studio.odin:1831-1848`):
//    Stray `"` inside `//` comments or rune literals `'"'` must NOT confuse quote auto-close,
//    and typing `"` or `{` inside a `//` line comment must NEVER trigger auto-close.
@(test)
test_redteam_delim_autoclose_quote_and_comment_isolation :: proc(t: ^testing.T) {
	// 3a. Stray `"` inside trailing `//` comment on same line must NOT suppress opening a new string literal!
	line_cmt_q := `msg := " // TODO: fix "quote`
	cpos_a := strings.index_byte(line_cmt_q, '"') + 1
	testing.expect(
		t,
		cs.should_auto_close_delim(line_cmt_q, cpos_a, '"', '"'),
		"BUG(code_studio.odin:1831-1843): stray '\"' inside trailing // comment must NOT confuse quote balance and suppress auto-close",
	)

	// 3b. Rune literal `'"'` earlier on same line must NOT make quote count appear even!
	rune_lit_q := `if ch == '"' && s == "`
	testing.expect(
		t,
		cs.should_auto_close_delim(rune_lit_q, len(rune_lit_q), '"', '"'),
		"BUG(code_studio.odin:1831-1843): rune literal '\"' earlier on the same line must NOT confuse quote balance",
	)

	// 3c. Typing `"` inside a `//` line comment must NOT auto-close quotes!
	in_cmt_q := `// user says "`
	testing.expect(
		t,
		!cs.should_auto_close_delim(in_cmt_q, len(in_cmt_q), '"', '"'),
		"BUG(code_studio.odin:1831-1843): typing '\"' inside a // line comment must NOT auto-close",
	)

	// 3d. Typing `{` inside a `//` line comment when an earlier line has an unclosed `{` must NOT auto-close!
	in_cmt_brace := "foo :: proc() {\n// note {\n"
	cpos_cb := strings.last_index_byte(in_cmt_brace, '{') + 1
	testing.expect(
		t,
		!cs.should_auto_close_delim(in_cmt_brace, cpos_cb, '{', '}'),
		"BUG(code_studio.odin:1845): typing '{' inside a // line comment must NOT auto-close even if earlier code has unclosed '{'",
	)
}

// 4. Code Studio `compute_autocomplete_popup_rect`:
//    Short bottom-docked viewport bounds where caret is near bottom must flip ABOVE
//    and NEVER overlap `[line_top_y, line_bottom_y]` or leave viewport bounds!
@(test)
test_redteam_autocomplete_popup_rect_short_bottom_viewport :: proc(t: ^testing.T) {
	// 4a. Short bottom-docked viewport: y in [560, 880] (height 320), caret near bottom [838, 856]
	bpos  := im.Vec2{0, 560}
	bsize := im.Vec2{1280, 320}
	pop_w := f32(420)
	pop_h := f32(220)
	lt    := f32(838)
	lb    := f32(856)

	pos, above := cs.compute_autocomplete_popup_rect(120, lt, lb, pop_w, pop_h, bpos, bsize)
	testing.expect(t, above, "caret near bottom of short bottom-docked viewport must flip popup ABOVE")
	testing.expectf(t, pos.y + pop_h <= lt, "popup bottom (%.1f) must NEVER overlap caret line_top_y (%.1f)", pos.y + pop_h, lt)
	testing.expectf(t, pos.y >= bpos.y && pos.y + pop_h <= bpos.y + bsize.y, "popup Y [%.1f, %.1f] must stay within viewport [%.1f, %.1f]", pos.y, pos.y + pop_h, bpos.y, bpos.y + bsize.y)

	// 4b. Horizontal clamping near right edge and left edge
	pos_r, _ := cs.compute_autocomplete_popup_rect(1260, lt, lb, pop_w, pop_h, bpos, bsize)
	testing.expectf(t, pos_r.x >= bpos.x && pos_r.x + pop_w <= bpos.x + bsize.x, "right-edge popup X [%.1f, %.1f] must stay inside [%.1f, %.1f]", pos_r.x, pos_r.x + pop_w, bpos.x, bpos.x + bsize.x)

	pos_l, _ := cs.compute_autocomplete_popup_rect(-40, lt, lb, pop_w, pop_h, bpos, bsize)
	testing.expectf(t, pos_l.x >= bpos.x + 8.0, "left-edge popup X (%.1f) must clamp >= bounds_pos.x + 8", pos_l.x)

	// 4c. Sweep caret across entire height of a 300px docked viewport with pop_h = 120:
	//     EVERY caret position must satisfy zero overlap AND stay strictly inside viewport!
	sw_pos  := im.Vec2{100, 600}
	sw_size := im.Vec2{900, 300}
	sw_h    := f32(120)
	for step in 0 ..< 14 {
		y0 := sw_pos.y + 12.0 + f32(step) * 18.0
		y1 := y0 + 18.0
		p, is_abv := cs.compute_autocomplete_popup_rect(200, y0, y1, 300, sw_h, sw_pos, sw_size)
		overlaps := !(p.y + sw_h <= y0 || p.y >= y1)
		in_bounds := p.y >= sw_pos.y && (p.y + sw_h) <= (sw_pos.y + sw_size.y)
		testing.expectf(t, !overlaps, "step %d (above=%v): popup [%.1f, %.1f] overlapped caret [%.1f, %.1f]", step, is_abv, p.y, p.y + sw_h, y0, y1)
		testing.expectf(t, in_bounds, "step %d (above=%v): popup [%.1f, %.1f] escaped viewport [%.1f, %.1f]", step, is_abv, p.y, p.y + sw_h, sw_pos.y, sw_pos.y + sw_size.y)
	}
}

// 5. Cramped short bottom-docked viewport height clamping (`compute_autocomplete_popup_layout`):
//    When `pop_h > max(avail_above, avail_below)`, `compute_autocomplete_popup_layout` shrinks
//    `clamped_h` to fit strictly inside `[bounds_pos.y, bounds_pos.y + bounds_size.y]` with
//    ZERO overlap against `[line_top_y, line_bottom_y]` for BOTH above and below placements!
@(test)
test_redteam_autocomplete_popup_rect_cramped_viewport_overflow :: proc(t: ^testing.T) {
	bpos  := im.Vec2{0, 600}
	bsize := im.Vec2{1200, 260} // y in [600, 860]

	// 5a. Caret near bottom [810, 828]: avail_above = 198, avail_below = 20, desired pop_h = 220
	lt_b := f32(810)
	lb_b := f32(828)
	p_b, h_b, abv_b := cs.compute_autocomplete_popup_layout(150, lt_b, lb_b, 400, 220, bpos, bsize)
	overlaps_b := !(p_b.y + h_b <= lt_b || p_b.y >= lb_b)
	testing.expectf(
		t,
		abv_b && h_b > 0 && !overlaps_b && p_b.y >= bpos.y && p_b.y + h_b <= bpos.y + bsize.y,
		"cramped bottom caret (above=%v) returned pos.y=%.1f clamped_h=%.1f -> [%.1f, %.1f] must NOT overlap caret [%.1f, %.1f] or leave [%.1f, %.1f]",
		abv_b, p_b.y, h_b, p_b.y, p_b.y + h_b, lt_b, lb_b, bpos.y, bpos.y + bsize.y,
	)

	// 5b. Caret near top [630, 648]: avail_above = 18, avail_below = 200, desired pop_h = 240
	lt_t := f32(630)
	lb_t := f32(648)
	p_t, h_t, abv_t := cs.compute_autocomplete_popup_layout(150, lt_t, lb_t, 400, 240, bpos, bsize)
	overlaps_t := !(p_t.y + h_t <= lt_t || p_t.y >= lb_t)
	testing.expectf(
		t,
		!abv_t && h_t > 0 && !overlaps_t && p_t.y >= bpos.y && p_t.y + h_t <= bpos.y + bsize.y,
		"cramped top caret (above=%v) returned pos.y=%.1f clamped_h=%.1f -> [%.1f, %.1f] must NOT overlap caret [%.1f, %.1f] or leave [%.1f, %.1f]",
		abv_t, p_t.y, h_t, p_t.y, p_t.y + h_t, lt_t, lb_t, bpos.y, bpos.y + bsize.y,
	)
}

// 6. Non-destructive Event Deletion (`vg_remove_odin_decl_non_destructive`,
//    `vg_list_odin_event_decl_names`, `transpile_graph_to_clean_v2_odin`):
//    Deleting `Event: On Tick` (and custom events) removes ONLY that proc and preserves
//    `package`, `import`, `State`, comments, helper proc, `on_init`, and `On_jumpPressed`
//    byte-for-byte across FIRST / MIDDLE / LAST declaration positions and CRLF.
@(test)
test_redteam_non_destructive_event_deletion_and_order_edge_cases :: proc(t: ^testing.T) {
	pkg_and_imports := "package rescue_demo\n\nimport hot \"haati:engine/hot_api\"\n\n// Top user comment: preserve byte-for-byte!\n/* Multi-line\n * user block comment */\n"
	state_block := "State :: struct {\n\thp:    f32,\n\tjumps: i32,\n}\n\n"
	helper_block := "// Helper comment\nhelper_calc :: proc(a, b: f32) -> f32 {\n\treturn a * 2.0 + b\n}\n\n"
	init_block := "@(event = \"init\")\non_init :: proc(st: ^State) {\n\thot.print(\"boot\")\n}\n\n"
	tick_block := "@(event = \"tick\")\non_tick :: proc(st: ^State, dt: f32) {\n\tst.hp += dt\n}\n\n"
	custom_block := "@(event = \"custom\")\nOn_jumpPressed :: proc(st: ^State, b: f32) {\n\thot.print(\"jump\")\n}\n"

	orig_src := strings.concatenate({pkg_and_imports, state_block, helper_block, init_block, tick_block, custom_block}, context.temp_allocator)
	want_without_tick := strings.concatenate({pkg_and_imports, state_block, helper_block, init_block, custom_block}, context.temp_allocator)

	// 6a. `vg_list_odin_event_decl_names` lists ONLY event procs (never `State` or `helper_calc`)
	ev_names := engine.vg_list_odin_event_decl_names(orig_src, context.temp_allocator)
	testing.expectf(t, len(ev_names) == 3, "expected exactly 3 event decls (on_init, on_tick, On_jumpPressed), got %d", len(ev_names))
	has_init, has_tick, has_jump, has_helper := false, false, false, false
	for nm in ev_names {
		if nm == "on_init"        do has_init   = true
		if nm == "on_tick"        do has_tick   = true
		if nm == "On_jumpPressed" do has_jump   = true
		if nm == "helper_calc" || nm == "State" do has_helper = true
	}
	testing.expect(t, has_init && has_tick && has_jump && !has_helper, "vg_list_odin_event_decl_names must include on_init/on_tick/On_jumpPressed and exclude helper_calc/State")

	// 6b. Full lift -> delete `Event_Tick` -> transpile round-trip preserves everything else byte-for-byte!
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	diags, lifted := engine.vg_lift_odin_source_to_graph(&g, orig_src, "rescue_demo", context.temp_allocator)
	testing.expectf(t, lifted && len(diags) == 0, "orig_src must lift cleanly (diags=%d)", len(diags))

	removed_tick_node := false
	for ni := len(g.nodes) - 1; ni >= 0; ni -= 1 {
		if g.nodes[ni].kind == .Event_Tick {
			_redteam_delete_node_by_uid(&g, g.nodes[ni].uid)
			removed_tick_node = true
		}
	}
	testing.expect(t, removed_tick_node, "must find and delete Event_Tick node from lifted graph")

	after_tick_del := vs.transpile_graph_to_clean_v2_odin(&g, orig_src, context.temp_allocator, "rescue_demo")
	testing.expectf(
		t,
		after_tick_del == want_without_tick,
		"deleting Event_Tick must remove ONLY @(event = \"tick\") on_tick and preserve everything else byte-for-byte!\n---GOT---\n%s\n---WANT---\n%s",
		after_tick_del,
		want_without_tick,
	)

	// Verify resulting Odin has 0 syntax errors
	syn_d, _ := cs.check_odin_syntax_in_ram(after_tick_del, false, context.temp_allocator)
	syn_errs := 0
	for d in syn_d do if !d.is_warning do syn_errs += 1
	testing.expectf(t, syn_errs == 0, "post-deletion Odin must have 0 syntax errors, got %d", syn_errs)

	// 6c. Now also delete custom event `On_jumpPressed` (LAST decl in file!)
	removed_custom := false
	for ni := len(g.nodes) - 1; ni >= 0; ni -= 1 {
		if g.nodes[ni].kind == .Custom_Proc_Entry && g.nodes[ni].hot_proc_target == "On_jumpPressed" {
			_redteam_delete_node_by_uid(&g, g.nodes[ni].uid)
			removed_custom = true
		}
	}
	testing.expect(t, removed_custom, "must find and delete Custom_Proc_Entry On_jumpPressed")
	after_custom_del := vs.transpile_graph_to_clean_v2_odin(&g, after_tick_del, context.temp_allocator, "rescue_demo")
	testing.expect(t, !strings.contains(after_custom_del, "On_jumpPressed"), "deleted custom event must be removed")
	testing.expect(t, strings.contains(after_custom_del, pkg_and_imports), "package/import/comments must survive custom event deletion byte-for-byte")
	testing.expect(t, strings.contains(after_custom_del, state_block), "State must survive custom event deletion byte-for-byte")
	testing.expect(t, strings.contains(after_custom_del, helper_block), "helper_calc must survive custom event deletion byte-for-byte")
	testing.expect(t, strings.contains(after_custom_del, strings.trim_right_space(init_block)), "on_init must survive custom event deletion byte-for-byte")
	testing.expect(t, strings.has_suffix(after_custom_del, "}\n") && !strings.has_suffix(after_custom_del, "\n\n"), "deleting LAST decl must trim trailing blank lines cleanly")

	// 6d. Direct `vg_remove_odin_decl_non_destructive` FIRST decl vs MIDDLE decl vs LAST decl vs CRLF vs missing
	first_src := strings.concatenate({pkg_and_imports, tick_block, state_block, init_block}, context.temp_allocator)
	want_first := strings.concatenate({pkg_and_imports, state_block, init_block}, context.temp_allocator)
	got_first, ok_first := engine.vg_remove_odin_decl_non_destructive(first_src, "on_tick", context.temp_allocator)
	testing.expectf(t, ok_first && got_first == want_first, "deleting FIRST decl must match byte-for-byte:\n%s", got_first)

	// CRLF source deletion
	crlf_src, _ := strings.replace_all(orig_src, "\n", "\r\n", context.temp_allocator)
	got_crlf, ok_crlf := engine.vg_remove_odin_decl_non_destructive(crlf_src, "on_tick", context.temp_allocator)
	testing.expect(t, ok_crlf && !strings.contains(got_crlf, "on_tick") && strings.contains(got_crlf, "On_jumpPressed") && strings.contains(got_crlf, "helper_calc"), "CRLF deletion must cleanly remove only on_tick")

	// Non-existent decl returns removed=false and identical source
	got_miss, ok_miss := engine.vg_remove_odin_decl_non_destructive(orig_src, "does_not_exist", context.temp_allocator)
	testing.expect(t, !ok_miss && got_miss == orig_src, "missing decl must return removed=false and identical source")
}

// 7. ADVERSARIAL DEFECT PROBE (`transpiler.odin:3763`):
//    When an existing `.odin` file begins with a leading comment BEFORE `package <name>`,
//    adding a node that introduces a new import (`hot_api`) must insert `import` AFTER
//    the `package` line — NEVER above `package`!
@(test)
test_redteam_non_destructive_import_injection_with_leading_comment :: proc(t: ^testing.T) {
	orig_src := `// Gameplay controller file header comment
package header_cmt_demo

@(event = "init")
on_init :: proc() {
}
`
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	_, lifted := engine.vg_lift_odin_source_to_graph(&g, orig_src, "header_cmt_demo", context.temp_allocator)
	testing.expect(t, lifted, "header_cmt_demo must lift cleanly")

	init_uid := 0
	for n in g.nodes {
		if n.kind == .Event_Init {
			init_uid = n.uid
			break
		}
	}
	testing.expect(t, init_uid > 0, "must locate Event_Init")
	pr_uid := engine.vg_add_node(&g, .Print_String, {300, 80}, "Hello")
	append(&g.wires, engine.VG_Wire{from_uid = init_uid, from_pin = 0, to_uid = pr_uid, to_pin = 0})

	patched := vs.transpile_graph_to_clean_v2_odin(&g, orig_src, context.temp_allocator, "header_cmt_demo")
	pkg_idx := strings.index(patched, "package header_cmt_demo")
	imp_idx := strings.index(patched, `import hot "haati:engine/hot_api"`)
	testing.expectf(
		t,
		pkg_idx >= 0 && imp_idx > pkg_idx,
		"BUG(transpiler.odin:3763): auto-injected import must appear AFTER `package`, not above it! (pkg_idx=%d imp_idx=%d)\n%s",
		pkg_idx, imp_idx, patched,
	)
}

// 8. Missing-package guard in `bodin_async_sync`:
//    When `package <name>` is temporarily deleted (or commented out) during live editing,
//    `bodin_async_sync` MUST hold the previous valid graph untouched instead of nuking it!
@(test)
test_redteam_bodin_async_sync_missing_package_guard :: proc(t: ^testing.T) {
	engine.job_system_init()
	defer engine.job_system_shutdown()
	vs.bodin_async_sync_init()
	defer vs.bodin_async_sync_shutdown()

	vpath := "mem://redteam_pkg_guard.odin"
	valid_src := `package pkg_guard_demo

import hot "haati:engine/hot_api"

State :: struct {
	score: i32,
}

@(event = "init")
on_init :: proc(st: ^State) {
	hot.print("ready")
}

@(event = "tick")
on_tick :: proc(st: ^State, dt: f32) {
	_ = dt
}
`
	dst_g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&dst_g)

	// 8a. Initial valid sync establishes baseline graph
	vs.bodin_async_sync_notify_edit(vpath, "pkg_guard_demo", valid_src, nil, immediate = true)
	testing.expect(t, vs.bodin_async_sync_wait_idle(3000), "initial valid async sync must settle")
	app0, _, hold0, err0 := vs.bodin_async_sync_poll_and_apply(&dst_g, vpath, context.temp_allocator)
	testing.expectf(t, app0 && !hold0 && err0 == "", "initial valid sync must apply cleanly (app=%v hold=%v err=%q)", app0, hold0, err0)
	base_node_cnt := len(dst_g.nodes)
	base_var_cnt  := len(dst_g.variables)
	testing.expectf(t, base_node_cnt >= 3 && base_var_cnt == 1, "baseline graph must have >=3 nodes & 1 var (got nodes=%d vars=%d)", base_node_cnt, base_var_cnt)

	// 8b. User deletes `package pkg_guard_demo` completely — body is otherwise valid Odin!
	no_pkg_src := `import hot "haati:engine/hot_api"

State :: struct {
	score: i32,
}

@(event = "init")
on_init :: proc(st: ^State) {
	hot.print("ready")
}
`
	vs.bodin_async_sync_notify_edit(vpath, "pkg_guard_demo", no_pkg_src, &dst_g, immediate = true)
	testing.expect(t, vs.bodin_async_sync_wait_idle(3000), "missing-package sync must settle")
	app1, _, hold1, err1 := vs.bodin_async_sync_poll_and_apply(&dst_g, vpath, context.temp_allocator)
	testing.expectf(t, !app1 && hold1, "missing `package` MUST hold previous valid graph (applied=%v holding=%v err=%q)", app1, hold1, err1)
	testing.expectf(t, strings.contains(err1, "package"), "hold diagnostic should mention missing package, got %q", err1)
	testing.expectf(t, len(dst_g.nodes) == base_node_cnt && len(dst_g.variables) == base_var_cnt, "previous valid graph must remain 100%% intact (nodes=%d/%d vars=%d/%d)", len(dst_g.nodes), base_node_cnt, len(dst_g.variables), base_var_cnt)

	// 8c. Commented-out `// package fake` must STILL trigger the missing-package hold!
	cmt_pkg_src := "// package pkg_guard_demo\n\nState :: struct {\n\tscore: i32,\n}\n"
	vs.bodin_async_sync_notify_edit(vpath, "pkg_guard_demo", cmt_pkg_src, &dst_g, immediate = true)
	testing.expect(t, vs.bodin_async_sync_wait_idle(3000), "commented-package sync must settle")
	app2, _, hold2, _ := vs.bodin_async_sync_poll_and_apply(&dst_g, vpath, context.temp_allocator)
	testing.expect(t, !app2 && hold2 && len(dst_g.nodes) == base_node_cnt, "commented `// package` must still hold last valid graph untouched")

	// 8d. Restoring valid `package` resumes sync cleanly
	restored_src := strings.concatenate({valid_src, "\n@(event = \"destroy\")\non_destroy :: proc(st: ^State) {\n}\n"}, context.temp_allocator)
	vs.bodin_async_sync_notify_edit(vpath, "pkg_guard_demo", restored_src, &dst_g, immediate = true)
	testing.expect(t, vs.bodin_async_sync_wait_idle(3000), "restored valid sync must settle")
	app3, _, hold3, err3 := vs.bodin_async_sync_poll_and_apply(&dst_g, vpath, context.temp_allocator)
	testing.expectf(t, app3 && !hold3 && err3 == "", "restoring valid package must apply cleanly (app=%v hold=%v err=%q)", app3, hold3, err3)
	saw_destroy := false
	for n in dst_g.nodes do if n.kind == .Event_Destroy do saw_destroy = true
	testing.expect(t, saw_destroy, "restored graph must include newly added Event_Destroy")
}

// 9. Multi-select node drag delta math (`canvas_apply_node_drag_delta`):
//    3 selected nodes + 2 unselected nodes + 1 hidden sentinel (`{-1e6, -1e6}`):
//    dragging ANY selected node moves ALL 3 selected nodes by exact `delta` AND updates
//    `dragged_pos^` by exact `delta` (zero snap-back!), leaving unselected & hidden nodes untouched.
@(test)
test_redteam_multi_select_node_drag_delta_and_sentinel :: proc(t: ^testing.T) {
	cv: nc.Node_Canvas
	nc.canvas_init(&cv)
	defer nc.canvas_destroy(&cv)

	base_id :: 10
	// Indices 0, 2, 4 selected; indices 1, 3 unselected; index 5 hidden sentinel (EVEN marked selected!)
	pos_arr := [6]im.Vec2{
		{100, 200},
		{300, 200},
		{500, 200},
		{700, 200},
		{900, 200},
		{-1e6, -1e6},
	}
	nc.canvas_set_selected(&cv, base_id + 0, true)
	nc.canvas_set_selected(&cv, base_id + 2, true)
	nc.canvas_set_selected(&cv, base_id + 4, true)
	nc.canvas_set_selected(&cv, base_id + 5, true) // hidden sentinel mistakenly selected

	// Drag each of the 3 selected visible nodes in turn with a stack-copy `drag_pos`
	deltas := [3]im.Vec2{{35.5, -18.25}, {-12.0, 44.0}, {7.25, 9.75}}
	sel_idxs := [3]int{0, 2, 4}
	for si, step in sel_idxs {
		d := deltas[step]
		exp0 := pos_arr[0] + d
		exp2 := pos_arr[2] + d
		exp4 := pos_arr[4] + d
		drag_pos := pos_arr[si]
		exp_drag := drag_pos + d

		moved := nc.canvas_apply_node_drag_delta(&cv, base_id + si, base_id, &drag_pos, pos_arr[:], d)
		testing.expectf(t, moved == 3, "step %d: dragging selected node %d must move exactly 3 visible selected nodes (got %d)", step, si, moved)
		testing.expectf(t, drag_pos == exp_drag, "step %d: dragged_pos^ must update in lockstep to %v (got %v)", step, exp_drag, drag_pos)
		testing.expectf(t, pos_arr[0] == exp0 && pos_arr[2] == exp2 && pos_arr[4] == exp4, "step %d: all 3 selected nodes must move by exact delta", step)
		testing.expect(t, pos_arr[1] == im.Vec2{300, 200} && pos_arr[3] == im.Vec2{700, 200}, "unselected nodes must stay untouched")
		testing.expect(t, pos_arr[5] == im.Vec2{-1e6, -1e6}, "hidden sentinel {-1e6, -1e6} must NEVER move even if marked selected")
	}

	// Single-node drag (dragging an unselected node, OR when only 1 node is selected)
	un_drag := pos_arr[1]
	moved_u := nc.canvas_apply_node_drag_delta(&cv, base_id + 1, base_id, &un_drag, pos_arr[:], {10, 20})
	testing.expect(t, moved_u == 1 && un_drag == im.Vec2{310, 220} && pos_arr[1] == im.Vec2{310, 220}, "dragging unselected node updates both pos^ and all_node_positions[local_idx]")
	testing.expect(t, pos_arr[3] == im.Vec2{700, 200}, "other unselected node stays untouched")

	nc.canvas_clear_selection(&cv)
	nc.canvas_set_selected(&cv, base_id + 3, true)
	s_drag := pos_arr[3]
	moved_s := nc.canvas_apply_node_drag_delta(&cv, base_id + 3, base_id, &s_drag, pos_arr[:], {-5, 15})
	testing.expect(t, moved_s == 1 && s_drag == im.Vec2{695, 215} && pos_arr[3] == im.Vec2{695, 215}, "single-selected node drag updates both pos^ and pos_arr[local_idx]")

	// Nil safety
	testing.expect(t, nc.canvas_apply_node_drag_delta(nil, 0, 0, &s_drag, pos_arr[:], {1, 1}) == 0, "nil canvas must return 0 safely")
	testing.expect(t, nc.canvas_apply_node_drag_delta(&cv, 0, 0, nil, pos_arr[:], {1, 1}) == 0, "nil dragged_pos must return 0 safely")
}

// 10. ADVERSARIAL DEFECT PROBE (`node_block.odin:95-105`):
//     Passing an aliased `dragged_pos = &all_node_positions[local_idx]` during multi-select
//     drag MUST move the dragged node by `1 * delta` (same as siblings), NEVER `2 * delta`!
@(test)
test_redteam_multi_select_drag_aliased_pointer_no_double_move :: proc(t: ^testing.T) {
	cv: nc.Node_Canvas
	nc.canvas_init(&cv)
	defer nc.canvas_destroy(&cv)

	pos_arr := [3]im.Vec2{{100, 100}, {300, 100}, {500, 100}}
	nc.canvas_set_selected(&cv, 0, true)
	nc.canvas_set_selected(&cv, 1, true)
	nc.canvas_set_selected(&cv, 2, true)

	delta := im.Vec2{25.0, -15.0}
	_ = nc.canvas_apply_node_drag_delta(&cv, 0, 0, &pos_arr[0], pos_arr[:], delta)

	testing.expectf(
		t,
		pos_arr[0] == im.Vec2{125.0, 85.0},
		"BUG(node_block.odin:99+103): aliased dragged_pos=&pos_arr[0] was double-moved to %v instead of {{125, 85}}!",
		pos_arr[0],
	)
	testing.expect(t, pos_arr[1] == im.Vec2{325.0, 85.0} && pos_arr[2] == im.Vec2{525.0, 85.0}, "sibling nodes must move by 1*delta")
}

// 11. Comment box wrapping, hidden-sentinel exclusion, 32-slot capacity & 0.15..4.0 zoom constants:
@(test)
test_redteam_comment_box_wrap_capacity_and_zoom_constants :: proc(t: ^testing.T) {
	testing.expectf(t, nc.CANVAS_ZOOM_MIN == f32(0.15), "CANVAS_ZOOM_MIN must be 0.15 (got %v)", nc.CANVAS_ZOOM_MIN)
	testing.expectf(t, nc.CANVAS_ZOOM_MAX == f32(4.0),  "CANVAS_ZOOM_MAX must be 4.0 (got %v)",  nc.CANVAS_ZOOM_MAX)
	testing.expectf(t, nc.CANVAS_MAX_COMMENTS == 32,    "CANVAS_MAX_COMMENTS must be 32 (got %d)", nc.CANVAS_MAX_COMMENTS)

	cv: nc.Node_Canvas
	nc.canvas_init(&cv)
	defer nc.canvas_destroy(&cv)
	cv.size = {1200, 800}

	// 2 visible selected nodes + 1 hidden sentinel (also marked selected!) + 1 far unselected node
	positions := [4]im.Vec2{
		{200, 150},
		{520, 310},
		{-1e6, -1e6},
		{9000, 9000},
	}
	nc.canvas_set_node_size(&cv, 0, {260, 120})
	nc.canvas_set_node_size(&cv, 1, {280, 140})
	nc.canvas_set_selected(&cv, 0, true)
	nc.canvas_set_selected(&cv, 1, true)
	nc.canvas_set_selected(&cv, 2, true) // hidden sentinel

	ok0 := nc.canvas_spawn_comment_for_selection(&cv, positions[:], 0, "Selected Group")
	testing.expect(t, ok0 && cv.comments[0].active, "comment wrap for selection must succeed")

	// Expected bounding box: x in [200, 520+280=800], y in [150, 310+140=450]
	// With padding: pos = {176, 108}, size = {648, 364}
	c0 := cv.comments[0]
	testing.expectf(t, abs(c0.pos.x - 176.0) < 0.01 && abs(c0.pos.y - 108.0) < 0.01, "comment pos must wrap visible nodes tightly at {176, 108} ignoring sentinel (got %v)", c0.pos)
	testing.expectf(t, abs(c0.size.x - 648.0) < 0.01 && abs(c0.size.y - 364.0) < 0.01, "comment size must be {648, 364} (got %v)", c0.size)
	testing.expect(t, string(cstring(&c0.title_buf[0])) == "Selected Group", "comment title must be stored cleanly")

	// Fill all remaining 31 slots (proves capacity > 8 up to CANVAS_MAX_COMMENTS == 32)
	for i in 1 ..< nc.CANVAS_MAX_COMMENTS {
		ok_i := nc.canvas_spawn_comment_for_selection(&cv, positions[:], 0, fmt.tprintf("Group %d", i))
		testing.expectf(t, ok_i, "comment slot %d (< 32) must spawn cleanly", i)
	}
	// 33rd comment must fail cleanly without overflow
	testing.expect(t, !nc.canvas_spawn_comment_for_selection(&cv, positions[:], 0, "Overflow"), "33rd comment must return false cleanly when all 32 slots are occupied")

	// Deactivate slot 12 and spawn with NO selection (headless fallback path) -> reuses slot 12!
	cv.comments[12].active = false
	nc.canvas_clear_selection(&cv)
	ok_reuse := nc.canvas_spawn_comment_for_selection(&cv, positions[:], 0, "Reused Headless")
	testing.expect(t, ok_reuse && cv.comments[12].active && string(cstring(&cv.comments[12].title_buf[0])) == "Reused Headless", "reused slot 12 must spawn cleanly with no selection")
}

// 12. `Make_Vec4` & `Get_Variable` preservation across Graph->Code sync + Compile:
//     Tab-normalized hash matches between `\t`-indented transpiled Odin and 4-space-expanded
//     Code Studio buffer; `Make_Vec4` wired into `Print_String.Color` + `Get_Variable` survive
//     `sync_graph_to_open_clean_odin_tab` + `compile_in_ram_only` WITHOUT vanishing; while a
//     genuine user edit in Code Studio IS still lifted cleanly on Compile.
@(test)
test_redteam_make_vec4_and_get_variable_preserved_on_sync_and_compile :: proc(t: ^testing.T) {
	// 12a. `vg_hash_normalized_odin_src` equivalence across tabs, 4 spaces, LF, CRLF
	tab_lf   := "package p\n\non_init :: proc() {\n\thot.print(\"hi\", [4]f32{1, 0, 0, 1})\n}\n"
	spc_lf   := "package p\n\non_init :: proc() {\n    hot.print(\"hi\", [4]f32{1, 0, 0, 1})\n}\n"
	tab_crlf := "package p\r\n\r\non_init :: proc() {\r\n\thot.print(\"hi\", [4]f32{1, 0, 0, 1})\r\n}\r\n"
	spc_crlf := "package p\r\n\r\non_init :: proc() {\r\n    hot.print(\"hi\", [4]f32{1, 0, 0, 1})\r\n}\r\n"
	diff_src := "package p\n\non_init :: proc() {\n    hot.print(\"bye\", [4]f32{1, 0, 0, 1})\n}\n"

	h_tlf   := vs.vg_hash_normalized_odin_src(tab_lf)
	h_slf   := vs.vg_hash_normalized_odin_src(spc_lf)
	h_tcrlf := vs.vg_hash_normalized_odin_src(tab_crlf)
	h_scrlf := vs.vg_hash_normalized_odin_src(spc_crlf)
	h_diff  := vs.vg_hash_normalized_odin_src(diff_src)
	testing.expect(t, h_tlf != 0 && h_tlf == h_slf && h_tlf == h_tcrlf && h_tlf == h_scrlf, "tab/space/CRLF variants must produce identical normalized FNV-1a64 hash")
	testing.expect(t, h_diff != h_tlf, "semantically different Odin source must produce a different normalized hash")

	// 12b. Live Blueprint + Code Studio tab sync + RAM compile preservation
	repo_root := engine.resolve_repo_root(context.temp_allocator)
	testing.expect(t, repo_root != "", "repo_root must resolve")
	if repo_root == "" do return

	tmp_root, _ := filepath.join({repo_root, "builds", "_test_redteam_vec4_sync"}, context.temp_allocator)
	scripts_dir, _ := filepath.join({tmp_root, "scripts"}, context.temp_allocator)
	_remove_tree(tmp_root)
	_ = os.make_directory_all(scripts_dir)
	defer _remove_tree(tmp_root)

	vs.shutdown_visual_script_studio()
	cs.shutdown_studio()
	defer {
		vs.shutdown_visual_script_studio()
		cs.shutdown_studio()
		engine.visual_script_invalidate_cached_graph("")
	}

	rel_p, _, created := vs.create_new_blueprint_asset("vec4_preserve", scripts_dir, false)
	testing.expect(t, created, "create_new_blueprint_asset must succeed")
	if !created do return

	norm_rel, _ := strings.replace_all(rel_p, "\\", "/", context.temp_allocator)
	abs_bodin, _ := filepath.join({repo_root, norm_rel}, context.temp_allocator)
	abs_odin := engine.vg_bodin_sibling_odin_path(abs_bodin, context.temp_allocator)
	testing.expect(t, cs.open_file_in_studio(abs_odin, 0), "sibling .odin must open in Code Studio")

	g := vs.active_visual_graph()
	init_uid := 0
	for n in g.nodes do if n.kind == .Event_Init { init_uid = n.uid; break }
	testing.expect(t, init_uid > 0, "starter graph must have Event_Init")

	// Mutate active studio graph using runtime.default_allocator() (matching shutdown_visual_script_studio)
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	append(&g.variables, engine.VG_Var_Decl{
		name        = strings.clone("tint_r"),
		pin_type    = .Float,
		default_f32 = 0.75,
	})
	u_get  := engine.vg_add_node(g, .Get_Variable, {40, 260}, "tint_r")
	u_vec4 := engine.vg_add_node(g, .Make_Vec4,    {260, 260})
	u_pr   := engine.vg_add_node(g, .Print_String, {520, 80}, "Vec4Alive")
	if v4n := engine.vg_find_node(g, u_vec4); v4n != nil && len(v4n.inputs) >= 4 {
		v4n.inputs[1].default_f32 = 0.25
		v4n.inputs[2].default_f32 = 0.50
		v4n.inputs[3].default_f32 = 1.0
	}
	append(&g.wires, engine.VG_Wire{from_uid = init_uid, from_pin = 0, to_uid = u_pr,   to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = u_get,    from_pin = 0, to_uid = u_vec4, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = u_vec4,   from_pin = 0, to_uid = u_pr,   to_pin = 5}) // Print_String.Color = pin 5
	context.allocator = prev_a

	synced, gen := vs.sync_graph_to_open_clean_odin_tab(g, rel_p, false, context.temp_allocator)
	testing.expectf(t, synced && strings.contains(gen, "[4]f32{st.tint_r"), "Graph->Code sync must emit [4]f32{st.tint_r...}, got:\n%s", gen)

	// Open tab now holds the synced Odin source; also replace with 4-space-expanded variant
	// to prove tab-vs-4-space hash normalization keeps `last_g2c_written_hash` matching!
	tab_after_sync, is_open := cs.get_open_tab_text(abs_odin, context.temp_allocator)
	testing.expect(t, is_open && strings.contains(tab_after_sync, "[4]f32{st.tint_r"), "Code Studio RAM buffer should hold synced [4]f32{st.tint_r...} text")
	spaces_only, _ := cs.normalize_tabs_preserving_cursor(gen, 0, context.temp_allocator)
	cs.upsert_open_tab_ram_text(abs_odin, spaces_only, mark_dirty = true)
	tab_spaces, _ := cs.get_open_tab_text(abs_odin, context.temp_allocator)
	testing.expect(t, !strings.contains_rune(tab_spaces, '\t') && vs.vg_hash_normalized_odin_src(tab_spaces) == vs.vg_hash_normalized_odin_src(gen), "4-space Code Studio buffer must hash identically to tab-indented transpiled Odin")

	// Compile in RAM -> MUST preserve Make_Vec4 & Get_Variable and their wires!
	comp_ok := vs.compile_in_ram_only()
	testing.expect(t, comp_ok, "compile_in_ram_only must succeed")

	has_vec4, has_get_var, has_vec4_wire, has_get_wire := false, false, false, false
	g_after := vs.active_visual_graph()
	for n in g_after.nodes {
		if n.kind == .Make_Vec4 && n.uid == u_vec4        do has_vec4    = true
		if n.kind == .Get_Variable && n.var_name == "tint_r" do has_get_var = true
	}
	for w in g_after.wires {
		if w.from_uid == u_vec4 && w.to_uid == u_pr && w.to_pin == 5 do has_vec4_wire = true
		if w.from_uid == u_get  && w.to_uid == u_vec4 && w.to_pin == 0 do has_get_wire = true
	}
	testing.expect(t, has_vec4 && has_vec4_wire, "Make_Vec4 node & Color wire MUST survive sync + compile_in_ram_only without vanishing")
	testing.expect(t, has_get_var && has_get_wire, "Get_Variable node & wire MUST survive sync + compile_in_ram_only without vanishing")

	// 12c. Genuine user code edit in Code Studio MUST still be lifted on Compile!
	edited_tab, _ := strings.replace_all(tab_after_sync, "Vec4Alive", "UserEditedMsg", context.temp_allocator)
	cs.upsert_open_tab_ram_text(abs_odin, edited_tab, mark_dirty = true)
	testing.expect(t, vs.compile_in_ram_only(), "compile after genuine user code edit must succeed")
	saw_user_edit := false
	for n in vs.active_visual_graph().nodes {
		if n.kind == .Print_String && len(n.inputs) > 1 && n.inputs[1].default_str == "UserEditedMsg" {
			saw_user_edit = true
			break
		}
	}
	testing.expect(t, saw_user_edit, "genuine user edit in Code Studio must still lift on compile_in_ram_only")
}

// 13. ADVERSARIAL DEFECT PROBE (`visual_script_editor.odin:2485, 3994`):
//     Save a Blueprint with `Make_Vec4` + `Get_Variable`, shut down and REOPEN it via
//     `open_blueprint_in_studio` (which loads `.bodin`, opens `.odin` in Code Studio expanding
//     `\t` -> 4 spaces, and resets `last_g2c_written_hash = 0`), then click Compile (`F7`)
//     WITHOUT editing any code. Because `_sync_clean_odin_tab_into_graph_if_dirty` checks raw
//     `open_txt == disk_txt` (4 spaces != `\t`!), it falsely re-lifts the unmodified `.odin`
//     over `_vs.graph` and WIPES OUT `Make_Vec4`!
@(test)
test_redteam_make_vec4_preserved_on_compile_after_reopen_without_g2c_sync :: proc(t: ^testing.T) {
	repo_root := engine.resolve_repo_root(context.temp_allocator)
	testing.expect(t, repo_root != "", "repo_root must resolve")
	if repo_root == "" do return

	tmp_root, _ := filepath.join({repo_root, "builds", "_test_redteam_vec4_reopen"}, context.temp_allocator)
	scripts_dir, _ := filepath.join({tmp_root, "scripts"}, context.temp_allocator)
	_remove_tree(tmp_root)
	_ = os.make_directory_all(scripts_dir)
	defer _remove_tree(tmp_root)

	vs.shutdown_visual_script_studio()
	cs.shutdown_studio()
	defer {
		vs.shutdown_visual_script_studio()
		cs.shutdown_studio()
		engine.visual_script_invalidate_cached_graph("")
	}

	rel_p, _, created := vs.create_new_blueprint_asset("vec4_reopen", scripts_dir, false)
	testing.expect(t, created, "create_new_blueprint_asset must succeed")
	if !created do return

	norm_rel, _ := strings.replace_all(rel_p, "\\", "/", context.temp_allocator)
	abs_bodin, _ := filepath.join({repo_root, norm_rel}, context.temp_allocator)

	g := vs.active_visual_graph()
	init_uid := 0
	for n in g.nodes do if n.kind == .Event_Init { init_uid = n.uid; break }

	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("alpha_v"), pin_type = .Float, default_f32 = 0.8})
	u_get  := engine.vg_add_node(g, .Get_Variable, {40, 260}, "alpha_v")
	u_vec4 := engine.vg_add_node(g, .Make_Vec4,    {260, 260})
	u_pr   := engine.vg_add_node(g, .Print_String, {520, 80}, "Persisted")
	append(&g.wires, engine.VG_Wire{from_uid = init_uid, from_pin = 0, to_uid = u_pr,   to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = u_get,    from_pin = 0, to_uid = u_vec4, to_pin = 3})
	append(&g.wires, engine.VG_Wire{from_uid = u_vec4,   from_pin = 0, to_uid = u_pr,   to_pin = 5})
	context.allocator = prev_a

	testing.expect(t, vs.compile_and_save_v2(), "compile_and_save_v2 must persist .bodin V3 + .odin")

	// Simulate editor restart & reopening the saved Blueprint
	vs.shutdown_visual_script_studio()
	cs.shutdown_studio()

	testing.expect(t, vs.open_blueprint_in_studio(abs_bodin), "open_blueprint_in_studio must succeed")

	pre_has_vec4 := false
	for n in vs.active_visual_graph().nodes do if n.kind == .Make_Vec4 do pre_has_vec4 = true
	testing.expect(t, pre_has_vec4, "Make_Vec4 must be loaded from saved .bodin V3 before Compile")

	// Click Compile (`F7`) immediately WITHOUT editing any code in Code Studio!
	testing.expect(t, vs.compile_in_ram_only(), "compile_in_ram_only after reopen must succeed")

	post_has_vec4 := false
	for n in vs.active_visual_graph().nodes do if n.kind == .Make_Vec4 do post_has_vec4 = true
	testing.expect(
		t,
		post_has_vec4,
		"BUG(visual_script_editor.odin:2485,3994): Make_Vec4 VANISHED on first Compile after reopening saved Blueprint because open_txt==disk_txt guard requires `_vs.dirty_unbaked` and `last_g2c_written_hash==0`, so unmodified .odin re-lifted over .bodin!",
	)
}

// 14. Custom Event parameter parsing, add/duplicate rejection, middle removal + wire index
//     remapping on BOTH `Custom_Proc_Entry` and `Call_Blueprint_Proc`, and Odin transpilation:
@(test)
test_redteam_custom_event_params_parse_add_remove_remap_and_transpile :: proc(t: ^testing.T) {
	g: engine.Visual_Graph
	g.name = strings.clone("custom_params_demo")
	defer engine.vg_destroy_graph(&g)

	// Seed graph-local struct, enum (+ bitset), and State variable
	ed := engine.VG_Enum_Decl{
		name        = strings.clone("Damage_Kind"),
		has_bitset  = true,
		bitset_name = strings.clone("Damage_Flags"),
	}
	append(&ed.variants, strings.clone("Kinetic"), strings.clone("Thermal"))
	append(&g.enums, ed)

	sd := engine.VG_Struct_Decl{name = strings.clone("Hit_Payload")}
	append(&sd.fields, engine.VG_Struct_Field{name = strings.clone("force"), pin_type = .Float})
	append(&g.structs, sd)

	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("last_dmg"), pin_type = .Int})

	// 14a. `vg_parse_param_decl` positive cases
	{
		nm, pt, ck, cust, is_ref, ok := engine.vg_parse_param_decl("b: f32", &g, context.temp_allocator)
		testing.expect(t, ok && nm == "b" && pt == .Float && ck == .Single && cust == "" && !is_ref, "b: f32 parse failed")

		nm, pt, ck, cust, is_ref, ok = engine.vg_parse_param_decl("pos: [3]f32", &g, context.temp_allocator)
		testing.expect(t, ok && nm == "pos" && pt == .Vec3 && ck == .Single && !is_ref, "pos: [3]f32 parse failed")

		nm, pt, ck, cust, is_ref, ok = engine.vg_parse_param_decl("col: [4]f32", &g, context.temp_allocator)
		testing.expect(t, ok && nm == "col" && pt == .Vec4 && ck == .Single && !is_ref, "col: [4]f32 parse failed")

		nm, pt, ck, cust, is_ref, ok = engine.vg_parse_param_decl("dmg: ^i32", &g, context.temp_allocator)
		testing.expect(t, ok && nm == "dmg" && pt == .Int && ck == .Single && is_ref, "dmg: ^i32 parse failed")

		nm, pt, ck, cust, is_ref, ok = engine.vg_parse_param_decl("tags: []string", &g, context.temp_allocator)
		testing.expect(t, ok && nm == "tags" && pt == .String && ck == .Slice && cust == "string" && !is_ref, "tags: []string parse failed")

		nm, pt, ck, cust, is_ref, ok = engine.vg_parse_param_decl("items: [dynamic]f32", &g, context.temp_allocator)
		testing.expect(t, ok && nm == "items" && pt == .Float && ck == .Dynamic_Array && !is_ref, "items: [dynamic]f32 parse failed")

		nm, pt, ck, cust, is_ref, ok = engine.vg_parse_param_decl("x", &g, context.temp_allocator)
		testing.expect(t, ok && nm == "x" && pt == .Float && ck == .Single && !is_ref, "bare x must default to f32")

		nm, pt, ck, cust, is_ref, ok = engine.vg_parse_param_decl("hit: Hit_Payload", &g, context.temp_allocator)
		testing.expect(t, ok && nm == "hit" && pt == .Struct_Val && ck == .Single && cust == "Hit_Payload" && !is_ref, "custom struct parse failed")

		nm, pt, ck, cust, is_ref, ok = engine.vg_parse_param_decl("kind: Damage_Kind", &g, context.temp_allocator)
		testing.expect(t, ok && nm == "kind" && pt == .Enum_U8 && ck == .Single && cust == "Damage_Kind" && !is_ref, "custom enum parse failed")

		nm, pt, ck, cust, is_ref, ok = engine.vg_parse_param_decl("flags: Damage_Flags", &g, context.temp_allocator)
		testing.expect(t, ok && nm == "flags" && pt == .BitSet_U8 && ck == .Single && cust == "Damage_Kind" && !is_ref, "custom bitset parse failed")
	}

	// 14b. `vg_parse_param_decl` invalid / reserved names must ALL be rejected
	bad_specs := [?]string{"", "   ", "_", "_: f32", "st", "st: ^State", "self", "self: hot.Hot_Entity", "proc", "struct", "enum", "return", "package", "import", "123", "123: f32"}
	for bs in bad_specs {
		_, _, _, _, _, ok_bad := engine.vg_parse_param_decl(bs, &g, context.temp_allocator)
		testing.expectf(t, !ok_bad, "invalid/reserved param spec %q MUST be rejected", bs)
	}

	// 14c. Add params + duplicate rejection + mirroring onto matching Call_Blueprint_Proc ONLY
	u_init       := engine.vg_add_node(&g, .Event_Init,        {0, 0})
	u_bind       := engine.vg_add_node(&g, .Bind_Input_Action, {220, 0}, "Jump")
	u_entry      := engine.vg_add_node(&g, .Custom_Proc_Entry, {0, 260}, "On_jumpPressed")
	u_call       := engine.vg_add_node(&g, .Call_Blueprint_Proc, {460, 0}, "On_jumpPressed")
	u_other_call := engine.vg_add_node(&g, .Call_Blueprint_Proc, {460, 140}, "On_otherEvent")

	testing.expect(t, engine.vg_custom_proc_add_param_ex(&g, u_entry, "b", .Float), "add param b: f32 must succeed")
	testing.expect(t, !engine.vg_custom_proc_add_param_ex(&g, u_entry, "b", .Float), "duplicate param b must be rejected")
	testing.expect(t, !engine.vg_custom_proc_add_param_ex(&g, u_entry, "Delegate", .Float), "reserved pin name Delegate must be rejected")
	testing.expect(t, !engine.vg_custom_proc_add_param_ex(&g, u_entry, "Exec", .Float), "reserved pin name Exec must be rejected")
	testing.expect(t, !engine.vg_custom_proc_add_param_ex(&g, u_init, "b", .Float), "adding param to non-Custom_Proc_Entry must fail")

	testing.expect(t, engine.vg_custom_proc_add_param_ex(&g, u_entry, "mid_drop", .Float), "add middle param mid_drop must succeed")
	testing.expect(t, engine.vg_custom_proc_add_param_ex(&g, u_entry, "pos", .Vec3), "add param pos: [3]f32 must succeed")
	testing.expect(t, engine.vg_custom_proc_add_param_ex(&g, u_entry, "dmg", .Int, .Single, "", true), "add param dmg: ^i32 must succeed")

	other_call_n := engine.vg_find_node(&g, u_other_call)
	testing.expectf(t, other_call_n != nil && len(other_call_n.inputs) == 1, "unrelated Call_Blueprint_Proc must NOT receive params (inputs=%d)", other_call_n != nil ? len(other_call_n.inputs) : -1)

	// 14d. Wire BOTH `Custom_Proc_Entry` outputs AND `Call_Blueprint_Proc` inputs before removing middle param `mid_drop`!
	//      entry.outputs: [0=Delegate, 1=Exec, 2=b, 3=mid_drop, 4=pos, 5=dmg]
	//      call.inputs:   [0=Exec, 1=b, 2=mid_drop, 3=pos, 4=dmg]
	u_pr3d    := engine.vg_add_node(&g, .Print_String_3D, {300, 260}, "Jumped")
	u_math    := engine.vg_add_node(&g, .Math_Float,      {300, 420})
	u_set     := engine.vg_add_node(&g, .Set_Variable,    {600, 260}, "last_dmg")
	u_lit_b   := engine.vg_add_node(&g, .Make_Literal,    {200, -140}, "f32")
	u_lit_mid := engine.vg_add_node(&g, .Make_Literal,    {200, -80},  "f32")
	u_mk_pos  := engine.vg_add_node(&g, .Make_Vec3,       {200, -20})
	u_get_dmg := engine.vg_add_node(&g, .Get_Variable,    {200, 40},   "last_dmg")

	// Entry wires
	append(&g.wires, engine.VG_Wire{from_uid = u_entry, from_pin = 0, to_uid = u_bind,  to_pin = 1}) // Delegate
	append(&g.wires, engine.VG_Wire{from_uid = u_entry, from_pin = 1, to_uid = u_pr3d,  to_pin = 0}) // Exec
	append(&g.wires, engine.VG_Wire{from_uid = u_entry, from_pin = 2, to_uid = u_math,  to_pin = 0}) // b -> Math.A
	append(&g.wires, engine.VG_Wire{from_uid = u_entry, from_pin = 3, to_uid = u_math,  to_pin = 1}) // mid_drop -> Math.B (MUST SEVER!)
	append(&g.wires, engine.VG_Wire{from_uid = u_entry, from_pin = 4, to_uid = u_pr3d,  to_pin = 2}) // pos -> Print3D.WorldPos (MUST REMAP 4 -> 3!)
	append(&g.wires, engine.VG_Wire{from_uid = u_entry, from_pin = 5, to_uid = u_set,   to_pin = 1}) // dmg -> SetVar.Value (MUST REMAP 5 -> 4!)

	// Caller wires
	append(&g.wires, engine.VG_Wire{from_uid = u_init,    from_pin = 0, to_uid = u_call, to_pin = 0}) // Exec
	append(&g.wires, engine.VG_Wire{from_uid = u_lit_b,   from_pin = 0, to_uid = u_call, to_pin = 1}) // b
	append(&g.wires, engine.VG_Wire{from_uid = u_lit_mid, from_pin = 0, to_uid = u_call, to_pin = 2}) // mid_drop (MUST SEVER!)
	append(&g.wires, engine.VG_Wire{from_uid = u_mk_pos,  from_pin = 0, to_uid = u_call, to_pin = 3}) // pos (MUST REMAP 3 -> 2!)
	append(&g.wires, engine.VG_Wire{from_uid = u_get_dmg, from_pin = 1, to_uid = u_call, to_pin = 4}) // dmg ^Ref (MUST REMAP 4 -> 3!)

	// Refuses removing Delegate / Exec / nonexistent
	testing.expect(t, !engine.vg_custom_proc_remove_param(&g, u_entry, "Delegate"), "cannot remove Delegate pin")
	testing.expect(t, !engine.vg_custom_proc_remove_param(&g, u_entry, "Exec"), "cannot remove Exec pin")
	testing.expect(t, !engine.vg_custom_proc_remove_param(&g, u_entry, "no_such_param"), "removing unknown param must return false")

	// Remove middle param `mid_drop`!
	testing.expect(t, engine.vg_custom_proc_remove_param(&g, u_entry, "mid_drop"), "removing middle param mid_drop must succeed")

	entry_n := engine.vg_find_node(&g, u_entry)
	call_n  := engine.vg_find_node(&g, u_call)
	testing.expectf(t, entry_n != nil && len(entry_n.outputs) == 5, "entry must have 5 outputs after removal (Delegate,Exec,b,pos,dmg), got %d", entry_n != nil ? len(entry_n.outputs) : -1)
	testing.expectf(t, call_n  != nil && len(call_n.inputs)  == 4, "caller must have 4 inputs after removal (Exec,b,pos,dmg), got %d", call_n != nil ? len(call_n.inputs) : -1)

	has_del, has_exec, has_b_e, has_mid_e, has_pos_e, has_dmg_e := false, false, false, false, false, false
	has_c_exec, has_c_b, has_c_mid, has_c_pos, has_c_dmg := false, false, false, false, false
	for w in g.wires {
		if w.from_uid == u_entry && w.to_uid == u_bind && w.from_pin == 0 && w.to_pin == 1 do has_del   = true
		if w.from_uid == u_entry && w.to_uid == u_pr3d && w.from_pin == 1 && w.to_pin == 0 do has_exec  = true
		if w.from_uid == u_entry && w.to_uid == u_math && w.from_pin == 2 && w.to_pin == 0 do has_b_e   = true
		if w.from_uid == u_entry && w.to_uid == u_math && w.to_pin == 1                    do has_mid_e = true
		if w.from_uid == u_entry && w.to_uid == u_pr3d && w.from_pin == 3 && w.to_pin == 2 do has_pos_e = true
		if w.from_uid == u_entry && w.to_uid == u_set  && w.from_pin == 4 && w.to_pin == 1 do has_dmg_e = true

		if w.from_uid == u_init    && w.to_uid == u_call && w.to_pin == 0 do has_c_exec = true
		if w.from_uid == u_lit_b   && w.to_uid == u_call && w.to_pin == 1 do has_c_b    = true
		if w.from_uid == u_lit_mid && w.to_uid == u_call                  do has_c_mid  = true
		if w.from_uid == u_mk_pos  && w.to_uid == u_call && w.to_pin == 2 do has_c_pos  = true
		if w.from_uid == u_get_dmg && w.to_uid == u_call && w.to_pin == 3 do has_c_dmg  = true
	}
	testing.expect(t, has_del && has_exec && has_b_e && !has_mid_e && has_pos_e && has_dmg_e, "Custom_Proc_Entry wires must sever mid_drop and remap pos (4->3) & dmg (5->4) while preserving Delegate/Exec/b")
	testing.expect(t, has_c_exec && has_c_b && !has_c_mid && has_c_pos && has_c_dmg, "Call_Blueprint_Proc wires must sever mid_drop and remap pos (3->2) & dmg (4->3) while preserving Exec/b")

	// 14e. Transpile exact Odin signature `On_jumpPressed :: proc(st: ^State, b: f32, pos: [3]f32)` (after removing dmg)
	testing.expect(t, engine.vg_custom_proc_remove_param(&g, u_entry, "dmg"), "removing trailing param dmg must succeed")
	odin_sig := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "custom_params_demo")
	testing.expectf(
		t,
		strings.contains(odin_sig, "On_jumpPressed :: proc(st: ^State, b: f32, pos: [3]f32)"),
		"transpiled Odin must emit exact signature `On_jumpPressed :: proc(st: ^State, b: f32, pos: [3]f32)`, got:\n%s",
		odin_sig,
	)

	// 14f. Add rich types (`dmg: ^i32`, `tags: []string`, `items: [dynamic]f32`, `col: [4]f32`) + verify transpile & lift round-trip
	for spec in ([4]string{"dmg: ^i32", "tags: []string", "items: [dynamic]f32", "col: [4]f32"}) {
		pnm, pt, ck, cust, is_ref, ok_p := engine.vg_parse_param_decl(spec, &g, context.temp_allocator)
		testing.expectf(t, ok_p && engine.vg_custom_proc_add_param_ex(&g, u_entry, pnm, pt, ck, cust, is_ref), "must add %q", spec)
	}
	odin_rich := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "custom_params_demo")
	want_rich := "On_jumpPressed :: proc(st: ^State, b: f32, pos: [3]f32, dmg: ^i32, tags: []string, items: [dynamic]f32, col: [4]f32)"
	testing.expectf(t, strings.contains(odin_rich, want_rich), "rich param signature mismatch!\nwant: %s\ngot:\n%s", want_rich, odin_rich)

	// Lift rich signature back into fresh Visual_Graph and verify all 6 user params survive!
	rt_g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&rt_g)
	rt_diags, rt_ok := engine.vg_lift_odin_source_to_graph(&rt_g, odin_rich, "custom_params_demo", context.temp_allocator)
	testing.expectf(t, rt_ok && len(rt_diags) == 0, "rich transpiled custom event must lift back cleanly (diags=%d)", len(rt_diags))
	rt_entry := engine.vg_find_custom_proc_node(&rt_g, "On_jumpPressed")
	testing.expect(t, rt_entry != nil && len(rt_entry.outputs) == 8, "lifted On_jumpPressed must have 2 base + 6 user param pins")
	if rt_entry != nil && len(rt_entry.outputs) == 8 {
		testing.expect(t, rt_entry.outputs[2].name == "b"     && rt_entry.outputs[2].pin_type == .Float, "lifted param 0: b: f32")
		testing.expect(t, rt_entry.outputs[3].name == "pos"   && rt_entry.outputs[3].pin_type == .Vec3,  "lifted param 1: pos: [3]f32")
		testing.expect(t, rt_entry.outputs[4].name == "dmg"   && rt_entry.outputs[4].pin_type == .Int   && rt_entry.outputs[4].pass_mode == .By_Reference, "lifted param 2: dmg: ^i32")
		testing.expect(t, rt_entry.outputs[5].name == "tags"  && rt_entry.outputs[5].pin_type == .String && rt_entry.outputs[5].container_kind == .Slice, "lifted param 3: tags: []string")
		testing.expect(t, rt_entry.outputs[6].name == "items" && rt_entry.outputs[6].pin_type == .Float  && rt_entry.outputs[6].container_kind == .Dynamic_Array, "lifted param 4: items: [dynamic]f32")
		testing.expect(t, rt_entry.outputs[7].name == "col"   && rt_entry.outputs[7].pin_type == .Vec4,  "lifted param 5: col: [4]f32")
	}

	// Verify modifying a `code_authored` lifted custom event via `vg_custom_proc_add_param_ex` updates existing Odin non-destructively!
	if rt_entry != nil {
		testing.expect(t, engine.vg_custom_proc_add_param_ex(&rt_g, rt_entry.uid, "bonus", .F64), "add bonus: f64 onto lifted code_authored custom event")
		patched_rt := vs.transpile_graph_to_clean_v2_odin(&rt_g, odin_rich, context.temp_allocator, "custom_params_demo")
		testing.expectf(t, strings.contains(patched_rt, "bonus: f64"), "non-destructive patch must emit newly added param on code_authored custom event:\n%s", patched_rt)
	}
}

// 15. ADVERSARIAL DEFECT PROBE (`visual_script.odin:5587-5673` & `transpiler.odin:51-60`):
//     Malformed empty type suffixes (`"x: ^"`, `"x: []"`, `"x: [dynamic]"`, `"x: [4]"`)
//     must be rejected (NOT silently coerced into `^rawptr` / `[]rawptr`), and fixed-size
//     array params (`"buf: [4]i32"`) must preserve their exact length `[4]` on transpilation!
@(test)
test_redteam_parse_param_decl_malformed_types_and_fixed_array_len :: proc(t: ^testing.T) {
	// 15a. Malformed incomplete type specs MUST fail with ok == false
	for bad_ty in ([4]string{"x: ^", "x: []", "x: [dynamic]", "x: [4]"}) {
		nm, pt, ck, cust, is_ref, ok := engine.vg_parse_param_decl(bad_ty, nil, context.temp_allocator)
		testing.expectf(
			t,
			!ok,
			"BUG(visual_script.odin:5587-5673): malformed param spec %q must be rejected (got ok=true nm=%q pt=%v ck=%v cust=%q ref=%v)",
			bad_ty, nm, pt, ck, cust, is_ref,
		)
	}

	// 15b. Fixed-size array param `buf: [4]i32` must preserve length 4 through transpilation (not silently turn into `[8]i32`!)
	g: engine.Visual_Graph
	g.name = strings.clone("fixed_arr_param_test")
	defer engine.vg_destroy_graph(&g)
	u_entry := engine.vg_add_node(&g, .Custom_Proc_Entry, {0, 0}, "On_Burst")

	pnm, pt, ck, cust, is_ref, ok_p := engine.vg_parse_param_decl("buf: [4]i32", &g, context.temp_allocator)
	testing.expect(t, ok_p && pnm == "buf" && pt == .Int && ck == .Fixed_Array, "buf: [4]i32 must parse as Fixed_Array of Int")
	testing.expect(t, engine.vg_custom_proc_add_param_ex(&g, u_entry, pnm, pt, ck, cust, is_ref), "must add buf param")

	emitted := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "fixed_arr_param_test")
	testing.expectf(
		t,
		strings.contains(emitted, "buf: [4]i32"),
		"BUG(visual_script.odin:5628-5649 & transpiler.odin:51-60): fixed-array length [4] was lost on transpilation! got:\n%s",
		emitted,
	)
}

// 16. Blueprint Custom Event parameter editing (`vg_format_param_decl`, `vg_custom_proc_edit_param`,
//     `vg_custom_proc_edit_param_from_spec`): round-trip formatting, rename preserving wires/binds/split
//     children, type change severing ONLY incompatible wires & binds, split recombine on type change,
//     aliasing safety, rejection of invalid/reserved/duplicate edits, and clean Odin transpilation!
@(test)
test_redteam_custom_event_param_edit_rename_retype_split_and_format_roundtrip :: proc(t: ^testing.T) {
	g: engine.Visual_Graph
	g.name = strings.clone("param_edit_suite")
	defer engine.vg_destroy_graph(&g)

	ed := engine.VG_Enum_Decl{
		name        = strings.clone("Element_Kind"),
		has_bitset  = true,
		bitset_name = strings.clone("Element_Flags"),
	}
	append(&ed.variants, strings.clone("Fire"), strings.clone("Ice"))
	append(&g.enums, ed)

	sd := engine.VG_Struct_Decl{name = strings.clone("Hit_Info")}
	append(&sd.fields, engine.VG_Struct_Field{name = strings.clone("power"), pin_type = .Float})
	append(&g.structs, sd)

	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("base_force"), pin_type = .Float, default_f32 = 5.0})

	// 16a. Format <-> Parse 1:1 round-trip across all supported Odin parameter forms
	roundtrip_specs := [?]string{
		"b: f32",
		"dmg: ^i32",
		"tags: []string",
		"items: [dynamic]f32",
		"arr: [4]i32",
		"buf: [<=8]u8",
		"pos: [3]f32",
		"kind: Element_Kind",
		"flags: Element_Flags",
		"info: Hit_Info",
	}
	for spec in roundtrip_specs {
		nm, pt, ck, cust, is_ref, ok := engine.vg_parse_param_decl(spec, &g, context.temp_allocator)
		testing.expectf(t, ok, "roundtrip parse failed for %q", spec)
		pin := engine.VG_Pin_Def{
			name             = nm,
			pin_type         = pt,
			pass_mode        = is_ref ? .By_Reference : .Copy_Value,
			container_kind   = ck,
			is_array         = ck != .Single,
			custom_type_name = cust,
		}
		formatted := engine.vg_format_param_decl(pin, &g, context.temp_allocator)
		testing.expectf(t, formatted == spec, "vg_format_param_decl round-trip mismatch: want %q, got %q", spec, formatted)
	}

	// 16b. Build Custom Event + Caller + wired consumers + split Vec3 param + inline bound caller pin
	u_entry := engine.vg_add_node(&g, .Custom_Proc_Entry,  {0, 0},     "On_Jump")
	u_call  := engine.vg_add_node(&g, .Call_Blueprint_Proc, {0, -240},  "On_Jump")
	u_math  := engine.vg_add_node(&g, .Math_Float,          {320, 0})
	u_math2 := engine.vg_add_node(&g, .Math_Float,          {320, 140})

	testing.expect(t, engine.vg_custom_proc_add_param_ex(&g, u_entry, "b", .Float), "add b: f32")
	testing.expect(t, engine.vg_custom_proc_add_param_ex(&g, u_entry, "pos", .Vec3), "add pos: [3]f32")

	// Wire `b` (out 2) -> Math.A, split `pos` (out 3) -> wire `pos.x` (out 4) -> Math2.A
	append(&g.wires, engine.VG_Wire{from_uid = u_entry, from_pin = 2, to_uid = u_math, to_pin = 0})
	testing.expect(t, engine.vg_split_pin_inline(&g, u_entry, true, 3), "split pos on entry must succeed")
	append(&g.wires, engine.VG_Wire{from_uid = u_entry, from_pin = 4, to_uid = u_math2, to_pin = 0}) // pos.x

	// Bind caller's `b` input (pin 1) inline to `st.base_force`
	call_n := engine.vg_find_node(&g, u_call)
	testing.expect(t, call_n != nil && len(call_n.inputs) == 3, "caller must have Exec + b + pos")
	if call_n != nil && len(call_n.inputs) == 3 {
		engine.vg_pin_set_bound_expr(&call_n.inputs[1], "st.base_force")
	}

	// 16c. Pure rename `b` -> `force` AND `pos` -> `origin` MUST keep all wires, caller `bound_expr`, and split children!
	testing.expect(t, engine.vg_custom_proc_edit_param(&g, u_entry, 2, "force", .Float), "rename b -> force must succeed")
	testing.expect(t, engine.vg_custom_proc_edit_param(&g, u_entry, 3, "origin", .Vec3), "rename split pos -> origin must succeed")

	entry_n := engine.vg_find_node(&g, u_entry)
	call_n   = engine.vg_find_node(&g, u_call)
	testing.expect(t, entry_n.outputs[2].name == "force", "entry param 2 must be renamed to force")
	testing.expect(t, call_n.inputs[1].name == "force" && call_n.inputs[1].bound_expr == "st.base_force", "caller must mirror rename AND preserve bound_expr")
	testing.expect(t, entry_n.outputs[3].name == "origin" && entry_n.outputs[3].split_expanded, "split parent must stay expanded after pure rename")
	testing.expect(t, entry_n.outputs[4].name == "origin.x" && entry_n.outputs[4].split_parent_name == "origin", "split child must rename to origin.x")

	wire_force_ok, wire_originx_ok := false, false
	for w in g.wires {
		if w.from_uid == u_entry && w.from_pin == 2 && w.to_uid == u_math  do wire_force_ok   = true
		if w.from_uid == u_entry && w.from_pin == 4 && w.to_uid == u_math2 do wire_originx_ok = true
	}
	testing.expect(t, wire_force_ok && wire_originx_ok, "pure parameter renames must preserve all wires including split child wires")

	// 16d. Self-aliasing call (passing `entry_n.outputs[2].name` directly while changing type) MUST NOT UAF!
	testing.expect(t, engine.vg_custom_proc_edit_param(&g, u_entry, 2, entry_n.outputs[2].name, .String, .Slice, "string", false), "aliasing rename/retype to []string must succeed")
	// Incompatible float wire on pin 2 AND float `st.base_force` bound_expr on caller MUST be cleaned up!
	wire_force_still := false
	for w in g.wires do if w.from_uid == u_entry && w.from_pin == 2 do wire_force_still = true
	testing.expect(t, !wire_force_still, "incompatible float wire MUST be severed when param type changes to []string")
	testing.expect(t, call_n.inputs[1].bound_expr == "", "incompatible st.base_force bound_expr MUST be cleared when caller param becomes []string")
	testing.expect(t, call_n.inputs[1].pin_type == .String && call_n.inputs[1].container_kind == .Slice, "caller param must mirror []string type")

	// 16e. Changing type of `split_expanded` `origin: [3]f32` -> `dmg: ^i32` via spec MUST cleanly recombine split children!
	testing.expect(t, engine.vg_custom_proc_edit_param_from_spec(&g, u_entry, 3, "dmg: ^i32"), "spec edit origin -> dmg: ^i32 must succeed")
	testing.expectf(t, len(entry_n.outputs) == 4, "recombined entry must have exactly 4 outputs (Delegate,Exec,force,dmg), got %d", len(entry_n.outputs))
	testing.expect(t, !entry_n.outputs[3].split_expanded && entry_n.outputs[3].name == "dmg" && entry_n.outputs[3].pass_mode == .By_Reference, "param 3 must be unsplit dmg: ^i32")

	// 16f. Reject invalid/reserved/duplicate/out-of-bounds edits
	testing.expect(t, !engine.vg_custom_proc_edit_param(&g, u_entry, 0, "bad", .Float), "cannot edit Delegate pin")
	testing.expect(t, !engine.vg_custom_proc_edit_param(&g, u_entry, 1, "bad", .Float), "cannot edit Exec pin")
	testing.expect(t, !engine.vg_custom_proc_edit_param(&g, u_entry, 2, "dmg", .Float), "cannot rename to duplicate sibling param name")
	testing.expect(t, !engine.vg_custom_proc_edit_param(&g, u_entry, 2, "st", .Float), "cannot rename to reserved ident st")
	testing.expect(t, !engine.vg_custom_proc_edit_param(&g, u_entry, 2, "ok_nm", .Exec), "cannot set param type to Exec")
	testing.expect(t, !engine.vg_custom_proc_edit_param(&g, u_entry, 2, "ok_nm", .Delegate), "cannot set param type to Delegate")

	// 16g. Verify Odin transpilation reflects exact edited signature
	emitted := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "param_edit_suite")
	testing.expectf(
		t,
		strings.contains(emitted, "On_Jump :: proc(st: ^State, force: []string, dmg: ^i32)"),
		"transpiled Odin must reflect edited params `force: []string, dmg: ^i32`, got:\n%s",
		emitted,
	)
}

// 17. Reordering Custom Event parameters (`vg_custom_proc_move_param`) swaps pin positions & wire
//     indices on BOTH entry and callers, and removing a `split_expanded` param cleans all split children.
@(test)
test_redteam_custom_event_param_reorder_and_split_remove :: proc(t: ^testing.T) {
	g: engine.Visual_Graph
	g.name = strings.clone("param_reorder_suite")
	defer engine.vg_destroy_graph(&g)

	u_entry := engine.vg_add_node(&g, .Custom_Proc_Entry,  {0, 0},    "On_Combo")
	u_call  := engine.vg_add_node(&g, .Call_Blueprint_Proc, {0, -200}, "On_Combo")
	u_lit_a := engine.vg_add_node(&g, .Make_Literal,       {-240, -240}, "f32")
	u_mk_b  := engine.vg_add_node(&g, .Make_Vec3,          {-240, -160})
	u_lit_c := engine.vg_add_node(&g, .Make_Literal,       {-240, -80},  "i32")
	u_math  := engine.vg_add_node(&g, .Math_Float,         {300, 0})

	testing.expect(t, engine.vg_custom_proc_add_param_ex(&g, u_entry, "a", .Float), "add a")
	testing.expect(t, engine.vg_custom_proc_add_param_ex(&g, u_entry, "b", .Vec3),  "add b")
	testing.expect(t, engine.vg_custom_proc_add_param_ex(&g, u_entry, "c", .Int),   "add c")

	// entry outputs: [0=Del, 1=Exec, 2=a, 3=b, 4=c]
	// call inputs:   [0=Exec, 1=a, 2=b, 3=c]
	append(&g.wires, engine.VG_Wire{from_uid = u_entry, from_pin = 2, to_uid = u_math, to_pin = 0}) // a -> Math.A
	append(&g.wires, engine.VG_Wire{from_uid = u_lit_a, from_pin = 0, to_uid = u_call, to_pin = 1}) // a
	append(&g.wires, engine.VG_Wire{from_uid = u_mk_b,  from_pin = 0, to_uid = u_call, to_pin = 2}) // b
	append(&g.wires, engine.VG_Wire{from_uid = u_lit_c, from_pin = 0, to_uid = u_call, to_pin = 3}) // c

	// Bounds checks
	testing.expect(t, !engine.vg_custom_proc_move_param(&g, u_entry, 2, -1), "cannot move first param up")
	testing.expect(t, !engine.vg_custom_proc_move_param(&g, u_entry, 4, +1), "cannot move last param down")

	// Move `c` up twice: [a, b, c] -> [a, c, b] -> [c, a, b]
	testing.expect(t, engine.vg_custom_proc_move_param(&g, u_entry, 4, -1), "move c up to index 3")
	testing.expect(t, engine.vg_custom_proc_move_param(&g, u_entry, 3, -1), "move c up to index 2")

	entry_n := engine.vg_find_node(&g, u_entry)
	call_n  := engine.vg_find_node(&g, u_call)
	testing.expect(t, entry_n.outputs[2].name == "c" && entry_n.outputs[3].name == "a" && entry_n.outputs[4].name == "b", "entry param order must be [c, a, b]")
	testing.expect(t, call_n.inputs[1].name == "c" && call_n.inputs[2].name == "a" && call_n.inputs[3].name == "b", "caller param order must be [c, a, b]")

	e_a_ok, c_c_ok, c_a_ok, c_b_ok := false, false, false, false
	for w in g.wires {
		if w.from_uid == u_entry && w.from_pin == 3 && w.to_uid == u_math do e_a_ok = true // a moved 2 -> 3
		if w.from_uid == u_lit_c && w.to_uid == u_call && w.to_pin == 1   do c_c_ok = true // c moved 3 -> 1
		if w.from_uid == u_lit_a && w.to_uid == u_call && w.to_pin == 2   do c_a_ok = true // a moved 1 -> 2
		if w.from_uid == u_mk_b  && w.to_uid == u_call && w.to_pin == 3   do c_b_ok = true // b moved 2 -> 3
	}
	testing.expect(t, e_a_ok && c_c_ok && c_a_ok && c_b_ok, "all entry & caller wires MUST follow reordered parameters")

	emitted := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "param_reorder_suite")
	testing.expectf(t, strings.contains(emitted, "On_Combo :: proc(c: i32, a: f32, b: [3]f32)"), "transpiled signature must match reordered [c, a, b], got:\n%s", emitted)

	// Split `b` on BOTH entry (idx 4) and caller (idx 3), then remove `b` -> ZERO orphaned split pins!
	testing.expect(t, engine.vg_split_pin_inline(&g, u_entry, true, 4), "split b on entry")
	testing.expect(t, engine.vg_split_pin_inline(&g, u_call, false, 3), "split b on caller")
	testing.expect(t, engine.vg_custom_proc_remove_param(&g, u_entry, "b"), "remove split param b must succeed")
	testing.expectf(t, len(entry_n.outputs) == 4, "entry must have 4 outputs (Delegate,Exec,c,a) with zero orphan split children, got %d", len(entry_n.outputs))
	testing.expectf(t, len(call_n.inputs) == 3, "caller must have 3 inputs (Exec,c,a) with zero orphan split children, got %d", len(call_n.inputs))
}

// 18. Blueprint State variable rename (`vg_rename_variable`) & type change (`vg_set_variable_type`)
//     update `Get`/`Set` nodes, inline `st.<var>` bindings, sever incompatible wires, and transpile cleanly!
@(test)
test_redteam_variable_rename_and_type_change_syncs_nodes_wires_and_binds :: proc(t: ^testing.T) {
	g: engine.Visual_Graph
	g.name = strings.clone("var_edit_suite")
	defer engine.vg_destroy_graph(&g)

	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("Color"), pin_type = .Vec4, default_vec4 = {1, 0, 0, 1}})
	u_init := engine.vg_add_node(&g, .Event_Init,   {0, 0})
	u_get  := engine.vg_add_node(&g, .Get_Variable, {0, 180}, "Color")
	u_pr1  := engine.vg_add_node(&g, .Print_String, {260, 0}, "Wired")
	u_pr2  := engine.vg_add_node(&g, .Print_String, {520, 0}, "Inline")

	append(&g.wires, engine.VG_Wire{from_uid = u_init, from_pin = 0, to_uid = u_pr1, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = u_pr1,  from_pin = 0, to_uid = u_pr2, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = u_get,  from_pin = 0, to_uid = u_pr1, to_pin = 5}) // Color ([4]f32)
	pr2 := engine.vg_find_node(&g, u_pr2)
	engine.vg_pin_set_bound_expr(&pr2.inputs[5], "st.Color")

	// Rename Color -> Tint
	testing.expect(t, engine.vg_rename_variable(&g, 0, "Tint"), "vg_rename_variable Color -> Tint must succeed")
	get_n := engine.vg_find_node(&g, u_get)
	testing.expect(t, g.variables[0].name == "Tint", "variable name must update to Tint")
	testing.expect(t, get_n.var_name == "Tint" && get_n.title == "Get Tint", "Get_Variable must update var_name and title")
	testing.expect(t, pr2.inputs[5].bound_expr == "st.Tint", "inline st.Color binding must update to st.Tint")

	// Wire to Print_String.Color MUST still be intact after pure rename
	color_wire_alive := false
	for w in g.wires do if w.from_uid == u_get && w.to_uid == u_pr1 && w.to_pin == 5 do color_wire_alive = true
	testing.expect(t, color_wire_alive, "wire from Get Tint must survive pure rename")

	// Change Tint type from [4]f32 -> i32: incompatible wire & inline binding MUST be pruned!
	testing.expect(t, engine.vg_set_variable_type(&g, 0, .Int, .Single, ""), "vg_set_variable_type [4]f32 -> i32 must succeed")
	testing.expect(t, get_n.outputs[0].pin_type == .Int, "Get Tint output pin must update to .Int")
	color_wire_after := false
	for w in g.wires do if w.from_uid == u_get && w.to_uid == u_pr1 && w.to_pin == 5 do color_wire_after = true
	testing.expect(t, !color_wire_after, "incompatible [4]f32 wire must be severed after Tint changes to i32")
	testing.expect(t, pr2.inputs[5].bound_expr == "", "incompatible inline st.Tint binding on Vec4 Color pin must be cleared")

	emitted := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "var_edit_suite")
	testing.expectf(t, strings.contains(emitted, "Tint: i32"), "transpiled State struct must emit `Tint: i32`, got:\n%s", emitted)
}
