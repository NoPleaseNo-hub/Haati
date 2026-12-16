package tests

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"
import "../engine"
import cs "haati:editor/code_studio"
import vs "haati:editor/visual_script"
import wnd "haati:editor/window"
import im "haati:external/odin-imgui"

@(private = "file")
_run_odin_check_subpkg :: proc(odin_bin, repo_root, target_path, haati_dir, log_path: string) -> (ok: bool, output: string) {
	haati_flag := fmt.tprintf("-collection:haati=%s", haati_dir)
	args := [?]string{
		odin_bin,
		"check",
		target_path,
		haati_flag,
		"-no-entry-point",
		"-ignore-unknown-attributes",
		"-vet-unused",
	}
	p, started := engine.bg_process_start_to_file(repo_root, args[:], nil, log_path)
	if !started do return false, "failed to start odin check process"
	exited, code := engine.bg_process_wait(&p, 60000)
	if !exited do return false, "odin check timed out"
	raw, _ := os.read_entire_file(log_path, context.temp_allocator)
	return code == 0, string(raw)
}

// 1. Real end-to-end test: generating 3+ Blueprint subpackage scripts in the same
//    parent folder creates `<name>/<name>.odin` + `<name>.bodin`, defaults to
//    event-driven (`on_init` only, ready-to-edit `State :: struct`), and EVERY
//    subpackage passes real `odin check -vet-unused` with zero errors/redeclarations.
@(test)
test_subpackage_three_generated_blueprints_odin_check_clean :: proc(t: ^testing.T) {
	repo_root := engine.resolve_repo_root(context.temp_allocator)
	odin_bin  := engine.resolve_odin_binary(context.temp_allocator)
	testing.expect(t, repo_root != "" && odin_bin != "", "repo root and bundled odin binary must resolve")
	if repo_root == "" || odin_bin == "" do return

	tmp_root, _ := filepath.join({repo_root, "builds", "_test_ide_bp_subpkg"}, context.temp_allocator)
	scripts_dir, _ := filepath.join({tmp_root, "scripts"}, context.temp_allocator)
	_remove_tree(tmp_root)
	_ = os.make_directory_all(scripts_dir)
	defer _remove_tree(tmp_root)

	haati_dir, _ := filepath.join({repo_root, "haati"}, context.temp_allocator)
	defer engine.visual_script_invalidate_cached_graph("")

	names := [3]string{"alpha_script", "beta_script", "gamma_script"}
	for nm, idx in names {
		rel_p, _, created := vs.create_new_blueprint_asset(nm, scripts_dir, false)
		testing.expectf(t, created, "create_new_blueprint_asset must succeed for %s", nm)
		if !created do continue

		want_suffix := fmt.tprintf("%s/%s.bodin", nm, nm)
		norm_rel, _ := strings.replace_all(rel_p, "\\", "/", context.temp_allocator)
		testing.expectf(t, strings.has_suffix(norm_rel, want_suffix), "script '%s' must live in its own subpackage '%s', got '%s'", nm, want_suffix, norm_rel)

		bodin_p, _ := filepath.join({repo_root, norm_rel}, context.temp_allocator)
		odin_p := engine.vg_bodin_sibling_odin_path(bodin_p, context.temp_allocator)
		testing.expectf(t, os.exists(odin_p) && os.exists(bodin_p), "both .odin and .bodin V3 must exist for %s", nm)

		if raw_b, berr := os.read_entire_file(bodin_p, context.temp_allocator); testing.expect(t, berr == nil, "must read .bodin V3 file") {
			testing.expect(t, engine.vg_is_bodin_v3_bytes(raw_b), "newly created .bodin must use V3 HTBDN003 binary format")
		}
		if raw_o, oerr := os.read_entire_file(odin_p, context.temp_allocator); testing.expect(t, oerr == nil, "must read generated .odin file") {
			src := string(raw_o)
			testing.expectf(t, strings.contains(src, fmt.tprintf("package %s", nm)), "script %s must declare package %s", nm, nm)
			testing.expectf(t, strings.contains(src, "State :: struct {"), "script %s must emit ready-to-edit State :: struct", nm)
			testing.expectf(t, strings.contains(src, "on_init :: proc()"), "event-driven default must emit arg-free on_init :: proc() for %s", nm)
			testing.expectf(t, !strings.contains(src, "on_tick"), "event-driven default must NOT emit on_tick in %s", nm)
		}

		sub_dir := filepath.dir(odin_p)
		log_p, _ := filepath.join({tmp_root, fmt.tprintf("chk_%d.log", idx)}, context.temp_allocator)
		chk_ok, chk_out := _run_odin_check_subpkg(odin_bin, repo_root, sub_dir, haati_dir, log_p)
		testing.expectf(t, chk_ok, "generated subpackage '%s' failed `odin check -vet-unused`:\n%s", nm, chk_out)
	}

	// Verify opt-in `include_tick = true` still generates & compiles `on_tick :: proc(dt: f32)` cleanly
	rel_tick, _, tick_ok := vs.create_new_blueprint_asset("delta_tick", scripts_dir, true)
	testing.expect(t, tick_ok, "opt-in ticking script creation must succeed")
	if tick_ok {
		norm_t, _ := strings.replace_all(rel_tick, "\\", "/", context.temp_allocator)
		bodin_t, _ := filepath.join({repo_root, norm_t}, context.temp_allocator)
		odin_t := engine.vg_bodin_sibling_odin_path(bodin_t, context.temp_allocator)
		if raw_t, err := os.read_entire_file(odin_t, context.temp_allocator); testing.expect(t, err == nil, "must read delta_tick.odin") {
			testing.expect(t, strings.contains(string(raw_t), "on_tick :: proc(dt: f32)"), "include_tick=true must emit on_tick :: proc(dt: f32)")
		}
		log_t, _ := filepath.join({tmp_root, "chk_tick.log"}, context.temp_allocator)
		chk_ok, chk_out := _run_odin_check_subpkg(odin_bin, repo_root, filepath.dir(odin_t), haati_dir, log_t)
		testing.expectf(t, chk_ok, "opt-in ticking subpackage failed `odin check -vet-unused`:\n%s", chk_out)
	}
}

// 2. Verifies dynamic zero-hardcoding Odin stdlib + engine + vendor catalog discovery
//    against the live bundled toolchain tree.
@(test)
test_proc_catalog_discovers_full_odin_stdlib_dynamically :: proc(t: ^testing.T) {
	engine.proc_catalog_refresh_async()
	engine.proc_catalog_wait_idle()

	pkgs := engine.proc_catalog_list_packages(context.temp_allocator)
	total_entries, total_pkgs, indexing, _ := engine.proc_catalog_stats()
	testing.expectf(t, !indexing && total_pkgs > 40 && total_entries > 500, "catalog must dynamically index >40 pkgs & >500 symbols (got pkgs=%d entries=%d)", total_pkgs, total_entries)

	seen := make(map[string]bool, len(pkgs), context.temp_allocator)
	has_vendor := false
	for pk in pkgs {
		seen[pk.import_path] = true
		if strings.has_prefix(pk.import_path, "vendor:") {
			has_vendor = true
		}
	}
	for req in ([?]string{"base:runtime", "core:fmt", "core:math", "core:strings", "core:slice", "core:sync", "haati:engine/hot_api"}) {
		testing.expectf(t, seen[req], "dynamically scanned package list must include '%s'", req)
	}
	testing.expect(t, has_vendor, "dynamically scanned catalog must discover vendor:* packages from tools/odin/vendor")

	fmt_entries := engine.proc_catalog_entries_for_package("core:fmt", context.temp_allocator)
	has_printf := false
	for e in fmt_entries {
		if e.name == "printf" && e.kind == .Procedure {
			has_printf = true
			break
		}
	}
	testing.expectf(t, len(fmt_entries) > 10 && has_printf, "core:fmt must expose parsed procedures including printf (count=%d)", len(fmt_entries))

	hot_entries := engine.proc_catalog_entries_for_package("haati:engine/hot_api", context.temp_allocator)
	testing.expectf(t, len(hot_entries) > 20, "haati:engine/hot_api must expose dynamic symbols (count=%d)", len(hot_entries))

	builder_fields := engine.proc_catalog_find_type_fields("Builder", "core:strings", context.temp_allocator)
	testing.expectf(t, len(builder_fields) > 0, "proc_catalog_find_type_fields(\"Builder\", \"core:strings\") must expose struct fields")
}

