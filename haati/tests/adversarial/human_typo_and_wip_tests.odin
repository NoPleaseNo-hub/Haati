package adversarial_tests

// =============================================================================
// Human Typo, Slow-Typing, Typo-Hammering & WIP Save-Before-Calling-It-A-Day Tests
// =============================================================================
// Exercises Odin Micro-Studio + Blueprint Studio V2 + WolfGuard Vault under
// realistic flawed human authoring:
//   1. Exhaustive typo catalog (keywords, declarations, single-colon vs `::`,
//      C/C#/GLSL types, literals, unquoted imports, after `do`), verifying
//      actionable diagnostics, Quick-Fix rewrites (`Alt+Enter`), autocomplete typo
//      recovery, and ZERO false positives on valid shadowing/identifiers.
//   2. Hostile broken syntax (parser:938 `for ; a, b =` trap, 200-deep nesting,
//      unclosed strings/raw-strings/comments, trailing `\`, NUL & UTF-8 chaos).
//   3. Slow incremental character-by-character typing past errors, typo
//      hammering (backspace/retype spam across `Ctrl+S`), and mid-thought type
//      churn against the real `async_checker` & `code_autocomplete` threads.
//   4. Blueprint Studio V2 (`F7` RAM compile, `Ctrl+S` save-block vs `Save Anyway`,
//      no V1 `.bodin` clobber, visual graph preservation on broken syntax,
//      WolfGuard Kernel RAM Vault dirty-tab recovery, and next-day reopen).

import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"

import cs "haati:editor/code_studio"
import vs "haati:editor/visual_script"
import engine "haati:engine"
import ow "haati:engine/overwatch_ipc"
import common "haati:tests/common"

@(private = "file")
_diags_contain :: proc(diags: []cs.Studio_Diagnostic, needle: string, req_error := true) -> bool {
	low_n := strings.to_lower(needle, context.temp_allocator)
	for d in diags {
		if req_error && d.is_warning do continue
		if strings.contains(strings.to_lower(d.message, context.temp_allocator), low_n) {
			return true
		}
	}
	return false
}

@(private = "file")
_wait_checker_settled :: proc(timeout_ms: f64 = 10000.0) -> (snap: cs.Checker_Snapshot, settled: bool) {
	t0 := time.tick_now()
	for time.duration_milliseconds(time.tick_since(t0)) < timeout_ms {
		s := cs.read_checker_snapshot(context.temp_allocator)
		if s.stage != .Pending_Syntax && s.stage != .Running_Compiler && s.stage != .Idle {
			return s, true
		}
		time.sleep(15 * time.Millisecond)
	}
	return cs.read_checker_snapshot(context.temp_allocator), false
}

