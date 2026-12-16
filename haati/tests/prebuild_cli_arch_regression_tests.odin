package tests

// =============================================================================
// Prebuild Codegen, CLI Toolchain, MCP Shim, Architecture & Hygiene Regression Suite
// =============================================================================

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"

import engine "haati:engine"
import catalog "haati:engine/catalog"
import core "haati:engine/core"
import gfx "haati:engine/gfx"
import ow "haati:engine/overwatch_ipc"
import inspector "haati:editor/inspector"
import inspector_panel "haati:editor/inspector_panel"
import hooks "haati:editor/plugin_hooks"
import decgen "haati:prebuild/decorator_gen"
import gendb "haati:prebuild/gen_db"
import facts "haati:prebuild/gen_facts"
import common "haati:tests/common"

@(private = "file")
_arch_tmp_dir :: proc(tag: string) -> string {
	dir, _ := filepath.join({"builds", fmt.tprintf("_haati_%s_%d", tag, os.get_pid())}, context.temp_allocator)
	common.remove_tree(dir)
	_ = os.make_directory_all(dir)
	return dir
}

@(test)
test_r2_6_pool_generation_never_wraps_to_zero :: proc(t: ^testing.T) {
	p: core.Pool(u32, 4)
	core.pool_init(&p)
	defer core.pool_free(&p)

	h, ptr := core.pool_create(&p)
	ptr^ = 77
	testing.expect(t, h.generation == 1, "initial slot generation must be 1")

	p._slots[h.index].generation = max(u16)
	h.generation = max(u16)
	core.pool_destroy(&p, h)

	h2, ptr2 := core.pool_create(&p)
	ptr2^ = 88
	testing.expect(t, h2.generation != 0, "pool generation must never wrap to 0")
	testing.expect(t, !core.pool_valid(&p, core.Handle{}), "zeroed Handle{} must NEVER validate against a live slot")
	core.pool_destroy(&p, h2)
}

@(test)
test_r2_6_hot_input_table_reuses_native_target_slots :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)
	defer engine.hot_input_reset_all()

	dummy_cb :: proc(_: u8, _: bool, _: rawptr) -> bool { return false }
	dummy_owner := int(123)
	for _ in 0 ..< 200 {
		h := engine.hot_input_bind_native_action(1, 5, dummy_cb, &dummy_owner)
		testing.expect(t, h != 0, "bind must succeed across repeated cycles")
		engine.hot_input_unbind_native_channel(1, &dummy_owner)
	}
	for _ in 0 ..< 100 {
		h := engine.hot_input_bind_native_action(1, 5, dummy_cb, &dummy_owner)
		testing.expect(t, h != 0, "replacing native action binding must recycle target slot")
	}
	tel := engine.hot_input_telemetry()
	testing.expect(t, tel.total_slots == 1 && tel.active_slots <= tel.total_slots, "replacing leaves 1 slot")
}

@(test)
test_r2_6_project_slug_canonical_rules :: proc(t: ^testing.T) {
	testing.expect_value(t, engine.project_slug_from_name("My--Game", context.temp_allocator), "my_game")
	testing.expect_value(t, engine.project_slug_from_name("My.Cool Game!", context.temp_allocator), "my_cool_game")
	testing.expect_value(t, engine.project_slug_from_name("123 Test", context.temp_allocator), "p_123_test")
	testing.expect_value(t, engine.project_slug_from_name("", context.temp_allocator), "game_project")
	testing.expect_value(t, engine.project_slug_from_name("___---", context.temp_allocator), "game_project")
}

@(test)
test_r2_6_wolf_guard_ipc_rejects_zero_crc_tampering :: proc(t: ^testing.T) {
	payload_str := "corrupted_scene_payload_for_crc_check"
	buf_len := int(ow.WD_VAULT_SCENE_SLOT0_OFF) + len(payload_str) + 64
	buf := make([]u8, buf_len, runtime.default_allocator())
	defer delete(buf, runtime.default_allocator())

	hdr := cast(^ow.Wolf_Guard_Vault_Header)raw_data(buf)
	hdr.v4_double_buf_active = 1; hdr.scene_active_slot = 0
	hdr.scene_slot_seq[0] = 2; hdr.scene_slot_has[0] = 1
	hdr.scene_slot_len[0] = u32(len(payload_str)); hdr.scene_slot_crc[0] = 0
	mem.copy(rawptr(uintptr(raw_data(buf)) + ow.wd_vault_scene_slot_offset(0)), raw_data(payload_str), len(payload_str))

	got, has, valid := ow.wd_vault_read_scene_zone(raw_data(buf), context.temp_allocator)
	testing.expect(t, !valid && !has && got == nil, "Zeroed slot_crc must be rejected")

	hdr.scene_slot_crc[0] = hash.crc32(transmute([]u8)payload_str)
	got2, has2, valid2 := ow.wd_vault_read_scene_zone(raw_data(buf), context.temp_allocator)
	testing.expect(t, valid2 && has2 && string(got2) == payload_str, "Valid CRC32 slot must read back identically")
}

@(test)
test_r2_6_os_write_file_atomic_roundtrip :: proc(t: ^testing.T) {
	dir := _arch_tmp_dir("r2_6_atomic")
	defer common.remove_tree(dir)
	path, _ := filepath.join({dir, "atomic_test.bin"}, context.temp_allocator)

	testing.expect(t, engine.os_write_file_atomic(path, transmute([]u8)string("version_one_payload")), "initial atomic write")
	testing.expect(t, engine.os_write_file_atomic(path, transmute([]u8)string("version_two_replaced_cleanly")), "replacement atomic write")
	read_back, err := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, err == nil && string(read_back) == "version_two_replaced_cleanly", "atomic file matches replaced payload")
}