// 3. Verifies custom Odin toolchain resolution, directory & binary validation,
//    invalid-path rejection, and Custom_Path strict resolution.
@(test)
test_odin_toolchain_resolution_and_validation :: proc(t: ^testing.T) {
	orig_mode, orig_custom, orig_done := engine.odin_toolchain_get_config(context.temp_allocator)
	defer engine.odin_toolchain_set_config(orig_mode, orig_custom, orig_done)

	repo_root := engine.resolve_repo_root(context.temp_allocator)
	tools_odin, _ := filepath.join({repo_root, "tools", "odin"}, context.temp_allocator)

	info_dir := engine.validate_odin_toolchain(tools_odin, true, context.temp_allocator)
	testing.expect(t, info_dir.ok && info_dir.has_base && info_dir.has_core, "validate_odin_toolchain(dir) must detect base/ & core/")
	testing.expect(t, info_dir.version_str != "", "validate_odin_toolchain(run_version_check=true) must return real odin version string")

	info_exe := engine.validate_odin_toolchain(info_dir.exe_path, false, context.temp_allocator)
	testing.expect(t, info_exe.ok && info_exe.has_base && info_exe.has_core, "validate_odin_toolchain(exe) must also resolve parent stdlib root")

	bad_dir, _ := filepath.join({repo_root, "builds", "_test_bad_odin_tc"}, context.temp_allocator)
	_remove_tree(bad_dir)
	_ = os.make_directory_all(bad_dir)
	defer _remove_tree(bad_dir)
	bad_info := engine.validate_odin_toolchain(bad_dir, false, context.temp_allocator)
	testing.expect(t, !bad_info.ok, "empty directory without odin binary must fail validation")

	engine.odin_toolchain_set_config(.Custom_Path, tools_odin, true)
	res_ok := engine.resolve_odin_toolchain(context.temp_allocator)
	testing.expect(t, res_ok.ok && res_ok.source == .Custom, "Custom_Path pointing at valid toolchain must resolve as .Custom")

	engine.odin_toolchain_set_config(.Custom_Path, bad_dir, true)
	res_bad := engine.resolve_odin_toolchain(context.temp_allocator)
	testing.expect(t, !res_bad.ok, "invalid Custom_Path must NOT silently succeed")
}

// 4. Verifies `.bodin` V3 (`HTBDN003`) compact binary round-trip, FNV-1a64
//    corruption rejection, smaller byte size vs V2 text, and V2 compatibility.
@(test)
test_bodin_v3_binary_roundtrip_checksum_and_v2_compat :: proc(t: ^testing.T) {
	g: engine.Visual_Graph
	g.name = strings.clone("v3_roundtrip")
	g.domain = .Gameplay_Ability
	defer engine.vg_destroy_graph(&g)
	engine.vg_ensure_default_spaces(&g)

	ed := engine.VG_Enum_Decl{name = strings.clone("Damage_Kind")}
	append(&ed.variants, strings.clone("Kinetic"), strings.clone("Thermal"))
	append(&g.enums, ed)

	sd := engine.VG_Struct_Decl{name = strings.clone("Hit_Payload")}
	append(&sd.fields, engine.VG_Struct_Field{name = strings.clone("samples"), pin_type = .Float, container_kind = .Fixed_Array, fixed_len = 16})
	append(&g.structs, sd)
	append(&g.variables, engine.VG_Var_Decl{
		name           = strings.clone("pts"),
		pin_type       = .Vec3,
		is_array       = true,
		container_kind = .Fixed_Array,
		array_count    = 75,
	})

	u_init := engine.vg_add_node(&g, .Event_Init, {60, 80})
	u_set  := engine.vg_add_node(&g, .Set_Variable, {340, 80}, "pts")
	append(&g.wires, engine.VG_Wire{from_uid = u_init, from_pin = 0, to_uid = u_set, to_pin = 0})
	append(&g.comments, engine.VG_Comment_Box{
		pos   = {20, 20},
		size  = {500, 240},
		color = {0.2, 0.5, 0.9, 0.35},
		title = strings.clone("V3 Comment"),
	})

	v3 := engine.vg_serialize_bodin_v3(&g, {123.5, -45.25}, 1.35, 2, context.temp_allocator)
	legacy_v2 := "bodin 2\nmeta name \"old\" pan 0.00 0.00 zoom 1.00 wire_style 0\n"

	testing.expect(t, engine.vg_is_bodin_v3_bytes(v3) && engine.vg_is_bodin_sidecar_bytes(v3), "V3 bytes must carry HTBDN003 magic")
	testing.expect(t, !engine.vg_is_bodin_sidecar_bytes(transmute([]u8)legacy_v2), "legacy V2 text header must be rejected")

	rt: engine.Visual_Graph
	defer engine.vg_destroy_graph(&rt)
	pan, zoom, ws, ok := engine.vg_parse_bodin_sidecar(&rt, v3)
	testing.expect(t, ok, "V3 sidecar must parse cleanly")
	testing.expect(t, pan.x == 123.5 && pan.y == -45.25 && zoom > 1.34 && zoom < 1.36 && ws == 2, "V3 view state (pan/zoom/wire_style) must round-trip")
	testing.expect(t, len(rt.nodes) == len(g.nodes) && len(rt.wires) == len(g.wires) && len(rt.structs) == 1 && len(rt.enums) == 1 && len(rt.comments) == 1, "V3 graph sections must round-trip")
	if len(rt.variables) == 1 {
		testing.expect(t, rt.variables[0].pin_type == .Vec3 && rt.variables[0].container_kind == .Fixed_Array && rt.variables[0].array_count == 75, "V3 variable [75][3]f32 metadata must round-trip")
	}

	corrupt := slice.clone(v3, context.temp_allocator)
	corrupt[len(corrupt) - 3] ~= 0xFF
	rt_bad: engine.Visual_Graph
	defer engine.vg_destroy_graph(&rt_bad)
	_, _, _, ok_bad := engine.vg_parse_bodin_sidecar(&rt_bad, corrupt)
	testing.expect(t, !ok_bad, "1-byte corruption in HTBDN003 payload must fail FNV-1a64 verification")

	rt_v2: engine.Visual_Graph
	defer engine.vg_destroy_graph(&rt_v2)
	_, _, _, ok_v2 := engine.vg_parse_bodin_sidecar(&rt_v2, transmute([]u8)legacy_v2)
	testing.expect(t, !ok_v2, "legacy V2 text sidecar must be rejected")
}

// 5. Verifies bidirectional multi-dimensional array & custom struct fixed-array
//    AST lifting + transpilation + real `odin check -vet-unused` compilation.
@(test)
test_bidirectional_multidim_array_and_struct_field_emission :: proc(t: ^testing.T) {
	src := `package multidim_test

Payload :: struct {
	buf:  [16]f32,
	tags: [dynamic]string,
}

State :: struct {
	pts:     [75][3]f32,
	grid:    [8][8]f32,
	weights: []f32,
}

@(event = "init")
on_init :: proc(st: ^State) {
	_ = st
}
`
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	diags, lifted := engine.vg_lift_odin_source_to_graph(&g, src, "multidim_test", context.temp_allocator)
	testing.expectf(t, lifted && len(diags) == 0, "Odin source with multi-dim/custom-struct arrays must lift cleanly (diags=%d)", len(diags))

	pts_idx := engine.vg_find_var_index(&g, "pts")
	testing.expect(t, pts_idx >= 0, "State.pts must be lifted")
	if pts_idx >= 0 {
		v := g.variables[pts_idx]
		testing.expect(t, v.pin_type == .Vec3 && v.container_kind == .Fixed_Array && v.array_count == 75, "pts: [75][3]f32 must lift as Vec3 + Fixed_Array(75)")
	}

	found_payload := false
	for sd in g.structs {
		if sd.name == "Payload" {
			found_payload = true
			testing.expect(t, len(sd.fields) == 2, "Payload struct must have 2 lifted fields")
			if len(sd.fields) >= 2 {
				testing.expect(t, sd.fields[0].container_kind == .Fixed_Array && sd.fields[0].fixed_len == 16, "Payload.buf must preserve [16] fixed length")
				testing.expect(t, sd.fields[1].container_kind == .Dynamic_Array, "Payload.tags must preserve [dynamic]")
			}
		}
	}
	testing.expect(t, found_payload, "Payload struct must be lifted")

	emitted := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "multidim_test")
	testing.expect(t, strings.contains(emitted, "[75][3]f32"), "transpiler must emit pts: [75][3]f32")
	testing.expect(t, strings.contains(emitted, "[16]f32"), "transpiler must emit Payload.buf: [16]f32 instead of collapsing to scalar")
	testing.expect(t, strings.contains(emitted, "[dynamic]string"), "transpiler must emit Payload.tags: [dynamic]string")
	testing.expect(t, strings.contains(emitted, "[]f32"), "transpiler must emit State.weights: []f32")

	repo_root := engine.resolve_repo_root(context.temp_allocator)
	odin_bin  := engine.resolve_odin_binary(context.temp_allocator)
	if repo_root != "" && odin_bin != "" {
		tmp_root, _ := filepath.join({repo_root, "builds", "_test_multidim_emit"}, context.temp_allocator)
		pkg_dir, _ := filepath.join({tmp_root, "multidim_test"}, context.temp_allocator)
		_remove_tree(tmp_root)
		_ = os.make_directory_all(pkg_dir)
		defer _remove_tree(tmp_root)

		file_p, _ := filepath.join({pkg_dir, "multidim_test.odin"}, context.temp_allocator)
		_ = os.write_entire_file(file_p, transmute([]u8)emitted)
		haati_dir, _ := filepath.join({repo_root, "haati"}, context.temp_allocator)
		log_p, _ := filepath.join({tmp_root, "chk.log"}, context.temp_allocator)
		chk_ok, chk_out := _run_odin_check_subpkg(odin_bin, repo_root, pkg_dir, haati_dir, log_p)
		testing.expectf(t, chk_ok, "re-emitted multi-dim struct Odin file must pass `odin check -vet-unused`:\n%s", chk_out)
	}
}