// =============================================================================
// 1. Exhaustive Human Typo Catalog + Quick-Fix Rewrite + Autocomplete + No False Positives
// =============================================================================
@(test)
test_adv_human_all_typos_diagnostics_quickfix_and_autocomplete :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	Typo_Case :: struct {
		label:          string,
		src:            string,
		expect_needle:  string,
		expect_qf_sub:  string, // Expected Quick-Fix replacement substring if applicable
		verify_recheck: bool,   // Applying Quick Fix should eliminate the typo diagnostic
	}

	cases := [?]Typo_Case{
		// Declaration keyword typos & single-colon mistakes
		{"pakcage_typo",     "pakcage game\n",                                        "package",     "package",  true},
		{"pckg_typo",        "pckg game\n",                                           "package",     "package",  true},
		{"improt_typo",      "package game\nimprot \"core:math\"\n",                  "import",      "import",   true},
		{"imprt_typo",       "package game\nimprt \"core:math\"\n",                   "import",      "import",   true},
		{"unquoted_import",  "package game\nimport math\n",                           "quotes",      "",         false},
		{"struct_struck",    "package game\nHero :: struck { hp: f32 }\n",            "struct",      "struct",   true},
		{"struct_strutc",    "package game\nHero :: strutc { hp: f32 }\n",            "struct",      "struct",   true},
		{"struct_sruct",     "package game\nHero :: sruct { hp: f32 }\n",             "struct",      "struct",   true},
		{"class_decl",       "package game\nHero :: class { hp: f32 }\n",             "struct",      "struct",   false},
		{"class_stmt",       "package game\nclass Hero { }\n",                        "no `class`",  "",         false},
		{"single_colon_proc", "package game\nstep : proc() { }\n",                    "`::`",        "",         false},
		{"single_colon_ty",  "package game\nHero : struck { hp: f32 }\n",             ":: struct",   "",         false},
		{"proc_porc",        "package game\nstep :: porc() { }\n",                    "proc",        "proc",     true},
		{"proc_pro",         "package game\nstep :: pro() { }\n",                     "proc",        "proc",     true},
		{"proc_fucn",        "package game\nstep :: fucn() { }\n",                    "proc",        "proc",     true},
		{"func_stmt",        "package game\nfunc step() { }\n",                       ":: proc",     "",         false},
		{"enum_eunm",        "package game\nKind :: eunm { A, B }\n",                 "enum",        "enum",     true},
		{"union_unino",      "package game\nVal :: unino { i32, f32 }\n",             "union",       "union",    true},
		{"bit_set_typo",     "package game\nF :: bit_ste[Kind; u8]\n",                "bit_set",     "bit_set",  true},

		// Statement-start & control-flow typos (including after `do`)
		{"retrun_typo",      "package game\nf :: proc() -> int { retrun 1 }\n",       "return",      "return",   true},
		{"retrun_after_do",  "package game\nf :: proc(ok: bool) { if ok do retrun }\n", "return",    "return",   true},
		{"breka_typo",       "package game\nf :: proc() { for { breka } }\n",         "break",       "break",    true},
		{"breka_after_do",   "package game\nf :: proc(ok: bool) { for ok do breka }\n", "break",     "break",    true},
		{"cotinue_typo",     "package game\nf :: proc() { for { cotinue } }\n",       "continue",    "continue", true},
		{"deferr_typo",      "package game\nf :: proc() { deferr x() }\n",            "defer",       "defer",    true},
		{"swtich_typo",      "package game\nf :: proc(x: int) { swtich x {} }\n",     "switch",      "switch",   true},
		{"esle_typo",        "package game\nf :: proc(a: bool) { if a {} esle {} }\n", "else",        "else",     true},
		{"while_kw",         "package game\nf :: proc(ok: bool) { while ok {} }\n",   "`for`",       "for",      true},
		{"whlie_typo",       "package game\nf :: proc(ok: bool) { whlie ok {} }\n",   "`for`",       "for",      true},
		{"elif_kw",          "package game\nf :: proc(a, b: bool) { if a {} elif b {} }\n", "else if", "else if", true},
		{"foreach_kw",       "package game\nf :: proc(arr: []int) { foreach v in arr {} }\n", "for",   "for",      false},
		{"fro_typo",         "package game\nf :: proc() { fro i := 0; i < 3; i += 1 {} }\n", "for",    "for",      true},
		{"var_stmt",         "package game\nf :: proc() { var x = 1 }\n",             "does not use `var`", "",   false},

		// C / C# / GLSL type typos in `: Type` / `^Type` / `[]Type` / `-> Type`
		{"float_type",       "package game\nHero :: struct { hp: float }\n",           "f32",         "f32",      true},
		{"double_type",      "package game\nf :: proc(d: ^double) {}\n",              "f64",         "f64",      true},
		{"boolean_type",     "package game\nf :: proc() -> boolean { return true }\n", "bool",       "bool",     true},
		{"vec3_type",        "package game\nHero :: struct { pos: vec3 }\n",           "[3]f32",      "[3]f32",   true},
		{"dyn_float_type",   "package game\nf :: proc() { vals: [dynamic]float }\n",  "f32",         "f32",      true},
		{"cap_string_type",  "package game\nHero :: struct { name: String }\n",        "string",      "string",   true},

		// Inline boolean & null literal typos
		{"ture_lit",         "package game\nf :: proc() -> bool { return ture }\n",   "true",        "true",     true},
		{"flase_lit",        "package game\nf :: proc() -> bool { return flase }\n",  "false",       "false",    true},
		{"null_lit",         "package game\nf :: proc(p: rawptr) -> bool { return p == null }\n", "nil", "nil",  true},
	}

	for tc in cases {
		diags, _ := cs.check_odin_syntax_in_ram(tc.src, false, context.temp_allocator)
		testing.expectf(t, _diags_contain(diags, tc.expect_needle, true), "[%s] expected error containing '%s', got: %v", tc.label, tc.expect_needle, diags)

		if tc.expect_qf_sub != "" && len(diags) > 0 {
			applied_ok := false
			rechecked_ok := false
			for d in diags {
				if !strings.contains(strings.to_lower(d.message, context.temp_allocator), strings.to_lower(tc.expect_needle, context.temp_allocator)) {
					continue
				}
				qfs := cs.build_line_quick_fixes(tc.src, d.line, d.message, false, context.temp_allocator, "test.odin")
				for act in qfs {
					if act.kind == .Replace_Ident && strings.contains(act.replacement, tc.expect_qf_sub) {
						fixed_src, ok_fx := cs.apply_line_quick_fix(tc.src, act, context.temp_allocator)
						if ok_fx {
							applied_ok = true
							if tc.verify_recheck {
								after_diags, _ := cs.check_odin_syntax_in_ram(fixed_src, false, context.temp_allocator)
								rechecked_ok = !_diags_contain(after_diags, tc.expect_needle, true)
							}
							break
						}
					}
				}
				if applied_ok do break
			}
			testing.expectf(t, applied_ok, "[%s] expected Quick-Fix replacing with '%s'", tc.label, tc.expect_qf_sub)
			if tc.verify_recheck {
				testing.expectf(t, rechecked_ok, "[%s] expected typo diagnostic to clear after applying Quick Fix", tc.label)
			}
		}
	}

	// False-positive resistance: legal user identifiers & shadowed types must NOT trigger bogus typo errors
	valid_cases := [?]string{
		"package game\nf :: proc() -> int {\n\tpro := 1\n\tfro := 2\n\twhile := true\n\t_ = while\n\treturn pro + fro\n}\n",
		"package game\nimport la \"core:math/linalg\"\nf :: proc(v: la.Vector3f32) -> f32 { return v.x }\n",
		"package game\nfloat :: distinct f32\nHero :: struct { hp: float }\n",
		"package game\nf :: proc() -> string {\n\t// comment with struck retrun flase null while float\n\treturn \"struck retrun while vec3 null\"\n}\n",
	}
	for vsrc, idx in valid_cases {
		vdiags, _ := cs.check_odin_syntax_in_ram(vsrc, false, context.temp_allocator)
		testing.expectf(t, !_diags_contain(vdiags, "did you mean", true) && !_diags_contain(vdiags, "quotes", true), "valid case %d triggered false-positive typo error: %v", idx, vdiags)
	}

	// Autocomplete typo recovery: typing `My_Data :: strutc` / `fn :: prco` / `F :: bit_ste` offers real keyword!
	Ac_Probe :: struct {
		src:  string,
		want: string,
	}
	ac_probes := [?]Ac_Probe{
		{"package game\nMy_Data :: strutc", "struct"},
		{"package game\nmy_fn :: prco",     "proc"},
		{"package game\nFlags :: bit_ste",   "bit_set"},
		{"package game\nKind :: eunm",       "enum"},
		{"package game\nVal :: unino",       "union"},
	}
	for ap in ac_probes {
		items, rep_s := cs.query_autocomplete_suggestions(ap.src, len(ap.src), nil, true, false, context.temp_allocator)
		testing.expect(t, rep_s >= 0 && rep_s <= len(ap.src), "autocomplete replace_start must be valid")
		found := false
		for it in items {
			if it.label == ap.want || it.insert_text == ap.want {
				found = true
				break
			}
		}
		testing.expectf(t, found, "autocomplete must suggest '%s' for typo probe '%s'", ap.want, ap.src)
	}
}

