package tests

// =============================================================================
// Phase R4-7 Behavioral & Memory-Safety Tests:
// Direct Binary `Scene_TLV` Reflection Engine, Zero-JSON Subtree/Prefab/Undo,
// `HTSET001` Binary Catalog Import Settings, and `tools/haati -- scene-info`.
// =============================================================================

import "base:runtime"
import "core:encoding/endian"
import "core:encoding/uuid"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"

import "../engine"
import catalog "../engine/catalog"
import core "../engine/core"
import "../editor/undo"
import "haati:engine_editor/asset_pipeline"

@(private = "file")
_R47_Mode :: enum i32 {
	Alpha = 0,
	Beta  = 7,
	Gamma = 42,
}

@(private = "file")
_R47_Flag :: enum u8 {
	Visible,
	Static,
	Cast_Shadow,
}

@(private = "file")
_R47_Flags :: bit_set[_R47_Flag; u32]

@(private = "file")
_R47_Packed :: bit_field u32 {
	layer:  u8   | 6,
	active: bool | 1,
	prio:   u16  | 9,
}

@(private = "file")
_R47_Base_Using :: struct {
	embedded_id:  i64,
	embedded_lbl: string,
}

@(private = "file")
_R47_Sub :: struct {
	score: f32,
	note:  string,
}

@(private = "file")
_R47_Var_A :: struct {
	power: f32,
	label: string,
}

@(private = "file")
_R47_Var_B :: struct {
	count: i32,
}

@(private = "file")
_R47_Union :: union {
	_R47_Var_A,
	_R47_Var_B,
}

@(private = "file")
_R47_Complex :: struct {
	using _:     _R47_Base_Using,
	guid:        engine.Asset_GUID,
	tag:         engine.Gameplay_Tag,
	mat:         matrix[4, 4]f32,
	mode:        _R47_Mode,
	flags:       _R47_Flags,
	packed:      _R47_Packed,
	pos:         [3]f32,
	weights:     []f32,
	names:       [dynamic]string,
	table:       map[string]i32,
	sub:         _R47_Sub,
	choice:      _R47_Union,
	renamed:     i32 `json:"wire_renamed"`,
	ignored:     i32 `json:"-"`,
	_local_only: i32,
	nan_field:   f32,
	inf_field:   f64,
	neg_zero:    f32,
}

