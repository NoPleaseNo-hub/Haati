package adversarial_tests

// =============================================================================
// Universal Blueprint Catalog, `.Pressed` Fix, & Field Semantic Curveballs
// =============================================================================
// Adversarial tests covering:
//   1. Compound / deceptive identifier semantic classification (`color_scale` ->
//      Scale NOT Color, `world_normal` -> Direction, `text_location` ->
//      Position, `mystery_vec` -> Generic, explicit tag overrides).
//   2. Async multi-core `Proc_Catalog` indexing (> 200 callable Odin stdlib,
//      `hot_api`, and engine procedures), enum variant extraction (`Pressed,
//      Released,Both`), rapid search cancellation + incremental narrowing, and
//      0-leak cleanup under `mem.Tracking_Allocator`.
//   3. Real bundled `tools/odin/odin.exe check -no-entry-point
//      -ignore-unknown-attributes -vet-unused` verification on V2 clean `.odin`
//      transpiled from `.Call_Proc` (`hot.bind_action` with `.Pressed`,
//      `linalg.cross`, `hot.print_3d`) + `Custom_Proc_Entry`, proving zero
//      `.Pressed` overload ambiguity, zero unused `core:math`, and auto `self`.
//   4. `.bodin` V2 `Call_Proc` (`call_imp` + `pin_enum`) serialize/parse
//      roundtrip equality and leak-free `vg_destroy_graph`.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"

import vs "haati:editor/visual_script"
import widgets "haati:editor/widgets"
import engine "haati:engine"

@(test)
test_field_semantic_compound_curveballs :: proc(t: ^testing.T) {
	// Compound / deceptive identifiers must resolve by rightmost priority token!
	testing.expect(t, widgets.infer_field_semantic("color_scale", .Vec3) == .Scale, "`color_scale` must classify as Scale, not Color")
	testing.expect(t, widgets.infer_field_semantic("tint_speed", .Vec3) == .Generic, "`tint_speed` must classify as Generic, not Color")
	testing.expect(t, widgets.infer_field_semantic("world_normal", .Vec3) == .Direction, "`world_normal` must classify as Direction")
	testing.expect(t, widgets.infer_field_semantic("surface_dir", .Vec3) == .Direction, "`surface_dir` must classify as Direction")
	testing.expect(t, widgets.infer_field_semantic("text_location", .Vec3) == .Position, "`text_location` must classify as Position")
	testing.expect(t, widgets.infer_field_semantic("spawn_offset", .Vec3) == .Position, "`spawn_offset` must classify as Position")
	testing.expect(t, widgets.infer_field_semantic("local_rotation", .Vec3) == .Rotation_Euler, "`local_rotation` must classify as Rotation_Euler")
	testing.expect(t, widgets.infer_field_semantic("orient_quat", .Vec4) == .Rotation_Quat, "`orient_quat` [4]f32 must classify as Rotation_Quat")
	testing.expect(t, widgets.infer_field_semantic("albedo_color", .Vec3) == .Color_RGB, "`albedo_color` [3]f32 must classify as Color_RGB")
	testing.expect(t, widgets.infer_field_semantic("emissive_tint", .Vec4) == .Color_RGBA, "`emissive_tint` [4]f32 must classify as Color_RGBA")
	testing.expect(t, widgets.infer_field_semantic("mystery_vec", .Vec3) == .Generic, "unknown [3]f32 must default to Generic")
	testing.expect(t, widgets.infer_field_semantic("action_name", .String) == .Input_Action, "`action_name` must classify as Input_Action")
	testing.expect(t, widgets.infer_field_semantic("target_proc", .String) == .Event_Proc, "`target_proc` must classify as Event_Proc")

	// Explicit struct tag overrides name heuristics cleanly
	testing.expect(t, widgets.infer_field_semantic("velocity", .Vec3, "color") == .Color_RGB, "explicit `color` tag must override `velocity` -> Color_RGB")
	testing.expect(t, widgets.infer_field_semantic("tint", .Vec3, "direction") == .Direction, "explicit `direction` tag must override `tint` -> Direction")
}

