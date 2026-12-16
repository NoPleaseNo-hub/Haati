package tests

// =============================================================================
// Core, Async, Binary Codecs, Concurrency & VFS Regression Suite
// =============================================================================

import "base:intrinsics"
import "core:encoding/json"
import "core:encoding/uuid"
import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

import "../engine"
import catalog "../engine/catalog"
import core "../engine/core"
import ai "haati:engine/ai"
import hot "haati:engine/hot_api"
import mh_log "haati:engine/log"
import ser "haati:engine/serialization"
import common "common"

@(private = "file")
_core_tmp_dir :: proc(tag: string) -> string {
	base_tmp, _ := os.temp_directory(context.temp_allocator)
	dir, _ := filepath.join({base_tmp, fmt.tprintf("haati_%s_%d", tag, os.get_pid())}, context.temp_allocator)
	common.remove_tree(dir)
	_ = os.make_directory_all(dir)
	return dir
}

@(private = "file")
_r2_1_scan_dir_for_fake_alloc_blocks :: proc(t: ^testing.T, dir: string) {
	h, err := os.open(dir)
	if err != nil do return
	entries, rerr := os.read_dir(h, -1, context.temp_allocator)
	os.close(h)
	if rerr != nil do return

	for e in entries {
		if e.type == .Symlink do continue
		full, jerr := filepath.join({dir, e.name}, context.temp_allocator)
		if jerr != nil do continue
		if e.type == .Directory {
			if e.name == "external" || e.name == "packages" || e.name == "odin" || e.name == ".git" || e.name == "builds" {
				continue
			}
			_r2_1_scan_dir_for_fake_alloc_blocks(t, full)
			continue
		}
		if !strings.has_suffix(e.name, ".odin") do continue
		raw, rferr := os.read_entire_file(full, context.temp_allocator)
		if rferr != nil do continue
		lines := strings.split_lines(string(raw), context.temp_allocator)
		for i := 1; i < len(lines); i += 1 {
			cur := strings.trim_space(lines[i])
			if !strings.has_prefix(cur, "context.allocator") do continue
			if !strings.contains(cur, "=") || strings.contains(cur, "prev") || strings.contains(cur, "old") || strings.contains(cur, "saved") do continue
			prev_idx := i - 1
			for prev_idx >= 0 {
				tr := strings.trim_space(lines[prev_idx])
				if tr == "" || strings.has_prefix(tr, "//") {
					prev_idx -= 1
					continue
				}
				break
			}
			if prev_idx < 0 do continue
			prev := strings.trim_space(lines[prev_idx])
			if !strings.has_suffix(prev, "{") do continue
			if strings.contains(prev, "proc(") || strings.contains(prev, "proc \"") || strings.contains(prev, ":: proc") || prev == ") {" {
				continue
			}
			has_restore := false
			lo := max(0, i - 6)
			hi := min(len(lines), i + 14)
			for j := lo; j < hi; j += 1 {
				if j == i do continue
				nt := strings.trim_space(lines[j])
				if strings.has_prefix(nt, "defer context.allocator") ||
				   (j > i && strings.has_prefix(nt, "context.allocator =")) {
					has_restore = true
					break
				}
			}
			if has_restore do continue
			testing.expectf(t, false, "fake block-scoped context.allocator poison at %s:%d: %s (opened by %q)", full, i + 1, cur, prev)
		}
	}
}

@(test)
test_r2_1_zero_fake_block_context_allocator_scopes :: proc(t: ^testing.T) {
	eng_r := engine.engine_root(context.temp_allocator)
	for sub in ([?]string{"haati", "core_components", "plugins", "tools"}) {
		d, err := filepath.join({eng_r, sub}, context.temp_allocator)
		if err == nil && os.is_dir(d) {
			_r2_1_scan_dir_for_fake_alloc_blocks(t, d)
		}
	}
}

@(private = "file")
_R2_1_Fence_Counter :: struct {
	hits: i32,
}

@(private = "file")
_r2_1_bump_job :: proc(ud: rawptr) {
	c := cast(^_R2_1_Fence_Counter)ud
	intrinsics.atomic_add_explicit(&c.hits, 1, .Seq_Cst)
}

@(private = "file")
_r2_1_run_stack_fence_round :: proc(c: ^_R2_1_Fence_Counter) -> bool {
	f_main, f_cont: core.Job_Fence
	for _ in 0 ..< 8 do core.job_dispatch(_r2_1_bump_job, c, &f_main)
	core.job_dispatch_after(&f_main, _r2_1_bump_job, c, &f_cont)
	core.job_wait(&f_main)
	done_main := core.job_fence_is_done(&f_main)
	core.job_wait(&f_cont)
	return done_main && core.job_fence_is_done(&f_cont)
}

@(test)
test_r2_1_job_fence_stack_lifetime_stress :: proc(t: ^testing.T) {
	core.job_system_init()
	c: _R2_1_Fence_Counter
	ROUNDS :: 120
	for _ in 0 ..< ROUNDS {
		testing.expect(t, _r2_1_run_stack_fence_round(&c), "stack-allocated Job_Fence wait must observe fence done")
	}
	got := intrinsics.atomic_load_explicit(&c.hits, .Seq_Cst)
	testing.expectf(t, got == i32(ROUNDS * 9), "Job_Fence lost jobs/continuations: got %d want %d", got, i32(ROUNDS * 9))
}

@(test)
test_r2_1_scene_destroy_respects_s_world :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	live_tH := engine.transform_new("Live_Node")
	testing.expect(t, engine.pool_valid(&tc.world.transforms, engine.Handle(live_tH)), "live transform must be valid")

	prev_world := new(engine.World)
	defer free(prev_world)
	engine.w_init(prev_world)
	defer engine.world_destroy_all(prev_world)

	tc.uc.world = prev_world
	prev_scene := engine.scene_new()
	engine.scene_ensure_root(prev_scene)
	prev_root := prev_scene.root.handle
	testing.expect(t, engine.pool_valid(&prev_world.transforms, prev_root), "preview root must be valid in prev_world")

	tc.uc.world = &tc.world
	engine.scene_destroy(prev_scene)

	testing.expect(t, engine.pool_valid(&tc.world.transforms, engine.Handle(live_tH)),
		"scene_destroy on preview scene MUST NOT destroy transforms in the live world")
	testing.expect(t, !engine.pool_valid(&prev_world.transforms, prev_root),
		"scene_destroy must destroy transforms in s.world")
}