@(test)
test_r4_7_tlv_reflection_roundtrip_and_safety :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Register local test tagged-union + variant GUIDs outside the tracking allocator.
	var_a_guid, _ := uuid.read("11111111-2222-4333-8444-555555555501")
	var_b_guid, _ := uuid.read("11111111-2222-4333-8444-555555555502")
	core.guid_to_type[var_a_guid] = typeid_of(_R47_Var_A)
	core.typeid_to_guid[typeid_of(_R47_Var_A)] = var_a_guid
	core.guid_to_type[var_b_guid] = typeid_of(_R47_Var_B)
	core.typeid_to_guid[typeid_of(_R47_Var_B)] = var_b_guid
	engine.register_tagged_union_type(typeid_of(_R47_Union))
	defer {
		delete_key(&core.guid_to_type, var_a_guid)
		delete_key(&core.typeid_to_guid, typeid_of(_R47_Var_A))
		delete_key(&core.guid_to_type, var_b_guid)
		delete_key(&core.typeid_to_guid, typeid_of(_R47_Var_B))
	}
	// Intern Gameplay_Tag outside tracking allocator (tag intern table is process-global).
	test_tag := engine.gameplay_tag_make("Combat.Melee.Heavy")

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	context.allocator = mem.tracking_allocator(&track)

	{
		// 1. Full complex reflection encode -> validate -> decode round-trip.
		src_guid, _ := uuid.read("a1b2c3d4-e5f6-4789-8abc-def012345678")
		src := _R47_Complex{
			embedded_id  = 9001,
			embedded_lbl = "flattened",
			guid         = engine.Asset_GUID(src_guid),
			tag          = test_tag,
			mat          = matrix[4, 4]f32{
				1, 2, 3, 4,
				5, 6, 7, 8,
				9, 10, 11, 12,
				13, 14, 15, 16,
			},
			mode         = .Gamma,
			flags        = {.Visible, .Cast_Shadow},
			packed       = _R47_Packed{layer = 19, active = true, prio = 321},
			pos          = {1.25, -2.5, 3.75},
			sub          = {score = 99.5, note = "nested_ok"},
			choice       = _R47_Var_A{power = 42.5, label = "plasma"},
			renamed      = 777,
			ignored      = 12345,
			_local_only  = 54321,
			nan_field    = math.nan_f32(),
			inf_field    = math.inf_f64(1),
			neg_zero     = -0.0,
		}
		src.weights = slice.clone([]f32{0.25, 0.5, 0.75})
		defer delete(src.weights)
		src.names = make([dynamic]string, 0, 2)
		append(&src.names, strings.clone("alpha"), strings.clone("omega"))
		defer {
			for s in src.names do delete(s)
			delete(src.names)
		}
		src.table = make(map[string]i32)
		src.table[strings.clone("k_b")] = 20
		src.table[strings.clone("k_a")] = 10
		defer {
			for k in src.table do delete(k)
			delete(src.table)
		}

		tlv, eok := engine.tlv_encode_any(&src, typeid_of(_R47_Complex))
		testing.expect(t, eok && len(tlv) > 0, "tlv_encode_any must succeed on complex struct")
		defer delete(tlv)
		testing.expect(t, engine.tlv_validate_full(tlv), "encoded TLV must validate cleanly")

		// Runtime-local (`_local_only`) and `json:"-"` (`ignored`) must be omitted; `wire_renamed` must be present.
		_, has_ignored := engine.tlv_obj_get_field(tlv, "ignored")
		_, has_local   := engine.tlv_obj_get_field(tlv, "_local_only")
		_, has_renamed := engine.tlv_obj_get_field(tlv, "wire_renamed")
		testing.expect(t, !has_ignored, `json:"-" field must not be emitted`)
		testing.expect(t, !has_local, "`_`-prefixed runtime-local field must not be emitted")
		testing.expect(t, has_renamed, `json:"wire_renamed" field must be emitted under wire name`)

		// Deterministic encoding on second pass.
		tlv2, eok2 := engine.tlv_encode_any(&src, typeid_of(_R47_Complex))
		testing.expect(t, eok2)
		defer delete(tlv2)
		testing.expect(t, slice.equal(tlv, tlv2), "tlv_encode_any must produce byte-identical output")

		// Decode directly into zeroed destination.
		dst: _R47_Complex
		dok := engine.tlv_decode_into(tlv, &dst, typeid_of(_R47_Complex))
		testing.expect(t, dok, "tlv_decode_into must succeed")
		defer {
			delete(dst.embedded_lbl)
			delete(dst.weights)
			for s in dst.names do delete(s)
			delete(dst.names)
			for k in dst.table do delete(k)
			delete(dst.table)
			delete(dst.sub.note)
			if va, is_a := dst.choice.(_R47_Var_A); is_a do delete(va.label)
		}

		testing.expect_value(t, dst.embedded_id, i64(9001))
		testing.expect_value(t, dst.embedded_lbl, "flattened")
		testing.expect(t, dst.guid == src.guid, "Asset_GUID must round-trip")
		testing.expect(t, dst.tag == test_tag, "Gameplay_Tag must round-trip")
		testing.expect(t, dst.mat == src.mat, "matrix[4,4]f32 must round-trip")
		testing.expect_value(t, dst.mode, _R47_Mode.Gamma)
		testing.expect(t, dst.flags == src.flags, "bit_set must round-trip")
		testing.expect(t, dst.packed == src.packed, "bit_field must round-trip")
		testing.expect(t, dst.pos == src.pos, "fixed array must round-trip")
		testing.expect(t, len(dst.weights) == 3 && dst.weights[1] == 0.5, "slice must round-trip")
		testing.expect(t, len(dst.names) == 2 && dst.names[0] == "alpha" && dst.names[1] == "omega", "dynamic array must round-trip")
		testing.expect(t, dst.table["k_a"] == 10 && dst.table["k_b"] == 20, "map must round-trip")
		testing.expect(t, dst.sub.score == 99.5 && dst.sub.note == "nested_ok", "nested struct must round-trip")
		va, is_a := dst.choice.(_R47_Var_A)
		testing.expect(t, is_a && va.power == 42.5 && va.label == "plasma", "tagged union variant must round-trip")
		testing.expect_value(t, dst.renamed, i32(777))
		testing.expect_value(t, dst.ignored, i32(0))
		testing.expect_value(t, dst._local_only, i32(0))
		testing.expect(t, dst.nan_field == 0 && !math.is_nan(dst.nan_field), "NaN must be scrubbed to 0")
		testing.expect(t, dst.inf_field == 0 && !math.is_inf(dst.inf_field), "Inf must be scrubbed to 0")
		testing.expect(t, dst.neg_zero == 0, "-0.0 must normalize to +0.0")

		// 2. CORE-C1 tagged-union security: foreign registered type GUID (`Light`) must be rejected cleanly with 0 leaks.
		light_guid_str := uuid.to_string(engine.get_guid_by_typeid(typeid_of(engine.Light)), context.temp_allocator)
		forged_type_val := engine.tlv_make_string(light_guid_str, context.temp_allocator)
		forged_union, fok := engine.tlv_obj_set_path(nil, "__type_guid", forged_type_val)
		testing.expect(t, fok)
		defer delete(forged_union)
		bad_u: _R47_Union
		testing.expect(t, !engine.tlv_decode_into(forged_union, &bad_u, typeid_of(_R47_Union)),
			"CORE-C1: foreign registered type GUID must be rejected for tagged union")

		// 3. `tlv_decode_over_reset`: absent fields receive `reset_Light` defaults (intensity = 1, color = white).
		partial_light_v := engine.tlv_make_float(5.5, context.temp_allocator)
		partial_light, plok := engine.tlv_obj_set_path(nil, "range", partial_light_v)
		testing.expect(t, plok)
		defer delete(partial_light)
		lt: engine.Light
		testing.expect(t, engine.tlv_decode_over_reset(partial_light, &lt, typeid_of(engine.Light)),
			"tlv_decode_over_reset must succeed on partial Light")
		testing.expect_value(t, lt.range, f32(5.5))
		testing.expect(t, lt.intensity > 0 && lt.color == {1, 1, 1, 1},
			"absent Light fields must inherit reset_Light defaults")

		// 4. Atomic `tlv_decode_into_live_field`: malformed TLV leaves live memory untouched; valid TLV swaps cleanly.
		live_sub := _R47_Sub{score = 12.0, note = strings.clone("untouched")}
		defer delete(live_sub.note)
		bad_tlv := []u8{6, 1, 0, 0, 0, 4, 0, 0, 0, 'n', 'o', 't', 'e', 2, 1, 2, 3} // truncated integer
		testing.expect(t, !engine.tlv_validate_full(bad_tlv), "truncated TLV must fail validation")
		testing.expect(t, !engine.tlv_decode_into_live_field(bad_tlv, &live_sub, typeid_of(_R47_Sub)),
			"malformed TLV must be rejected without mutating live memory")
		testing.expect(t, live_sub.score == 12.0 && live_sub.note == "untouched",
			"live struct must remain intact after failed atomic decode")

		good_src := _R47_Sub{score = 88.0, note = "swapped"}
		good_tlv, gok := engine.tlv_encode_any(&good_src, typeid_of(_R47_Sub))
		testing.expect(t, gok)
		defer delete(good_tlv)
		testing.expect(t, engine.tlv_decode_into_live_field(good_tlv, &live_sub, typeid_of(_R47_Sub)),
			"valid TLV must atomically replace live struct")
		testing.expect(t, live_sub.score == 88.0 && live_sub.note == "swapped")

		// 5. Query, path patch, epsilon equality, LID remap, diff, GUID harvest, and large-f64 JSON export.
		v_int := engine.tlv_make_int(42)
		v_flt := engine.tlv_make_float(42.0 + 1e-8)
		v_far := engine.tlv_make_float(42.5)
		defer { delete(v_int); delete(v_flt); delete(v_far) }
		testing.expect(t, engine.tlv_values_equal(v_int, v_flt), "int/float within 1e-6 must compare equal")
		testing.expect(t, !engine.tlv_values_equal(v_int, v_far), "distinct numbers must compare unequal")

		patched, pok := engine.tlv_obj_set_path(tlv, "sub.score", engine.tlv_make_float(123.0, context.temp_allocator))
		testing.expect(t, pok)
		defer delete(patched)
		got_score, gsok := engine.tlv_obj_get_path(patched, "sub.score")
		testing.expect(t, gsok && engine.tlv_values_equal(got_score, engine.tlv_make_float(123.0, context.temp_allocator)))

		diffs := make([dynamic]engine.Override)
		defer {
			for &ov in diffs {
				delete(ov.property_path)
				delete(ov.value)
			}
			delete(diffs)
		}
		engine.tlv_diff_objects(tlv, patched, "", engine.PPtr{local_id = 7}, &diffs)
		testing.expect_value(t, len(diffs), 1)
		if len(diffs) == 1 {
			testing.expect_value(t, diffs[0].property_path, "sub.score")
		}

		// GUID harvest directly from TLV without JSON DOM.
		gset := make(map[engine.Asset_GUID]bool)
		defer delete(gset)
		engine.tlv_collect_guids(tlv, &gset)
		testing.expect(t, gset[src.guid], "tlv_collect_guids must harvest Asset_GUID from binary TLV")

		// LID remap directly on TLV bytes.
		obj_lid, olok := engine.tlv_obj_set_path(nil, "base.local_id", engine.tlv_make_int(10, context.temp_allocator))
		testing.expect(t, olok)
		defer delete(obj_lid)
		lid_map := make(map[engine.Local_ID]engine.Local_ID)
		defer delete(lid_map)
		lid_map[10] = 99
		remapped, rmok := engine.tlv_remap_lids(obj_lid, &lid_map)
		testing.expect(t, rmok)
		defer delete(remapped)
		got_lid, glok := engine.tlv_obj_get_lid(remapped)
		testing.expect(t, glok && got_lid == 99, "tlv_remap_lids must rewrite nested local_id in place")

		// Huge f64 binary TLV round-trip must preserve value cleanly.
		huge_tlv := engine.tlv_make_float(1e100)
		defer delete(huge_tlv)
		testing.expect(t, engine.tlv_validate_full(huge_tlv))
		huge_out: f64
		testing.expect(t, engine.tlv_decode_into(huge_tlv, &huge_out, typeid_of(f64)) && huge_out == 1e100)
	}

	testing.expectf(t, len(track.allocation_map) == 0, "expected 0 leaks in R4-7 TLV reflection test, got %d", len(track.allocation_map))
	testing.expectf(t, len(track.bad_free_array) == 0, "expected 0 bad frees in R4-7 TLV reflection test, got %d", len(track.bad_free_array))
}