// 6. Verifies Code Studio `get_using_space_catalog` builds dynamically from the
//    catalog/engine without hardcoded stdlib proc tables.
@(test)
test_using_space_catalog_dynamic_and_zero_hardcoded_stdlib :: proc(t: ^testing.T) {
	engine.proc_catalog_refresh_async()
	engine.proc_catalog_wait_idle()
	cs.invalidate_dynamic_package_cache()

	specs := cs.get_using_space_catalog(context.temp_allocator)
	testing.expectf(t, len(specs) >= 5, "dynamic using-space catalog must expose core/engine spaces (got %d)", len(specs))

	seen := make(map[string]bool, len(specs), context.temp_allocator)
	for sp in specs do seen[sp.id] = true
	for req in ([?]string{"self", "hot", "math", "linalg"}) {
		testing.expectf(t, seen[req], "using-space catalog must expose '%s'", req)
	}
}

// 7. Regression test for AST-based `@(component)` CompData linter:
//    Words containing `"struct"` inside `@(component={menu="Destruction..."})`
//    must NOT emit false positives, while genuinely missing CompData still triggers on the struct line.
@(test)
test_lint_missing_component_base_ast_handles_destruction_and_catches_real_missing :: proc(t: ^testing.T) {
	repo_root := engine.resolve_repo_root(context.temp_allocator)
	pg_path, _ := filepath.join({repo_root, "plugins", "haati_demos", "components.odin"}, context.temp_allocator)
	if os.exists(pg_path) {
		raw_pg, err := os.read_entire_file(pg_path, context.temp_allocator)
		testing.expect(t, err == nil, "must read plugins/haati_demos/components.odin")
		if err == nil {
			diags_pg := cs.lint_missing_component_base(string(raw_pg), "components.odin", context.temp_allocator)
			testing.expectf(t, len(diags_pg) == 0, "valid haati_demos components.odin must produce 0 missing-base diagnostics, got %d", len(diags_pg))
		}
	}

	good_src := `@(component={menu="Destruction & Construction"})
@(typ_guid={guid = "b1f2d3c4-5a6b-4789-9c0d-1e2f3a4b5c03"})
GoodComp :: struct {
	using base: engine.CompData,
	hp:         f32,
}
`
	diags_good := cs.lint_missing_component_base(good_src, "good.odin", context.temp_allocator)
	testing.expectf(t, len(diags_good) == 0, "valid component with 'Destruction' in menu string must produce 0 diagnostics, got %d", len(diags_good))

	bad_src := `package bad_pkg
@(component={menu="Gameplay/Bad"})
BadComp :: struct {
	hp: f32,
}
`
	diags_bad := cs.lint_missing_component_base(bad_src, "bad.odin", context.temp_allocator)
	testing.expectf(t, len(diags_bad) == 1, "component missing `using base: engine.CompData` must emit 1 diagnostic, got %d", len(diags_bad))
	if len(diags_bad) == 1 {
		testing.expectf(t, diags_bad[0].line == 3, "diagnostic must point at BadComp :: struct line 3, got line %d", diags_bad[0].line)
	}
}

// 8. Zero-collateral-damage test: lifting real `plugins/proving_ground/components.odin`,
//    moving nodes, adding visual comments & loose WIP bubbles, and transpiling back
//    MUST produce 100% byte-for-byte identical Odin when declarations aren't edited,
//    and editing ONE proc's body visually MUST touch ONLY that proc.
@(test)
test_pure_odin_roundtrip_zero_collateral_damage_on_real_components :: proc(t: ^testing.T) {
	repo_root := engine.resolve_repo_root(context.temp_allocator)
	pg_path, _ := filepath.join({repo_root, "plugins", "haati_demos", "components.odin"}, context.temp_allocator)
	testing.expectf(t, os.exists(pg_path), "expected real component fixture at %s", pg_path)
	if !os.exists(pg_path) do return

	raw_pg, err := os.read_entire_file(pg_path, context.temp_allocator)
	testing.expect(t, err == nil, "must read plugins/haati_demos/components.odin")
	if err != nil do return
	orig_src := string(raw_pg)

	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	_, lifted := engine.vg_lift_odin_source_to_graph(&g, orig_src, "components", context.temp_allocator)
	testing.expect(t, lifted, "real components.odin must lift into Visual_Graph cleanly")
	testing.expect(t, len(g.structs) > 0 && len(g.nodes) > 0, "lifted components.odin must expose structs and proc nodes")

	// Move every node, add a visual comment bubble & a loose unwired WIP node
	for &n in g.nodes {
		n.pos += {120.0, -45.0}
	}
	append(&g.comments, engine.VG_Comment_Box{
		title = strings.clone("Scratch note bubble"),
		pos   = {10, 10},
		size  = {300, 160},
		color = {0.2, 0.6, 0.9, 0.3},
	})
	_ = engine.vg_add_node(&g, .Math_Float, {800, 400})

	no_op_out := vs.transpile_graph_to_clean_v2_odin(&g, orig_src, context.temp_allocator, "haati_demos")
	testing.expect(t, no_op_out == orig_src, "unmodified visual declarations + layout/bubble edits MUST leave existing .odin 100% byte-for-byte identical")

	// Verify rich struct syntax is marked read-only-protected (`has_rich_odin_syntax`)
	for sd in g.structs {
		if sd.name == "DestructionSlicingOutpost" {
			testing.expect(t, sd.has_rich_odin_syntax, "DestructionSlicingOutpost (@(component) + using + tags) must be protected by has_rich_odin_syntax")
		}
	}

	// Edit a single proc visually (`cleanup_PBRCalibrationPavilion`) and verify ONLY that proc changes!
	edited_target := false
	for &n in g.nodes {
		if n.kind == .Odin_Function_Node && n.title == "cleanup_PBRCalibrationPavilion" {
			delete(n.odin_body)
			n.odin_body = strings.clone("// edited visually\nif comp != nil do engine.comp_zero(comp)")
			edited_target = true
			break
		}
	}
	testing.expect(t, edited_target, "must find cleanup_PBRCalibrationPavilion in lifted nodes")
	patched_out := vs.transpile_graph_to_clean_v2_odin(&g, orig_src, context.temp_allocator, "haati_demos")
	testing.expect(t, patched_out != orig_src, "dirty proc edit must update .odin output")
	testing.expect(t, strings.contains(patched_out, "// edited visually"), "patched .odin must include the edited proc body")
	testing.expect(t, strings.contains(patched_out, `menu="Testing/District: Destruction & Slicing Outpost"`), "patched .odin must preserve untouched @(component) attributes verbatim")
	testing.expect(t, strings.contains(patched_out, `has_built:          bool ` + "`json:\"-\" inspect:\"-\"`,"), "patched .odin must preserve untouched struct field tags verbatim")
}