@(test)
test_r2_1_hot_api_get_component_typed_compiles :: proc(t: ^testing.T) {
	cam := hot.get_component_typed(hot.Hot_Entity{}, engine.Camera)
	testing.expect(t, cam == nil, "unattached hot_api get_component_typed must safely return nil")
}

@(test)
test_r2_1_scaffold_odin_project_valid_mh_plugin_json :: proc(t: ^testing.T) {
	tmp_parent := _core_tmp_dir("r2_1_scaffold")
	defer common.remove_tree(tmp_parent)

	// 1. Blank Project: clean minimal scaffold without extra plugin boilerplate
	blank_dir, blank_err, blank_ok := engine.project_scaffold_new(tmp_parent, "BlankTestProj", context.temp_allocator, .Blank_Project)
	testing.expectf(t, blank_ok, "project_scaffold_new(.Blank_Project) failed: %s", blank_err)
	if blank_ok {
		blank_scene_p, _ := filepath.join({blank_dir, "assets", "scenes", "main.scene"}, context.temp_allocator)
		testing.expect(t, os.exists(blank_scene_p), "Blank_Project must scaffold assets/scenes/main.scene")
		blank_plug_p, _ := filepath.join({blank_dir, "haati.plugin"}, context.temp_allocator)
		testing.expect(t, !os.exists(blank_plug_p), "Blank_Project should stay clean without extra haati.plugin")
	}

	// 2. Engine Test Sandbox: valid haati.plugin + lightweight floor/block materials + starter script
	proj_dir, err_msg, ok := engine.project_scaffold_new(tmp_parent, "SandboxTestProj", context.temp_allocator, .Engine_Test_Sandbox)
	testing.expectf(t, ok, "project_scaffold_new(.Engine_Test_Sandbox) failed: %s", err_msg)
	if ok {
		mf_path, _ := filepath.join({proj_dir, "haati.plugin"}, context.temp_allocator)
		raw, rerr := os.read_entire_file(mf_path, context.temp_allocator)
		testing.expectf(t, rerr == nil && len(raw) > 0, "missing haati.plugin at %s", mf_path)
		if rerr == nil {
			kv, kok := catalog.kv_parse_flat(string(raw), context.temp_allocator)
			expected_slug := engine.project_slug_from_name("SandboxTestProj", context.temp_allocator)
			testing.expectf(t, kok, "haati.plugin failed Haati-KV parse")
			testing.expectf(t, kv["name"] == expected_slug, "haati.plugin name=%q want %q", kv["name"], expected_slug)
			testing.expectf(t, len(kv["guid"]) == 36, "haati.plugin must contain valid 36-char UUID, got %q", kv["guid"])
			deps := catalog.kv_split_list(kv["dependencies"], context.temp_allocator)
			testing.expectf(t, len(deps) >= 2, "haati.plugin must declare dependencies, got %v", deps)
		}
		floor_mat_p, _ := filepath.join({proj_dir, "assets", "materials", "Sandbox_Floor.mat"}, context.temp_allocator)
		block_mat_p, _ := filepath.join({proj_dir, "assets", "materials", "Sandbox_Block.mat"}, context.temp_allocator)
		script_p, _    := filepath.join({proj_dir, "assets", "scripts", "sandbox_test.odin"}, context.temp_allocator)
		testing.expect(t, os.exists(floor_mat_p), "Engine_Test_Sandbox must scaffold Sandbox_Floor.mat")
		testing.expect(t, os.exists(block_mat_p), "Engine_Test_Sandbox must scaffold Sandbox_Block.mat")
		testing.expect(t, os.exists(script_p), "Engine_Test_Sandbox must scaffold assets/scripts/sandbox_test.odin")
	}
}

@(test)
test_r2_1_ntfs_junction_rejects_cmd_injection :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		bad_inputs := [?]string{
			`C:\tmp\link" & calc.exe`,
			`C:\tmp\a|b`,
			`C:\tmp\a^b`,
			`C:\tmp\%TEMP%`,
			"C:\\tmp\\line1\nline2",
		}
		for bad in bad_inputs {
			testing.expectf(t, !engine.bg_process_create_ntfs_junction(bad, `C:\tmp\ok`),
				"bg_process_create_ntfs_junction must reject metacharacter link %q", bad)
			testing.expectf(t, !engine.bg_process_create_ntfs_junction(`C:\tmp\ok`, bad),
				"bg_process_create_ntfs_junction must reject metacharacter target %q", bad)
		}
	}
}

@(test)
test_phase1_hot_slot_inline_string_value_copy_no_uaf :: proc(t: ^testing.T) {
	a: hot.Hot_Slot
	hot.slot_write_string(&a, "Hello_Haati_Value_Safe")
	testing.expect(t, a.str_inline, "short string must store inline in Hot_Slot")
	testing.expect(t, a.val_cstr == nil, "inline Hot_Slot MUST NOT store a self-referential val_cstr pointer")

	b := a
	hot.slot_write_string(&a, "OVERWRITTEN_SOURCE_SLOT_999")
	testing.expectf(t, hot.slot_read_string(&b) == "Hello_Haati_Value_Safe",
		"value-copied Hot_Slot string must remain intact after overwriting source (got %q)", hot.slot_read_string(&b))
	testing.expectf(t, string(hot.slot_read_cstr(&b)) == "Hello_Haati_Value_Safe",
		"value-copied Hot_Slot cstr must remain intact after overwriting source (got %q)", string(hot.slot_read_cstr(&b)))
	testing.expectf(t, hot.slot_read_string(&a) == "OVERWRITTEN_SOURCE_SLOT_999",
		"source slot must hold new text (got %q)", hot.slot_read_string(&a))
}