@(test)
test_r4_7_binary_scene_subtree_undo_and_scene_info :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	path :: "haati/tests/fixtures/_r4_7_binary_scene.scene"
	info_log :: "haati/tests/fixtures/_r4_7_scene_info.log"
	defer {
		_ = os.remove(path)
		_ = os.remove(path + ".meta")
		_ = os.remove(info_log)
	}

	tc := new(TestCtx)
	defer free(tc)
	u := setup_undo(tc)
	context.user_ptr = &tc.uc
	defer teardown_undo(tc, u)

	root_tH := engine.Transform_Handle(tc.scene.root.handle)
	node_tH := engine.transform_new("BinaryBeacon", root_tH)
	if nt := engine.pool_get(&tc.world.transforms, engine.Handle(node_tH)); nt != nil {
		nt.position = {3, 4, 5}
	}
	_, lt := engine.transform_get_or_add_comp(node_tH, engine.Light)
	testing.expect(t, lt != nil)
	if lt != nil {
		lt.intensity = 7.25
		lt.color = {0.2, 0.6, 0.9, 1.0}
	}

	// 1. Subtree copy MUST emit binary `HTSCN001` (zero JSON) and paste cleanly.
	sub_bytes := engine.scene_copy_subtree(node_tH)
	testing.expect(t, sub_bytes != nil && len(sub_bytes) >= 32, "scene_copy_subtree must return bytes")
	defer delete(sub_bytes)
	testing.expect(t, engine.scene_bytes_is_binary(sub_bytes),
		"scene_copy_subtree must produce HTSCN001 binary bytes (not JSON)")

	pasted := engine.scene_paste_subtree(sub_bytes, root_tH)
	testing.expect(t, pasted != {}, "scene_paste_subtree must instantiate binary HTSCN001 subtree")
	_, pasted_lt := engine.transform_get_comp(pasted, engine.Light)
	testing.expect(t, pasted_lt != nil && pasted_lt.intensity == 7.25 && pasted_lt.color == {0.2, 0.6, 0.9, 1.0},
		"pasted binary subtree must preserve component fields")

	// 2. Undo create + delete using binary subtree payloads.
	undo.record_create(pasted, root_tH)
	testing.expect(t, undo.apply_undo(u), "undo create must remove pasted binary subtree")
	testing.expect(t, !engine.pool_valid(&tc.world.transforms, engine.Handle(pasted)), "undone subtree must be destroyed")
	testing.expect(t, undo.apply_redo(u), "redo create must restore binary subtree")

	del_cmd, dok := undo.record_delete_pre(node_tH)
	testing.expect(t, dok && engine.scene_bytes_is_binary(del_cmd.payload),
		"Delete_Subtree_Command payload must be HTSCN001 binary")
	engine.transform_destroy_with_records(node_tH)
	undo.record_commit(&del_cmd)
	testing.expect(t, undo.apply_undo(u), "undo delete must restore BinaryBeacon from HTSCN001 bytes")
	restored_h := find_transform_named(&tc.world, tc.scene, "BinaryBeacon", false)
	testing.expect(t, restored_h != {}, "restored BinaryBeacon must exist after undo delete")
	_, restored_lt := engine.transform_get_comp(restored_h, engine.Light)
	testing.expect(t, restored_lt != nil && restored_lt.intensity == 7.25, "restored BinaryBeacon Light must keep intensity")

	// 3. Deterministic binary `scene_save` + CRC32 + embedded summary + `tools/haati -- scene-info` CLI.
	testing.expect(t, engine.scene_save(tc.scene, path), "first scene_save must succeed")
	b1, r1 := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, r1 == nil && engine.scene_bytes_is_binary(b1), "saved .scene must be HTSCN001 binary")

	testing.expect(t, engine.scene_save(tc.scene, path), "second scene_save must succeed")
	b2, r2 := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, r2 == nil && slice.equal(b1, b2), "binary scene_save must be byte-deterministic")

	// Verify embedded UTF-8 summary directly via `scene_extract_summary`.
	summary, sok := engine.scene_extract_summary(b1)
	defer delete(summary)
	testing.expect(t, sok && strings.contains(summary, "BinaryBeacon"),
		"HTSCN001 embedded summary must contain BinaryBeacon transform name")

	// Verify CRC32 tampering is rejected by `scene_file_unmarshal`.
	if len(b1) > 40 {
		corrupt := slice.clone(b1, context.temp_allocator)
		corrupt[len(corrupt) - 1] ~= 0xFF
		bad_sf: engine.SceneFile
		testing.expect(t, engine.scene_file_unmarshal(corrupt, &bad_sf) != nil,
			"corrupted HTSCN001 CRC32 must be rejected")
		engine.scene_file_destroy(&bad_sf)
	}

	// Verify `tools/haati -- scene-info <path>` exits 0 and prints HTSCN001 summary.
	// Use a dedicated `-out:` path so this test works even when launched from inside `odin run tools/haati -- test`.
	repo_root := engine.resolve_repo_root(context.temp_allocator)
	odin_exe  := engine.resolve_odin_binary(context.temp_allocator)
	tmp_dir, _ := os.temp_directory(context.temp_allocator)
	exe_ext   := ".exe" when ODIN_OS == .Windows else ""
	bin_stem  := fmt.tprintf("_haati_scene_info_cli_%d", os.get_pid())
	tmp_exe, _ := filepath.join({tmp_dir, fmt.tprintf("%s%s", bin_stem, exe_ext)}, context.temp_allocator)
	tmp_pdb, _ := filepath.join({tmp_dir, fmt.tprintf("%s.pdb", bin_stem)}, context.temp_allocator)
	defer {
		_ = os.remove(tmp_exe)
		_ = os.remove(tmp_pdb)
	}
	abs_scene, _ := filepath.abs(path, context.temp_allocator)
	out_flag := fmt.tprintf("-out:%s", tmp_exe)
	args := [?]string{odin_exe, "run", "tools/haati", out_flag, "--", "scene-info", abs_scene}
	bg, started := engine.bg_process_start_to_file(repo_root, args[:], nil, info_log)
	testing.expect(t, started, "tools/haati -- scene-info must start")
	if started {
		exited, code := engine.bg_process_wait(&bg)
		out, oerr := os.read_entire_file(info_log, context.temp_allocator)
		testing.expectf(t, exited && code == 0, "scene-info exited=%v code=%d out=%s", exited, code, string(out))
		testing.expect(t, oerr == nil && strings.contains(string(out), "HTSCN001") && strings.contains(string(out), "BinaryBeacon"),
			"scene-info output must report HTSCN001 header and BinaryBeacon")
	}
}