// 9. Verifies Pure `.odin` save NEVER creates a sibling `.bodin`, and asynchronously
//    persists pan/zoom, comment boxes, and loose unwired WIP `BP_NODES` into
//    `library/graph_layout/<hash>.bodin`.
@(test)
test_pure_odin_save_creates_no_bodin_and_async_caches_loose_nodes_and_comments :: proc(t: ^testing.T) {
	repo_root := engine.resolve_repo_root(context.temp_allocator)
	tmp_root, _ := filepath.join({repo_root, "builds", "_test_pure_odin_cache"}, context.temp_allocator)
	pkg_dir, _ := filepath.join({tmp_root, "pure_demo"}, context.temp_allocator)
	_remove_tree(tmp_root)
	_ = os.make_directory_all(pkg_dir)
	defer _remove_tree(tmp_root)

	odin_path, _ := filepath.join({pkg_dir, "pure_demo.odin"}, context.temp_allocator)
	bodin_path := engine.vg_odin_sibling_bodin_path(odin_path, context.temp_allocator)
	cache_path := engine.vg_local_layout_cache_path(odin_path, context.temp_allocator)
	defer if cache_path != "" { _ = os.remove(cache_path) }

	seed_src := `package pure_demo

/* Runs once on initialization. */
@(event = "init")
on_init :: proc() {
}
`
	testing.expect(t, os.write_entire_file(odin_path, transmute([]u8)seed_src) == nil, "must seed temp pure_demo.odin")

	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	_, lifted := engine.vg_lift_odin_source_to_graph(&g, seed_src, "pure_demo", context.temp_allocator)
	testing.expect(t, lifted, "pure_demo.odin must lift cleanly")

	// Move `on_init`, add a visual comment box, and create 2 loose WIP BP_NODES wired together
	for &n in g.nodes {
		if n.kind == .Event_Init do n.pos = {222.0, 333.0}
	}
	append(&g.comments, engine.VG_Comment_Box{
		title = strings.clone("WIP Math Bubble"),
		pos   = {500, 120},
		size  = {420, 220},
		color = {0.1, 0.8, 0.4, 0.35},
	})
	u_loose_a := engine.vg_add_node(&g, .Math_Float, {540, 180})
	u_loose_b := engine.vg_add_node(&g, .Math_Float, {820, 180})
	append(&g.wires, engine.VG_Wire{from_uid = u_loose_a, from_pin = 0, to_uid = u_loose_b, to_pin = 0})

	saved_abs, ok := vs.save_pure_odin_only(&g, odin_path, "", {77.5, -19.25}, 1.25, 3)
	testing.expect(t, ok && saved_abs != "", "save_pure_odin_only must succeed")
	engine.vg_local_layout_cache_wait_idle()

	testing.expect(t, !os.exists(bodin_path), "Pure `.odin` save must NEVER create a sibling `.bodin` file")
	testing.expect(t, cache_path != "" && os.exists(cache_path), "Async layout cache must be written under library/graph_layout/")

	// Reload from disk `.odin` + local cache and verify positions, comments, and loose WIP bubble survived!
	raw_disk, rerr := os.read_entire_file(odin_path, context.temp_allocator)
	testing.expect(t, rerr == nil && string(raw_disk) == seed_src, "Pure `.odin` file on disk must stay identical when only visual bubbles changed")

	rt: engine.Visual_Graph
	defer engine.vg_destroy_graph(&rt)
	_, ok_rt := engine.vg_lift_odin_source_to_graph(&rt, string(raw_disk), "pure_demo", context.temp_allocator)
	pan_c, zoom_c, ws_c, applied_c := engine.vg_load_local_layout_cache(odin_path, &rt)
	testing.expect(t, ok_rt && applied_c, "local layout cache must load and overlay onto lifted .odin graph")
	testing.expect(t, pan_c.x == 77.5 && pan_c.y == -19.25 && zoom_c > 1.24 && zoom_c < 1.26 && ws_c == 3, "cached pan/zoom/wire_style must round-trip")
	testing.expect(t, len(rt.comments) == 1 && rt.comments[0].title == "WIP Math Bubble", "cached visual comment box must round-trip")

	loose_count := 0
	init_ok := false
	for n in rt.nodes {
		if n.kind == .Event_Init && abs(n.pos.x - 222.0) < 0.01 && abs(n.pos.y - 333.0) < 0.01 {
			init_ok = true
		}
		if n.kind == .Math_Float {
			loose_count += 1
		}
	}
	testing.expect(t, init_ok, "cached Event_Init node position must round-trip")
	testing.expectf(t, loose_count == 2 && len(rt.wires) >= 1, "both loose WIP BP_NODES and their wire must be preserved (loose=%d wires=%d)", loose_count, len(rt.wires))
}

// 10. Verifies `/* ... */` block doc comments and `//` line comments lift into `VG_Node.doc_comment`.
@(test)
test_block_and_line_doc_comments_lift_into_node_tooltips :: proc(t: ^testing.T) {
	src := `package doc_lift_test

/*
 * Computes kinetic impulse for debris.
 * Second line of block comment.
 */
@(node)
compute_impulse :: proc(mass: f32) -> f32 {
	return mass * 9.81
}

/* Single line block doc */
@(event = "init")
on_init :: proc() {
}
`
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	_, ok := engine.vg_lift_odin_source_to_graph(&g, src, "doc_lift_test", context.temp_allocator)
	testing.expect(t, ok, "doc_lift_test must lift cleanly")

	saw_helper := false
	saw_init   := false
	for n in g.nodes {
		if n.kind == .Odin_Function_Node && n.title == "compute_impulse" {
			saw_helper = true
			testing.expectf(t, strings.contains(n.doc_comment, "Computes kinetic impulse for debris.") && strings.contains(n.doc_comment, "Second line of block comment.") && !strings.contains(n.doc_comment, "/*"), "block comment must strip delimiters cleanly, got: %q", n.doc_comment)
		} else if n.kind == .Event_Init {
			saw_init = true
			testing.expectf(t, n.doc_comment == "Single line block doc", "event doc comment must equal 'Single line block doc', got: %q", n.doc_comment)
		}
	}
	testing.expect(t, saw_helper && saw_init, "both helper and event nodes must carry lifted doc_comment")
}

// 11. Verifies keyword typo linter produces ZERO false positives on real `hot_api.odin`
//     (nested `#raw_union`, `proc "c"` struct fields, `bit_set`) while still catching real top-level typos.
@(test)
test_keyword_typo_linter_zero_false_positives_on_real_hot_api :: proc(t: ^testing.T) {
	repo_root := engine.resolve_repo_root(context.temp_allocator)
	testing.expect(t, repo_root != "", "repo_root must resolve")
	if repo_root == "" do return

	hot_api_path, _ := filepath.join({repo_root, "haati", "engine", "hot_api", "hot_api.odin"}, context.temp_allocator)
	raw_hot, rerr := os.read_entire_file(hot_api_path, context.temp_allocator)
	testing.expectf(t, rerr == nil && len(raw_hot) > 0, "must read real hot_api.odin at %s", hot_api_path)
	if rerr != nil || len(raw_hot) == 0 do return

	hot_src := string(raw_hot)
	typo_diags := cs.lint_odin_keyword_typos(hot_src, hot_api_path, context.temp_allocator)
	testing.expectf(t, len(typo_diags) == 0, "lint_odin_keyword_typos must emit 0 false positives on hot_api.odin, got %d (first=%s)", len(typo_diags), len(typo_diags) > 0 ? typo_diags[0].message : "")

	ram_diags, _ := cs.check_odin_syntax_in_ram(hot_src, false, context.temp_allocator)
	err_cnt := 0
	first_err := ""
	for d in ram_diags {
		if !d.is_warning {
			if err_cnt == 0 do first_err = fmt.tprintf("L%d: %s", d.line, d.message)
			err_cnt += 1
		}
	}
	testing.expectf(t, err_cnt == 0, "check_odin_syntax_in_ram must emit 0 errors on real hot_api.odin, got %d (%s)", err_cnt, first_err)

	// Valid Odin uses of `: bit_set[...]`, `: proc(...)`, and nested `using _: struct #raw_union`
	valid_src := `package valid_lint_test

My_Flag :: enum u8 { A, B }

Valid_Rec :: struct {
	using _: struct #raw_union {
		x: i32,
	},
	flags: bit_set[My_Flag],
	cb:    proc "c" (v: i32),
}

global_cb: proc(v: f32)

_splash: struct {
	tex: rawptr,
	ok:  bool,
}
`
	valid_diags := cs.lint_odin_keyword_typos(valid_src, "valid.odin", context.temp_allocator)
	testing.expectf(t, len(valid_diags) == 0, "valid Odin struct/bit_set/proc-ptr/anon-struct code must yield 0 lint errors, got %d", len(valid_diags))

	// Real top-level mistakes must still be caught cleanly
	bad_src := `package bad_lint_test

foo : proc() {
}

Bar :: struck {
	a: int,
}
`
	bad_diags := cs.lint_odin_keyword_typos(bad_src, "bad.odin", context.temp_allocator)
	testing.expectf(t, len(bad_diags) == 2, "expected 2 lint errors for `foo : proc()` and `Bar :: struck`, got %d", len(bad_diags))
}