@(test)
test_phase1_quat_nonfinite_and_transform_invariants :: proc(t: ^testing.T) {
	inf_f := math.inf_f32(1)
	nan_f := math.nan_f32()
	testing.expect(t,
		engine.quat_to_euler_xyz({inf_f, 0, 0, 1}) == {0, 0, 0} &&
		engine.quat_to_euler_xyz({nan_f, 0, 0, 1}) == {0, 0, 0} &&
		engine.quat_to_euler_xyz({0, 0, 0, 0}) == {0, 0, 0},
		"non-finite or zero quaternions must safely return {0,0,0} without hanging")

	q90 := engine.quat_from_euler_xyz(0, 90, 0)
	e_scaled := engine.quat_to_euler_xyz(q90 * 5.0)
	testing.expectf(t, abs(e_scaled.y - 90.0) < 0.5 && abs(e_scaled.x) < 0.5 && abs(e_scaled.z) < 0.5,
		"unnormalized quat_to_euler_xyz must normalize before extraction (got %v)", e_scaled)

	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	testing.expect(t, !engine.transform_active_in_hierarchy({}), "zero handle MUST NOT report active in hierarchy")
	rootH := engine.Transform_Handle(tc.scene.root.handle)
	th := engine.transform_new("nan_probe", rootH)
	testing.expect(t, engine.transform_active_in_hierarchy(th), "live active transform must report active")
	if tr := engine.pool_get(&tc.world.transforms, engine.Handle(th)); tr != nil {
		tr.position = {nan_f, 1.0, 2.0}
	}
	_ = engine.transform_world(th)
	gen1 := engine.transform_mutation_generation()
	_ = engine.transform_world(th)
	gen2 := engine.transform_mutation_generation()
	testing.expectf(t, gen1 == gen2, "repeated transform_world reads on NaN position MUST NOT thrash mutation_generation (%d -> %d)", gen1, gen2)

	engine.transform_destroy(th)
	testing.expect(t, !engine.transform_active_in_hierarchy(th), "destroyed transform handle MUST return false")
}

@(test)
test_r3_1_pak_mmap_concurrent_and_vfs_o1 :: proc(t: ^testing.T) {
	root_dir := _core_tmp_dir("r3_1_pak")
	tmp_dir, _ := filepath.join({root_dir, "src"}, context.temp_allocator)
	pak_path, _ := filepath.join({root_dir, "test.pak"}, context.temp_allocator)
	sub_dir, _ := filepath.join({tmp_dir, "Sub"}, context.temp_allocator)
	_ = os.make_directory_all(sub_dir)
	defer {
		engine.vfs_unmount()
		common.remove_tree(root_dir)
	}

	a_path, _ := filepath.join({tmp_dir, "Alpha.txt"}, context.temp_allocator)
	b_path, _ := filepath.join({sub_dir, "Beta.bin"}, context.temp_allocator)
	a_payload := "Haati-MMap-Zero-Seek-Race-Payload-0123456789"
	b_bytes := make([]u8, 4096, context.temp_allocator)
	for i in 0 ..< len(b_bytes) do b_bytes[i] = u8((i * 31 + 7) & 0xFF)
	testing.expect(t, os.write_entire_file(a_path, transmute([]u8)a_payload) == nil, "write Alpha.txt")
	testing.expect(t, os.write_entire_file(b_path, b_bytes) == nil, "write Beta.bin")

	cnt, pack_ok := catalog.pak_pack_directory(tmp_dir, pak_path)
	testing.expect(t, pack_ok && cnt == 2, "pak_pack_directory should pack 2 files")
	testing.expect(t, engine.vfs_mount_pak(pak_path), "vfs_mount_pak should succeed")

	testing.expect(t, engine.vfs_exists("alpha.txt"), "case-insensitive vfs_exists(alpha.txt)")
	testing.expect(t, engine.vfs_exists("SUB\\BETA.BIN"), "case-insensitive backslash vfs_exists")

	_Read_Ctx :: struct {
		expected_a: string,
		expected_b: []u8,
		failures:   i32,
	}
	rctx := _Read_Ctx{expected_a = a_payload, expected_b = b_bytes}
	core.job_system_init(4)
	core.job_parallel_for(64, 4, proc(s, e: int, ud: rawptr) {
		c := (^_Read_Ctx)(ud)
		for i in s ..< e {
			if (i & 1) == 0 {
				data, err := engine.vfs_read_entire_file("ALPHA.TXT", context.temp_allocator)
				if err != nil || string(data) != c.expected_a {
					intrinsics.atomic_add_explicit(&c.failures, 1, .Relaxed)
				}
			} else {
				data, err := engine.vfs_read_entire_file("sub/beta.bin", context.temp_allocator)
				if err != nil || len(data) != len(c.expected_b) {
					intrinsics.atomic_add_explicit(&c.failures, 1, .Relaxed)
					continue
				}
				for j in 0 ..< len(data) {
					if data[j] != c.expected_b[j] {
						intrinsics.atomic_add_explicit(&c.failures, 1, .Relaxed)
						break
					}
				}
			}
		}
	}, &rctx)
	testing.expect_value(t, rctx.failures, i32(0))
}

@(test)
test_r3_1_fixed_tick_non_finite_dt :: proc(t: ^testing.T) {
	engine.fixed_reset()
	testing.expect_value(t, engine.fixed_frame_ticks(math.nan_f32()), 0)
	testing.expect_value(t, engine.fixed_frame_ticks(math.inf_f32(1)), 0)
	testing.expect_value(t, engine.fixed_frame_ticks(math.inf_f32(-1)), 0)
	testing.expect_value(t, engine.fixed_frame_ticks(-5.0), 0)
	steps := engine.fixed_frame_ticks(1e20)
	testing.expect(t, steps > 0 && steps <= engine.FIXED_MAX_CATCHUP_TICKS, "huge dt must clamp to FIXED_MAX_CATCHUP_TICKS")
	engine.fixed_reset()
}

@(test)
test_r3_1_nav3d_negative_and_large_coords :: proc(t: ^testing.T) {
	engine.nav3d_clear()
	defer engine.nav3d_clear()

	tris := [][3][3]f32{
		{{-24.0, -10.0, -24.0}, {-22.0, -10.0, -24.0}, {-24.0, -10.0, -22.0}},
	}
	chunks := engine.nav3d_rasterize_column_from_tris({-2, -2}, -16.0, 0.0, tris, 0.25, context.temp_allocator)
	testing.expect(t, len(chunks) > 0, "negative tile column should rasterize")
	engine.nav3d_commit_column({-2, -2}, chunks[:])
	testing.expect(t, engine.nav3d_is_point_baked({-23.5, -10.0, -23.5}), "negative coord should be baked")
	testing.expect(t, !engine.nav3d_is_point_free({-23.5, -10.0, -23.5}), "rasterized negative voxel should be solid")
	testing.expect(t, engine.nav3d_is_point_free({-23.5, -2.0, -23.5}), "empty negative voxel above floor should be free")
}