@(test)
test_r2_6_scene_append_failure_preserves_existing_file :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	dir := _arch_tmp_dir("r2_6_preserve")
	defer common.remove_tree(dir)
	path, _ := filepath.join({dir, "preserve_existing.scene"}, context.temp_allocator)
	sentinel := "ORIGINAL_EXISTING_FILE_SENTINEL_DO_NOT_OVERWRITE"
	_ = os.write_entire_file(path, transmute([]u8)sentinel)

	roots := [1]engine.Transform_Handle{engine.transform_new("Subtree_Obj")}
	ok := engine.scene_save_subtrees_to_file(tc.scene, roots[:], nil, nil, nil, "Root", path, append_to_existing = true)
	testing.expect(t, !ok, "append_to_existing must fail when existing file cannot be merged")
	after, rerr := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, rerr == nil && string(after) == sentinel, "Failed append must NEVER overwrite existing file")
}

@(test)
test_r3_6_mcp_tools_generated_zero_double_escaped_quotes :: proc(t: ^testing.T) {
	p := engine.engine_file_path("haati/editor/mcp_tools_generated.odin", context.temp_allocator)
	raw, err := os.read_entire_file(p, context.temp_allocator)
	testing.expectf(t, err == nil && len(raw) > 0, "expected readable %s", p)
	if err != nil do return
	txt := string(raw)
	testing.expect(t, !strings.contains(txt, `\\\\\"`), "mcp_tools_generated.odin must not contain quadruple-escaped quotes")
	for line in strings.split_lines(txt, context.temp_allocator) {
		di := strings.index(line, "description = ")
		si := strings.index(line, ", schema = ")
		if di >= 0 && si > di {
			testing.expectf(t, !strings.contains(line[di:si], `\\\"`), "double-escaped quote in description: %s", line[di:si])
		}
	}
}

@(test)
test_r3_6_bp_catalog_generated_clean_pins_and_purity :: proc(t: ^testing.T) {
	p := engine.engine_file_path("haati/engine/bp_catalog_generated.odin", context.temp_allocator)
	raw, err := os.read_entire_file(p, context.temp_allocator)
	testing.expectf(t, err == nil && len(raw) > 0, "expected readable %s", p)
	if err != nil do return
	txt := string(raw)

	testing.expect(t, !strings.contains(txt, `{name = "^"`) && !strings.contains(txt, `{name = "["`), "no corrupted unnamed return pin names")
	testing.expect(t, !strings.contains(txt, `{name = "$T", pin_type = .Struct_Val, odin_type = ""`) && !strings.contains(txt, "$T: ,"), "clean $T: typeid")

	for ent in engine.BP_STATIC_HOT_API_CATALOG {
		testing.expectf(t, ent.name != "build_state_schema" && ent.name != "cast_slot_ptr" && ent.name != "eqs_result_cast_slice" && ent.name != "to_cstr_temp" && ent.name != "copy_cstr_buf",
			"internal helper %q must not leak", ent.name)
		if ent.import_path == "haati:engine/csg" || ent.import_path == "haati:engine/vfx" ||
		   (ent.import_path == "haati:engine/audio" && ent.name != "is_voice_playing") ||
		   ent.name == "state" || strings.has_prefix(ent.name, "state_") || ent.name == "collide_and_slide" || ent.name == "async_write_file" {
			testing.expectf(t, !ent.is_pure, "mutating %s.%s must have is_pure = false", ent.import_alias, ent.name)
		}
		if ent.import_path == "haati:engine/move" && strings.has_prefix(ent.name, "apply_") {
			testing.expectf(t, ent.is_pure, "stateless kinematics math move.%s must have is_pure = true", ent.name)
		}
	}
}

@(test)
test_r4_6_decorator_gen_quote_safety_and_injection_defense :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	{
		calls, raw := decgen.parse_decor_calls_from_tag(`decor:tooltip(text="Say \"hi\"")`, "engine")
		defer { delete(calls); delete(raw) }
		testing.expect(t, len(calls) == 1 && calls[0].call_with_ctx == `decorator_tooltip(ctx=ctx, text="Say \"hi\"")`, "escaped quotes preserved")
	}
	{
		calls, raw := decgen.parse_decor_calls_from_tag(`decor:tooltip(text="x\"; evil(); //")`, "engine")
		defer { delete(calls); delete(raw) }
		testing.expect(t, len(calls) == 1 && calls[0].call_with_ctx == `decorator_tooltip(ctx=ctx, text="x\"; evil(); //")`, "quote-breakout trapped")
	}
	{
		calls, raw := decgen.parse_decor_calls_from_tag(`decor:tooltip(text="x"; evil())`, "engine")
		defer { delete(calls); delete(raw) }
		testing.expect_value(t, len(calls), 0)
	}
	{
		calls, raw := decgen.parse_decor_calls_from_tag(`decor:header("A = B")`, "engine")
		defer { delete(calls); delete(raw) }
		testing.expect(t, len(calls) == 1 && calls[0].call_with_ctx == `decorator_header(ctx, "A = B")`, "positional '=' inside string")
	}
	{
		calls, raw := decgen.parse_decor_calls_from_tag(`decor:button(fire_shot, label="row=99 label=nope", row=-2)`, "weapons")
		defer { delete(calls); delete(raw) }
		testing.expect(t, len(calls) == 1 && calls[0].row == -2 && strings.has_prefix(calls[0].call_with_ctx, `decorator_button(ctx, weapons.fire_shot,`), "button rewrite quote-aware")
	}
	{
		calls, raw := decgen.parse_decor_calls_from_tag(`decor:button(bad+ident(), label="X")`, "weapons")
		defer { delete(calls); delete(raw) }
		testing.expect_value(t, len(calls), 0)
	}
}