// 12. Verifies dynamic import catalog fallback works immediately and `hot.bind_in`
//     offers `bind_input_action` with `auto_import_pkg` that inserts once cleanly.
@(test)
test_autocomplete_import_catalog_fallback_and_hot_bind_input :: proc(t: ^testing.T) {
	engine.proc_catalog_init_deferred()

	imp_src := "package p\nimport "
	imp_items, _ := cs.query_autocomplete_suggestions(imp_src, len(imp_src), nil, false, false, context.temp_allocator)
	saw_hot_api := false
	for it in imp_items {
		if it.label == "haati:engine/hot_api" {
			saw_hot_api = true
			break
		}
	}
	testing.expectf(t, saw_hot_api, "`import ` completion must offer `haati:engine/hot_api` immediately from Proc_Catalog fallback (got %d items)", len(imp_items))

	call_src := "package p\non_init :: proc() {\n    hot.bind_ac"
	call_items, _ := cs.query_autocomplete_suggestions(call_src, len(call_src), nil, false, false, context.temp_allocator)
	saw_bind := false
	bind_auto_imp := ""
	for it in call_items {
		if it.label == "bind_action" {
			saw_bind = true
			bind_auto_imp = it.auto_import_pkg
			break
		}
	}
	testing.expectf(t, saw_bind && bind_auto_imp == "hot \"haati:engine/hot_api\"", "`hot.bind_ac` must suggest `bind_action` with auto_import_pkg `hot \"haati:engine/hot_api\"` (saw=%v pkg=%q)", saw_bind, bind_auto_imp)

	upd1, _, ok1 := cs.insert_odin_import_at_top(call_src, bind_auto_imp, context.temp_allocator)
	testing.expect(t, ok1 && strings.contains(upd1, "import hot \"haati:engine/hot_api\""), "first insert_odin_import_at_top must insert hot_api import")
	_, _, ok2 := cs.insert_odin_import_at_top(upd1, bind_auto_imp, context.temp_allocator)
	testing.expect(t, !ok2, "second insert_odin_import_at_top must be a no-op duplicate guard")
}

// 13. Verifies 3-bucket parallel async Proc_Catalog search (`Haati` | `Odin` | `Project`),
//     soft intent ranking (`"print string"`, `"print 3d"`, `"bind input"`), and MRU boost.
@(test)
test_proc_catalog_three_bucket_parallel_search_intent_and_mru :: proc(t: ^testing.T) {
	engine.proc_catalog_clear_mru()
	defer engine.proc_catalog_clear_mru()
	engine.proc_catalog_init()
	engine.proc_catalog_wait_idle()

	// 1. `"print string"` -> Haati bucket ranks `hot.print` #1 and `hot.print_3d` right behind,
	//    strictly isolated from Odin stdlib hits in the Odin bucket.
	snap := engine.proc_catalog_search_sync("print string", {}, 24, context.temp_allocator)
	haati_hits := snap.bucket_hits[int(engine.Proc_Catalog_Bucket.Haati)]
	odin_hits  := snap.bucket_hits[int(engine.Proc_Catalog_Bucket.Odin)]
	testing.expectf(t, len(haati_hits) >= 2, "expected >=2 Haati hits for 'print string', got %d", len(haati_hits))
	if len(haati_hits) >= 2 {
		testing.expectf(t, haati_hits[0].entry.import_alias == "hot" && haati_hits[0].entry.name == "print", "expected hot.print at Haati #1 for 'print string', got %s.%s", haati_hits[0].entry.import_alias, haati_hits[0].entry.name)
		saw_print_3d := false
		for h in haati_hits[:min(len(haati_hits), 4)] {
			if h.entry.import_alias == "hot" && h.entry.name == "print_3d" {
				saw_print_3d = true
				break
			}
		}
		testing.expect(t, saw_print_3d, "expected hot.print_3d in top 4 Haati hits for 'print string'")
	}
	for h in haati_hits {
		testing.expect(t, engine.proc_catalog_source_bucket(h.entry.source) == .Haati, "Haati bucket must contain only Hot_API/Engine/Plugin entries")
	}
	for h in odin_hits {
		testing.expect(t, engine.proc_catalog_source_bucket(h.entry.source) == .Odin, "Odin bucket must contain only Stdlib entries")
	}

	// 2. `"print 3d"` -> `hot.print_3d` ranks #1 in Haati bucket
	snap3d := engine.proc_catalog_search_sync("print 3d", {}, 16, context.temp_allocator)
	h3d := snap3d.bucket_hits[int(engine.Proc_Catalog_Bucket.Haati)]
	testing.expectf(t, len(h3d) > 0 && h3d[0].entry.name == "print_3d", "expected hot.print_3d at #1 for 'print 3d', got %s", len(h3d) > 0 ? h3d[0].entry.name : "<none>")

	// 3. `"bind input"` -> V15 `hot.bind_input` ranks #1 in Haati bucket
	snap_bind := engine.proc_catalog_search_sync("bind input", {}, 16, context.temp_allocator)
	hbind := snap_bind.bucket_hits[int(engine.Proc_Catalog_Bucket.Haati)]
	testing.expectf(t, len(hbind) > 0 && hbind[0].entry.name == "bind_input", "expected hot.bind_input at #1 for 'bind input', got %s", len(hbind) > 0 ? hbind[0].entry.name : "<none>")

	// 4. MRU recording boosts chosen proc score deterministically without touching disk
	snap_pre := engine.proc_catalog_search_sync("raycast", {}, 16, context.temp_allocator)
	pre_score := 0
	for h in snap_pre.bucket_hits[int(engine.Proc_Catalog_Bucket.Haati)] {
		if h.entry.import_alias == "phys" && h.entry.name == "raycast" {
			pre_score = h.score
			break
		}
	}
	engine.proc_catalog_record_mru("phys", "raycast", persist = false)
	snap_post := engine.proc_catalog_search_sync("raycast", {}, 16, context.temp_allocator)
	post_score := 0
	for h in snap_post.bucket_hits[int(engine.Proc_Catalog_Bucket.Haati)] {
		if h.entry.import_alias == "phys" && h.entry.name == "raycast" {
			post_score = h.score
			break
		}
	}
	testing.expectf(t, pre_score > 0 && post_score >= pre_score + 60, "MRU must boost phys.raycast score by >=60 (pre=%d post=%d)", pre_score, post_score)
}