@(test)
test_r3_1_pool_free_invalidates_inline_handles :: proc(t: ^testing.T) {
	p: core.Pool(int, 8)
	core.pool_init(&p)
	h, ptr := core.pool_create(&p)
	ptr^ = 42
	testing.expect(t, core.pool_valid(&p, h), "handle valid before pool_free")
	core.pool_free(&p)
	testing.expect(t, !core.pool_valid(&p, h), "inline handle must become invalid after pool_free")
	testing.expect(t, core.pool_get(&p, h) == nil, "pool_get must return nil after pool_free")
}

@(test)
test_r3_1_eqs_nan_scores_and_huge_radius :: proc(t: ^testing.T) {
	engine.eqs_reset()
	defer engine.eqs_reset()

	desc := hot.Hot_EQS_Query_Desc{
		generator   = .Nav2D_Grid,
		run_mode    = .Single_Best,
		origin      = {0, 0, 0},
		radius      = 1e30,
		step_size   = 0.0001,
		max_results = 32,
	}
	qid := engine.eqs_submit_query(desc, custom_scorer = proc(_: ^hot.Hot_EQS_Query_Desc, pt: [3]f32, _: rawptr) -> (f32, bool) {
		if pt.x < 0 do return math.nan_f32(), true
		if pt.z < 0 do return math.inf_f32(1), true
		return pt.x + pt.z, true
	})
	testing.expect(t, qid != 0, "eqs_submit_query should succeed")
	engine.eqs_flush_all()
	res, ok := engine.eqs_get_result(qid)
	testing.expect(t, ok && res.status == .Success, "EQS query with huge radius + NaN/Inf scores must complete cleanly")
	for sc in ai.eqs_result_scores(&res) {
		testing.expect(t, !math.is_nan(sc) && !math.is_inf(sc), "result score must be finite")
	}
}

@(test)
test_r3_1_gameplay_tag_empty_segment_normalization :: proc(t: ^testing.T) {
	a := engine.gameplay_tag_make("State.Combat.Stunned")
	b := engine.gameplay_tag_make("State..Combat...Stunned")
	c := engine.gameplay_tag_make("..State.Combat.Stunned..")
	testing.expect_value(t, b, a)
	testing.expect_value(t, c, a)
	testing.expect_value(t, engine.gameplay_tag_name(b), "State.Combat.Stunned")
	testing.expect(t, engine.gameplay_tag_matches(b, engine.gameplay_tag_make("State.Combat")), "parent prefix match must hold")
}

@(test)
test_r3_1_atomic_write_parallel_no_tmp_collision :: proc(t: ^testing.T) {
	dir := _core_tmp_dir("r3_1_atomic")
	defer common.remove_tree(dir)

	_Write_Ctx :: struct {
		dir:      string,
		failures: i32,
	}
	wctx := _Write_Ctx{dir = dir}
	core.job_system_init(4)
	core.job_parallel_for(16, 1, proc(s, e: int, ud: rawptr) {
		c := (^_Write_Ctx)(ud)
		for i in s ..< e {
			p := fmt.tprintf("%s/f_%d.bin", c.dir, i)
			msg := fmt.tprintf("atomic-payload-%d", i)
			if !engine.os_write_file_atomic(p, transmute([]u8)msg) {
				intrinsics.atomic_add_explicit(&c.failures, 1, .Relaxed)
			}
		}
	}, &wctx)
	testing.expect_value(t, wctx.failures, i32(0))
}

@(test)
test_r3_1_copy_recursive_rejects_self_and_descendant :: proc(t: ^testing.T) {
	base := _core_tmp_dir("r3_1_copy_loop")
	defer common.remove_tree(base)
	child, _ := filepath.join({base, "sub"}, context.temp_allocator)
	f, _ := filepath.join({base, "data.txt"}, context.temp_allocator)
	_ = os.write_entire_file(f, transmute([]u8)string("hello"))

	testing.expect(t, !engine.asset_fs_copy_recursive(base, base), "self-copy must be rejected")
	testing.expect(t, !engine.asset_fs_copy_recursive(base, child), "descendant-copy must be rejected")
}

@(test)
test_r6_material_htmat001_binary_tlv_and_reject_json :: proc(t: ^testing.T) {
	mat: engine.Material
	engine.reset_Material(&mat)
	defer engine.cleanup_Material(&mat)
	mat.shader             = .Lit
	mat.blend_mode         = .Alpha_Cutout
	mat.alpha_cutoff       = 0.42
	mat.double_sided       = true
	mat.color              = {0.25, 0.75, 0.9, 1.0}
	mat.metallic           = 0.85
	mat.roughness          = 0.22
	mat.emission_color     = {1.0, 0.4, 0.1}
	mat.emission_intensity = 3.5
	mat.texture            = engine.Asset_GUID{0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x47, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x01}
	append(&mat.properties, engine.Material_Property{name = strings.clone("GlowPower"), value = {4.2, 0, 0, 0}})
	append(&mat.textures, engine.Material_Texture{name = strings.clone("u_tex_1"), texture = mat.texture})

	blob, ok := engine.material_encode_binary(mat, context.temp_allocator)
	testing.expect(t, ok && engine.material_bytes_is_binary(blob), "material_encode_binary must emit HTMAT001")
	testing.expect(t, strings.contains(string(blob), "11223344-5566-4788-99aa-bbccddeeff01"),
		"HTMAT001 TLV must embed hyphenated ASCII UUIDs for catalog harvesting")

	dec, dok := engine.material_decode_binary(blob, context.allocator)
	testing.expect(t, dok, "HTMAT001 binary must decode cleanly")
	defer engine.cleanup_Material(&dec)
	testing.expect_value(t, dec.blend_mode, engine.Material_Blend_Mode.Alpha_Cutout)
	testing.expect_value(t, dec.double_sided, true)
	testing.expect_value(t, dec.texture, mat.texture)
	testing.expect_value(t, len(dec.properties), 1)
	testing.expect_value(t, dec.properties[0].name, "GlowPower")
	testing.expect_value(t, len(dec.textures), 1)

	// Corrupt a payload byte -> CRC32 must reject!
	corrupt := make([]u8, len(blob), context.temp_allocator)
	copy(corrupt, blob)
	corrupt[len(corrupt) - 1] ~= 0xFF
	_, bad_ok := engine.material_decode_binary(corrupt, context.temp_allocator)
	testing.expect(t, !bad_ok, "corrupted HTMAT001 CRC32 must be rejected")

	// Legacy JSON `.mat` must be strictly rejected!
	legacy_json := `{"__type_guid":"4d201ba5-2097-48bb-abd3-1a79e4f6f6f4","shader":1}`
	_, leg_ok := engine.material_decode_binary(transmute([]u8)legacy_json, context.temp_allocator)
	testing.expect(t, !leg_ok, "legacy JSON material bytes must be strictly rejected")
}