@(test)
test_r4_7_binary_prefab_overrides_diff_and_revert :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	dir :: "haati/tests/fixtures/_r4_7_prefab_tmp"
	prefab_path :: dir + "/lamp_prefab.scene"
	host_path   :: dir + "/lamp_host.scene"
	_ = os.make_directory(dir)
	defer {
		_remove_tree(dir)
		engine.scene_lib_shutdown()
		engine.asset_db_shutdown()
	}

	engine.asset_db_init(dir)

	tc := test_ctx_begin("")
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	// Author a binary prefab containing a Light.
	prefab_root := engine.Transform_Handle(tc.scene.root.handle)
	bulb := engine.transform_new("Bulb", prefab_root)
	_, bulb_lt := engine.transform_get_or_add_comp(bulb, engine.Light)
	testing.expect(t, bulb_lt != nil)
	if bulb_lt != nil {
		bulb_lt.intensity = 2.0
		bulb_lt.color = {1, 1, 1, 1}
	}
	testing.expect(t, engine.scene_save(tc.scene, prefab_path), "prefab save must succeed")
	prefab_guid_raw, gok := engine.asset_db_get_guid(prefab_path)
	testing.expect(t, gok, "prefab guid must register")
	prefab_guid := engine.Asset_GUID(prefab_guid_raw)

	// Instantiate prefab in a fresh host scene.
	host_sc := engine.scene_new()
	engine.sm_scene_set_active(host_sc)
	engine.scene_ensure_root(host_sc)
	tc.scene = host_sc
	host_root := engine.Transform_Handle(host_sc.root.handle)

	inst_h := engine.scene_instantiate_guid_nested(prefab_guid, host_root)
	testing.expect(t, inst_h != {}, "nested prefab instantiate must succeed")

	inst_bulb := find_nested_named_under_host(&tc.world, host_sc, inst_h, "Bulb")
	testing.expect(t, inst_bulb != {}, "nested Bulb must resolve")
	_, inst_lt := engine.transform_get_comp(inst_bulb, engine.Light)
	testing.expect(t, inst_lt != nil && inst_lt.intensity == 2.0)

	// Mutate live Light intensity and save host -> captures binary `Scene_TLV` override.
	if inst_lt != nil {
		inst_lt.intensity = 9.5
	}
	testing.expect(t, engine.scene_save(host_sc, host_path), "host scene save with override must succeed")

	testing.expect(t, len(host_sc.nested_scenes) == 1 && len(host_sc.nested_scenes[0].overrides) >= 1,
		"host NestedScene must capture intensity override")
	if len(host_sc.nested_scenes) == 1 {
		found_intensity := false
		for ov in host_sc.nested_scenes[0].overrides {
			testing.expect(t, engine.tlv_validate_full(ov.value),
				"Override.value must be valid binary Scene_TLV")
			if ov.property_path == "intensity" {
				found_intensity = true
				testing.expect(t, engine.tlv_values_equal(ov.value, engine.tlv_make_float(9.5, context.temp_allocator)),
					"intensity override TLV must encode 9.5")
			}
		}
		testing.expect(t, found_intensity, "expected 'intensity' override entry")
	}

	// Reload host from binary disk file and verify override applies cleanly.
	reloaded := engine.scene_load_single_path(host_path)
	testing.expect(t, reloaded != nil, "reloaded host must load cleanly")
	if reloaded != nil {
		tc.scene = reloaded
		testing.expect(t, len(reloaded.nested_scenes) == 1, "reloaded host must retain NestedScene record")
		if len(reloaded.nested_scenes) == 1 {
			r_host := engine.nested_scene_resolve_host_handle(reloaded, &reloaded.nested_scenes[0])
			r_bulb := find_nested_named_under_host(&tc.world, reloaded, r_host, "Bulb")
			_, r_lt := engine.transform_get_comp(r_bulb, engine.Light)
			testing.expect(t, r_lt != nil && r_lt.intensity == 9.5,
				"reloaded binary prefab override must restore intensity=9.5")

			// Revert the 'intensity' override through the binary TLV baseline path and verify live restoration.
			intensity_idx := -1
			for ov, oi in reloaded.nested_scenes[0].overrides {
				if ov.property_path == "intensity" {
					intensity_idx = oi
					break
				}
			}
			testing.expect(t, intensity_idx >= 0, "reloaded host must contain 'intensity' override")
			if intensity_idx >= 0 {
				before_cnt := len(reloaded.nested_scenes[0].overrides)
				ov := reloaded.nested_scenes[0].overrides[intensity_idx]
				engine.nested_scene_revert_override(reloaded, &reloaded.nested_scenes[0], ov.target, ov.property_path)
				testing.expect_value(t, len(reloaded.nested_scenes[0].overrides), before_cnt - 1)
				testing.expect(t, r_lt != nil && r_lt.intensity == 2.0,
					"reverted Light intensity must return to prefab baseline 2.0")
			}
		}
	}
}