@(test)
test_proc_catalog_async_index_cancel_and_leaks :: proc(t: ^testing.T) {
	engine.proc_catalog_init()
	defer engine.proc_catalog_shutdown()
	engine.proc_catalog_wait_idle()

	all_snap := engine.proc_catalog_search_sync("", {}, 512, context.temp_allocator)
	testing.expectf(t, all_snap.total_entries >= 200, "expected >= 200 indexed Odin+Haati procs, got %d", all_snap.total_entries)

	// Verify `hot.bind_action`, `hot.print_3d`, `linalg.cross`, `math.sin`, `strings.contains` are all present!
	ba_entry, has_ba := engine.proc_catalog_find_entry("haati:engine/hot_api", "bind_action", context.temp_allocator)
	testing.expect(t, has_ba, "hot.bind_action must exist in catalog")
	has_edge_enum := false
	for p in ba_entry.params {
		if p.pin_type == .Enum_U8 && strings.contains(p.enum_variants, "Pressed") && strings.contains(p.enum_variants, "Released") {
			has_edge_enum = true
			break
		}
	}
	testing.expect(t, has_edge_enum, "hot.bind_action must carry `Pressed,Released,Both` enum_variants")

	_, has_p3d   := engine.proc_catalog_find_entry("haati:engine/hot_api", "print_3d", context.temp_allocator)
	_, has_cross := engine.proc_catalog_find_entry("core:math/linalg", "cross", context.temp_allocator)
	_, has_sin   := engine.proc_catalog_find_entry("core:math", "sin", context.temp_allocator)
	_, has_strc  := engine.proc_catalog_find_entry("core:strings", "contains", context.temp_allocator)
	testing.expect(t, has_p3d && has_cross && has_sin && has_strc, "catalog must expose hot_api + stdlib (linalg, math, strings)")

	// Rapid-fire 25 search cancellations + incremental narrowing checks
	queries := [5]string{"b", "bi", "bin", "bind", "bind_action"}
	last_seq: u64 = 0
	for round in 0 ..< 25 {
		last_seq = engine.proc_catalog_search_request(queries[round % len(queries)], {}, 32)
	}
	engine.proc_catalog_wait_idle()

	// Final snapshot must match final query ("bind_action" because 24 % 5 == 4) and track 0 leaks on caller allocator!
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, runtime.default_allocator(), runtime.default_allocator())
	defer mem.tracking_allocator_destroy(&track)
	talloc := mem.tracking_allocator(&track)

	snap := engine.proc_catalog_search_snapshot(talloc)
	testing.expectf(t, snap.search_seq == last_seq && snap.query == "bind_action", "final async search snapshot must reflect last request seq=%d query=%q (got seq=%d query=%q)", last_seq, "bind_action", snap.search_seq, snap.query)
	found_ba := false
	for h in snap.hits {
		if h.entry.name == "bind_action" && h.entry.import_alias == "hot" {
			found_ba = true
			break
		}
	}
	testing.expect(t, found_ba, "async search for `bind_action` must return hot.bind_action")

	engine.proc_catalog_destroy_snapshot_view(&snap, talloc)
	testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "snapshot clone/destroy leaked %d allocs, %d bad_frees", len(track.allocation_map), len(track.bad_free_array))
}