@(private = "file")
_r3_vec_state: struct {
	low_calls:  int,
	low_last:   [2]f32,
	high_calls: int,
}

@(private = "file")
_r3_low_vec_cb :: proc(vec: [2]f32, _: rawptr) -> bool {
	_r3_vec_state.low_calls += 1
	_r3_vec_state.low_last = vec
	return false
}

@(private = "file")
_r3_high_vec_cb :: proc(_: [2]f32, _: rawptr) -> bool {
	_r3_vec_state.high_calls += 1
	return true
}

@(test)
test_r3_1_hot_input_table_native_recycle_pin_and_vector_cancel :: proc(t: ^testing.T) {
	engine.hot_input_reset_all()
	defer engine.hot_input_reset_all()
	_r3_vec_state = {}

	aid_fire := engine.hot_input_intern_action("Fire")
	for i in 0 ..< 256 {
		h := engine.hot_input_bind_native_action(aid_fire, 5, proc(_: u8, _: bool, _: rawptr) -> bool { return false }, rawptr(uintptr(i + 1)))
		testing.expect(t, h != 0, "native bind should succeed")
		testing.expect(t, engine.hot_input_unbind(h), "hot_input_unbind should remove native slot")
	}

	aid_jump_old := engine.hot_input_intern_action("jump")
	h_jump := engine.hot_input_bind_native_action(aid_jump_old, 3, proc(_: u8, _: bool, _: rawptr) -> bool { return true }, rawptr(uintptr(0x100)))
	testing.expect(t, h_jump != 0, "pre-pin bind succeeded")
	target_pin := u8(42)
	engine.hot_input_pin_action_id(target_pin, "Jump")
	testing.expect_value(t, engine.hot_input_bucket_inspect(aid_jump_old).total_slots, 0)
	testing.expect_value(t, engine.hot_input_bucket_inspect(target_pin).total_slots, 1)

	h_low := engine.hot_input_bind_native_vector(false, 1, _r3_low_vec_cb, rawptr(uintptr(1)), passthrough = false)
	testing.expect(t, h_low != 0, "low vector bind")
	_ = engine.hot_input_dispatch_vector(false, {1.0, 0.0})
	testing.expect_value(t, _r3_vec_state.low_calls, 1)
	testing.expect_value(t, _r3_vec_state.low_last, [2]f32{1.0, 0.0})

	h_high := engine.hot_input_bind_native_vector(false, 10, _r3_high_vec_cb, rawptr(uintptr(2)), passthrough = false)
	testing.expect(t, h_high != 0, "high vector bind")
	_ = engine.hot_input_dispatch_vector(false, {0.0, 0.0})
	testing.expect(t, _r3_vec_state.low_calls == 2 && _r3_vec_state.low_last == [2]f32{0, 0},
		"shadowed latched vector listener must receive one clean {0, 0} cancel")
}

@(private = "file")
_R3_Flags_BF :: bit_field u16 {
	a: u8   | 5,
	b: bool | 1,
	c: u16  | 10,
}

@(private = "file")
_R3_Empty_Elem :: struct {}

@(private = "file")
_R3_Complex_Val :: struct {
	label:         string,
	flags:         _R3_Flags_BF,
	scores:        map[string]int,
	ids:           map[int]string,
	nums:          [dynamic]f32,
	empties:       []_R3_Empty_Elem,
	transient_ptr: rawptr `json:"-"`,
}

@(test)
test_r3_1_binary_snapshot_map_bitfield_and_corrupt_rollback :: proc(t: ^testing.T) {
	src := _R3_Complex_Val{
		label         = strings.clone("alpha-beta"),
		flags         = _R3_Flags_BF{a = 19, b = true, c = 777},
		scores        = make(map[string]int),
		ids           = make(map[int]string),
		nums          = make([dynamic]f32, 0, 4),
		empties       = make([]_R3_Empty_Elem, 3),
		transient_ptr = rawptr(uintptr(0xDEADBEEF)),
	}
	src.scores[strings.clone("hp")] = 100
	src.scores[strings.clone("mp")] = 55
	src.ids[7] = strings.clone("seven")
	src.ids[42] = strings.clone("forty-two")
	append(&src.nums, 1.5, 2.5, 3.5)
	defer engine.binary_snapshot_cleanup_value(&src, typeid_of(_R3_Complex_Val))

	blob, enc_ok := engine.binary_snapshot_encode_value(&src, typeid_of(_R3_Complex_Val))
	testing.expect(t, enc_ok && len(blob) > 0, "binary_snapshot_encode_value should succeed")
	defer delete(blob)

	dst: _R3_Complex_Val
	dec_ok := engine.binary_snapshot_decode_value(blob, &dst, typeid_of(_R3_Complex_Val))
	defer engine.binary_snapshot_cleanup_value(&dst, typeid_of(_R3_Complex_Val))
	testing.expect(t, dec_ok, "binary_snapshot_decode_value should succeed")
	testing.expect_value(t, dst.label, "alpha-beta")
	testing.expect_value(t, dst.flags, src.flags)
	testing.expect_value(t, len(dst.scores), 2)
	testing.expect_value(t, dst.scores["hp"], 100)
	testing.expect_value(t, dst.scores["mp"], 55)
	testing.expect_value(t, len(dst.ids), 2)
	testing.expect_value(t, dst.ids[7], "seven")
	testing.expect_value(t, dst.ids[42], "forty-two")
	testing.expect_value(t, len(dst.nums), 3)
	testing.expect_value(t, dst.nums[2], f32(3.5))
	testing.expect_value(t, len(dst.empties), 3)
	testing.expect(t, dst.transient_ptr == nil, "json:\"-\" field must not be serialized")

	for trunc in 0 ..< len(blob) {
		bad: _R3_Complex_Val
		ok := engine.binary_snapshot_decode_value(blob[:trunc], &bad, typeid_of(_R3_Complex_Val))
		testing.expect(t, !ok, "truncated binary snapshot must fail cleanly")
		engine.binary_snapshot_cleanup_value(&bad, typeid_of(_R3_Complex_Val))
	}
}