@(test)
test_r4_7_binary_catalog_import_settings :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	src_dir :: "haati/tests/fixtures/_r4_7_cat_settings"
	tex_path :: src_dir + "/albedo.png"
	cat_path :: src_dir + "/catalog.bin"
	_ = os.make_directory(src_dir)
	defer {
		engine.asset_db_shutdown()
		_remove_tree(src_dir)
		_remove_tree("library")
	}

	png, rerr := os.read_entire_file("haati/tests/fixtures/textures/circle-256.png", context.temp_allocator)
	testing.expect(t, rerr == nil, "fixture png must exist")
	if rerr != nil do return
	testing.expect(t, os.write_entire_file(tex_path, png) == nil)

	asset_pipeline.asset_pipeline_init()
	engine.asset_db_init(src_dir)
	_ = asset_pipeline.asset_pipeline_import_asset(tex_path)
	tex_guid, gok := engine.asset_db_get_guid(tex_path)
	testing.expect(t, gok, "imported texture must have GUID")

	testing.expect(t, engine.asset_catalog_write(cat_path), "asset_catalog_write must succeed")
	engine.asset_db_shutdown()

	// Inspect raw `catalog.bin`: entry.settings MUST carry `HTSET001` binary TLV magic (not JSON `{`).
	cat_bytes, cerr := os.read_entire_file(cat_path, context.temp_allocator)
	testing.expect(t, cerr == nil)
	cf, pok := catalog.parse(cat_bytes, context.temp_allocator)
	testing.expect(t, pok, "catalog.parse must decode binary catalog")
	guid_str := uuid.to_string(tex_guid, context.temp_allocator)
	entry, has_entry := cf.assets[guid_str]
	testing.expect(t, has_entry, "texture entry must exist in catalog")
	testing.expect(t, strings.has_prefix(entry.settings, engine.CATALOG_SETTINGS_BIN_MAGIC),
		fmt.tprintf("catalog entry.settings must use binary HTSET001 prefix (not JSON), got len=%d", len(entry.settings)))
	if strings.has_prefix(entry.settings, engine.CATALOG_SETTINGS_BIN_MAGIC) {
		raw_tlv := transmute([]u8)entry.settings[len(engine.CATALOG_SETTINGS_BIN_MAGIC):]
		testing.expect(t, engine.tlv_validate_full(raw_tlv), "HTSET001 payload must be valid Scene_TLV")
	}

	// Boot catalog pipeline (zero `.meta` files read) and verify typed settings decode directly from TLV.
	testing.expect(t, engine.asset_db_init_from_catalog(cat_path), "asset_db_init_from_catalog must succeed")
	settings, sok := engine.asset_pipeline_get_settings(tex_path, context.temp_allocator)
	testing.expect(t, sok && settings.data != nil, "asset_pipeline_get_settings must decode HTSET001 settings")
	_, is_tex := settings.(engine.TextureSettings)
	testing.expect(t, is_tex, "decoded catalog settings must be engine.TextureSettings")

	// Also verify zero-alloc `endian` import is used cleanly via HTSCN001 header sanity check on TLV int.
	iv_tlv := engine.tlv_make_int(0x123456789ABCDEF, context.temp_allocator)
	got_iv, eok := endian.get_i64(iv_tlv[1:9], .Little)
	testing.expect(t, eok && got_iv == 0x123456789ABCDEF)
}