@(test)
test_r4_6_gen_facts_host_filtering_and_scanners :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	runnables := []facts.Runnable_Pkg{
		{name = "app", path = "haati/packages/app"},
		{name = "other_game", path = "haati/packages/other_game"},
	}
	testing.expect_value(t, facts.package_root("haati/packages/haati_demos/sub_demo", "sub_demo"), "haati_demos")
	testing.expect_value(t, facts.package_root("haati/packages/other_game/util", "other_util"), "other_game")
	testing.expect_value(t, facts.package_root("haati/engine", "engine"), "engine")

	testing.expect(t, !facts.is_included_for_host(runnables, "app", facts.package_root("haati/packages/other_game/util", "other_util")), "foreign runnable excluded")
	testing.expect(t, facts.is_included_for_host(runnables, "app", facts.package_root("haati/packages/app/sub", "app_sub")), "host subpackage included")
	testing.expect(t, !facts.is_included_for_host(runnables, "app", facts.package_root("haati/packages/haati_demos/sub", "demo_sub")), "editor_only excluded")

	src_imp := "package test_pkg\n// import \"haati:packages/commented\"\n/*\nimport \"haati:packages/in_block\"\n*/\nraw_str := `\nimport \"haati:packages/in_raw\"\n`\nimport_var := \"haati:packages/not_imp\"\n@(require) import \"haati:packages/audio\"\nimport seq \"haati:packages/sequencer/tweens\"\n"
	imps := make([dynamic]facts.Plugin_Import, context.temp_allocator)
	facts.plugin_scan_imports_src(src_imp, "test.odin", &imps)
	testing.expect(t, len(imps) == 2 && imps[0].path == "audio" && imps[1].path == "sequencer/tweens", "plugin_scan_imports_src")

	src_guid := "package test_pkg\n@(typ_guid = {\n\tguid = \"11111111-2222-4333-8444-555555555555\",\n\tmenu_assets_create = { file_name = \"Foo.asset\", order = 10 },\n})\n@(component)\nMultiLineAsset :: struct { x: f32 }\n"
	decls := make([dynamic]facts.Plugin_Type_Decl, context.temp_allocator)
	facts.plugin_scan_typ_guids(src_guid, "test_pkg", "plugins/test_pkg", &decls)
	testing.expect(t, len(decls) == 1 && decls[0].guid == "11111111-2222-4333-8444-555555555555" && decls[0].name == "MultiLineAsset", "multi-line @(typ_guid)")
}

@(test)
test_r4_6_mcp_shim_jsonrpc_protocol_and_eof_framing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	eng_r := engine.engine_root(context.temp_allocator)
	odin_bin := common.bundled_odin_exe(context.temp_allocator)
	testing.expect(t, eng_r != "" && odin_bin != "", "bundled odin compiler and engine root must resolve")
	if eng_r == "" || odin_bin == "" do return

	tmp_dir := _arch_tmp_dir("r4_6_mcp_shim")
	defer common.remove_tree(tmp_dir)

	exe_ext :: ".exe" when ODIN_OS == .Windows else ""
	shim_bin, _ := filepath.join({tmp_dir, fmt.tprintf("mcp_shim%s", exe_ext)}, context.temp_allocator)
	haati_dir, _ := filepath.join({eng_r, "haati"}, context.temp_allocator)
	shim_pkg, _ := filepath.join({eng_r, "haati", "mcp_shim"}, context.temp_allocator)

	build_state, _, build_stderr, berr := os.process_exec({
		command     = {odin_bin, "build", shim_pkg, fmt.tprintf("-collection:haati=%s", haati_dir), "-ignore-unknown-attributes", "-vet-unused", fmt.tprintf("-out:%s", shim_bin), "-o:minimal"},
		working_dir = eng_r,
	}, context.temp_allocator)
	testing.expectf(t, berr == nil && build_state.exit_code == 0, "mcp_shim build failed: %v %s", berr, string(build_stderr))
	if berr != nil || build_state.exit_code != 0 do return

	fake_bridge, _ := filepath.join({tmp_dir, "no_bridge.json"}, context.temp_allocator)
	in_path, _     := filepath.join({tmp_dir, "in.jsonl"}, context.temp_allocator)
	out_path, _    := filepath.join({tmp_dir, "out.jsonl"}, context.temp_allocator)

	input := strings.concatenate({
		"{not valid json\n",
		"[1,2]\n",
		`{"jsonrpc":"2.0","id":7,"method":123}` + "\n",
		`{"jsonrpc":"2.0","method":"notifications/initialized"}` + "\n",
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}` + "\n",
		`{"jsonrpc":"2.0","id":99,"method":"ping"}`,
	}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(in_path, transmute([]u8)input) == nil, "write stdin fixture")

	in_f, ierr := os.open(in_path, {.Read, .Inheritable})
	testing.expect(t, ierr == nil, "open stdin fixture")
	if ierr != nil do return
	out_f, oerr := os.open(out_path, {.Create, .Write, .Trunc, .Inheritable}, os.Permissions_Read_Write_All)
	testing.expect(t, oerr == nil, "open stdout capture")
	if oerr != nil { os.close(in_f); return }

	p, perr := os.process_start({command = {shim_bin, fake_bridge}, working_dir = eng_r, stdin = in_f, stdout = out_f})
	os.close(in_f); os.close(out_f)
	testing.expectf(t, perr == nil, "start mcp_shim: %v", perr)
	if perr != nil do return

	st, werr := os.process_wait(p, 15 * time.Second)
	if werr != nil { _ = os.process_kill(p); _, _ = os.process_wait(p, 2 * time.Second) }
	testing.expectf(t, werr == nil && st.exit_code == 0, "mcp_shim exit err=%v code=%d", werr, st.exit_code)

	out_bytes, rerr := os.read_entire_file(out_path, context.temp_allocator)
	testing.expect(t, rerr == nil, "read stdout")
	lines := make([dynamic]string, 0, 8, context.temp_allocator)
	for l in strings.split_lines(string(out_bytes), context.temp_allocator) {
		if tr := strings.trim_space(l); tr != "" do append(&lines, tr)
	}
	testing.expectf(t, len(lines) == 5, "expected 5 JSON-RPC responses, got %d: %v", len(lines), lines[:])
	if len(lines) == 5 {
		testing.expect(t, strings.contains(lines[0], `"code":-32700`), "-32700 Parse error")
		testing.expect(t, strings.contains(lines[1], `"code":-32600`), "-32600 Invalid Request")
		testing.expect(t, strings.contains(lines[2], `"id":7`) && strings.contains(lines[2], `"code":-32600`), "-32600 non-string method")
		testing.expect(t, strings.contains(lines[3], `"id":1`) && strings.contains(lines[3], `"haati-editor"`), "initialize serverInfo")
		testing.expect(t, strings.contains(lines[4], `"id":99`) && strings.contains(lines[4], `"result":{}`), "EOF unterminated ping")
	}
}

@(private = "file")
_p4_file_has_package_import :: proc(path: string, alloc := context.temp_allocator) -> (string, bool) {
	data, err := os.read_entire_file(path, alloc)
	if err != nil do return "", false
	text := string(data)
	for raw_line in strings.split_lines_iterator(&text) {
		line := strings.trim_space(raw_line)
		if strings.has_prefix(line, "//") do continue
		if strings.has_prefix(line, "import ") && strings.contains(line, `"haati:packages/`) do return line, true
	}
	return "", false
}