// =============================================================================
// 2. Hostile Broken Syntax Torture Across Parser, Highlighter, Delimiters & VM
// =============================================================================
@(test)
test_adv_human_hostile_broken_syntax_never_crashes_parser_or_studio :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	deep_parens := fmt.tprintf("package p\nf :: proc() {{ x := %s1%s }}\n", strings.repeat("(", 200, context.temp_allocator), strings.repeat(")", 200, context.temp_allocator))
	hostile_inputs := [?]string{
		// Exact `tools/odin/core/odin/parser/parser.odin:938` `assert(as.op.kind == .In)` trigger:
		"package p\nf :: proc() {\n\tfor i := 0; a, b = 1, 2 {\n\t}\n}\n",
		"package p\nf :: proc() {\n\tfor ; a, b, c = 1, 2, 3 { }\n}\n",
		// Excessive recursive nesting depth
		deep_parens,
		// Unterminated literals & block comments
		"package p\nf :: proc() -> string {\n\ts := \"hello world never closed\n\treturn s\n}\n",
		"package p\nf :: proc() -> string {\n\tr := `raw never closed\n\treturn r\n}\n",
		"package p\n/* block comment /* nested still open\nMy_Data :: struct { x: f32 }\n",
		"package p\nf :: proc() { s := \"trailing\\",
		// Embedded NUL bytes + UTF-8 emoji/accents + punctuation garbage
		"package p\n// café naive 🚀\nMy_\x00Data :: strcut {\n\thp: float\n",
		":: :: := -> -> ((( [[ {{ }} ]]",
		"\xff\xfepackage p\nbad :: proc(\n",
	}

	for src, i in hostile_inputs {
		// 1. Stage-A checker (both full-file and scoped node body)
		diags_full, _ := cs.check_odin_syntax_in_ram(src, false, context.temp_allocator)
		testing.expectf(t, len(diags_full) > 0, "hostile broken input #%d must report >= 1 diagnostic, got 0", i)
		_, _ = cs.check_odin_syntax_in_ram(src, true, context.temp_allocator)

		// 2. Tokenizer + syntax highlighter spans
		ls := cs.compute_line_starts(src, context.temp_allocator)
		spans := cs.tokenize_odin_lines(src, ls, context.temp_allocator)
		for sp in spans {
			testing.expect(t, sp.line >= 1 && sp.col_end >= sp.col_start, "syntax span bounds must stay valid")
		}
		_ = cs.check_odin_delimiter_balance(src, context.temp_allocator)

		// 3. Direct AST parser & V2 lifter & VM lowering on `for ; a, b =`
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		_, _, _ = cs.parse_odin_in_arena(src, "hostile.odin", false, &arena)
		mem.dynamic_arena_destroy(&arena)

		g: engine.Visual_Graph
		_, _ = engine.vg_lift_odin_source_to_graph(&g, src, "hostile", context.temp_allocator)
		engine.vg_destroy_graph(&g)
	}

	// Verify VM compiler ALSO survives `for i := 0; a, b = 1, 2 {` inside an `Odin_Function_Node`
	{
		g_vm: engine.Visual_Graph
		defer engine.vg_destroy_graph(&g_vm)
		engine.vg_ensure_default_spaces(&g_vm)
		ev_uid := engine.vg_add_node(&g_vm, .Event_Init, {})
		fn_uid := engine.vg_add_node(&g_vm, .Odin_Function_Node, {}, "Broken_For_Node")
		if fn := engine.vg_find_node(&g_vm, fn_uid); fn != nil {
			if fn.odin_body != "" do delete(fn.odin_body)
			fn.odin_body = strings.clone("for i := 0; a, b = 1, 2 {\n\ta += 1\n}")
		}
		append(&g_vm.wires, engine.VG_Wire{from_uid = ev_uid, from_pin = 0, to_uid = fn_uid, to_pin = 0})
		prog, _ := engine.vg_vm_ensure_compiled(&g_vm)
		testing.expect(t, prog != nil, "VM compiler must cleanly fall back without crashing on partial `for` comma header")
		testing.expect(t, engine.vg_vm_program_needs_native_build(prog), "unlowerable broken Odin body must flag needs_native_build rather than pretending to execute")
	}
}

