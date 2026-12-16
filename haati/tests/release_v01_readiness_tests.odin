package tests

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "haati:engine/catalog"
import ow "haati:engine/overwatch_ipc"

// Regression tests for the v0.1.0-alpha release-readiness blockers:
//   1. Privacy redaction in Overwatch hang logs & Wolf Guard `last_crash_meta.txt` (`project_root_hash=` in both external-project and `--no-project` modes).
//   2. Standalone `.pak` catalog export closure (always ships `packages/essentials/*` from fallback/root, ships multi-scene project graphs, excludes `editor_only = true` packages and unreferenced assets).
//   3. Packaging fallback (`haati/editor/haati.res`), dead `plugins/moonhug_animation/` removal, and version/docs accuracy.

@(test)
test_release_v01_privacy_redaction_and_vault_recovery_hash :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	prev_alloc := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer {
		free_all(context.temp_allocator)
		context.allocator = prev_alloc
		testing.expectf(t, len(track.allocation_map) == 0, "leaked %d allocations", len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "detected %d bad frees", len(track.bad_free_array))
		mem.tracking_allocator_destroy(&track)
	}

	eng_root  := `C:\Users\SecretDev\Desktop\Haati-main\Haati_Engine`
	proj_root := `C:\Users\SecretDev\Games\MyProject`

	// A. Simulated DbgHelp hang stack trace must strip host username & drive roots completely.
	eng_file  := `C:\Users\SecretDev\Desktop\Haati-main\Haati_Engine\haati\editor\wolf_guard.odin`
	proj_file := `C:\Users\SecretDev\Games\MyProject\assets\scripts\player.odin`
	ext_file  := `C:\Users\SecretDev\AppData\Local\Temp\third_party.dll`

	red_eng  := ow.redact_report_path(eng_file, eng_root, proj_root, context.temp_allocator)
	red_proj := ow.redact_report_path(proj_file, eng_root, proj_root, context.temp_allocator)
	red_ext  := ow.redact_report_path(ext_file, eng_root, proj_root, context.temp_allocator)

	testing.expect_value(t, red_eng, "<engine>/haati/editor/wolf_guard.odin")
	testing.expect_value(t, red_proj, "<project>/assets/scripts/player.odin")
	testing.expect_value(t, red_ext, "<external>/third_party.dll")

	raw_hang := fmt.tprintf(
		"  #00 editor.draw_frame  [%s:142]\n  #01 player.tick  [%s:88]\n  #02 ext_call  [%s:9]\n",
		eng_file, proj_file, ext_file,
	)
	red_hang := ow.redact_report_text(raw_hang, eng_root, proj_root, context.temp_allocator)
	testing.expect(t, !strings.contains(red_hang, "SecretDev"), "redacted hang log must never contain OS username")
	testing.expect(t, !strings.contains(red_hang, `C:\Users\`), "redacted hang log must never contain C:\\Users\\")
	testing.expect(t,
		strings.contains(red_hang, `<engine>\haati\editor\wolf_guard.odin:142`) ||
		strings.contains(red_hang, `<engine>/haati/editor/wolf_guard.odin:142`),
		"engine-relative path must remain readable",
	)
	testing.expect(t,
		strings.contains(red_hang, `<project>\assets\scripts\player.odin:88`) ||
		strings.contains(red_hang, `<project>/assets/scripts/player.odin:88`),
		"project-relative path must remain readable",
	)

	// B. `hash_project_root` determinism across separators, trailing slash, and case.
	h1 := ow.hash_project_root(`C:\Users\SecretDev\Games\MyProject\`)
	h2 := ow.hash_project_root(`c:/users/secretdev/games/myproject`)
	h3 := ow.hash_project_root(`C:\Users\SecretDev\Games\OtherProject`)
	testing.expect(t, h1 != 0 && h1 == h2, "hash_project_root must normalize slashes, trailing slash, and case")
	testing.expect(t, h1 != h3, "distinct projects must hash distinctly")

	// C. External-project spill writes `project_root_hash=` (project) and `<project>/...` scene path.
	vault_buf := make([]u8, ow.WD_VAULT_TABS_ZONE_OFF + 256, context.temp_allocator)
	hdr := (^ow.Wolf_Guard_Vault_Header)(raw_data(vault_buf))
	hdr.magic = ow.WD_VAULT_MAGIC

	sc_raw := `C:\Users\SecretDev\Games\MyProject\assets\scenes\boot.scene`
	copy(hdr.scene_path_buf[:len(sc_raw)], sc_raw)
	hdr.scene_path_len = u32(len(sc_raw))
	intrinsics.atomic_store(&hdr.meta_seq, u32(2))

	tabs_raw := `{"tabs":[]}`
	copy(vault_buf[ow.WD_VAULT_TABS_ZONE_OFF : ow.WD_VAULT_TABS_ZONE_OFF + len(tabs_raw)], tabs_raw)
	hdr.tabs_json_len = u32(len(tabs_raw))
	intrinsics.atomic_store(&hdr.tabs_seq, u32(2))

	rec_dir :: "haati/tests/fixtures/_v01_vault_privacy_rec"
	_remove_tree(rec_dir)
	defer _remove_tree(rec_dir)

	spill := ow.spill_vault_recovery_to_disk(
		raw_data(vault_buf),
		rec_dir,
		"unit_test_privacy",
		max_keep     = 2,
		allocator    = context.temp_allocator,
		project_root = proj_root,
		engine_root  = eng_root,
	)
	testing.expect(t, spill.spilled, "simulated external-project vault spill must succeed")
	if meta_bytes, merr := os.read_entire_file(rec_dir + "/last_crash_meta.txt", context.temp_allocator); merr == nil {
		meta_s := string(meta_bytes)
		testing.expect(t, strings.contains(meta_s, fmt.tprintf("project_root_hash=%016x", h1)), "external spill must record project hash")
		testing.expect(t, strings.contains(meta_s, "scene_path=<project>/assets/scenes/boot.scene"), "scene_path must redact to <project>/...")
		testing.expect(t, !strings.contains(meta_s, "project_root="), "last_crash_meta.txt must not emit plaintext project_root=")
		testing.expect(t, !strings.contains(meta_s, "SecretDev") && !strings.contains(meta_s, `C:\Users\`), "must never leak username")
	} else {
		testing.expect(t, false, "last_crash_meta.txt must exist")
	}

	// D. `--no-project` spill (`project_root = ""`, `engine_root = eng_root`) hashes `engine_root`
	//    (matching `wolf_guard.odin` Safe Hub `engine.engine_root()`) and redacts to `<engine>/...`.
	sc_eng := `C:\Users\SecretDev\Desktop\Haati-main\Haati_Engine\haati\assets\scenes\boot.scene`
	hdr.scene_path_buf = {}
	copy(hdr.scene_path_buf[:len(sc_eng)], sc_eng)
	hdr.scene_path_len = u32(len(sc_eng))
	intrinsics.atomic_store(&hdr.meta_seq, u32(4))

	spill_np := ow.spill_vault_recovery_to_disk(
		raw_data(vault_buf),
		rec_dir,
		"unit_test_no_project",
		max_keep     = 2,
		allocator    = context.temp_allocator,
		project_root = "",
		engine_root  = eng_root,
	)
	testing.expect(t, spill_np.spilled, "simulated --no-project vault spill must succeed")
	if meta_bytes, merr := os.read_entire_file(rec_dir + "/last_crash_meta.txt", context.temp_allocator); merr == nil {
		meta_s := string(meta_bytes)
		want_eng_hash := fmt.tprintf("project_root_hash=%016x", ow.hash_project_root(eng_root))
		testing.expect(t, strings.contains(meta_s, want_eng_hash), "--no-project spill hash must match engine_root")
		testing.expect(t, strings.contains(meta_s, "scene_path=<engine>/haati/assets/scenes/boot.scene"), "--no-project scene_path must redact to <engine>/...")
		testing.expect(t, !strings.contains(meta_s, "SecretDev") && !strings.contains(meta_s, `C:\Users\`), "must never leak username in --no-project mode")
	} else {
		testing.expect(t, false, "--no-project last_crash_meta.txt must exist")
	}
}

@(test)
test_release_v01_catalog_export_essentials_and_multi_scene_closure :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	prev_alloc := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer {
		free_all(context.temp_allocator)
		context.allocator = prev_alloc
		testing.expectf(t, len(track.allocation_map) == 0, "leaked %d allocations", len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "detected %d bad frees", len(track.bad_free_array))
		mem.tracking_allocator_destroy(&track)
	}

	proj_root  :: "haati/tests/fixtures/_v01_pak_proj"
	fb_root    :: "haati/tests/fixtures/_v01_pak_engine_fb"
	lib_dir    :: proj_root + "/library"
	cat_path   :: lib_dir + "/catalog.bin"
	out_single :: "haati/tests/fixtures/_v01_pak_closure_single"
	out_multi  :: "haati/tests/fixtures/_v01_pak_closure_multi"

	_remove_tree(proj_root)
	_remove_tree(fb_root)
	_remove_tree(out_single)
	_remove_tree(out_multi)
	defer {
		_remove_tree(proj_root)
		_remove_tree(fb_root)
		_remove_tree(out_single)
		_remove_tree(out_multi)
	}

	_ = os.make_directory_all(proj_root + "/assets/scenes")
	_ = os.make_directory_all(lib_dir)
	_ = os.make_directory_all(fb_root + "/packages/essentials/shaders")
	_ = os.make_directory_all(fb_root + "/packages/demo_ed/assets")

	g_boot   :: "10000000-0000-4000-8000-000000000001"
	g_level2 :: "10000000-0000-4000-8000-000000000002"
	g_used1  :: "10000000-0000-4000-8000-000000000003"
	g_used2  :: "10000000-0000-4000-8000-000000000004"
	g_unused :: "10000000-0000-4000-8000-000000000005"
	g_ess    :: "10000000-0000-4000-8000-000000000006"
	g_edonly :: "10000000-0000-4000-8000-000000000007"

	_ = os.write_entire_file(proj_root + "/assets/scenes/boot.scene", transmute([]u8)string(`{"mat":"` + g_used1 + `"}`))
	_ = os.write_entire_file(proj_root + "/assets/scenes/level2.scene", transmute([]u8)string(`{"mat":"` + g_used2 + `"}`))
	_ = os.write_entire_file(proj_root + "/assets/used1.mat", transmute([]u8)string("albedo = 1"))
	_ = os.write_entire_file(proj_root + "/assets/used2.mat", transmute([]u8)string("albedo = 2"))
	_ = os.write_entire_file(proj_root + "/assets/unused.mat", transmute([]u8)string("albedo = 0"))
	_ = os.write_entire_file(fb_root + "/packages/essentials/shaders/default.mat", transmute([]u8)string("pbr = 1"))
	_ = os.write_entire_file(fb_root + "/packages/demo_ed/haati.plugin", transmute([]u8)string("name = demo_ed\neditor_only = true\n"))
	_ = os.write_entire_file(fb_root + "/packages/demo_ed/assets/editor_demo.mat", transmute([]u8)string("demo = 1"))

	cf: catalog.File
	cf.version = catalog.VERSION
	cf.boot_scene = g_boot
	cf.assets = make(map[string]catalog.Entry, 8, context.temp_allocator)
	cf.assets[g_boot]   = catalog.Entry{path = "assets/scenes/boot.scene"}
	cf.assets[g_level2] = catalog.Entry{path = "assets/scenes/level2.scene"}
	cf.assets[g_used1]  = catalog.Entry{path = "assets/used1.mat"}
	cf.assets[g_used2]  = catalog.Entry{path = "assets/used2.mat"}
	cf.assets[g_unused] = catalog.Entry{path = "assets/unused.mat"}
	cf.assets[g_ess]    = catalog.Entry{path = "packages/essentials/shaders/default.mat"}
	cf.assets[g_edonly] = catalog.Entry{path = "packages/demo_ed/assets/editor_demo.mat"}
	testing.expect(t, catalog.save(&cf, cat_path), "catalog.save must succeed")

	// 1. Single-scene export (`include_all_project_scenes = false`) must STILL ship `packages/essentials/*`
	//    from `fallback_root`, while excluding secondary scenes, `editor_only` packages, and unreferenced assets.
	ok_single := catalog.export_from(
		cat_path,
		out_single,
		boot_scene                 = "assets/scenes/boot.scene",
		root                       = proj_root,
		fallback_root              = fb_root,
		include_all_project_scenes = false,
	)
	testing.expect(t, ok_single, "single-scene catalog export must succeed")
	if ok_single {
		raw_s, rerr := os.read_entire_file(out_single + "/catalog.bin", context.temp_allocator)
		testing.expect(t, rerr == nil)
		if parsed, pok := catalog.parse(raw_s, context.temp_allocator); pok {
			testing.expect(t, g_boot in parsed.assets, "boot scene must ship")
			testing.expect(t, g_used1 in parsed.assets, "boot scene dependency must ship")
			testing.expect(t, g_ess in parsed.assets, "packages/essentials/* must ALWAYS ship even with --scene")
			testing.expect(t, !(g_edonly in parsed.assets), "editor_only = true packages must never ship")
			testing.expect(t, !(g_level2 in parsed.assets), "strict single-scene export must omit unreferenced level2.scene")
			testing.expect(t, !(g_used2 in parsed.assets), "strict single-scene export must omit level2 dependency")
			testing.expect(t, !(g_unused in parsed.assets), "unreferenced asset must not ship")
		} else {
			testing.expect(t, false, "exported single-scene catalog must parse")
		}
	}

	// 2. Project multi-scene export (`include_all_project_scenes = true`) ships boot.scene,
	//    level2.scene, both scenes' transitive dependencies, AND packages/essentials/* from `fallback_root`,
	//    while excluding both `editor_only = true` packages and unreferenced project assets.
	ok_multi := catalog.export_from(
		cat_path,
		out_multi,
		boot_scene                 = "assets/scenes/boot.scene",
		root                       = proj_root,
		fallback_root              = fb_root,
		include_all_project_scenes = true,
	)
	testing.expect(t, ok_multi, "multi-scene project catalog export must succeed")
	if ok_multi {
		raw_m, rerr := os.read_entire_file(out_multi + "/catalog.bin", context.temp_allocator)
		testing.expect(t, rerr == nil)
		if parsed, pok := catalog.parse(raw_m, context.temp_allocator); pok {
			testing.expect(t, g_boot in parsed.assets, "boot scene must ship")
			testing.expect(t, g_level2 in parsed.assets, "secondary project scene must ship when include_all_project_scenes=true")
			testing.expect(t, g_used1 in parsed.assets, "boot scene dependency must ship")
			testing.expect(t, g_used2 in parsed.assets, "secondary project scene dependency must ship via BFS")
			testing.expect(t, g_ess in parsed.assets, "packages/essentials/* must ship from fallback_root")
			testing.expect(t, !(g_edonly in parsed.assets), "editor_only = true packages must stay excluded in multi-scene mode")
			testing.expect(t, !(g_unused in parsed.assets), "unreferenced project asset must stay excluded")
		} else {
			testing.expect(t, false, "exported multi-scene catalog must parse")
		}
	}
}

@(test)
test_release_v01_dead_plugin_fallback_res_and_docs_hygiene :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	prev_alloc := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer {
		free_all(context.temp_allocator)
		context.allocator = prev_alloc
		testing.expectf(t, len(track.allocation_map) == 0, "leaked %d allocations", len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "detected %d bad frees", len(track.bad_free_array))
		mem.tracking_allocator_destroy(&track)
	}

	// A. Dead `plugins/moonhug_animation` must be completely removed and absent from generated plugin types.
	testing.expect(t, !os.exists("plugins/moonhug_animation"), "dead plugins/moonhug_animation directory must be removed")
	testing.expect(t, !os.exists("haati/packages/moonhug_animation"), "haati/packages/moonhug_animation must not exist")
	if gen_raw, gerr := os.read_entire_file("haati/editor/plugin_types_generated.odin", context.temp_allocator); gerr == nil {
		testing.expect(t, !strings.contains(string(gen_raw), "moonhug_animation"), "plugin_types_generated.odin must not contain stale moonhug_animation entries")
	}

	// B. Precompiled Windows icon resource fallback (`haati/editor/haati.res`) must exist so packaging & fresh clones work without rc.exe.
	if res_raw, rerr := os.read_entire_file("haati/editor/haati.res", context.temp_allocator); rerr == nil {
		testing.expect(t, len(res_raw) > 64, "haati/editor/haati.res fallback resource must be non-empty")
	} else {
		testing.expect(t, false, "haati/editor/haati.res must exist for rc.exe-free builds")
	}

	// C. Release version & user-facing docs factual alignment.
	if ver_raw, verr := os.read_entire_file("haati/version", context.temp_allocator); verr == nil {
		testing.expect_value(t, strings.trim_space(string(ver_raw)), "0.1.0")
	} else {
		testing.expect(t, false, "haati/version must exist")
	}
	if readme_raw, rerr := os.read_entire_file("README.md", context.temp_allocator); rerr == nil {
		rs := string(readme_raw)
		testing.expect(t, strings.contains(rs, "v0.1.0-alpha"), "README.md must state v0.1.0-alpha status")
		testing.expect(t, strings.contains(rs, "haati.project") && !strings.contains(rs, "haati_project.json"), "README.md must name haati.project")
		testing.expect(t, strings.contains(rs, "haati.plugin") && !strings.contains(rs, "haati_plugin.meta"), "README.md must name haati.plugin")
		testing.expect(t, strings.contains(rs, "plugins/physics2d") && !strings.contains(rs, "core_components/physics2d"), "README.md must place physics2d under plugins/")
		testing.expect(t, !strings.contains(rs, "plugins/physics3d") && !strings.contains(rs, "plugins/cad_csg"), "README.md must reference core_components/")
	}
	if chg_raw, cerr := os.read_entire_file("CHANGELOG.md", context.temp_allocator); cerr == nil {
		cs := string(chg_raw)
		testing.expect(t, strings.contains(cs, "## v0.1.0-alpha"), "CHANGELOG.md must include v0.1.0-alpha release notes")
		testing.expect(t, !strings.contains(cs, "docs/architecture/navmesh_eqs_cubemap_probes.md"), "CHANGELOG.md must not link to missing docs/ files")
	}
	if man_raw, merr := os.read_entire_file("MANUAL.md", context.temp_allocator); merr == nil {
		ms := string(man_raw)
		testing.expect(t, !strings.contains(ms, "haati/hot_scripts/"), "MANUAL.md must not point users to retired haati/hot_scripts/")
		testing.expect(t, strings.contains(ms, "haati.project") && !strings.contains(ms, "haati_project.json"), "MANUAL.md must name haati.project")
	}
	if vm_raw, verr := os.read_entire_file("haati/editor/view_manual.odin", context.temp_allocator); verr == nil {
		testing.expect(t, !strings.contains(string(vm_raw), "haati_project.json"), "view_manual.odin must name haati.project")
	}
}