@(test)
test_phase4_no_plugin_imports_in_core_editor :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	for rel in ([?]string{"haati/editor/dock.odin", "haati/editor/drop_asset.odin", "haati/editor/gizmo.odin", "haati/editor/gizmo_pass.odin", "haati/editor/hierarchy_menu.odin", "haati/editor/view_scene.odin", "haati/editor/window.odin"}) {
		full := engine.engine_file_path(rel, context.temp_allocator)
		testing.expectf(t, os.exists(full), "core editor file must exist: %s", rel)
		if bad_line, has_bad := _p4_file_has_package_import(full); has_bad {
			testing.expectf(t, false, "%s must not import haati:packages/* (%s)", rel, bad_line)
		}
	}

	for rel_dir in ([?]string{"haati/editor/plugin_hooks", "haati/editor/material_studio", "haati/editor/file_explorer", "haati/editor/hierarchy", "haati/editor/inspector_panel"}) {
		full_dir := engine.engine_file_path(rel_dir, context.temp_allocator)
		testing.expectf(t, os.is_dir(full_dir), "decoupled editor dir must exist: %s", rel_dir)
		fd, oerr := os.open(full_dir)
		if oerr != nil { testing.expectf(t, false, "open %s", rel_dir); continue }
		entries, _ := os.read_dir(fd, -1, context.temp_allocator)
		os.close(fd)
		for fi in entries {
			if fi.type == .Directory || !strings.has_suffix(fi.name, ".odin") do continue
			fp, _ := filepath.join({full_dir, fi.name}, context.temp_allocator)
			if bad_line, has_bad := _p4_file_has_package_import(fp); has_bad {
				testing.expectf(t, false, "%s/%s must not import haati:packages/* (%s)", rel_dir, fi.name, bad_line)
			}
		}
	}

	testing.expect(t, os.exists(engine.engine_file_path("haati/editor/inspector/camera_inspector.odin", context.temp_allocator)), "camera_inspector in core")
	if data, err := os.read_entire_file(engine.engine_file_path("core_components/haati_ui/editor/haati_ui_editor.odin", context.temp_allocator), context.temp_allocator); err == nil {
		testing.expect(t, !strings.contains(string(data), "typeid_of(engine.Camera)"), "haati_ui must not register engine.Camera inspector")
	}
}

@(test)
test_phase4_folder_maze_and_cli_consolidation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	testing.expect(t, !os.exists(engine.engine_file_path("haati/engine/odin_intel", context.temp_allocator)), "L2 odin_intel gone")
	testing.expect(t, os.is_dir(engine.engine_file_path("haati/editor/odin_intel", context.temp_allocator)), "L3 odin_intel exists")
	testing.expect(t, !os.exists(engine.engine_file_path("haati/editor/file_explorer/editor", context.temp_allocator)), "file_explorer/editor gone")

	for rel in ([?]string{"haati/editor/file_explorer/file_explorer_window.odin", "haati/editor/hierarchy/hierarchy_window.odin", "haati/editor/hierarchy/unified_catalog.odin", "haati/editor/inspector_panel/inspector_window.odin"}) {
		testing.expectf(t, os.exists(engine.engine_file_path(rel, context.temp_allocator)), "split editor file exists: %s", rel)
	}
	for rel in ([?]string{"assets", "haati/plugins", "haati/void_quickmenu_settings.json", "haati/ProjectSettings/void_file_explorer.json", "haati/ProjectSettings/editor_visuals.json", "haati/ProjectSettings/mcp.json"}) {
		testing.expectf(t, !os.exists(engine.engine_file_path(rel, context.temp_allocator)), "purged orphan gone: %s", rel)
	}
	haati_cli := engine.engine_file_path("tools/haati/haati.odin", context.temp_allocator)
	if data, err := os.read_entire_file(haati_cli, context.temp_allocator); err == nil {
		testing.expect(t, !strings.contains(string(data), `"tools/mh"`), "tools/haati does not shell out to tools/mh")
	} else {
		testing.expect(t, false, "tools/haati/haati.odin must exist")
	}
}

@(test)
test_phase4_plugin_hooks_nil_safety :: proc(t: ^testing.T) {
	saved_cad, saved_rig, saved_phys, saved_audio, saved_pg := hooks.cad, hooks.rig, hooks.phys, hooks.audio, hooks.catalog_pg_build
	defer { hooks.cad = saved_cad; hooks.rig = saved_rig; hooks.phys = saved_phys; hooks.audio = saved_audio; hooks.catalog_pg_build = saved_pg }
	hooks.cad = {}; hooks.rig = {}; hooks.phys = {}; hooks.audio = {}; hooks.catalog_pg_build = nil

	testing.expect(t, !hooks.cad_left_drawer_wants_mouse() && !hooks.cad_is_tool_active() && !hooks.cad_is_in_mode() &&
		!hooks.cad_is_tool_busy() && !hooks.cad_is_editing_brush() && !hooks.cad_mesh_editor_owns_viewport() && !hooks.cad_mesh_editor_wants_mouse(), "nil cad hooks safe")
	_, _, has_obs := hooks.cad_floating_obstruction_rect()
	testing.expect(t, !has_obs, "nil cad obstruction safe")
	hooks.cad_deactivate_tool()
	testing.expect(t, hooks.rig_get_viewport_mode() == .Default && hooks.rig_get_char_edit_mode() == .Rig_Controls && !hooks.rig_is_brush_or_slider_dragging(), "nil rig hooks safe")
	hooks.rig_set_viewport_mode(.CAD_Blockout); hooks.rig_set_char_edit_mode(.Bone_Mode)
}