@(test)
test_r5_1_tlv_pptr_remap_safety_and_edge_cases :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	context.allocator = mem.tracking_allocator(&track)

	{
		// C1 regression: tlv_remap_lids must rewrite in-scene local_id (guid == zero)
		// while preserving cross-asset PPtr local_id (guid != zero) verbatim.
		ext_guid := engine.Asset_GUID{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
		PPtr_Holder :: struct {
			base:      engine.CompData,
			local_ref: engine.PPtr,
			asset_ref: engine.PPtr,
			_runtime:  int,
			big_map:   map[u64]int,
		}
		src := PPtr_Holder{
			base      = {local_id = 10, enabled = true},
			local_ref = {local_id = 10, guid = {}},
			asset_ref = {local_id = 10, guid = ext_guid},
			_runtime  = 777,
			big_map   = make(map[u64]int),
		}
		defer delete(src.big_map)
		HIGH_KEY :: u64(1) << 63 | 0x12345
		src.big_map[HIGH_KEY] = 42

		tlv, tok := engine.tlv_encode_any(&src, typeid_of(PPtr_Holder))
		testing.expect(t, tok)
		defer delete(tlv)

		lid_map := make(map[engine.Local_ID]engine.Local_ID)
		defer delete(lid_map)
		lid_map[10] = 99
		remapped, rok := engine.tlv_remap_lids(tlv, &lid_map)
		testing.expect(t, rok)
		defer delete(remapped)

		// Inject a malicious "_runtime" override into TLV and ensure decode ignores `_`-prefixed fields.
		poisoned, pok := engine.tlv_obj_set_path(remapped, "_runtime", engine.tlv_make_int(999, context.temp_allocator))
		testing.expect(t, pok)
		defer delete(poisoned)

		dst := PPtr_Holder{_runtime = 123}
		defer delete(dst.big_map)
		testing.expect(t, engine.tlv_decode_into(poisoned, &dst, typeid_of(PPtr_Holder)))
		testing.expect_value(t, dst.base.local_id, engine.Local_ID(99))
		testing.expect_value(t, dst.local_ref.local_id, engine.Local_ID(99))
		testing.expect_value(t, dst.asset_ref.local_id, engine.Local_ID(10))
		testing.expect_value(t, dst.asset_ref.guid, ext_guid)
		testing.expect_value(t, dst._runtime, 123)
		testing.expect_value(t, dst.big_map[HIGH_KEY], 42)

		// Corrupt 0xFFFFFFFF object count (TLV Object tag = 6) in tlv_values_equal must fail fast without OOM.
		corrupt := []u8{6, 0xFF, 0xFF, 0xFF, 0xFF}
		testing.expect(t, !engine.tlv_values_equal(corrupt, corrupt))

		// C5 regression: reflect_union_active_variant on Maybe(^int) must handle nil and non-nil safely.
		m_nil: Maybe(^int) = nil
		ti_maybe := type_info_of(Maybe(^int)).variant.(^runtime.Type_Info_Named).base.variant.(^runtime.Type_Info_Union)
		v_nil, is_nil_0 := engine.reflect_union_active_variant(&m_nil, ti_maybe)
		testing.expect(t, is_nil_0 && v_nil == nil)
		val := 55
		m_set: Maybe(^int) = &val
		v_set, is_nil_1 := engine.reflect_union_active_variant(&m_set, ti_maybe)
		testing.expect(t, !is_nil_1 && v_set == typeid_of(^int))
	}

	testing.expectf(t, len(track.allocation_map) == 0, "expected 0 leaks in R5-1 test, got %d", len(track.allocation_map))
	testing.expectf(t, len(track.bad_free_array) == 0, "expected 0 bad frees in R5-1 test, got %d", len(track.bad_free_array))
}

