package tests

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "haati:engine"
import intel "haati:editor/odin_intel"

@(test)
test_m1_odin_intel_document_position_context_and_locals :: proc(t: ^testing.T) {
	doc: intel.Document
	intel.document_init(&doc, "C:/virtual/test_scopes.odin", context.allocator)
	defer intel.document_destroy(&doc)

	src := `package demo

import "core:fmt"
import hapi "haati:engine/hot_api"

State :: struct {
	hp: f32,
}

alpha :: proc(self: u32, st: ^State) {
	x: int = 10
	if y := f32(3.5); y > 0 {
		x := "shadowed_str"
		_ = x
	}
	for item, idx in ([3]f32{1, 2, 3}) {
		_ = item
		_ = idx
	}
	_ = x
}

beta :: proc() {
	x: bool = true
	_ = x
}
`
	testing.expect(t, intel.document_update(&doc, src, 1), "Document update should parse cleanly")
	testing.expect_value(t, len(doc.imports), 2)
	if len(doc.imports) == 2 {
		testing.expect_value(t, doc.imports[0].alias, "fmt")
		testing.expect_value(t, doc.imports[1].alias, "hapi")
		testing.expect_value(t, doc.imports[1].collection, "haati")
	}

	// 1. Inside `alpha` inner `if` block: `x` must shadow to `"shadowed_str"`, `y` visible
	inner_marker := strings.index(src, "_ = x")
	testing.expect(t, inner_marker > 0, "Should find inner _ = x marker")
	pctx_inner, ok_pi := intel.get_position_context(&doc, inner_marker, .Completion, context.temp_allocator)
	testing.expect(t, ok_pi, "Position context inside alpha inner block should succeed")
	locals_inner := intel.collect_locals_at(&doc, &pctx_inner, context.temp_allocator)
	if lx, has_x := locals_inner["x"]; has_x {
		val_txt := intel.ast_slice(src, lx.value_expr)
		testing.expect(t, strings.contains(val_txt, "shadowed_str"), "Inner x should shadow outer int x")
	} else {
		testing.expect(t, false, "Inner shadowed x must be in scope")
	}
	_, has_y := locals_inner["y"]
	testing.expect(t, has_y, "if-init y must be in scope inside if body")

	// 2. Inside `for item, idx` body: both `item` and `idx` in scope
	for_marker := strings.index(src, "_ = item")
	pctx_for, ok_pf := intel.get_position_context(&doc, for_marker, .Completion, context.temp_allocator)
	testing.expect(t, ok_pf, "Position context inside for loop should succeed")
	locals_for := intel.collect_locals_at(&doc, &pctx_for, context.temp_allocator)
	l_item, has_item := locals_for["item"]
	l_idx, has_idx := locals_for["idx"]
	testing.expect(t, has_item && l_item.is_range_val, "for-range iterator item must be collected")
	testing.expect(t, has_idx && l_idx.is_range_key, "for-range index idx must be collected")

	// 3. Inside `beta`: `x` must be `bool`, NEVER colliding with `alpha`'s `int` or `string`!
	beta_marker := strings.last_index(src, "_ = x")
	pctx_beta, ok_pb := intel.get_position_context(&doc, beta_marker, .Completion, context.temp_allocator)
	testing.expect(t, ok_pb, "Position context inside beta should succeed")
	locals_beta := intel.collect_locals_at(&doc, &pctx_beta, context.temp_allocator)
	beta_x_type := ""
	if bx, has_bx := locals_beta["x"]; has_bx {
		beta_x_type = intel.ast_slice(src, bx.type_expr)
	}
	testing.expect_value(t, beta_x_type, "bool")

	// 4. Mid-typing broken-syntax fallback for incomplete `.` and `(`
	broken_src := `package demo
foo :: proc() {
	hot.
}
bar :: proc() {
	hot.bind_input(self, "Jump", 
}
`
	intel.document_update(&doc, broken_src, 2)
	dot_off := strings.index(broken_src, "hot.") + len("hot.")
	pctx_dot, ok_dot := intel.get_position_context(&doc, dot_off, .Completion, context.temp_allocator)
	testing.expect(t, ok_dot, "Position context on incomplete dot should succeed")
	testing.expect(t, pctx_dot.selector != nil, "Mid-typing `hot.` must recover selector receiver")
	if pctx_dot.selector != nil {
		testing.expect_value(t, intel.ast_slice(broken_src, pctx_dot.selector), "hot")
	}

	call_off := strings.index(broken_src, `"Jump", `) + len(`"Jump", `)
	pctx_call, ok_call := intel.get_position_context(&doc, call_off, .Signature_Help, context.temp_allocator)
	testing.expect(t, ok_call, "Position context on incomplete call should succeed")
	testing.expect(t, pctx_call.active_call != nil, "Mid-typing `hot.bind_input(self, \"Jump\", ` must recover active_call")
	testing.expect_value(t, pctx_call.active_call_arg_idx, 2)
}