@(test)
test_phase4_unified_inspector_lock_state :: proc(t: ^testing.T) {
	inspector_panel.inspector_unlock()
	defer inspector_panel.inspector_unlock()

	testing.expect(t, !inspector.is_locked() && inspector_panel.inspector_locked_target() == {}, "unlocked")
	fake_h := engine.Transform_Handle{index = 42, generation = 7}
	inspector_panel.inspector_lock_entity(fake_h)
	testing.expect(t, inspector.is_locked() && inspector_panel.inspector_locked_target() == fake_h, "locked")
	inspector.set_locked(false)
	testing.expect(t, !inspector.is_locked() && inspector_panel.inspector_locked_target() == {}, "canonical unlock")
	inspector_panel.inspector_lock_entity(fake_h)
	inspector_panel.inspector_unlock()
	testing.expect(t, !inspector.is_locked() && inspector_panel.inspector_locked_target() == {}, "panel unlock")
}

@(test)
test_phase4_editor_only_settings_never_write_project_settings :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	defer engine.project_settings_shutdown()

	root_dir := _arch_tmp_dir("p4_settings_guard")
	eng_dir  := fmt.tprintf("%s/engine_settings", root_dir)
	proj_dir := fmt.tprintf("%s/project_settings", root_dir)
	_ = os.make_directory_all(eng_dir); _ = os.make_directory_all(proj_dir)
	defer { _ = engine.async_io_flush(); common.remove_tree(root_dir) }

	engine.project_settings_shutdown()
	engine.project_settings_set_dirs_for_test(eng_dir, proj_dir)
	engine.project_settings_set_tiered_mode(true)

	for tab in ([?]string{"Editor & Appearance", "Code & Script IDE", "File Explorer", "Editor Visuals", "MCP"}) {
		testing.expectf(t, engine.project_settings_is_editor_only_tab(tab), "tab '%s' editor-only", tab)
	}
	testing.expect(t, !engine.project_settings_is_editor_only_tab("Time"), "Time is runtime tab")

	Dummy_Editor_Cfg :: struct { grid_opacity: f32, show_gizmos: bool }
	cfg := Dummy_Editor_Cfg{grid_opacity = 0.75, show_gizmos = true}
	testing.expect(t, engine.project_settings_save("Editor Visuals", &cfg, typeid_of(Dummy_Editor_Cfg)), "save editor-only tab")
	testing.expect(t, os.exists(fmt.tprintf("%s/editor_visuals.json", eng_dir)) && !os.exists(fmt.tprintf("%s/editor_visuals.json", proj_dir)), "editor-only stays out of ProjectSettings")

	testing.expect(t, !engine.project_settings_set_field_override("Editor Visuals", "grid_opacity", true, &cfg, typeid_of(Dummy_Editor_Cfg)), "reject [P] override on editor-only tab")
	testing.expect(t, !engine.project_settings_has_field_override("Editor Visuals", "grid_opacity") && !os.exists(fmt.tprintf("%s/project_overrides.json", proj_dir)), "no project_overrides.json created")

	time_cfg := engine.Time_Settings{fixed_rate = 60.0, time_scale = 1.0}
	testing.expect(t, engine.project_settings_save("Time", &time_cfg, typeid_of(engine.Time_Settings)), "save runtime Time")
	testing.expect(t, os.exists(fmt.tprintf("%s/time.json", eng_dir)) && os.exists(fmt.tprintf("%s/time.json", proj_dir)), "runtime Time mirrors to ProjectSettings")
}

@(test)
test_phase5_tween_tank_and_demo_consolidation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	testing.expect(t, !os.exists(engine.engine_file_path("plugins/tween", context.temp_allocator)) &&
		!os.exists(engine.engine_file_path("haati/packages/tween", context.temp_allocator)) &&
		os.is_dir(engine.engine_file_path("plugins/sequencer", context.temp_allocator)), "sequencer canonical, tween retired")
	testing.expect(t, os.exists(engine.engine_file_path("core_components/app/app.odin", context.temp_allocator)), "minimal app.odin exists")

	for rel in ([?]string{"core_components/app/game.odin", "core_components/app/bootstrap.odin", "core_components/app/demo_menu.odin", "core_components/app/component_Tank.odin", "core_components/app/component_Player.odin", "core_components/app/component_Projectile.odin", "core_components/app/component_DemoMenu.odin", "core_components/app/editor", "core_components/app/assets", "plugins/proving_ground", "haati/packages/proving_ground", "haati/engine/component_SDFTestBall.odin", "haati/engine/sdf_test_ball.odin", "haati/editor/lighting_torture_scene.odin"}) {
		testing.expectf(t, !os.exists(engine.engine_file_path(rel, context.temp_allocator)), "purged demo artifact gone: %s", rel)
	}
	for rel in ([?]string{"plugins/haati_demos/haati.plugin", "plugins/haati_demos/components.odin", "plugins/haati_demos/component_SDFTestBall.odin", "plugins/haati_demos/sdf_test_ball.odin", "plugins/haati_demos/editor/proving_ground_editor.odin", "plugins/haati_demos/editor/lighting_torture_scene.odin", "plugins/haati_demos/editor/sdf_test_ball_editor.odin", "plugins/haati_demos/assets"}) {
		testing.expectf(t, os.exists(engine.engine_file_path(rel, context.temp_allocator)), "haati_demos artifact exists: %s", rel)
	}

	if render_data, err := os.read_entire_file(engine.engine_file_path("haati/engine/render.odin", context.temp_allocator), context.temp_allocator); err == nil {
		txt := string(render_data)
		for raw_line in strings.split_lines_iterator(&txt) {
			line := strings.trim_space(raw_line)
			if !strings.has_prefix(line, "//") do testing.expect(t, !strings.contains(line, "sdf_test_balls_render"), "no hardcoded sdf_test_balls_render")
		}
	}
	if wsdf_data, err := os.read_entire_file(engine.engine_file_path("haati/engine/world_sdf.odin", context.temp_allocator), context.temp_allocator); err == nil {
		txt := string(wsdf_data)
		for raw_line in strings.split_lines_iterator(&txt) {
			line := strings.trim_space(raw_line)
			if !strings.has_prefix(line, "//") do testing.expect(t, !strings.contains(line, "SDFTestBall"), "no hardcoded SDFTestBall")
		}
	}
	testing.expect(t, engine.GI_Solver_Mode.Screen_Probe_Lumen != engine.GI_Solver_Mode.Cascaded_SDFGI, "both GI modes preserved")
}