@(test)
test_universal_call_proc_v2_clean_transpile_real_odin_check :: proc(t: ^testing.T) {
	engine.proc_catalog_init()
	defer engine.proc_catalog_shutdown()
	engine.proc_catalog_wait_idle()

	ba_entry, ok_ba   := engine.proc_catalog_find_entry("haati:engine/hot_api", "bind_action", context.temp_allocator)
	p3_entry, ok_p3   := engine.proc_catalog_find_entry("haati:engine/hot_api", "print_3d", context.temp_allocator)
	cr_entry, ok_cr   := engine.proc_catalog_find_entry("core:math/linalg", "cross", context.temp_allocator)
	testing.expect(t, ok_ba && ok_p3 && ok_cr, "required procs must resolve in Proc_Catalog")
	if !ok_ba || !ok_p3 || !ok_cr do return

	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	g.name = strings.clone("adv_universal_bp")
	append(&g.variables, engine.VG_Var_Decl{
		name              = strings.clone("text_location"),
		pin_type          = .Vec3,
		default_vec3      = {1, 2, 3},
		instance_editable = true,
	})

	init_uid := engine.vg_add_node(&g, .Event_Init, {0, 0})
	ba_uid   := engine.vg_add_call_proc_node(&g, ba_entry, {260, 0})
	if ban := engine.vg_find_node(&g, ba_uid); ban != nil {
		// Set action_name="Jump", target_proc="On_Jump", trigger=.Pressed
		if len(ban.inputs) > 2 { ban.inputs[2].default_str = strings.clone("Jump") }
		if len(ban.inputs) > 3 { ban.inputs[3].default_str = strings.clone("On_Jump") }
		if len(ban.inputs) > 4 { ban.inputs[4].default_u64 = 0 }
	}
	append(&g.wires, engine.VG_Wire{from_uid = init_uid, from_pin = 0, to_uid = ba_uid, to_pin = 0})

	// Custom event On_Jump -> pure linalg.cross(st.text_location, {0, 1, 0}) -> hot.print_3d("Jumped!", pos)
	ev_uid    := engine.vg_add_node(&g, .Custom_Proc_Entry, {0, 220}, "On_Jump")
	tl_uid    := engine.vg_add_node(&g, .Get_Variable, {0, 360}, "text_location")
	cross_uid := engine.vg_add_call_proc_node(&g, cr_entry, {260, 360})
	if cn := engine.vg_find_node(&g, cross_uid); cn != nil && len(cn.inputs) >= 2 {
		cn.inputs[1].default_vec3 = {0, 1, 0}
	}
	p3d_uid := engine.vg_add_call_proc_node(&g, p3_entry, {540, 220})
	if pn := engine.vg_find_node(&g, p3d_uid); pn != nil && len(pn.inputs) >= 3 {
		pn.inputs[1].default_str = strings.clone("Jumped!")
	}
	append(&g.wires, engine.VG_Wire{from_uid = ev_uid, from_pin = 1, to_uid = p3d_uid, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = tl_uid, from_pin = 0, to_uid = cross_uid, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = cross_uid, from_pin = 0, to_uid = p3d_uid, to_pin = 2})

	clean_src := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "adv_test_pkg")
	testing.expectf(t, !strings.contains(clean_src, "\"core:math\""), "must NOT emit unused `core:math` import!\n%s", clean_src)
	testing.expectf(t, strings.contains(clean_src, "\"haati:engine/hot_api\""), "must emit `haati:engine/hot_api`\n%s", clean_src)
	testing.expectf(t, strings.contains(clean_src, "\"core:math/linalg\""), "must emit `core:math/linalg`\n%s", clean_src)
	testing.expectf(t, strings.contains(clean_src, "self: hot.Hot_Entity") && strings.contains(clean_src, ".Pressed"), "on_init must receive `self: hot.Hot_Entity` and `.Pressed` must emit cleanly!\n%s", clean_src)

	// Compile-verify the generated file with the real bundled Odin compiler (`-vet-unused`!)
	eng_r := engine.engine_root(context.temp_allocator)
	tmp_dir, _ := filepath.join({eng_r, "builds", "test_universal_bp_tmp"}, context.temp_allocator)
	os.make_directory(tmp_dir)
	defer {
		if f_p, err := filepath.join({tmp_dir, "adv_universal_bp.odin"}, context.temp_allocator); err == nil do os.remove(f_p)
		if l_p, err := filepath.join({tmp_dir, "chk.log"}, context.temp_allocator); err == nil do os.remove(l_p)
		os.remove(tmp_dir)
	}

	out_file, _ := filepath.join({tmp_dir, "adv_universal_bp.odin"}, context.temp_allocator)
	w_err := os.write_entire_file(out_file, transmute([]u8)clean_src)
	testing.expect(t, w_err == nil, "must write temporary transpiled .odin file")

	odin_bin, _ := filepath.join({eng_r, "tools", "odin", "odin.exe"}, context.temp_allocator)
	haati_dir, _ := filepath.join({eng_r, "haati"}, context.temp_allocator)
	chk_log, _ := filepath.join({tmp_dir, "chk.log"}, context.temp_allocator)
	haati_flag := fmt.tprintf("-collection:haati=%s", haati_dir)

	bp, started := engine.bg_process_start_to_file(
		eng_r,
		{odin_bin, "check", tmp_dir, haati_flag, "-no-entry-point", "-ignore-unknown-attributes", "-vet-unused"},
		nil,
		chk_log,
	)
	testing.expect(t, started, "bundled odin.exe check must launch")
	exited, code := engine.bg_process_wait(&bp, 60000)
	log_raw, _ := os.read_entire_file(chk_log, context.temp_allocator)
	testing.expectf(t, exited && code == 0, "real bundled `odin.exe check -vet-unused` failed (exit=%d):\n%s\n\nGenerated source:\n%s", code, string(log_raw), clean_src)
}

@(test)
test_bodin_v2_call_proc_roundtrip_zero_leaks :: proc(t: ^testing.T) {
	engine.proc_catalog_init()
	defer engine.proc_catalog_shutdown()
	engine.proc_catalog_wait_idle()

	ba_entry, ok_ba := engine.proc_catalog_find_entry("haati:engine/hot_api", "bind_action", context.temp_allocator)
	testing.expect(t, ok_ba, "hot.bind_action must resolve")
	if !ok_ba do return

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, runtime.default_allocator(), runtime.default_allocator())
	defer mem.tracking_allocator_destroy(&track)
	talloc := mem.tracking_allocator(&track)

	prev := context.allocator
	context.allocator = talloc
	g: engine.Visual_Graph
	engine.vg_ensure_default_spaces(&g)
	uid := engine.vg_add_call_proc_node(&g, ba_entry, {120, 80})
	n_orig := engine.vg_find_node(&g, uid)
	testing.expect(t, n_orig != nil && n_orig.kind == .Call_Proc && n_orig.call_import_path == "haati:engine/hot_api", "vg_add_call_proc_node must populate Call_Proc metadata")

	b2_txt := engine.vg_serialize_bodin_v2(&g, {10, 20}, 1.25, 1, context.temp_allocator)
	testing.expect(t, strings.contains(b2_txt, "call_imp ") && strings.contains(b2_txt, "pin_enum "), "serialized .bodin v2 must emit `call_imp` and `pin_enum`")

	g_rt: engine.Visual_Graph
	_, _, _, ok_p := engine.vg_parse_bodin_v2(&g_rt, b2_txt)
	testing.expect(t, ok_p && engine.vg_graphs_equal(&g, &g_rt), ".bodin v2 Call_Proc roundtrip must equal original graph")

	engine.vg_destroy_graph(&g)
	engine.vg_destroy_graph(&g_rt)
	context.allocator = prev

	testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "Visual_Graph Call_Proc roundtrip leaked %d allocs, %d bad_frees", len(track.allocation_map), len(track.bad_free_array))
}