// =============================================================================
// 3. Slow Incremental Typing, Keep-Typing-After-Typo, Typo-Hammering & Ctrl+S Churn
// =============================================================================
@(test)
test_adv_slow_incremental_typing_and_typo_hammering_async_worker :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	repo_root := engine.resolve_repo_root(context.temp_allocator)
	slow_pkg_dir, _ := filepath.join({repo_root, "builds", "_test_adv_slow_pkg"}, context.temp_allocator)
	common.remove_tree(slow_pkg_dir)
	os.make_directory_all(slow_pkg_dir)
	test_file, _ := filepath.join({slow_pkg_dir, "game.odin"}, context.temp_allocator)
	_ = os.write_entire_file(test_file, transmute([]u8)string("package game\n"))

	prev_delay := cs.get_problem_check_delay_sec()
	cs.set_problem_check_delay_sec(0.15) // clamped floor is 150 ms
	defer {
		cs.set_problem_check_delay_sec(prev_delay)
		cs.set_checker_dirty_overlays(nil)
		cs.shutdown_studio()
		common.remove_tree(slow_pkg_dir)
	}

	// A. Slow incremental typing with a typo (`strutc`) AND continuing to type more lines after it!
	stages := [?]struct{ text: string, pause_after: bool, want_err: string }{
		// Slow pause mid-header while thinking
		{"package game\nPlayer :: st",                                   true,  ""},
		// Completes typo `strutc`, waits >150ms: IDE must report `struct` typo!
		{"package game\nPlayer :: strutc",                               true,  "struct"},
		// Keeps typing entire fields & a second typo (`float`, `retrun`) WITHOUT fixing `strutc` first!
		{"package game\nPlayer :: strutc {\n\thp: float\n}\nstep :: proc() -> int {\n\tretrun 1", true, "struct"},
		// Hammering backspace/retype on the SAME typo repeatedly (`strutc` -> `struct` -> `strcut` -> `struck`) + Ctrl+S force on broken code!
		{"package game\nPlayer :: strcut {\n\thp: float\n}\nstep :: proc() -> int {\n\tretrun 1\n}\n", false, ""},
		{"package game\nPlayer :: struck {\n\thp: float\n}\nstep :: proc() -> int {\n\tretrun 1\n}\n", true, "struct"},
	}

	for st, idx in stages {
		cs.submit_async_check(st.text, false, "", false, test_file)
		cs.submit_async_autocomplete_index(st.text, false, "")
		if !st.pause_after {
			// Sub-debounce burst: snapshot must stay responsive and not hang or panic
			snap_fast := cs.read_checker_snapshot(context.temp_allocator)
			testing.expect(t, utf8.valid_string(snap_fast.summary_label), "fast-typing snapshot summary must stay valid UTF-8")
			time.sleep(20 * time.Millisecond)
			continue
		}
		time.sleep(210 * time.Millisecond)
		snap, ok_s := _wait_checker_settled(10000.0)
		testing.expectf(t, ok_s, "async checker failed to settle on slow-typing stage %d (stage=%v, summary='%s')", idx, snap.stage, snap.summary_label)
		testing.expect(t, snap.stage == .Syntax_Error || snap.stage == .Syntax_OK || snap.stage == .Compiler_Error || snap.stage == .Compiler_OK, "settled stage must be terminal")
		if st.want_err != "" {
			testing.expectf(t, snap.stage == .Syntax_Error, "stage %d with typo expected Syntax_Error, got %v", idx, snap.stage)
			testing.expectf(t, _diags_contain(snap.diagnostics, st.want_err, true), "stage %d expected diag containing '%s', got %v", idx, st.want_err, snap.diagnostics)
		}
	}

	// B. Hit Ctrl+S (force_compiler_now = true) WHILE having syntax error, then hammer fast sub-debounce edits:
	// regression check that stale `req_force_stage_b` was cleared and Stage A still respects debounce cleanly!
	broken_save := "package game\nPlayer :: strutc {\n\thp: float\n}\n"
	cs.submit_async_check(broken_save, false, "", true, test_file)
	time.sleep(60 * time.Millisecond)
	snap_b, ok_b := _wait_checker_settled(10000.0)
	testing.expect(t, ok_b && snap_b.stage == .Syntax_Error, "Ctrl+S on broken code must settle promptly at Syntax_Error")

	// Rapidly hammer 15 identical/mutating typos back-and-forth while trying to remember the right type (`float` vs `vec3` vs `f32`)
	churn := [?]string{
		"package game\nPlayer :: struct { pos: float }\n",
		"package game\nPlayer :: struct { pos: vec3 }\n",
		"package game\nPlayer :: struct { pos: vec }",
		"package game\nPlayer :: struct { pos: vec3 }\n",
		"package game\nPlayer :: struct { pos: [3]float }\n",
		"package game\nPlayer :: struct { pos: [3] }",
		"package game\nPlayer :: struct { pos: float3 }\n",
	}
	for round in 0 ..< 3 {
		for s in churn {
			cs.submit_async_check(s, false, "", false, test_file)
			cs.submit_async_autocomplete_index(s, false, "")
			time.sleep(10 * time.Millisecond)
		}
		_ = round
	}

	// Immediately after final burst keystroke, Stage A MUST be in `.Pending_Syntax` (NOT bypassing debounce from old Ctrl+S!)
	cs.submit_async_check("package game\nPlayer :: struct { hp: float }\n", false, "", false, test_file)
	snap_imm := cs.read_checker_snapshot(context.temp_allocator)
	testing.expectf(t, snap_imm.stage == .Pending_Syntax || snap_imm.stage == .Syntax_Error, "immediate snapshot after Ctrl+S error recovery must respect debounce, got %v", snap_imm.stage)

	// Wait > 150ms debounce for final hammered typo to settle accurately
	time.sleep(220 * time.Millisecond)
	snap_fin, ok_fin := _wait_checker_settled(10000.0)
	testing.expect(t, ok_fin && snap_fin.stage == .Syntax_Error, "final typo after hammering must settle at Syntax_Error")
	testing.expect(t, _diags_contain(snap_fin.diagnostics, "f32", true), "final typo snapshot must report `float` -> `f32`")

	// C. Now user finally remembers valid Odin and fixes it -> Stage A & Stage B clear cleanly!
	cs.submit_async_check("package game\nPlayer :: struct {\n\thp: f32,\n\tpos: [3]f32,\n}\n", false, "", false, test_file)
	time.sleep(220 * time.Millisecond)
	snap_clean, ok_clean := _wait_checker_settled(10000.0)
	testing.expectf(t, ok_clean && (snap_clean.stage == .Syntax_OK || snap_clean.stage == .Compiler_OK), "valid fixed code must clear Syntax_Error (settled=%v, stage=%v, summary='%s', diags=%v)", ok_clean, snap_clean.stage, snap_clean.summary_label, snap_clean.diagnostics)
}