@(private = "file")
_p5_reset_hook_calls: int
@(private = "file")
_p5_test_reset_hook :: proc() { _p5_reset_hook_calls += 1 }
@(private = "file")
_p5_test_overlay_hook :: proc(_: engine.Render_View) {}
@(private = "file")
_p5_test_emitter_hook :: proc(_: [3]f32, _: ^[dynamic]gfx.Lumen_Emitter) {}

@(test)
test_phase5_runtime_extension_hooks_lifecycle :: proc(t: ^testing.T) {
	_p5_reset_hook_calls = 0
	engine.world_sdf_register_reset_hook(_p5_test_reset_hook)
	engine.world_sdf_register_reset_hook(_p5_test_reset_hook)
	defer engine.world_sdf_unregister_reset_hook(_p5_test_reset_hook)

	engine.world_sdf_reset(); testing.expect_value(t, _p5_reset_hook_calls, 1)
	engine.world_sdf_unregister_reset_hook(_p5_test_reset_hook)
	engine.world_sdf_reset(); testing.expect_value(t, _p5_reset_hook_calls, 1)

	engine.render_register_overlay_hook(nil); engine.render_register_overlay_hook(_p5_test_overlay_hook); engine.render_register_overlay_hook(_p5_test_overlay_hook)
	engine.render_unregister_overlay_hook(_p5_test_overlay_hook); engine.render_unregister_overlay_hook(nil)
	engine.world_sdf_register_emitter_hook(nil); engine.world_sdf_register_emitter_hook(_p5_test_emitter_hook); engine.world_sdf_register_emitter_hook(_p5_test_emitter_hook)
	engine.world_sdf_unregister_emitter_hook(_p5_test_emitter_hook); engine.world_sdf_unregister_emitter_hook(nil)
}

@(test)
test_phase5_code_studio_piece_table_o1_sync_and_cad_csg_cleanup :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	if bridge_data, err := os.read_entire_file(engine.engine_file_path("haati/editor/code_studio/studio_canvas_bridge.odin", context.temp_allocator), context.temp_allocator); err == nil {
		txt := string(bridge_data)
		testing.expect(t, !strings.contains(txt, "_fnv1a_src(") && strings.contains(txt, "_g_studio_buf_write_gen"), "O(1) canvas bridge guard")
	} else {
		testing.expect(t, false, "read studio_canvas_bridge.odin")
	}
	// Pillar 2 & Pillar 3 (`csg_detail_and_glass.odin`) have been fully purged, with `_clip_poly_2d_halfplane` relocated to `csg_faker_clip.odin`.
	testing.expect(t, !os.exists(engine.engine_file_path("core_components/cad_csg/csg_detail_and_glass.odin", context.temp_allocator)),
		"dead Pillar 2/3 csg_detail_and_glass.odin must remain deleted")
	if faker_data, err := os.read_entire_file(engine.engine_file_path("core_components/cad_csg/csg_faker_clip.odin", context.temp_allocator), context.temp_allocator); err == nil {
		txt := string(faker_data)
		testing.expect(t, strings.contains(txt, "_clip_poly_2d_halfplane ::"), "2D clipper must live in csg_faker_clip.odin")
	} else {
		testing.expect(t, false, "read csg_faker_clip.odin")
	}
}

@(test)
test_phase6_pool_explicit_tracking_allocator :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	p: core.Pool(u64, 4)
	core.pool_init(&p, mem.tracking_allocator(&track))

	handles := make([dynamic]core.Handle, 0, 24, context.temp_allocator)
	for i in 0 ..< 24 {
		h, ptr := core.pool_create(&p)
		testing.expect(t, ptr != nil, "pool_create across inline + overflow")
		if ptr != nil do ptr^ = u64(i * 10 + 7)
		append(&handles, h)
	}
	testing.expect(t, track.total_memory_allocated > 0 && len(track.allocation_map) > 0, "overflow tracked")

	for i := 4; i < 16; i += 2 do core.pool_destroy(&p, handles[i])
	for i := 4; i < 16; i += 2 {
		h2, ptr2 := core.pool_create(&p)
		testing.expect(t, ptr2 != nil && core.pool_valid(&p, h2), "re-allocated overflow valid")
		if ptr2 != nil do ptr2^ = u64(9000 + i)
		handles[i] = h2
	}
	for h, idx in handles {
		v := core.pool_get(&p, h)
		expected := (idx >= 4 && idx < 16 && idx % 2 == 0) ? u64(9000 + idx) : u64(idx * 10 + 7)
		testing.expect(t, v != nil && v^ == expected, "live handle value matches")
	}
	core.pool_free(&p)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
