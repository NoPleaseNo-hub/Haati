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
	v2 := engine.vg_serialize_bodin_v2(&g, {123.5, -45.25}, 1.35, 2, context.temp_allocator)

	testing.expect(t, engine.vg_is_bodin_v3_bytes(v3) && !engine.vg_is_bodin_v2_bytes(v3), "V3 bytes must carry HTBDN003 magic and not match V2 text header")
	testing.expect(t, engine.vg_is_bodin_sidecar_bytes(v3) && engine.vg_is_bodin_sidecar_bytes(transmute([]u8)v2), "sidecar detector must accept both V3 and V2")
	testing.expectf(t, len(v3) < len(v2), "binary V3 (%d B) must be more compact than text V2 (%d B)", len(v3), len(v2))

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
	_, _, _, ok_v2 := engine.vg_parse_bodin_sidecar(&rt_v2, transmute([]u8)v2)
	testing.expect(t, ok_v2 && len(rt_v2.nodes) == len(g.nodes) && len(rt_v2.wires) == len(g.wires), "legacy V2 text sidecar must remain readable")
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
	pg_path, _ := filepath.join({repo_root, "plugins", "proving_ground", "components.odin"}, context.temp_allocator)
	if os.exists(pg_path) {
		raw_pg, err := os.read_entire_file(pg_path, context.temp_allocator)
		testing.expect(t, err == nil, "must read plugins/proving_ground/components.odin")
		if err == nil {
			diags_pg := cs.lint_missing_component_base(string(raw_pg), "components.odin", context.temp_allocator)
			testing.expectf(t, len(diags_pg) == 0, "valid proving_ground components.odin must produce 0 missing-base diagnostics, got %d", len(diags_pg))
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
	pg_path, _ := filepath.join({repo_root, "plugins", "proving_ground", "components.odin"}, context.temp_allocator)
	if !os.exists(pg_path) do return

	raw_pg, err := os.read_entire_file(pg_path, context.temp_allocator)
	testing.expect(t, err == nil, "must read plugins/proving_ground/components.odin")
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

	no_op_out := vs.transpile_graph_to_clean_v2_odin(&g, orig_src, context.temp_allocator, "proving_ground")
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
	patched_out := vs.transpile_graph_to_clean_v2_odin(&g, orig_src, context.temp_allocator, "proving_ground")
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
`
	valid_diags := cs.lint_odin_keyword_typos(valid_src, "valid.odin", context.temp_allocator)
	testing.expectf(t, len(valid_diags) == 0, "valid Odin struct/bit_set/proc-ptr code must yield 0 lint errors, got %d", len(valid_diags))

	// Real top-level mistakes must still be caught cleanly
	bad_src := `package bad_lint_test

Bob : struct {
	x: f32,
}

foo : proc() {
}

Bar :: struck {
	a: int,
}
`
	bad_diags := cs.lint_odin_keyword_typos(bad_src, "bad.odin", context.temp_allocator)
	testing.expectf(t, len(bad_diags) == 3, "expected 3 lint errors for `Bob : struct`, `foo : proc()`, and `Bar :: struck`, got %d", len(bad_diags))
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