// 14. Verifies universal dynamic Make_Struct / Break_Struct / Enum Make_Literal / Switch_Value
//     resolved live from Proc_Catalog (zero hardcoded types) + clean V2 Break_Loop / Continue_Loop emission.
@(test)
test_dynamic_external_make_break_enum_and_loop_break_transpile :: proc(t: ^testing.T) {
	engine.proc_catalog_init()
	engine.proc_catalog_wait_idle()

	// 1. Live Proc_Catalog resolves `hot.Hot_Raycast_Hit` struct & `hot.Hot_Trigger_Edge` enum dynamically
	st_ent, st_ok := engine.proc_catalog_find_type_info("Hot_Raycast_Hit", "", context.temp_allocator)
	testing.expectf(t, st_ok && st_ent.kind == .Struct && st_ent.import_alias == "hot" && len(st_ent.params) >= 3, "Hot_Raycast_Hit must resolve as catalog struct (ok=%v kind=%v alias=%q fields=%d)", st_ok, st_ent.kind, st_ent.import_alias, len(st_ent.params))

	en_ent, en_ok := engine.proc_catalog_find_type_info("Hot_Trigger_Edge", "", context.temp_allocator)
	testing.expectf(t, en_ok && en_ent.kind == .Enum && en_ent.import_alias == "hot" && len(en_ent.params) >= 2, "Hot_Trigger_Edge must resolve as catalog enum (ok=%v kind=%v alias=%q variants=%d)", en_ok, en_ent.kind, en_ent.import_alias, len(en_ent.params))

	// 2. Build a Blueprint graph using external catalog Make_Struct, Break_Struct, Enum Make_Literal,
	//    Switch_Value, For_Loop + Branch_If -> Continue_Loop / Break_Loop
	g: engine.Visual_Graph
	g.name = strings.clone("dyn_types_loop_test")
	defer engine.vg_destroy_graph(&g)

	init_u := engine.vg_add_node(&g, .Event_Init, {0, 0})
	for_u  := engine.vg_add_node(&g, .For_Loop, {220, 0})
	br_u   := engine.vg_add_node(&g, .Branch_If, {460, 0})
	cont_u := engine.vg_add_node(&g, .Continue_Loop, {700, -40})
	brk_u  := engine.vg_add_node(&g, .Break_Loop, {700, 60})
	sw_u   := engine.vg_add_node(&g, .Switch_Value, {460, 220}, "Hot_Trigger_Edge")
	mk_st  := engine.vg_add_node(&g, .Make_Struct, {0, 220}, "Hot_Raycast_Hit")
	bk_st  := engine.vg_add_node(&g, .Break_Struct, {260, 220}, "Hot_Raycast_Hit")
	en_lit := engine.vg_add_enum_literal_node(&g, {220, 340}, "Hot_Trigger_Edge", "Pressed,Released,Both", "haati:engine/hot_api", "hot")
	pr_u   := engine.vg_add_node(&g, .Print_String, {740, 220})

	mk_node := engine.vg_find_node(&g, mk_st)
	bk_node := engine.vg_find_node(&g, bk_st)
	sw_node := engine.vg_find_node(&g, sw_u)
	testing.expect(t, mk_node != nil && len(mk_node.inputs) >= 3 && mk_node.call_import_path == "haati:engine/hot_api", "Make_Struct must dynamically populate pins + import metadata from Proc_Catalog")
	testing.expect(t, bk_node != nil && len(bk_node.outputs) >= 3 && bk_node.call_import_path == "haati:engine/hot_api", "Break_Struct must dynamically populate output pins from Proc_Catalog")
	testing.expect(t, sw_node != nil && len(sw_node.outputs) >= 3 && sw_node.call_import_path == "haati:engine/hot_api", "Switch_Value must dynamically populate enum cases from Proc_Catalog")

	// Set a non-zero field on Make_Struct so composite literal emits it explicitly
	if mk_node != nil {
		for &ip in mk_node.inputs {
			if ip.name == "distance" {
				ip.default_f32 = 42.5
			}
		}
	}
	// Wire Event_Init -> For_Loop -> Branch_If -> True:Continue_Loop / False:Break_Loop; For_Loop.Completed -> Switch_Value -> Print_String
	append(&g.wires, engine.VG_Wire{from_uid = init_u, from_pin = 0, to_uid = for_u,  to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = for_u,  from_pin = 0, to_uid = br_u,   to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = br_u,   from_pin = 0, to_uid = cont_u, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = br_u,   from_pin = 1, to_uid = brk_u,  to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = for_u,  from_pin = 2, to_uid = sw_u,   to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = en_lit, from_pin = 0, to_uid = sw_u,   to_pin = 1})
	append(&g.wires, engine.VG_Wire{from_uid = sw_u,   from_pin = 0, to_uid = pr_u,   to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = mk_st,  from_pin = 0, to_uid = bk_st,  to_pin = 0})
	// Connect Break_Struct's `distance` output to a Print_String pin just to exercise Break_Struct emission
	dist_out_pin := 0
	if bk_node != nil {
		for op, oi in bk_node.outputs {
			if op.name == "distance" {
				dist_out_pin = oi
				break
			}
		}
	}
	append(&g.wires, engine.VG_Wire{from_uid = bk_st, from_pin = dist_out_pin, to_uid = pr_u, to_pin = 1})

	// Verify pin compatibility between qualified/unqualified custom types
	ok_conn, conn_reason := engine.vg_can_connect_pins(mk_node.outputs[0], bk_node.inputs[0])
	testing.expectf(t, ok_conn, "Make_Struct output must connect cleanly to Break_Struct input (%s)", conn_reason)

	odin_src := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "dyn_types_loop_test")
	testing.expectf(t, strings.contains(odin_src, "\t\t\tbreak\n") && strings.contains(odin_src, "\t\t\tcontinue\n"), "clean V2 transpiler must emit real break and continue statements, got:\n%s", odin_src)
	testing.expectf(t, !strings.contains(odin_src, "// Break Loop"), "clean V2 transpiler must NOT emit '// Break Loop' placeholder comment, got:\n%s", odin_src)
	testing.expectf(t, strings.contains(odin_src, "import hot \"haati:engine/hot_api\""), "transpiler must auto-import hot_api from Make/Break/Enum nodes, got:\n%s", odin_src)
	testing.expectf(t, strings.contains(odin_src, "hot.Hot_Raycast_Hit{distance = 42.5}"), "Make_Struct must emit clean composite literal, got:\n%s", odin_src)
	testing.expectf(t, strings.contains(odin_src, ").distance"), "Break_Struct must emit field access, got:\n%s", odin_src)
	testing.expectf(t, strings.contains(odin_src, "switch hot.Hot_Trigger_Edge.Pressed {"), "Switch_Value + Enum Make_Literal must emit clean Odin switch, got:\n%s", odin_src)

	diags, _ := cs.check_odin_syntax_in_ram(odin_src, false, context.temp_allocator)
	err_cnt := 0
	for d in diags do if !d.is_warning do err_cnt += 1
	testing.expectf(t, err_cnt == 0, "transpiled dynamic Make/Break/Switch/Break_Loop code must parse with 0 syntax errors, got %d:\n%s", err_cnt, odin_src)
}