test_phase6_core_files_zero_context_allocator_mutations :: proc(t: ^testing.T) {
	cleaned_files := [?]string{
		"haati/engine/core/pool.odin", "haati/engine/project_settings.odin", "haati/engine/hot_input_table.odin",
		"haati/engine/eqs.odin", "haati/engine/hot_cartridge.odin", "haati/editor/selection.odin",
		"haati/editor/code_studio/user_snippets.odin", "haati/editor/code_studio/code_refactor.odin",
		"haati/editor/code_studio/code_intel.odin", "haati/editor/code_studio/code_multicursor_fold.odin",
		"haati/editor/material_studio/glsl_catalog.odin",
		"haati/editor/material_studio/mat_graph_v2.odin",
		"haati/editor/material_studio/mat_mgraph_bin.odin",
		"haati/editor/material_studio/mat_shader_compiler.odin",
		"haati/editor/material_studio/mat_studio_v2.odin",
		"haati/editor/material_studio/mat_studio_ui.odin",
	}
	for rel in cleaned_files {
		raw, err := os.read_entire_file(engine.engine_file_path(rel, context.temp_allocator), context.temp_allocator)
		testing.expectf(t, err == nil && len(raw) > 0, "read %s", rel)
		if err != nil do continue
		for ln, idx in strings.split_lines(string(raw), context.temp_allocator) {
			code := ln
			if ci := strings.index(code, "//"); ci >= 0 do code = code[:ci]
			testing.expectf(t, !strings.contains(code, "context.allocator =") && !strings.contains(code, "context.allocator="),
				"%s:%d must not mutate context.allocator", rel, idx + 1)
		}
	}
}

@(test)
test_phase6_visual_script_no_unrestored_default_allocator_poison :: proc(t: ^testing.T) {
	for rel in ([?]string{"haati/editor/visual_script/vs_canvas.odin", "haati/editor/visual_script/visual_script_editor.odin", "haati/engine/visual_script.odin"}) {
		raw, err := os.read_entire_file(engine.engine_file_path(rel, context.temp_allocator), context.temp_allocator)
		testing.expectf(t, err == nil && len(raw) > 0, "read %s", rel)
		if err != nil do continue
		sets, restores := 0, 0
		for ln in strings.split_lines(string(raw), context.temp_allocator) {
			code := ln
			if ci := strings.index(code, "//"); ci >= 0 do code = code[:ci]
			trimmed := strings.trim_space(code)
			eq := strings.index_byte(trimmed, '=')
			if eq <= 0 || trimmed[eq - 1] == ':' || trimmed[eq - 1] == '!' || (eq + 1 < len(trimmed) && trimmed[eq + 1] == '=') do continue
			lhs, rhs := strings.trim_space(trimmed[:eq]), strings.trim_space(trimmed[eq + 1:])
			is_defer := strings.has_prefix(lhs, "defer ")
			if is_defer do lhs = strings.trim_space(lhs[len("defer "):])
			if lhs != "context.allocator" do continue
			if is_defer || strings.has_prefix(rhs, "prev") || rhs == "pa" do restores += 1
			else if rhs == "context.temp_allocator" && rel == "haati/engine/visual_script.odin" do continue
			else do sets += 1
		}
		testing.expectf(t, sets == restores, "%s imbalanced context.allocator (%d vs %d)", rel, sets, restores)
	}
}

@(test)
test_phase6_cross_platform_odin_cli_helper :: proc(t: ^testing.T) {
	odin_bin := common.bundled_odin_exe(context.temp_allocator)
	testing.expect(t, odin_bin != "" && os.exists(odin_bin), "bundled_odin_exe locates compiler")

	ok_good, code_good, log_good := common.run_odin_check_source("phase6_good", "package phase6_good\nadd_pair :: proc(a, b: int) -> int { return a + b }\n")
	testing.expectf(t, ok_good && code_good == 0, "valid Odin passes check: %s", log_good)

	ok_bad, code_bad, log_bad := common.run_odin_check_source("phase6_bad", "package phase6_bad\nbroken :: proc() -> int { return \"not_an_int\" }\n")
	testing.expect(t, !ok_bad && code_bad != 0 && len(log_bad) > 0, "invalid Odin fails check with diagnostics")

	for rel in ([?]string{"core_components/input_manager/tests/input_manager_v2_redteam_tests.odin", "haati/tests/adversarial/gpu_vfx_stress_tests.odin", "haati/tests/adversarial/ide_beginner_redteam_tests.odin", "haati/tests/adversarial/phase5_ide_redteam_tests.odin", "haati/tests/adversarial/phase6a_hot_input_redteam_tests.odin", "haati/tests/adversarial/universal_bp_and_semantics_tests.odin"}) {
		raw, err := os.read_entire_file(engine.engine_file_path(rel, context.temp_allocator), context.temp_allocator)
		testing.expectf(t, err == nil && !strings.contains(string(raw), `"odin.exe"`), "%s must not hardcode \"odin.exe\"", rel)
	}
}

// =============================================================================
// Round-5 Targeted Regression Tests (C15, decorator_gen, gen_db, core/odin_scan)
// =============================================================================

@(test)
test_r5_c15_plugin_read_text_reads_htscn001_binary_scene_and_scans_uuids :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := _arch_tmp_dir("r5_c15_scene_scan")
	defer common.remove_tree(dir)

	guid_a := "11111111-2222-4333-8444-555555555555"
	guid_b := "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"

	// Synthetic HTSCN001 binary container with NUL bytes + embedded UUIDs (summary + TLV)
	buf := make([dynamic]u8, 0, 128, context.temp_allocator)
	append(&buf, ..transmute([]u8)string("HTSCN001"))
	append(&buf, 0, 0, 0, 1, 0, 0, 0, 0) // binary NULs inside header!
	append(&buf, ..transmute([]u8)string("deps:"))
	append(&buf, ..transmute([]u8)guid_a)
	append(&buf, 0, 0, 0xFF, 0)
	append(&buf, ..transmute([]u8)guid_b)
	scene_p, _ := filepath.join({dir, "level.scene"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(scene_p, buf[:]) == nil, "write binary HTSCN001 scene")

	txt, ok := facts.plugin_read_text(scene_p)
	testing.expect(t, ok && len(txt) == len(buf), "C15: plugin_read_text must read HTSCN001 binary scenes despite NUL bytes")

	ids := make([dynamic]string, context.temp_allocator)
	facts.plugin_scan_uuids(txt, &ids)
	has_a, has_b: bool
	for id in ids {
		if id == guid_a do has_a = true
		if id == guid_b do has_b = true
	}
	testing.expect(t, has_a && has_b, "C15: plugin_scan_uuids must extract both UUIDs from HTSCN001 binary scene")

	// Non-HTSCN001 binary with NUL bytes must still be skipped cleanly.
	other_p, _ := filepath.join({dir, "blob.bin"}, context.temp_allocator)
	_ = os.write_entire_file(other_p, []u8{0x89, 'P', 'N', 'G', 0, 0, 0, 1})
	_, ok_other := facts.plugin_read_text(other_p)
	testing.expect(t, !ok_other, "non-HTSCN001 binary files must still be skipped")
}