@(test)
test_phase0_kv_tlv_and_meta_no_overwrite_guard :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	context.allocator = mem.tracking_allocator(&track)

	{
		// 1. Flat manifest KV: UTF-8 dash + inline '#' in value preserved, JSON rejected.
		manifest_txt := catalog.kv_format_plugin_manifest(
			"demo_mod",
			"12345678-1234-4234-8234-1234567890ab",
			"Solver #1 — UTF-8: a, b",
			{"physics3d", "motion"},
			true,
			false,
			context.temp_allocator,
		)
		kv, ok_kv := catalog.kv_parse_flat(manifest_txt, context.temp_allocator)
		testing.expect(t, ok_kv)
		testing.expect_value(t, kv["name"], "demo_mod")
		testing.expect_value(t, kv["description"], "Solver #1 — UTF-8: a, b")
		testing.expect(t, catalog.kv_parse_bool(kv["editor_only"]))
		testing.expect(t, !catalog.kv_parse_bool(kv["disabled_by_default"] or_else ""))
		deps := catalog.kv_split_list(kv["dependencies"], context.temp_allocator)
		testing.expect(t, len(deps) == 2 && deps[0] == "physics3d" && deps[1] == "motion")
		_, json_rejected := catalog.kv_parse_flat(`{"name":"legacy"}`, context.temp_allocator)
		testing.expect(t, !json_rejected, "kv_parse_flat must reject legacy JSON manifests")

		// 2. Typed KV <-> TLV round-trip with 63-bit Local_ID and 4-level Mesh_Clip.settings Opaque_TLV.
		nested_clip_cfg, ok_nc := engine.tlv_from_json_bytes(
			transmute([]u8)string(`{"frame_rate": 60.0, "wrap": 1}`),
			context.temp_allocator,
		)
		testing.expect(t, ok_nc)

		Sub_Clip :: struct {
			id:       engine.Local_ID,
			name:     string,
			guid:     engine.Asset_GUID,
			settings: engine.Opaque_TLV,
			orphan:   bool,
		}
		Complex_Meta :: struct {
			guid:     string,
			importer: string,
			scale:    f32,
			clips:    []Sub_Clip,
		}

		sub_guid := engine.Asset_GUID{0xAA, 0xBB, 0xCC, 0xDD, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12}
		src := Complex_Meta{
			guid     = "abcd1234-0000-4000-8000-000000000011",
			importer = "mesh",
			scale    = 1.0,
			clips    = []Sub_Clip{
				{id = engine.Local_ID(9211908964262058090), name = "Idle", guid = sub_guid, settings = nil, orphan = false},
				{id = engine.Local_ID(9211908964262058091), name = "Run", guid = sub_guid, settings = engine.Opaque_TLV(nested_clip_cfg), orphan = true},
			},
		}
		orig_tlv, ok_enc := engine.tlv_encode_any(&src, typeid_of(Complex_Meta), context.temp_allocator)
		testing.expect(t, ok_enc)

		kv_text, ok_print := catalog.tlv_to_kv(orig_tlv, context.temp_allocator)
		testing.expect(t, ok_print && strings.contains(kv_text, "9211908964262058090"))

		rt_tlv, ok_rt := catalog.kv_to_tlv(transmute([]u8)kv_text, context.temp_allocator)
		testing.expect(t, ok_rt && engine.tlv_values_equal(orig_tlv, rt_tlv), "KV <-> TLV must preserve 63-bit integers, floats, and nested clip Opaque_TLV")

		decoded: Complex_Meta
		testing.expect(t, engine.tlv_decode_into(rt_tlv, &decoded, typeid_of(Complex_Meta), context.temp_allocator))
		testing.expect_value(t, decoded.clips[0].id, engine.Local_ID(9211908964262058090))
		testing.expect_value(t, len(decoded.clips[0].settings), 0)
		testing.expect_value(t, decoded.clips[1].id, engine.Local_ID(9211908964262058091))
		testing.expect(t, len(decoded.clips[1].settings) > 0 && decoded.clips[1].orphan)

		_, meta_json_rejected := catalog.kv_to_tlv(transmute([]u8)string(`{"guid":"abcd"}`), context.temp_allocator)
		testing.expect(t, !meta_json_rejected, "kv_to_tlv must reject legacy JSON .meta")

		// 3. No-overwrite guard: legacy/corrupt existing .meta must NOT be silently overwritten with a random GUID.
		guard_dir :: "haati/tests/fixtures/_phase0_meta_guard"
		asset_p :: guard_dir + "/keep.txt"
		meta_p  :: asset_p + ".meta"
		_ = os.make_directory(guard_dir)
		defer _remove_tree(guard_dir)
		legacy_raw :: `{"guid": "deadbeef-1111-4111-8111-111111111111"}`
		testing.expect(t, os.write_entire_file(asset_p, transmute([]u8)string("hi")) == nil)
		testing.expect(t, os.write_entire_file(meta_p, transmute([]u8)string(legacy_raw)) == nil)

		engine.asset_db_init(guard_dir)
		defer engine.asset_db_shutdown()
		_, got_ok := engine.asset_db_get_guid(asset_p)
		testing.expect(t, !got_ok, "unparseable existing .meta must fail rather than mint a new GUID")
		after_bytes, rerr := os.read_entire_file(meta_p, context.temp_allocator)
		testing.expect(t, rerr == nil && string(after_bytes) == legacy_raw, "unparseable existing .meta bytes must be preserved untouched")
	}

	testing.expectf(t, len(track.allocation_map) == 0, "expected 0 leaks in Phase 0 KV test, got %d", len(track.allocation_map))
	testing.expectf(t, len(track.bad_free_array) == 0, "expected 0 bad frees in Phase 0 KV test, got %d", len(track.bad_free_array))
}