@(test)
test_r3_7_async_io_read_write_and_normalized_coalescing :: proc(t: ^testing.T) {
	tmp_dir := _core_tmp_dir("r3_7_aio")
	defer common.remove_tree(tmp_dir)

	p_fwd, _ := filepath.join({tmp_dir, "payload.bin"}, context.temp_allocator)
	p_fwd, _ = strings.replace_all(p_fwd, "\\", "/", context.temp_allocator)
	p_bck, _ := strings.replace_all(p_fwd, "/", "\\", context.temp_allocator)

	engine.async_io_init()
	defer engine.async_io_shutdown()

	payload1 := transmute([]u8)string("FIRST_DRAFT_0001")
	payload2 := transmute([]u8)string("LATEST_ASYNC_PAYLOAD_R3_7")
	testing.expect(t, engine.async_io_write_file(p_fwd, payload1, ensure_dir = true, atomic = true), "first async write must enqueue")
	testing.expect(t, engine.async_io_write_file(p_bck, payload2, ensure_dir = true, atomic = true), "second async write must enqueue")

	Cb_Ctx :: struct {
		called: i32,
		nbytes: int,
	}
	cb_ctx := new(Cb_Ctx)
	defer free(cb_ctx)
	read_h := engine.async_io_read_file(
		p_fwd,
		callback = proc(_: string, data: []u8, err: os.Error, ud: rawptr) {
			c := cast(^Cb_Ctx)ud
			if err == nil do c.nbytes = len(data)
			intrinsics.atomic_add_explicit(&c.called, 1, .Seq_Cst)
		},
		user_data = cb_ctx,
		use_vfs = false,
	)
	defer engine.async_io_read_free(read_h)

	testing.expect(t, engine.async_io_read_wait(read_h, 5 * time.Second), "async_io_read_wait must finish")
	testing.expect(t, engine.async_io_read_state(read_h) == .Ready, "async read state must be .Ready")
	testing.expectf(t, string(read_h.data) == "LATEST_ASYNC_PAYLOAD_R3_7",
		"read-your-own-writes must return latest payload, got %q", string(read_h.data))
	testing.expect_value(t, intrinsics.atomic_load_explicit(&cb_ctx.called, .Seq_Cst), i32(1))
	testing.expect_value(t, cb_ctx.nbytes, len(payload2))

	testing.expect(t, engine.async_io_flush(5 * time.Second), "async_io_flush must finish")

	disk_h := engine.async_io_read_file(p_fwd, use_vfs = false)
	defer engine.async_io_read_free(disk_h)
	testing.expect(t, engine.async_io_read_wait(disk_h, 5 * time.Second), "disk async read must finish")
	testing.expect(t, engine.async_io_read_state(disk_h) == .Ready, "disk async read must succeed")
	testing.expectf(t, string(disk_h.data) == "LATEST_ASYNC_PAYLOAD_R3_7",
		"disk async read must match flushed file, got %q", string(disk_h.data))

	miss_p := strings.concatenate({tmp_dir, "/does_not_exist.bin"}, context.temp_allocator)
	miss_h := engine.async_io_read_file(miss_p, use_vfs = false)
	defer engine.async_io_read_free(miss_h)
	testing.expect(t, engine.async_io_read_wait(miss_h, 5 * time.Second), "missing file async read must complete")
	testing.expect(t, engine.async_io_read_state(miss_h) == .Failed, "missing file async read must report .Failed")
}

@(test)
test_r3_7_catalog_binary_format_deterministic_and_zero_json :: proc(t: ^testing.T) {
	cf := catalog.File{
		version     = catalog.VERSION,
		relocatable = true,
		boot_scene  = "11111111-2222-4333-8444-555555555555",
		assets      = make(map[string]catalog.Entry, 4, context.temp_allocator),
	}
	cf.assets["bbbbbbbb-0000-4000-8000-000000000002"] = catalog.Entry{
		path = "assets/hero.glb", artifact = "deadbeefcafebabe", settings = `{"scale":1}`, sub = 0,
	}
	cf.assets["aaaaaaaa-0000-4000-8000-000000000001"] = catalog.Entry{
		path = "assets/hero.glb", sub = 42,
	}

	b1 := catalog.encode_binary(&cf, context.temp_allocator)
	b2 := catalog.encode_binary(&cf, context.temp_allocator)
	testing.expect(t, len(b1) >= 13 && string(b1[0:8]) == catalog.CATALOG_BIN_MAGIC, "catalog binary must begin with HTCAT001 magic")
	testing.expect(t, string(b1) == string(b2), "catalog.encode_binary must be deterministic across calls")

	parsed, ok := catalog.parse(b1, context.temp_allocator)
	testing.expect(t, ok, "HTCAT001 binary catalog must parse cleanly")
	testing.expect_value(t, parsed.version, catalog.VERSION)
	testing.expect(t, parsed.relocatable, "relocatable flag must round-trip")
	testing.expect(t, parsed.boot_scene == cf.boot_scene, "boot_scene must round-trip")
	testing.expect_value(t, len(parsed.assets), 2)
	e1, has1 := parsed.assets["aaaaaaaa-0000-4000-8000-000000000001"]
	testing.expect(t, has1 && e1.sub == 42 && e1.path == "assets/hero.glb", "sub-asset entry must round-trip")
	e2, has2 := parsed.assets["bbbbbbbb-0000-4000-8000-000000000002"]
	testing.expect(t, has2 && e2.artifact == "deadbeefcafebabe" && e2.settings == `{"scale":1}`, "owner entry must round-trip")

	_, ok_json := catalog.parse(transmute([]u8)string(`{"version":1,"assets":{}}`), context.temp_allocator)
	testing.expect(t, !ok_json, "catalog.parse must reject legacy JSON format")
	_, ok_trunc := catalog.parse(b1[:10], context.temp_allocator)
	testing.expect(t, !ok_trunc, "catalog.parse must reject truncated binary buffer")
}