@(test)
test_r5_decorator_gen_mixed_positional_and_named_args :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	calls, raw := decgen.parse_decor_calls_from_tag(`decor:foo(1, label="hi")`, "engine")
	defer { delete(calls); delete(raw) }
	testing.expect_value(t, len(calls), 1)
	if len(calls) == 1 {
		testing.expect_value(t, calls[0].call_with_ctx, `decorator_foo(ctx, 1, label="hi")`)
	}
}

@(test)
test_r5_gen_db_matched_nil_pool_safe :: proc(t: ^testing.T) {
	w: gendb.World
	nil_store: ^gendb.Comps(int) = nil
	m := gendb.matcher({gendb.r(nil_store)})
	defer gendb.matcher_destroy(&m)
	res := gendb.matched(&w, &m)
	testing.expect_value(t, len(res), 0)
}

@(test)
test_r5_core_odin_scan_nesting_and_backtick_state :: proc(t: ^testing.T) {
	deep := strings.concatenate({strings.repeat("(", 100, context.temp_allocator), "1", strings.repeat(")", 100, context.temp_allocator)}, context.temp_allocator)
	ex, ln, _ := core.odin_exceeds_parse_nesting_depth(deep)
	testing.expect(t, ex && ln == 1, "100-deep nesting exceeds default limit 96")

	ok_ex, _, _ := core.odin_exceeds_parse_nesting_depth("foo :: proc() { x := (1 + (2)) }")
	testing.expect(t, !ok_ex, "normal nesting passes")

	// Raw backtick state tracking ignores `//` comments and quoted strings
	testing.expect(t, !core.odin_advance_backtick_state(`x := "` + "`" + `" // ` + "`", false), "quoted/commented backticks do not open raw string")
	testing.expect(t, core.odin_advance_backtick_state("s := `start of multiline", false), "unclosed raw string sets state true")
	testing.expect(t, core.odin_advance_backtick_state("still inside // `?", false) == false, "commented backtick ignored")
	testing.expect(t, !core.odin_advance_backtick_state("end of multiline`", true), "closing backtick clears state")
}

@(test)
test_r6_standalone_pak_htmat001_and_plugin_read_text_e2e :: proc(t: ^testing.T) {
	dir := _arch_tmp_dir("r6_pak_htmat001")
	defer common.remove_tree(dir)
	stage_dir, _ := filepath.join({dir, "stage"}, context.temp_allocator)
	mat_dir, _   := filepath.join({stage_dir, "assets/materials"}, context.temp_allocator)
	_ = os.make_directory_all(mat_dir)

	tex_guid := engine.Asset_GUID{0xaa, 0xbb, 0xcc, 0xdd, 0x11, 0x22, 0x43, 0x33, 0x84, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0x00}
	mat: engine.Material
	engine.reset_Material(&mat)
	defer engine.cleanup_Material(&mat)
	mat.shader       = .Lit
	mat.blend_mode   = .Alpha_Blend
	mat.double_sided = true
	mat.color        = {0.4, 0.7, 1.0, 0.5}
	mat.texture      = tex_guid
	append(&mat.properties, engine.Material_Property{name = strings.clone("FresnelPow"), value = {3.5, 0, 0, 0}})

	mat_path, _ := filepath.join({mat_dir, "Glass.mat"}, context.temp_allocator)
	testing.expect(t, engine.material_save_to_file(mat_path, mat), "material_save_to_file must write HTMAT001")

	// Verify `facts.plugin_read_text` + `plugin_scan_uuids` harvests UUIDs from binary HTMAT001 `.mat`!
	txt, tok := facts.plugin_read_text(mat_path)
	testing.expect(t, tok && len(txt) > 24, "plugin_read_text must read HTMAT001 binary materials")
	ids := make([dynamic]string, context.temp_allocator)
	facts.plugin_scan_uuids(txt, &ids)
	found_tex := false
	for id in ids {
		if id == "aabbccdd-1122-4333-8444-556677889900" do found_tex = true
	}
	testing.expect(t, found_tex, "plugin_scan_uuids must harvest texture UUID from binary HTMAT001 material")

	// Pack staged directory into real `MHPAK001` `.pak` archive, mount VFS, and read `.mat` back from pak!
	pak_path, _ := filepath.join({dir, "game.pak"}, context.temp_allocator)
	_, pak_ok := catalog.pak_pack_directory(stage_dir, pak_path)
	testing.expect(t, pak_ok, "pak_pack_directory must pack HTMAT001 assets cleanly")

	testing.expect(t, engine.vfs_mount_pak(pak_path), "vfs_mount_pak must mount packed archive")
	defer engine.vfs_unmount()

	raw, rerr := engine.vfs_read_entire_file("assets/materials/Glass.mat", context.temp_allocator)
	testing.expect(t, rerr == nil && engine.material_bytes_is_binary(raw), "VFS must serve binary HTMAT001 from .pak")
	loaded, lok := engine.material_decode_binary(raw, context.allocator)
	testing.expect(t, lok, "HTMAT001 read from .pak must decode cleanly")
	defer engine.cleanup_Material(&loaded)
	testing.expect_value(t, loaded.blend_mode, engine.Material_Blend_Mode.Alpha_Blend)
	testing.expect_value(t, loaded.double_sided, true)
	testing.expect_value(t, loaded.texture, tex_guid)
	testing.expect_value(t, len(loaded.properties), 1)
	testing.expect_value(t, loaded.properties[0].name, "FresnelPow")
}