// =============================================================================
// 4. Blueprint Studio V2: Broken Tab F7 / Save Block / Save Anyway ("Call It a Day") / Vault Reopen
// =============================================================================
@(test)
test_adv_human_blueprint_v2_broken_wip_save_anyway_and_vault_reopen :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	repo_root := engine.resolve_repo_root(context.temp_allocator)
	testing.expect(t, repo_root != "", "resolve_repo_root must locate repo root")
	if repo_root == "" do return

	tmp_dir, _ := filepath.join({repo_root, "builds", "_test_adv_human_wip"}, context.temp_allocator)
	gen_shim, _ := filepath.join({repo_root, "haati", "hot_scripts", "_test_adv_human_wip_bp_mhgraph_generated.odin"}, context.temp_allocator)
	common.remove_tree(tmp_dir)
	_ = os.remove(gen_shim)
	os.make_directory_all(tmp_dir)
	defer {
		vs.shutdown_visual_script_studio()
		cs.shutdown_studio()
		_ = os.remove(gen_shim)
		common.remove_tree(tmp_dir)
	}

	bodin_abs, _ := filepath.join({tmp_dir, "_test_adv_human_wip_bp.bodin"}, context.temp_allocator)
	odin_abs,  _ := filepath.join({tmp_dir, "_test_adv_human_wip_bp.odin"}, context.temp_allocator)

	// 1. Seed a clean V2 Blueprint pair (`_test_adv_human_wip_bp.odin` + `_test_adv_human_wip_bp.bodin`) with variables & Init/Tick events
	g_init: engine.Visual_Graph
	g_init.name = strings.clone("_test_adv_human_wip_bp")
	engine.vg_ensure_default_spaces(&g_init)
	append(&g_init.variables, engine.VG_Var_Decl{name = strings.clone("speed"), pin_type = .Float, default_f32 = 8.0})
	init_uid := engine.vg_add_node(&g_init, .Event_Init, {80, 100})
	tick_uid := engine.vg_add_node(&g_init, .Event_Tick, {80, 260})
	pr_uid   := engine.vg_add_node(&g_init, .Odin_Function_Node, {320, 100}, "Init_Hero")
	if pr := engine.vg_find_node(&g_init, pr_uid); pr != nil {
		if pr.odin_body != "" do delete(pr.odin_body)
		pr.odin_body = strings.clone("st.speed = 12.0")
	}
	append(&g_init.wires, engine.VG_Wire{from_uid = init_uid, from_pin = 0, to_uid = pr_uid, to_pin = 0})
	_ = tick_uid

	out_o, out_b, saved_init := vs.save_bodin_v2_clean_pair(&g_init, bodin_abs)
	engine.vg_destroy_graph(&g_init)
	testing.expect(t, saved_init && out_o != "" && out_b != "", "initial V2 pair save must succeed")

	orig_odin_bytes, orig_o_err := os.read_entire_file(odin_abs, context.temp_allocator)
	orig_bodin_bytes, orig_b_err := os.read_entire_file(bodin_abs, context.temp_allocator)
	testing.expect(t, orig_o_err == nil && orig_b_err == nil && engine.vg_is_bodin_sidecar_bytes(orig_bodin_bytes), "saved pair must be valid .bodin sidecar layout")

	// Open both in Blueprint Studio + Code Studio
	testing.expect(t, vs.open_blueprint_in_studio(bodin_abs), "open_blueprint_in_studio must load V2 pair")
	testing.expect(t, cs.open_file_in_studio(odin_abs, 1), "open_file_in_studio must open sibling .odin")

	// Verify `ensure_active_blueprint_script_path()` NEVER overwrites V2 `.bodin` with V1 Chimera!
	ensured_path := vs.ensure_active_blueprint_script_path()
	testing.expect(t, strings.has_suffix(strings.to_lower(ensured_path, context.temp_allocator), ".odin"), "V2 ensure path must resolve to sibling .odin")
	check_b2, _ := os.read_entire_file(bodin_abs, context.temp_allocator)
	testing.expect(t, engine.vg_is_bodin_sidecar_bytes(check_b2), "ensure_active_blueprint_script_path must NEVER clobber `.bodin` sidecar with V1 Chimera")

	// 2. Human introduces partial typo inside `on_tick` + fatal top-level syntax error & hits F7 / Ctrl+S!
	//    Verify:
	//      a) F7 (`compile_in_ram_only`) MUST return false (NO false green on empty/broken graph!).
	//      b) Visual graph nodes/variables MUST remain intact (NOT wiped to empty!).
	//      c) Normal Save (`compile_and_save_v2(false)`) MUST refuse to write broken code to disk!
	fatal_broken_wip := "package scripts\n// TODO calling it a day, remember to fix types!\nMy_Draft :: struck {\n\thp: float,\n\tpos: vec3,\n\t// unfinished loop below\n\tfor i := 0; a, b = 1, 2 {\n"
	cs.upsert_open_tab_ram_text(odin_abs, fatal_broken_wip)

	testing.expect(t, !vs.compile_in_ram_only(), "F7 compile_in_ram_only MUST fail when open .odin tab has fatal syntax errors")
	live_g := vs.active_visual_graph()
	testing.expect(t, live_g != nil && len(live_g.nodes) >= 2 && len(live_g.variables) >= 1, "fatal .odin syntax error must preserve existing visual graph nodes & variables instead of wiping them")
	testing.expect(t, !vs.compile_and_save_v2(false), "Ctrl+S compile_and_save_v2(false) MUST block saving broken WIP Odin")

	// Disk MUST still be 100% untouched after blocked F7 / Ctrl+S
	disk_after_block, _ := os.read_entire_file(odin_abs, context.temp_allocator)
	testing.expect_value(t, string(disk_after_block), string(orig_odin_bytes))

	// Also verify partial-liftable syntax error (valid decl + bad statement inside body) still blocks F7 & normal Save
	partial_broken_wip := "package scripts\nState :: struct {\n\tspeed: f32,\n}\non_tick :: proc(st: ^State, dt: f32) {\n\tif dt > 0 do retrun\n}\n"
	cs.upsert_open_tab_ram_text(odin_abs, partial_broken_wip)
	testing.expect(t, !vs.compile_in_ram_only(), "F7 compile_in_ram_only MUST block partial-lifted file with Odin parser errors")
	testing.expect(t, !vs.compile_and_save_v2(false), "Ctrl+S compile_and_save_v2(false) MUST block partial-lifted file with Odin parser errors")

	// 3. WolfGuard Vault Crash/Unsaved-Exit Protection BEFORE saving ("calling it a day" without Ctrl+S):
	cs.upsert_open_tab_ram_text(odin_abs, fatal_broken_wip)
	dirty_json := cs.export_dirty_tabs_json(context.temp_allocator)
	testing.expect(t, len(dirty_json) > 0, "export_dirty_tabs_json must capture unsaved broken WIP tab")

	when ODIN_OS == .Windows || ODIN_OS == .Linux || ODIN_OS == .Darwin {
		vname := fmt.tprintf("Local\\Haati_WD_HumanWip_%d", os.get_pid())
		vh, vok := engine.wolf_guard_vault_create(vname)
		testing.expect(t, vok && vh != nil, "wolf_guard_vault_create must succeed")
		if vok && vh != nil {
			defer {
				engine.wolf_guard_vault_close(vh)
				ow.raw_shm_unlink(vname)
			}
			testing.expect(t, engine.wolf_guard_vault_write_tabs(vh, dirty_json), "wolf_guard_vault_write_tabs must persist dirty WIP JSON")

			// Simulate cold restart next session
			vs.shutdown_visual_script_studio()
			cs.shutdown_studio()

			_, recovered_tabs, rok := engine.wolf_guard_vault_read_and_consume(vname, context.temp_allocator)
			testing.expect(t, rok && len(recovered_tabs) > 0, "next-session Vault recovery must restore dirty WIP tabs")
			restored_n := cs.restore_dirty_tabs_json(recovered_tabs)
			testing.expect(t, restored_n >= 1, "restore_dirty_tabs_json must restore at least 1 dirty tab")

			rec_txt, is_open_rec := cs.get_open_tab_text(odin_abs, context.temp_allocator)
			testing.expect(t, is_open_rec && rec_txt == fatal_broken_wip, "recovered tab must match broken WIP Odin verbatim byte-for-byte")
		}
	}

	// Re-attach Blueprint Studio cleanly after simulated restart & test explicit "Save Anyway (Force)"!
	testing.expect(t, vs.open_blueprint_in_studio(bodin_abs), "reopening Blueprint Studio next session must succeed even with broken tab")
	testing.expect(t, vs.compile_and_save_v2(true), "Save Anyway (force_save = true) must allow saving broken WIP work before quitting")

	saved_wip_bytes, rerr_wip := os.read_entire_file(odin_abs, context.temp_allocator)
	saved_b2_bytes,  rerr_b2  := os.read_entire_file(bodin_abs, context.temp_allocator)
	testing.expect(t, rerr_wip == nil && string(saved_wip_bytes) == fatal_broken_wip, "Save Anyway MUST preserve broken WIP Odin verbatim on disk instead of overwriting with stale graph!")
	testing.expect(t, rerr_b2 == nil && engine.vg_is_bodin_sidecar_bytes(saved_b2_bytes), "Save Anyway must keep valid `.bodin` sidecar layout on disk")

	// 4. Reopen cleanly next day from disk ONLY (fresh studio), verify broken `.odin` + `.bodin` loads without crash, then fix typos!
	vs.shutdown_visual_script_studio()
	cs.shutdown_studio()
	testing.expect(t, vs.open_blueprint_in_studio(bodin_abs), "reopening saved broken V2 pair from disk next morning must succeed cleanly")
	testing.expect(t, cs.open_file_in_studio(odin_abs, 1), "reopening broken WIP .odin from disk must succeed cleanly")

	fixed_next_day := "package scripts\nMy_Draft :: struct {\n\thp: f32,\n\tpos: [3]f32,\n}\nState :: struct {\n\tspeed: f32,\n}\non_tick :: proc(st: ^State, dt: f32) {\n\tfor i := 0; i < 2; i += 1 {\n\t\tst.speed += dt\n\t}\n}\n"
	cs.upsert_open_tab_ram_text(odin_abs, fixed_next_day)
	testing.expect(t, vs.compile_and_save_v2(false), "after fixing typos next morning, normal compile_and_save_v2(false) must succeed")
	repaired_g := vs.active_visual_graph()
	testing.expect(t, repaired_g != nil && len(repaired_g.structs) >= 1 && len(repaired_g.variables) >= 1, "fixed next-morning .odin must lift cleanly back into Blueprint Studio structs & variables")
}