@(test)
test_r3_7_bp_mru_binary_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	src_keys := []string{"hot.get_position", "math.lerp", "linalg.normalize"}
	encoded := engine.proc_catalog_mru_encode_binary(src_keys, context.temp_allocator)
	testing.expect(t, len(encoded) >= 12 && string(encoded[0:8]) == "HTMRU001", "bp_mru binary must begin with HTMRU001 magic")

	decoded, ok := engine.proc_catalog_mru_decode_binary(encoded, context.temp_allocator)
	testing.expect(t, ok, "HTMRU001 binary must decode cleanly")
	testing.expect_value(t, len(decoded), len(src_keys))
	for expected, i in src_keys {
		if i < len(decoded) do testing.expect_value(t, decoded[i], expected)
	}

	_, ok_json := engine.proc_catalog_mru_decode_binary(transmute([]u8)string(`["hot.get_position"]`), context.temp_allocator)
	testing.expect(t, !ok_json, "HTMRU001 decoder must reject legacy JSON")
	_, ok_trunc := engine.proc_catalog_mru_decode_binary(encoded[:len(encoded) - 2], context.temp_allocator)
	testing.expect(t, !ok_trunc, "HTMRU001 decoder must reject truncated payload")
}

@(test)
test_r3_7_haati_demos_unlinked_from_standalone_app :: proc(t: ^testing.T) {
	eng_r := engine.engine_root(context.temp_allocator)
	for fname in ([?]string{"packages_generated.odin", "type_registration_generated.odin", "phases_generated.odin", "update_generated.odin", "hot_procs_generated.odin"}) {
		p, _ := filepath.join({eng_r, "core_components", "app", fname}, context.temp_allocator)
		raw, err := os.read_entire_file(p, context.temp_allocator)
		testing.expectf(t, err == nil, "expected generated file %s", p)
		if err == nil {
			testing.expectf(t, !strings.contains(string(raw), "haati_demos"),
				"standalone app generated file %s must NOT link editor-only plugin haati_demos", fname)
		}
	}

	reg_p, _ := filepath.join({eng_r, "haati", "engine", "registration", "packages_generated.odin"}, context.temp_allocator)
	reg_raw, reg_err := os.read_entire_file(reg_p, context.temp_allocator)
	testing.expect(t, reg_err == nil && strings.contains(string(reg_raw), "haati_demos"),
		"central registration must still include haati_demos for editor and tests")
}

@(test)
test_r4_1_union_from_value_rejects_foreign_oversized_type :: proc(t: ^testing.T) {
	Small_Union :: union { i32, f32 }
	target: Small_Union = i32(42)

	cam_guid := engine.get_guid_by_typeid(typeid_of(engine.Camera))
	obj := make(json.Object, context.temp_allocator)
	obj["__type_guid"] = json.String(uuid.to_string(cam_guid, context.temp_allocator))
	obj["fov"] = json.Float(75.0)

	err := ser.union_from_value(json.Value(obj), target, context.allocator)
	testing.expect(t, err != nil, "union_from_value must reject foreign/oversized registered __type_guid")
	val, is_i32 := target.(i32)
	testing.expect(t, is_i32 && val == 42, "failed union_from_value must leave target untouched")
}

@(test)
test_r4_1_catalog_oom_bomb_duplicate_and_traversal_guards :: proc(t: ^testing.T) {
	bomb: [21]u8
	copy(bomb[0:8], catalog.CATALOG_BIN_MAGIC)
	bomb[8] = 1
	bomb[17] = 0x80; bomb[18] = 0x96; bomb[19] = 0x98; bomb[20] = 0x00 // 10,000,000
	_, ok_bomb := catalog.parse(bomb[:], context.allocator)
	testing.expect(t, !ok_bomb, "21-byte HTCAT001 claiming 10M entries must be rejected without allocating")

	dup_buf := make([dynamic]u8, 0, 128, context.temp_allocator)
	_put_u32 := proc(b: ^[dynamic]u8, v: u32) {
		append(b, u8(v & 0xff), u8((v >> 8) & 0xff), u8((v >> 16) & 0xff), u8((v >> 24) & 0xff))
	}
	_put_str := proc(b: ^[dynamic]u8, s: string, put_u32: proc(^[dynamic]u8, u32)) {
		put_u32(b, u32(len(s)))
		append(b, ..transmute([]u8)s)
	}
	append(&dup_buf, ..transmute([]u8)string(catalog.CATALOG_BIN_MAGIC))
	_put_u32(&dup_buf, 1)
	append(&dup_buf, 0)
	_put_str(&dup_buf, "", _put_u32)
	_put_u32(&dup_buf, 2)
	for _ in 0 ..< 2 {
		_put_str(&dup_buf, "11111111-2222-4333-8444-555555555555", _put_u32)
		_put_str(&dup_buf, "assets/a.scene", _put_u32)
		_put_str(&dup_buf, "", _put_u32)
		_put_str(&dup_buf, "", _put_u32)
		for _ in 0 ..< 8 do append(&dup_buf, 0)
	}
	_, ok_dup := catalog.parse(dup_buf[:], context.allocator)
	testing.expect(t, !ok_dup, "duplicate asset keys in catalog.bin must be rejected cleanly with zero leaks")

	tmp_dir := _core_tmp_dir("r4_1_cat")
	defer common.remove_tree(tmp_dir)
	evil_cf := catalog.File{
		version = catalog.VERSION,
		assets  = make(map[string]catalog.Entry, 2, context.temp_allocator),
	}
	evil_cf.assets["11111111-2222-4333-8444-555555555555"] = catalog.Entry{path = "../../escaped_evil.txt"}
	cat_path, _ := filepath.join({tmp_dir, "evil.bin"}, context.temp_allocator)
	out_dir, _  := filepath.join({tmp_dir, "out"}, context.temp_allocator)
	testing.expect(t, catalog.save(&evil_cf, cat_path), "save test catalog")
	testing.expect(t, !catalog.export_from(cat_path, out_dir), "catalog.export_from must reject path traversal entries")
}