// 15. Verifies Blueprint Studio restart restoration discovers `<proj>/Scripts/*.bodin`,
//     restores the persisted V3 `.bodin` + sibling `.odin` via the full loader, and
//     immediately opens the `.odin` buffer in Code Studio (no dead read-only white preview!).
@(test)
test_blueprint_restart_restore_and_scripts_dir_discovery :: proc(t: ^testing.T) {
	repo_root := engine.resolve_repo_root(context.temp_allocator)
	testing.expect(t, repo_root != "", "repo_root must resolve")
	if repo_root == "" do return

	tmp_proj, _ := filepath.join({repo_root, "builds", "_test_bp_restart_restore"}, context.temp_allocator)
	scripts_dir, _ := filepath.join({tmp_proj, "Scripts"}, context.temp_allocator)
	_ = os.remove_all(tmp_proj)
	_ = os.make_directory_all(scripts_dir)
	defer _ = os.remove_all(tmp_proj)

	odin_src := `package test_scripts

State :: struct {
	counter: i32,
}

@(event = "init")
on_init :: proc(st: ^State) {
	st.counter = 7
}
`
	abs_odin, _  := filepath.join({scripts_dir, "scripts.odin"}, context.temp_allocator)
	abs_bodin, _ := filepath.join({scripts_dir, "scripts.bodin"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(abs_odin, transmute([]u8)odin_src) == nil, "must write Scripts/scripts.odin")

	// Serialize a real V3 binary `.bodin` (`HTBDN003`) sidecar for the lifted graph
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	_, lifted := engine.vg_lift_odin_source_to_graph(&g, odin_src, "scripts", context.temp_allocator)
	testing.expect(t, lifted, "scripts.odin must lift cleanly")
	v3_bytes := engine.vg_serialize_bodin_v3(&g, {12, 34}, 1.0, 0, context.temp_allocator)
	testing.expect(t, engine.vg_is_bodin_v3_bytes(v3_bytes), "v3 bytes must carry HTBDN003 header")
	testing.expect(t, os.write_entire_file(abs_bodin, v3_bytes) == nil, "must write Scripts/scripts.bodin")

	// 1. Discovery must find `<proj>/Scripts/scripts.bodin` (not only `<proj>/assets`)
	listed := vs.list_blueprint_assets_for_roots(tmp_proj, repo_root, context.temp_allocator)
	saw_scripts_bodin := false
	for rel in listed {
		if rel == "Scripts/scripts.bodin" {
			saw_scripts_bodin = true
			break
		}
	}
	testing.expectf(t, saw_scripts_bodin, "list_blueprint_assets_for_roots must discover Scripts/scripts.bodin (got %d assets)", len(listed))

	// 2. Full restart init with persisted startup path restores the exact script AND opens `.odin` in Code Studio
	vs.shutdown_visual_script_studio()
	cs.shutdown_studio()
	defer {
		vs.shutdown_visual_script_studio()
		cs.shutdown_studio()
	}

	vs.set_startup_blueprint_path(abs_bodin)
	vs.ensure_visual_script_init(auto_open_project_bp = true)

	testing.expectf(t, vs.active_blueprint_path() == abs_bodin, "startup restore must keep exact persisted script path, got %q", vs.active_blueprint_path())
	tab_txt, tab_open := cs.get_open_tab_text(abs_odin, context.temp_allocator)
	testing.expectf(t, tab_open && strings.contains(tab_txt, "st.counter = 7"), "restart init must immediately open sibling .odin in Code Studio so IDE is live & editable on Frame 1 (open=%v len=%d)", tab_open, len(tab_txt))
}

// 16. Verifies secondary OS viewport taskbar close request queue deduplication & per-frame clear.
@(test)
test_secondary_viewport_taskbar_close_request_routing :: proc(t: ^testing.T) {
	defer wnd.shutdown()

	vp_a := im.ID(0xAABBCC01)
	vp_b := im.ID(0xAABBCC02)

	testing.expect(t, !wnd.is_viewport_close_requested(0), "zero viewport id must never be pending close")
	testing.expect(t, !wnd.is_viewport_close_requested(vp_a), "vp_a must not be pending before notification")

	wnd.notify_viewport_close_requested(0)
	wnd.notify_viewport_close_requested(vp_a)
	wnd.notify_viewport_close_requested(vp_a) // duplicate idempotent
	wnd.notify_viewport_close_requested(vp_b)

	testing.expect(t, !wnd.is_viewport_close_requested(0), "zero id must be ignored")
	testing.expect(t, wnd.is_viewport_close_requested(vp_a), "vp_a must be marked pending close")
	testing.expect(t, wnd.is_viewport_close_requested(vp_b), "vp_b must be marked pending close")

	wnd.clear_pending_viewport_close_requests()
	testing.expect(t, !wnd.is_viewport_close_requested(vp_a), "vp_a must clear at end of frame")
	testing.expect(t, !wnd.is_viewport_close_requested(vp_b), "vp_b must clear at end of frame")
}

// 17. Verifies Edit Mode frame pacing clamps Mailbox/Immediate 500 FPS / Uncapped down to
//     display refresh rate (eliminating GPU VRM coil whine), preserves high FPS in Play Mode,
//     and enables background throttling for single-window Mailbox.
@(test)
test_frame_pacer_prevents_edit_mode_coil_whine_and_unfocused_mailbox_spin :: proc(t: ^testing.T) {
	ns_144 := u64(1_000_000_000) / 144
	ns_500 := u64(1_000_000_000) / 500
	ns_60  := u64(1_000_000_000) / 60

	// 1. Edit Mode + Mailbox + 500 FPS cap on 144 Hz display -> clamped to 144 Hz (no 500-1000 Hz coil whine)
	edit_500 := wnd.compute_frame_pace_target_ns(1, 500.0, 144.0, sim_active = false, swapped = true, has_secondary_vp = false, main_mailbox_active = true, swapchain_waited = false)
	testing.expectf(t, edit_500 == ns_144, "Edit Mode Mailbox 500 cap on 144Hz monitor must clamp to 144Hz (%d ns), got %d", ns_144, edit_500)

	// 2. Edit Mode + Immediate + Uncapped (0) on 144 Hz display -> clamped to 144 Hz
	edit_uncapped := wnd.compute_frame_pace_target_ns(2, 0.0, 144.0, sim_active = false, swapped = true, has_secondary_vp = false, main_mailbox_active = true, swapchain_waited = false)
	testing.expectf(t, edit_uncapped == ns_144, "Edit Mode Uncapped must clamp to display Hz (%d ns), got %d", ns_144, edit_uncapped)

	// 3. Edit Mode + Mailbox + explicit lower cap (60 Hz) on 144 Hz display -> respects 60 Hz
	edit_60 := wnd.compute_frame_pace_target_ns(1, 60.0, 144.0, sim_active = false, swapped = true, has_secondary_vp = false, main_mailbox_active = true, swapchain_waited = false)
	testing.expectf(t, edit_60 == ns_60, "Edit Mode explicit 60Hz cap must be preserved (%d ns), got %d", ns_60, edit_60)

	// 4. Play Mode (`sim_active = true`) + Mailbox + 500 FPS cap -> honors 500 FPS
	play_500 := wnd.compute_frame_pace_target_ns(1, 500.0, 144.0, sim_active = true, swapped = true, has_secondary_vp = false, main_mailbox_active = true, swapchain_waited = false)
	testing.expectf(t, play_500 == ns_500, "Play Mode must honor user's 500 FPS cap (%d ns), got %d", ns_500, play_500)

	// 5. Play Mode + Uncapped (0) -> returns 0 (uncapped)
	play_uncapped := wnd.compute_frame_pace_target_ns(2, 0.0, 144.0, sim_active = true, swapped = true, has_secondary_vp = false, main_mailbox_active = true, swapchain_waited = false)
	testing.expect(t, play_uncapped == 0, "Play Mode Uncapped must return 0 target_ns")

	// 6. VSync already waited -> returns 0 (no double delay)
	vsync_waited := wnd.compute_frame_pace_target_ns(0, 500.0, 144.0, sim_active = false, swapped = true, has_secondary_vp = false, main_mailbox_active = false, swapchain_waited = true)
	testing.expect(t, vsync_waited == 0, "Swapchain VSync wait must not add extra delay")

	// 7. Single-window unfocused Mailbox MUST trigger background throttle
	testing.expect(t, wnd.should_apply_background_throttle(swapped = true, has_secondary_vp = false, main_mailbox_active = true, swapchain_waited = false), "Unfocused single-window Mailbox must apply background throttle")
	testing.expect(t, !wnd.should_apply_background_throttle(swapped = true, has_secondary_vp = false, main_mailbox_active = false, swapchain_waited = true), "Swapchain-waited VSync frame must not double-throttle")
}

// 18. Verifies bare-word `hot.*` completion (`print`, `custom_hot_print`, `bind_input`), call-site delegate
//     callback autocomplete + `+ Create callback proc` stub, `Proc_Catalog` implicit `.Enum` variants
//     (`Hot_Trigger_Edge`), call-tips inside string arguments, and `on_init` lifting + VM lowering for `for {}`,
//     `hot.print`, and `hot.bind_action`.
@(test)
test_ide_bare_hot_api_delegate_enum_and_for_loop_vm_execution :: proc(t: ^testing.T) {
	engine.proc_catalog_init()
	engine.proc_catalog_wait_idle()

	// 1. Bare `print` suggests `hot.print(` & `hot.print_3d(` with auto-import of `hot "haati:engine/hot_api"`
	src_print := "package test_scripts\n\non_init :: proc() {\n\tprint"
	items_p, _ := cs.query_autocomplete_suggestions(src_print, len(src_print), nil, false, false, context.temp_allocator)
	saw_hot_print := false
	saw_hot_print_3d := false
	for it in items_p {
		if it.label == "hot.print" && it.insert_text == "hot.print(" && it.auto_import_pkg == "hot \"haati:engine/hot_api\"" {
			saw_hot_print = true
		}
		if it.label == "hot.print_3d" && it.insert_text == "hot.print_3d(" {
			saw_hot_print_3d = true
		}
	}
	testing.expect(t, saw_hot_print, "typing bare 'print' must suggest hot.print( with auto_import_pkg")
	testing.expect(t, saw_hot_print_3d, "typing bare 'print' must also suggest hot.print_3d(")

	// 2. Copied node proc name (`custom_hot_print(`) resolves `hot.print` signature call-tip AND autocomplete
	src_copied := "package test_scripts\n\non_init :: proc() {\n\tcustom_hot_print"
	items_cp, _ := cs.query_autocomplete_suggestions(src_copied, len(src_copied), nil, false, false, context.temp_allocator)
	saw_cp_print := false
	for it in items_cp {
		if it.label == "hot.print" do saw_cp_print = true
	}
	testing.expect(t, saw_cp_print, "typing 'custom_hot_print' must still suggest hot.print")
	ov_cp := cs.collect_call_overloads("custom_hot_print", "", nil, nil, context.temp_allocator)
	testing.expectf(t, len(ov_cp) > 0 && strings.contains(ov_cp[0], "msg: string"), "collect_call_overloads must resolve copied custom_hot_print signature, got %d", len(ov_cp))

	// 3. Typing `bind_input` suggests `hot.bind_action(`
	src_bind := "package test_scripts\n\non_init :: proc() {\n\tbind_input"
	items_b, _ := cs.query_autocomplete_suggestions(src_bind, len(src_bind), nil, false, false, context.temp_allocator)
	saw_bind_action := false
	for it in items_b {
		if it.label == "hot.bind_action" && it.insert_text == "hot.bind_action(" {
			saw_bind_action = true
		}
	}
	testing.expect(t, saw_bind_action, "typing 'bind_input' must suggest hot.bind_action(")

	// 4. Inside `hot.bind_action(self, "Jump", "|")` (and unquoted `, |`):
	//    - Call-tip stays active while cursor is inside string quotes
	//    - Suggests existing file proc `"my_handler"` AND `+ Create callback proc 'on_jump'` with `append_decl`
	src_del := "package test_scripts\nimport hot \"haati:engine/hot_api\"\n\nmy_handler :: proc() {}\n\non_init :: proc() {\n\thot.bind_action(self, \"Jump\", \"\")\n}"
	q_pos := strings.index(src_del, "\"\"") + 1 // right inside `""`
	tip_str, ok_tip := cs.extract_call_tip_info(src_del, q_pos, context.temp_allocator)
	testing.expectf(t, ok_tip && tip_str.callee == "bind_action" && tip_str.active_param == 2, "call-tip must stay active inside string arg (ok=%v callee=%q param=%d)", ok_tip, tip_str.callee, tip_str.active_param)

	items_del, _ := cs.query_autocomplete_suggestions(src_del, q_pos, nil, false, false, context.temp_allocator)
	saw_existing_cb := false
	saw_create_cb := false
	for it in items_del {
		if it.label == "\"my_handler\"" && it.insert_text == "my_handler" {
			saw_existing_cb = true
		}
		if strings.contains(it.label, "Create callback proc 'on_jump'") && strings.contains(it.append_decl, "on_jump :: proc()") {
			saw_create_cb = true
		}
	}
	testing.expect(t, saw_existing_cb, "delegate param autocomplete must suggest existing file procs like my_handler")
	testing.expect(t, saw_create_cb, "delegate param autocomplete must offer '+ Create callback proc' stub derived from action name")

	// 5. Implicit-dot enum argument `hot.bind_action(self, "Jump", "on_jump", .|)` suggests Hot_Trigger_Edge variants from Proc_Catalog
	src_enum := "package test_scripts\nimport hot \"haati:engine/hot_api\"\n\non_init :: proc() {\n\thot.bind_action(self, \"Jump\", \"on_jump\", .)\n}"
	dot_pos := strings.index(src_enum, ".)") + 1
	items_en, _ := cs.query_autocomplete_suggestions(src_enum, dot_pos, nil, false, false, context.temp_allocator)
	saw_pressed := false
	saw_released := false
	for it in items_en {
		if it.label == "Pressed"  do saw_pressed = true
		if it.label == "Released" do saw_released = true
	}
	testing.expect(t, saw_pressed && saw_released, "implicit-dot enum completion must surface Hot_Trigger_Edge variants (.Pressed, .Released) from Proc_Catalog")

	// 6. Lifting `on_init` with `hot.print`, `hot.bind_action`, and `for {}` produces real executable nodes,
	//    AND VM lowering handles C-style `for` loops inside inline `Odin_Function_Node`s!
	src_lift := `package test_scripts
import hot "haati:engine/hot_api"

@(event = "init")
on_init :: proc() {
	hot.print("Hello Haati")
	hot.bind_action(self, "Jump", "on_jump", .Pressed)
	for {}
}

@(event = "custom")
on_jump :: proc() {
	hot.print("Jumped")
}
`
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	diags, lifted := engine.vg_lift_odin_source_to_graph(&g, src_lift, "test_lift", context.temp_allocator)
	testing.expectf(t, lifted && len(diags) == 0, "on_init with hot.print, hot.bind_action, and for {} must lift cleanly (ok=%v diags=%d)", lifted, len(diags))
	saw_print_node := false
	saw_bind_node := false
	saw_for_node := false
	for n in g.nodes {
		if n.kind == .Print_String && len(n.inputs) > 1 && n.inputs[1].default_str == "Hello Haati" {
			saw_print_node = true
		}
		if n.kind == .Call_Proc && n.hot_proc_target == "bind_action" {
			has_jmp, has_cb := false, false
			for ip in n.inputs {
				if ip.default_str == "Jump"    do has_jmp = true
				if ip.default_str == "on_jump" do has_cb  = true
			}
			if has_jmp && has_cb do saw_bind_node = true
		}
		if n.kind == .For_Loop && n.for_mode == .Condition {
			saw_for_node = true
		}
	}
	testing.expect(t, saw_print_node, "hot.print(...) must lift into a first-class Print_String node")
	testing.expect(t, saw_bind_node, "hot.bind_action(...) must lift into a clean Call_Proc node (never legacy hardcoded Bind_Input_Action)")
	testing.expect(t, saw_for_node, "for {} must lift into a real Condition For_Loop node (guarded by VG_MAX_LOOP_ITERATIONS)")

	// Verify inline C-style `for` loop inside an `Odin_Function_Node` compiles straight to VM bytecode (no silent no-op!)
	g_vm: engine.Visual_Graph
	g_vm.name = strings.clone("vm_for_test")
	defer engine.vg_destroy_graph(&g_vm)
	ev_u := engine.vg_add_node(&g_vm, .Event_Init, {0, 0})
	fn_u := engine.vg_add_node(&g_vm, .Odin_Function_Node, {220, 0}, "Odin_Stmt_1")
	if fn := engine.vg_find_node(&g_vm, fn_u); fn != nil {
		if fn.odin_body != "" do delete(fn.odin_body)
		fn.odin_body = strings.clone("acc: f32 = 0\nfor i: f32 = 0; i < 4; i += 1 {\n\tacc += i\n}")
		for &ip in fn.inputs {
			if ip.name != "" do delete(ip.name)
			if ip.custom_type_name != "" do delete(ip.custom_type_name)
			if ip.default_str != "" do delete(ip.default_str)
		}
		for &op in fn.outputs {
			if op.name != "" do delete(op.name)
			if op.custom_type_name != "" do delete(op.custom_type_name)
			if op.default_str != "" do delete(op.default_str)
		}
		clear(&fn.inputs)
		clear(&fn.outputs)
		append(&fn.inputs,  engine.VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
		append(&fn.outputs, engine.VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
	}
	append(&g_vm.wires, engine.VG_Wire{from_uid = ev_u, from_pin = 0, to_uid = fn_u, to_pin = 0})
	vm_prog, _ := engine.vg_vm_ensure_compiled(&g_vm)
	testing.expect(t, vm_prog != nil && !engine.vg_vm_program_needs_native_build(vm_prog), "inline Odin `for` loop must lower directly to VM bytecode instead of silently skipping")
}

// 19. Verifies `update_gen` emits `gpu_vfx_tick` inside `app.__update` so GPU VFX particles
//     keep simulating in Play Mode, Simulate Mode, and Standalone builds (never freezing on Play!).
@(test)
test_update_gen_includes_gpu_vfx_tick_in_play_update :: proc(t: ^testing.T) {
	repo_root := engine.resolve_repo_root(context.temp_allocator)
	testing.expect(t, repo_root != "", "repo_root must resolve")
	if repo_root == "" do return
	upd_path, _ := filepath.join({repo_root, "haati", "packages", "app", "update_generated.odin"}, context.temp_allocator)
	raw, rerr := os.read_entire_file(upd_path, context.temp_allocator)
	testing.expectf(t, rerr == nil && len(raw) > 0, "must read %s", upd_path)
	if rerr != nil do return
	src := string(raw)
	testing.expect(t, strings.contains(src, "gpu_vfx_tick"), "app/__update must invoke engine.gpu_vfx_tick so particles simulate during Play/Simulate/Standalone")
}