@(test)
test_m1_odin_intel_text_diagnostics_and_overlay_format :: proc(t: ^testing.T) {
	stderr_sample := `C:/proj/player.odin:12:9: Error: Cannot assign value '"hi"' of type 'untyped string' to 'int'
	x = "hi"
	    ^~~^
	Suggestion: Use strconv.atoi
C:/proj/player.odin:25:2: Warning: Unused variable 'tmp'
	tmp := 1
	^~^
C:/proj/legacy.odin(7:3) Syntax Error: Expected ';'
`
	diags := intel.parse_odin_text_diagnostics(stderr_sample, context.temp_allocator)
	testing.expect_value(t, len(diags), 3)
	if len(diags) == 3 {
		testing.expect_value(t, diags[0].file, "C:/proj/player.odin")
		testing.expect_value(t, diags[0].line, 12)
		testing.expect_value(t, diags[0].col, 9)
		testing.expect_value(t, diags[0].end_col, 13) // col 9 + len("^~~^") 4
		testing.expect_value(t, diags[0].severity, intel.Diagnostic_Severity.Error)
		testing.expect(t, strings.contains(diags[0].message, "Suggestion: Use strconv.atoi"), "Continuation suggestion should attach")

		testing.expect_value(t, diags[1].line, 25)
		testing.expect_value(t, diags[1].col, 2)
		testing.expect_value(t, diags[1].end_col, 5)
		testing.expect_value(t, diags[1].severity, intel.Diagnostic_Severity.Warning)

		testing.expect_value(t, diags[2].file, "C:/proj/legacy.odin")
		testing.expect_value(t, diags[2].line, 7)
		testing.expect_value(t, diags[2].col, 3)
		testing.expect_value(t, diags[2].severity, intel.Diagnostic_Severity.Error)
	}

	ov_bytes := intel.format_odin_overlay_bytes([]intel.Overlay_Entry{
		{original_path = `C:/a/b.odin`, replacement_path = `C:/tmp/r "1".odin`},
	}, context.temp_allocator)
	ov_str := string(ov_bytes)
	testing.expect(t, strings.contains(ov_str, `{"Replace":{`), "Overlay must have Go/Odin Replace map")
	testing.expect(t, strings.contains(ov_str, `\"1\"`), "Overlay serializer must escape quotes without core:encoding/json")
}