@(test)
test_r4_1_job_commit_main_no_deadlock_over_ring_capacity :: proc(t: ^testing.T) {
	core.job_system_init()
	TOTAL :: 2400
	Commit_State :: struct { count: i32 }
	st := new(Commit_State)
	defer free(st)

	fence: core.Job_Fence
	for _ in 0 ..< 8 {
		core.job_dispatch(proc(raw: rawptr) {
			for _ in 0 ..< 300 {
				core.job_commit_main(proc(ud: rawptr) {
					s := cast(^Commit_State)ud
					intrinsics.atomic_add_explicit(&s.count, 1, .Relaxed)
				}, raw)
			}
		}, st, &fence)
	}
	core.job_wait(&fence)
	for core.job_drain_commits(50.0) > 0 {}
	testing.expect_value(t, intrinsics.atomic_load_explicit(&st.count, .Acquire), i32(TOTAL))
}

@(test)
test_r4_1_binary_snapshot_maybe_ptr_union_and_local_id_preserve :: proc(t: ^testing.T) {
	Holder :: struct {
		opt_ptr: Maybe(^int),
		tag:     i32,
	}
	x := 99
	h := Holder{opt_ptr = nil, tag = 7}
	blob, ok_enc := engine.binary_snapshot_encode_tagged(&h, typeid_of(Holder), false, context.allocator)
	testing.expect(t, ok_enc && len(blob) > 0, "encoding struct with nil Maybe(^int) must succeed")
	defer delete(blob)

	out := Holder{opt_ptr = &x}
	testing.expect(t, engine.binary_snapshot_decode_tagged(blob, &out, typeid_of(Holder), false, context.allocator),
		"decoding struct with nil Maybe(^int) must succeed without nil tag_type crash")
	testing.expect(t, out.opt_ptr == nil && out.tag == 7, "decoded Maybe(^int) holder must match")

	Tagged_Union :: union { i32, f32 }
	tu: Tagged_Union = i32(5)
	ublob, uok := engine.binary_snapshot_encode_tagged(&tu, typeid_of(Tagged_Union), false, context.allocator)
	testing.expect(t, uok, "encode tagged union")
	defer delete(ublob)
	ublob[8] = 0xE7; ublob[9] = 0x03; ublob[10] = 0; ublob[11] = 0
	tu_out: Tagged_Union
	testing.expect(t, !engine.binary_snapshot_decode_tagged(ublob, &tu_out, typeid_of(Tagged_Union), false, context.allocator),
		"corrupt union variant index 999 must fail decode")

	src_cam := engine.Camera{
		base = engine.CompData{
			owner    = engine.Transform_Handle(engine.Handle{index = 11, generation = 2, type_key = .Transform}),
			local_id = 111,
		},
		fov = 88.0,
	}
	dst_cam := engine.Camera{
		base = engine.CompData{
			owner        = engine.Transform_Handle(engine.Handle{index = 22, generation = 3, type_key = .Transform}),
			local_id     = 222,
			enabled      = true,
			nested_owned = true,
		},
		fov = 60.0,
	}
	cam_blob, cok := engine.binary_snapshot_encode_tagged(&src_cam, typeid_of(engine.Camera), false, context.allocator)
	testing.expect(t, cok, "encode source Camera")
	defer delete(cam_blob)

	testing.expect(t, engine.binary_snapshot_replace_tagged(cam_blob, &dst_cam, typeid_of(engine.Camera), false, context.allocator),
		"replace target Camera")
	testing.expect_value(t, dst_cam.fov, f32(88.0))
	testing.expect_value(t, dst_cam.local_id, engine.Local_ID(222))
	testing.expect_value(t, dst_cam.owner, engine.Transform_Handle(engine.Handle{index = 22, generation = 3, type_key = .Transform}))
	testing.expect(t, dst_cam.nested_owned, "nested_owned must be preserved on replace")
}

@(test)
test_r4_1_hot_input_relocated_handle_and_epoch_reentrancy :: proc(t: ^testing.T) {
	engine.hot_input_reset_all()
	defer engine.hot_input_reset_all()

	Cb_State :: struct { calls: i32 }
	st := new(Cb_State)
	defer free(st)

	aid := engine.hot_input_intern_action("CustomDash")
	h := engine.hot_input_bind_native_action(aid, 10, proc(_: u8, pressed: bool, owner: rawptr) -> bool {
		if pressed do (cast(^Cb_State)owner).calls += 1
		return false
	}, st, passthrough = true)
	testing.expect(t, h != 0, "bind native action")

	engine.hot_input_pin_action_id(aid, "PinnedJump")
	testing.expect(t, engine.hot_input_unbind(h), "handle must still unbind cleanly after bucket relocation")
	testing.expect(t, engine.hot_input_dispatch_action("CustomDash", true) == 0, "unbound relocated action must not fire")

	Reset_State :: struct { second_fired: bool }
	rs := new(Reset_State)
	defer free(rs)

	act_id := engine.hot_input_intern_action("ResetTrigger")
	_ = engine.hot_input_bind_native_action(act_id, 20, proc(_: u8, _: bool, _: rawptr) -> bool {
		engine.hot_input_reset_all()
		return false
	}, rawptr(uintptr(1)), passthrough = true)
	_ = engine.hot_input_bind_native_action(act_id, 10, proc(_: u8, _: bool, owner: rawptr) -> bool {
		(cast(^Reset_State)owner).second_fired = true
		return false
	}, rs, passthrough = true)

	_ = engine.hot_input_dispatch_action("ResetTrigger", true)
	testing.expect(t, !rs.second_fired, "reset_epoch change mid-dispatch must abort remaining snapshot listeners")
}

@(test)
test_r4_1_log_cross_thread_safety_and_async_io_double_shutdown :: proc(t: ^testing.T) {
	mh_log.drain()
	workers: [4]^thread.Thread
	for i in 0 ..< 4 {
		workers[i] = thread.create(proc(_: ^thread.Thread) {
			for k in 0 ..< 25 do mh_log.infof("r4_1_worker_log_%d", k)
		})
		thread.start(workers[i])
	}
	for _ in 0 ..< 10 {
		mh_log.drain()
		time.sleep(1 * time.Millisecond)
	}
	for w in workers {
		thread.join(w)
		thread.destroy(w)
	}
	mh_log.drain()

	engine.async_io_init()
	t_sd := thread.create(proc(_: ^thread.Thread) { engine.async_io_shutdown() })
	thread.start(t_sd)
	engine.async_io_shutdown()
	thread.join(t_sd)
	thread.destroy(t_sd)
}