@(test)
test_m1_odin_intel_real_compiler_cbor_semantics_and_overlay :: proc(t: ^testing.T) {
	eng_root := engine.engine_root(context.temp_allocator)
	if eng_root == "" {
		eng_root = engine.resolve_repo_root(context.temp_allocator)
	}
	odin_exe := engine.resolve_odin_binary(context.temp_allocator)
	testing.expect(t, odin_exe != "" && os.exists(odin_exe), "Bundled odin.exe must exist")

	tmp_dir, _ := filepath.join({eng_root, "builds", fmt.tprintf("_m1_cbor_test_%d", os.get_pid())}, context.temp_allocator)
	_ = os.make_directory_all(tmp_dir)
	defer {
		_ = os.remove_all(tmp_dir)
	}

	a_path, _ := filepath.join({tmp_dir, "a.odin"}, context.temp_allocator)
	b_path, _ := filepath.join({tmp_dir, "b.odin"}, context.temp_allocator)
	a_ram_path, _ := filepath.join({tmp_dir, "a_ram.tmp"}, context.temp_allocator)
	ov_path, _ := filepath.join({tmp_dir, "overlay.manifest"}, context.temp_allocator)
	diag_path, _ := filepath.join({tmp_dir, "diag.txt"}, context.temp_allocator)
	cbor_path, _ := filepath.join({tmp_dir, "sem.cbor"}, context.temp_allocator)

	a_disk_src := `package m1_cbor_pkg
Hero :: struct {
	hp: f32,
}
`
	// Unsaved RAM buffer overlaid via `-overlay`: includes struct layout, const, unused import,
	// inactive `when false`, cross-file call to `helper_add`, AND an intentional type error
	// to prove `-export-semantics:cbor` STILL produces ground-truth semantics with errors!
	a_ram_src := `package m1_cbor_pkg

import "core:fmt"
import "core:math"

MAX_HP :: 250

Hero :: struct {
	id:    u32,
	hp:    f32,
	flags: u64,
}

compute_hero :: proc(h: ^Hero) -> int {
	when false {
		_ = math.sin(f32(1.0))
	}
	_ = fmt.tprintf("")
	res := helper_add(int(h.id), MAX_HP)
	bad: int = "intentional_overlay_error"
	_ = bad
	return res
}
`
	b_src := `package m1_cbor_pkg

helper_add :: proc(a, b: int) -> int {
	return a + b
}
`
	testing.expect(t, os.write_entire_file(a_path, transmute([]u8)a_disk_src) == nil, "Write a.odin")
	testing.expect(t, os.write_entire_file(b_path, transmute([]u8)b_src) == nil, "Write b.odin")
	testing.expect(t, os.write_entire_file(a_ram_path, transmute([]u8)a_ram_src) == nil, "Write a_ram.tmp")

	a_norm, _ := strings.replace_all(a_path, "\\", "/", context.temp_allocator)
	a_ram_norm, _ := strings.replace_all(a_ram_path, "\\", "/", context.temp_allocator)
	ov_bytes := intel.format_odin_overlay_bytes([]intel.Overlay_Entry{
		{original_path = a_norm, replacement_path = a_ram_norm},
	}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(ov_path, ov_bytes) == nil, "Write overlay manifest")

	cmd := []string{
		odin_exe,
		"check",
		tmp_dir,
		"-no-entry-point",
		"-error-pos-style:unix",
		"-max-error-count:1000",
		fmt.tprintf("-overlay:%s", ov_path),
		"-export-semantics:cbor",
		fmt.tprintf("-export-semantics-file:%s", cbor_path),
	}
	p_h, started := engine.bg_process_start_to_file(eng_root, cmd, nil, diag_path, true)
	testing.expect(t, started, "odin check process must start")
	exited, exit_code := engine.bg_process_wait(&p_h, 20000)
	testing.expect(t, exited, "odin check must finish within timeout")
	testing.expect(t, exit_code != 0, "Overlay type error must yield non-zero exit code")

	// 1. Plain-text diagnostics parser catches the overlaid RAM error at the original file path
	diag_raw, derr := os.read_entire_file(diag_path, context.temp_allocator)
	testing.expect(t, derr == nil, "diag.txt should exist")
	diags := intel.parse_odin_text_diagnostics(string(diag_raw), context.temp_allocator)
	testing.expect(t, len(diags) >= 1, "Must parse at least one compiler diagnostic")
	if len(diags) >= 1 {
		testing.expect(t, strings.has_suffix(diags[0].file, "a.odin"), "Overlay error must map to original a.odin")
		testing.expect(t, diags[0].end_col > diags[0].col, "Caret span must widen end_col")
	}

	// 2. Binary CBOR semantics store loads cleanly with zero JSON
	cbor_bytes, cerr := os.read_entire_file(cbor_path, context.temp_allocator)
	testing.expect(t, cerr == nil && len(cbor_bytes) > 0, "sem.cbor must be emitted even with type errors")

	store: intel.Semantics_Store
	intel.semantics_store_init(&store, context.allocator)
	defer intel.semantics_store_destroy(&store)

	doc_vers := make(map[string]u64, 2, context.temp_allocator)
	doc_vers[intel.canonical_path_key(a_path, context.temp_allocator)] = 1
	loaded, load_ok := intel.semantics_store_load_cbor(&store, cbor_bytes, doc_vers)
	testing.expect(t, load_ok && loaded >= 2, "CBOR must load both a.odin and b.odin")

	// 3. Struct layout (`size`, `align`, field byte offsets) on `Hero`
	hero_off := strings.index(a_ram_src, "Hero :: struct")
	ent_hero, _, ok_hero := intel.semantics_entity_at(&store, a_path, a_ram_src, hero_off, context.temp_allocator)
	testing.expect(t, ok_hero, "Hero entity must resolve from CBOR")
	testing.expect_value(t, ent_hero.name, "Hero")
	testing.expect_value(t, ent_hero.size, 16)
	testing.expect_value(t, ent_hero.align, 8)
	testing.expect_value(t, len(ent_hero.fields), 3)
	if len(ent_hero.fields) == 3 {
		testing.expect_value(t, ent_hero.fields[0].name, "id")
		testing.expect_value(t, ent_hero.fields[0].offset, 0)
		testing.expect_value(t, ent_hero.fields[1].name, "hp")
		testing.expect_value(t, ent_hero.fields[1].offset, 4)
		testing.expect_value(t, ent_hero.fields[2].name, "flags")
		testing.expect_value(t, ent_hero.fields[2].offset, 8)
	}

	// 4. Cross-file Go-to-Definition on `helper_add` inside `a.odin` -> `b.odin`
	call_off := strings.index(a_ram_src, "helper_add(")
	ent_call, _, ok_call := intel.semantics_entity_at(&store, a_path, a_ram_src, call_off, context.temp_allocator)
	testing.expect(t, ok_call, "helper_add call must resolve via CBOR")
	testing.expect(t, strings.has_suffix(strings.to_lower(ent_call.def_file, context.temp_allocator), "b.odin"), "helper_add def_file must point to b.odin")

	// 5. Cross-file References on `helper_add` must find BOTH def in `b.odin` and use in `a.odin`
	refs := intel.semantics_find_references(&store, ent_call.def_file, ent_call.def_offset, context.temp_allocator)
	testing.expect(t, len(refs) >= 2, "Must find both definition in b.odin and call site in a.odin")

	// 6. Inactive `when false` range must be reported by compiler CBOR
	inactive := intel.semantics_inactive_ranges(&store, a_path, context.temp_allocator)
	testing.expect(t, len(inactive) >= 1, "Untaken `when false` branch must appear in inactive ranges")

	// 7. Unused imports respects `math` referenced inside untaken `when false` branch!
	doc_a: intel.Document
	intel.document_init(&doc_a, a_path, context.allocator)
	defer intel.document_destroy(&doc_a)
	intel.document_update(&doc_a, a_ram_src, 1)
	unused_imps, avail := intel.semantics_unused_imports(&store, &doc_a, context.temp_allocator)
	testing.expect(t, avail, "semantics_unused_imports should be available")
	testing.expect_value(t, len(unused_imps), 0)
}
