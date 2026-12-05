package tests

// =============================================================================
// Consolidated Core Invariants & High-Signal Regression Guards
// =============================================================================
// Replaces ~80 legacy happy-path test files with focused guards for real,
// high-impact failure modes:
//   1. Deep prefab/variant chains, spurious-override capture, and cycle guards
//   2. Unknown & unparseable component preservation across save cycles
//   3. Scene schema migration & multi-scene pool slot-reuse / rootless sweep
//   4. Undo/redo structural edits, Ref handle re-binding, and Play/Stop purge
//   5. IronLane Job System V2 (nested parallel_for, DAG fences, priority, commits)
//   6. Sandbox Layer-1/Layer-2 recovery, breaker freeze, bad_free lock safety, NaN scrub
//   7. Visual Script & Code Studio safety gates (hazards, loop fuse, -vet-unused, buf resize, UAF)
//   8. Asset catalog closure, failed-import rollback, and Overwatch V2 TID publishing

import "base:intrinsics"
import "base:runtime"
import "core:encoding/json"
import "core:encoding/uuid"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "core:unicode/utf8"

import "../engine"
import "../editor"
import "../editor/menu"
import "../editor/simulate"
import "../editor/undo"
import cs "haati:editor/code_studio"
import vs "haati:editor/visual_script"
import catalog "haati:engine/catalog"
import crash_journal "haati:engine/crash_journal"
import hot "haati:engine/hot_api"
import ow "haati:engine/overwatch_ipc"
import "haati:engine_editor/asset_pipeline"
import common "common"

// -----------------------------------------------------------------------------
// 1. Deep Prefab / Variant Chain, Spurious-Override Guard, Prune, & Cycle Guard
// -----------------------------------------------------------------------------
@(test)
test_invariant_deep_prefab_variant_chain_overrides_and_cycle_guard :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Part A: Hermetic 4-level prefab/variant chain (c -> c_Variant -> bullet -> bullet_Variant -> host)
	{
		dir := "haati/tests/fixtures/_inv_chain_tmp"
		fx: Fixture_Chain
		defer fixture_chain_destroy(&fx)

		tc := new(TestCtx)
		defer free(tc)
		setup(tc, "")
		context.user_ptr = &tc.uc
		defer teardown(tc)

		ok: bool
		fx, ok = fixture_chain_author(t, tc, dir)
		testing.expect(t, ok, "fixture_chain_author must succeed")
		if ok {
			// Host must see the deep variant override color.
			lt, _ := fixture_find_light(&tc.world, tc.scene, nested_only = true)
			testing.expect(t, lt != nil && fixture_color_close(lt.color, FIXTURE_COLOR_DEEP),
				"nested variant deep override must propagate into host")

			// Saving host unchanged must not invent extra overrides.
			before := 0
			for &ns in tc.scene.nested_scenes do before += len(ns.overrides)
			testing.expect(t, engine.scene_save(tc.scene, fx.host_path), "unchanged host save must succeed")
			after := 0
			for &ns in tc.scene.nested_scenes do after += len(ns.overrides)
			testing.expect_value(t, after, before)
		}
	}

	// Part B: 4-level fixture chain save/reload + variant cycle guard + nested_scenes prune
	engine.asset_db_init("haati/tests/fixtures/nested_scenes")
	defer engine.asset_db_shutdown()
	defer engine.scene_lib_shutdown()

	tc_mem := new(TestCtx)
	defer free(tc_mem)
	setup(tc_mem, "haati/tests/fixtures/_inv_deep4.scene")
	context.user_ptr = &tc_mem.uc
	defer teardown(tc_mem)

	loaded := engine.scene_load_single_path("haati/tests/fixtures/nested_scenes/TestA.scene")
	testing.expect(t, loaded != nil, "TestA.scene must load")
	if loaded != nil {
		tc_mem.scene = loaded
		host_b1 := find_transform_named(&tc_mem.world, loaded, "TestB", false)
		td := find_nested_named_under_host(&tc_mem.world, loaded, host_b1, "TransformD")
		testing.expect(t, host_b1 != {} && td != {}, "4-level nested TransformD must resolve")
		if td != {} {
			if t_d := engine.pool_get(&tc_mem.world.transforms, engine.Handle(td)); t_d != nil {
				want_pos := [3]f32{77, 88, 99}
				t_d.position = want_pos
				testing.expect(t, engine.scene_save(loaded, tc_mem.path), "4-level override save must succeed")

				reloaded := engine.scene_load_single_path(tc_mem.path)
				testing.expect(t, reloaded != nil, "reloaded 4-level host must load")
				if reloaded != nil {
					tc_mem.scene = reloaded
					hb_r := find_transform_named(&tc_mem.world, reloaded, "TestB", false)
					td_r := find_nested_named_under_host(&tc_mem.world, reloaded, hb_r, "TransformD")
					t_dr := engine.pool_get(&tc_mem.world.transforms, engine.Handle(td_r))
					testing.expect(t, t_dr != nil && t_dr.position == want_pos, "4-level override must survive reload")
				}
			}
		}
	}

	// Variant nesting cycle must terminate finitely without stack overflow.
	cyc_v := engine.scene_load_single_path("haati/tests/fixtures/nested_scenes/CycleAVariant.scene")
	testing.expect(t, cyc_v != nil, "cyclic variant must load without crashing")
	cyc_a := engine.scene_load_single_path("haati/tests/fixtures/nested_scenes/CycleA.scene")
	testing.expect(t, cyc_a != nil, "prefab nesting its own variant must load without crashing")
	if cyc_a != nil {
		tc_mem.scene = cyc_a
		count := 0
		it_c := engine.pool_iterator(&tc_mem.world.transforms)
		for tr, _ in engine.pool_next(&it_c) {
			if tr.scene == cyc_a do count += 1
		}
		testing.expect(t, count > 0 && count < 100, "cyclic nesting transform count must be finite")
	}

	// Deleting a host branch via transform_destroy_with_records must prune its NestedScene entry.
	sc := engine.sm_scene_get_active()
	if sc != nil {
		prev_ns := len(sc.nested_scenes)
		branch_a := engine.transform_new("InvBranch_A")
		child_a  := engine.transform_new("InvPrefabHost_A", branch_a)
		branch_b := engine.transform_new("InvBranch_B")
		lid_a := engine.scene_new_lid(sc)
		lid_b := engine.scene_new_lid(sc)
		append(&sc.nested_scenes,
			engine.NestedScene{local_id = lid_a, expand_parent = child_a},
			engine.NestedScene{local_id = lid_b, expand_parent = branch_b},
		)
		engine.transform_destroy_with_records(branch_a)
		testing.expect_value(t, len(sc.nested_scenes), prev_ns + 1)
		testing.expect_value(t, sc.nested_scenes[len(sc.nested_scenes) - 1].local_id, lid_b)
	}
}

// -----------------------------------------------------------------------------
// 2. Unknown & Unparseable Component Preservation (No Data Loss / No Duplicates)
// -----------------------------------------------------------------------------
@(test)
test_invariant_unknown_and_unparseable_component_preservation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	dir := "haati/tests/_inv_unknown_comp"
	os.make_directory(dir)
	path := strings.concatenate({dir, "/s.scene"}, context.temp_allocator)
	meta := strings.concatenate({dir, "/s.scene.meta"}, context.temp_allocator)
	defer {
		_ = os.remove(path)
		_ = os.remove(meta)
		_ = os.remove(dir)
	}

	MESH_FILTER_GUID :: "32f52908-51a9-4f3b-819b-fc9d8cbc5972"
	FAKE_GUID :: "deadbeef-0000-4000-8000-000000000042"
	scene_json := fmt.tprintf(`{{
  "root": 1, "next_local_id": 20,
  "transforms": [
    {{"local_id": 1, "name": "Root", "is_active": true,
      "position": [0,0,0], "rotation": [0,0,0,1], "scale": [1,1,1], "render_layer": 1,
      "parent": {{"pptr": {{"local_id": 0, "guid": "00000000-0000-0000-0000-000000000000"}}}},
      "children": [], "components": [{{"local_id": 10}}, {{"local_id": 11}}]}}
  ],
  "nested_scenes": [], "breadcrumbs": [],
  "components": [
    {{"__type": "%s", "base": {{"local_id": 10, "enabled": true}}, "mesh": {{"guid": "not-a-guid", "local_id": 0}}}},
    {{"__type": "%s", "base": {{"local_id": 11, "enabled": true}}, "mystery": 7}}
  ]
}}`, MESH_FILTER_GUID, FAKE_GUID)
	testing.expect(t, os.write_entire_file(path, transmute([]byte)scene_json) == nil)
	testing.expect(t, os.write_entire_file(meta, transmute([]byte)string(`{"guid": "abcd1234-0000-4000-8000-000000000099"}`)) == nil)

	engine.asset_db_init(dir)
	defer engine.asset_db_shutdown()
	defer engine.scene_lib_shutdown()

	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer common.teardown(tc)

	// Load -> save -> reload -> save: both records must survive verbatim with NO duplicate component entries.
	for pass in 0 ..< 2 {
		s := engine.scene_load_single_path(path)
		testing.expect(t, s != nil, "scene with unknown/unparseable components must load")
		if s == nil do return
		tc.scene = s
		testing.expect_value(t, len(s.unknown_components), 2)

		root_t := engine.pool_get(&tc.world.transforms, s.root.handle)
		testing.expect(t, root_t != nil)
		if root_t != nil {
			testing.expect_value(t, len(root_t.components), 2)
			for c in root_t.components {
				testing.expect_value(t, c.handle.type_key, engine.INVALID_TYPE_KEY)
			}
			// Guard: removing zero handle must not strip stashed entries.
			engine.transform_remove_comp(engine.Transform_Handle(s.root.handle), {})
			testing.expect_value(t, len(root_t.components), 2)
		}

		testing.expectf(t, engine.scene_save(s, path), "pass %d save must succeed", pass)
		saved, _ := os.read_entire_file(path, context.temp_allocator)
		testing.expect(t, strings.contains(string(saved), "not-a-guid"), "unparseable component must survive verbatim")
		testing.expect(t, strings.contains(string(saved), "mystery"), "unknown component must survive verbatim")

		sf: engine.SceneFile
		testing.expect(t, engine.scene_file_unmarshal(saved, &sf) == nil)
		defer engine.scene_file_destroy(&sf)
		entry_hits := 0
		for &tr in sf.transforms {
			if tr.local_id != 1 do continue
			for c in tr.components do if c.local_id == 11 do entry_hits += 1
		}
		testing.expect_value(t, entry_hits, 1)
	}
}

// -----------------------------------------------------------------------------
// 3. Scene Schema Migration, Pool Slot Reuse, Rootless Sweep, & Foreign World Guard
// -----------------------------------------------------------------------------
@(test)
test_invariant_scene_schema_migration_and_lifecycle_slot_reuse :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	defer engine.scene_migration_shutdown()

	// Part A: Schema migration v0 -> v2 and v2 zero-copy fast path
	legacy := transmute([]u8)string(`{"root": 42, "entities": []}`)
	migrated, from_ver, changed, ok := engine.scene_migrate_json_bytes(legacy, context.temp_allocator)
	testing.expect(t, ok && changed && from_ver == 0, "v0->v2 migration must rewrite legacy scene")
	testing.expect(t, strings.contains(string(migrated), `"schema_version"`))

	current := transmute([]u8)string(`{"schema_version": 2, "root": 42, "entities": []}`)
	same, cur_ver, cur_changed, cur_ok := engine.scene_migrate_json_bytes(current, context.temp_allocator)
	testing.expect(t, cur_ok && !cur_changed && cur_ver == engine.SCENE_SCHEMA_VERSION)
	testing.expect_value(t, len(same), len(current))

	// Part B: Additive unload + slot reuse + foreign world destroy + rootless sweep
	dir := "haati/tests/_inv_slot_reuse"
	os.make_directory(dir)
	x_path := strings.concatenate({dir, "/x.scene"}, context.temp_allocator)
	x_meta := strings.concatenate({dir, "/x.scene.meta"}, context.temp_allocator)
	defer { _ = os.remove(x_path); _ = os.remove(x_meta); _ = os.remove(dir) }

	LIGHT_GUID :: "9f36ee91-34b6-4636-a360-ee872af0436b"
	x_json := `{
  "root": 1, "next_local_id": 20,
  "transforms": [
    {"local_id": 1, "name": "XRoot", "is_active": true, "position": [0,0,0], "rotation": [0,0,0,1], "scale": [1,1,1], "render_layer": 1,
     "parent": {"pptr": {"local_id": 0, "guid": "00000000-0000-0000-0000-000000000000"}},
     "children": [{"pptr": {"local_id": 2, "guid": "00000000-0000-0000-0000-000000000000"}}], "components": []},
    {"local_id": 2, "name": "XA", "is_active": true, "position": [1,0,0], "rotation": [0,0,0,1], "scale": [1,1,1], "render_layer": 1,
     "parent": {"pptr": {"local_id": 1, "guid": "00000000-0000-0000-0000-000000000000"}}, "children": [], "components": [{"local_id": 12}]}
  ],
  "nested_scenes": [], "breadcrumbs": [],
  "components": [{"__type": "` + LIGHT_GUID + `", "base": {"local_id": 12, "enabled": true}, "color": [1, 0, 0, 1]}]
}`
	testing.expect(t, os.write_entire_file(x_path, transmute([]byte)x_json) == nil)

	engine.asset_db_init(dir)
	defer engine.asset_db_shutdown()
	defer engine.scene_lib_shutdown()

	tc := new(TestCtx)
	defer free(tc)
	setup(tc, "")
	context.user_ptr = &tc.uc
	defer teardown(tc)

	x_guid, gok := engine.asset_db_get_guid(x_path)
	testing.expect(t, gok)

	x1 := engine.scene_load_additive_path(x_path)
	x2 := engine.scene_load_additive_path(x_path)
	testing.expect(t, x1 != nil && x2 != nil)
	if x1 == nil || x2 == nil do return
	defer engine.sm_scene_destroy_or_unload(x2)

	before, bok := engine.scene_serialize(x2)
	testing.expect(t, bok)
	defer delete(before)

	engine.sm_scene_destroy_or_unload(x1)
	spawnH := engine.scene_instantiate_guid_nested(engine.Asset_GUID(x_guid), engine.Transform_Handle(tc.scene.root.handle))
	testing.expect(t, spawnH != {})

	after, aok := engine.scene_serialize(x2)
	testing.expect(t, aok)
	defer delete(after)
	testing.expect(t, string(before) == string(after), "surviving additive scene bytes must stay intact after slot reuse")

	// Foreign/preview world destroy with colliding root handle must not touch live root.
	live := tc.scene
	target := live.root.handle
	pv := new(engine.World)
	defer free(pv)
	engine.w_init(pv)
	defer engine.world_destroy_all(pv)
	uc := engine.ctx_get()
	prev_w := uc.world
	uc.world = pv
	pv_scene := engine.scene_new()
	engine.scene_ensure_root(pv_scene)
	testing.expect(t, pv_scene.root.handle == target, "premise: fresh worlds collide on root handle")
	engine.transform_destroy(engine.Transform_Handle(pv_scene.root.handle))
	engine.scene_destroy(pv_scene)
	uc.world = prev_w
	testing.expect(t, live.root.handle == target && engine.pool_valid(&tc.world.transforms, live.root.handle),
		"foreign world destroy must not clear live root")

	// Rootless scene sweep: clearing root before unload must still free every transform.
	baseline := 0
	{
		it := engine.pool_iterator(&tc.world.transforms)
		for _ in engine.pool_next(&it) do baseline += 1
	}
	s_tmp := engine.scene_load_additive_path(x_path)
	testing.expect(t, s_tmp != nil)
	if s_tmp != nil {
		engine.scene_clear_root(s_tmp)
		engine.sm_scene_unload(s_tmp)
		after_cnt := 0
		it := engine.pool_iterator(&tc.world.transforms)
		for _ in engine.pool_next(&it) do after_cnt += 1
		testing.expect_value(t, after_cnt, baseline)
	}
}

// -----------------------------------------------------------------------------
// 4. Undo Structural Integrity, Ref Re-binding, Group Auto-Abort, & Play/Stop Purge
// -----------------------------------------------------------------------------
@(private = "file")
_inv_hosts := [1]simulate.Host{{name = "inv_play_undo", update = proc(dt: f32) {}, fixed_update = proc(dt: f32) {}}}
@(private = "file")
_inv_setting: int

@(private = "file")
_inv_set_intensity :: proc(owned: engine.Owned, p: ^engine.Light, v: f32) {
	undo.push_component_owner(owned.handle)
	defer undo.pop_owner()
	e := undo.edit_begin(owned.handle, &p.intensity, typeid_of(f32))
	p.intensity = v
	undo.edit_end(&e)
}

@(private = "file")
_inv_light_in :: proc(sc: ^engine.Scene, lid: engine.Local_ID) -> ^engine.Light {
	tH, ok := engine.scene_find_selectable_transform_local_id(sc, lid)
	if !ok do return nil
	_, p := engine.transform_get_comp(tH, engine.Light)
	return p
}

@(test)
test_invariant_undo_structural_ref_restore_and_play_stop_purge :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	tc := new(TestCtx)
	defer free(tc)
	s := setup_undo(tc)
	context.user_ptr = &tc.uc
	defer teardown_undo(tc, s)

	// Part A: Ref clear -> undo restores resolved handle (not unresolved pptr only).
	path := "haati/tests/_inv_undo_ref.scene"
	defer _ = os.remove(path)
	scene_json := `{
  "root": 1,
  "transforms": [
    {"local_id": 1, "name": "Root", "is_active": true, "position": [0,0,0], "rotation": [0,0,0,1], "scale": [1,1,1], "render_layer": 1,
     "parent": {"pptr": {"local_id": 0, "guid": "00000000-0000-0000-0000-000000000000"}},
     "children": [{"pptr": {"local_id": 2, "guid": "00000000-0000-0000-0000-000000000000"}}], "components": []},
    {"local_id": 2, "name": "Turret", "is_active": true, "position": [0,0,0], "rotation": [0,0,0,1], "scale": [1,1,1], "render_layer": 1,
     "parent": {"pptr": {"local_id": 1, "guid": "00000000-0000-0000-0000-000000000000"}}, "children": [], "components": []}
  ],
  "nested_scenes": [], "breadcrumbs": [], "components": []
}`
	testing.expect(t, os.write_entire_file(path, transmute([]byte)scene_json) == nil)
	loaded := engine.scene_load_single_path(path)
	testing.expect(t, loaded != nil)
	if loaded == nil do return
	tc.scene = loaded

	root_h, rok := engine.bimap_get(&loaded.local_ids, engine.Local_ID(1))
	turret_h, tok := engine.bimap_get(&loaded.local_ids, engine.Local_ID(2))
	testing.expect(t, rok && tok)
	if !rok || !tok do return
	turret := engine.pool_get(&tc.world.transforms, turret_h)
	testing.expect(t, turret != nil && turret.parent.handle == root_h)
	if turret == nil do return

	target := undo.make_transform_target(engine.Transform_Handle(turret_h), offset_of(engine.Transform, parent), typeid_of(engine.Ref))
	old_j := undo.capture_json(&turret.parent, typeid_of(engine.Ref))
	turret.parent = engine.Ref{}
	new_j := undo.capture_json(&turret.parent, typeid_of(engine.Ref))
	undo.push_value(s, target, old_j, new_j)

	testing.expect(t, undo.apply_undo(s) && turret.parent.handle == root_h, "undo must restore resolved Ref handle")
	testing.expect(t, undo.apply_redo(s) && turret.parent.handle == engine.Handle{}, "redo clear must clear handle too")
	testing.expect(t, undo.apply_undo(s) && turret.parent.handle == root_h, "second undo must re-resolve handle")
	undo.clear(s)

	// Part B: Group scope auto-abort leaves stack clean
	{
		undo.begin_group_command(s, "Abandoned")
		t_extra := engine.transform_new("TmpGroup", engine.Transform_Handle(loaded.root.handle))
		undo.record_create(t_extra, engine.Transform_Handle(loaded.root.handle))
		undo.abort_group_command(s)
		testing.expect_value(t, len(s.items), 0)
	}

	// Part C: Play/Stop purges play-mode scene steps while keeping pre-play & non-scene steps,
	// including twice-loaded scene disambiguation.
	simulate.install({}, _inv_hosts[:])
	defer simulate.install({}, nil)
	defer simulate.stop()

	guid := engine.Asset_GUID{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
	first := loaded
	first.asset_guid = guid
	f_lamp_h := engine.transform_new("FirstLamp", engine.Transform_Handle(first.root.handle))
	f_lid := engine.pool_get(&tc.world.transforms, engine.Handle(f_lamp_h)).local_id
	_, f_lamp := engine.transform_get_or_add_comp(f_lamp_h, engine.Light)
	if f_lamp != nil do f_lamp.intensity = 999

	second := engine.scene_new()
	second.asset_guid = guid
	engine.sm_scene_set_active(second)
	engine.scene_ensure_root(second)
	s_lamp_h := engine.transform_new("SecondLamp", engine.Transform_Handle(second.root.handle))
	s_lid := engine.pool_get(&tc.world.transforms, engine.Handle(s_lamp_h)).local_id
	owned, p := engine.transform_get_or_add_comp(s_lamp_h, engine.Light)
	testing.expect(t, p != nil)
	if p == nil do return
	p.intensity = 55
	_inv_set_intensity(owned, p, 123) // pre-Play

	testing.expect(t, simulate.start(), "Play starts")
	_inv_set_intensity(owned, p, 200) // Play scene step
	_inv_setting = 0
	se := undo.edit_raw_begin(&_inv_setting, typeid_of(int), &_inv_setting, typeid_of(int), "Setting")
	_inv_setting = 7
	undo.edit_end(&se) // Play non-scene step

	editor._register_menu_items()
	defer menu.shutdown_menu()
	u1, _ := menu.invoke_path("Edit/Undo")
	u2, _ := menu.invoke_path("Edit/Undo")
	u3, _ := menu.invoke_path("Edit/Undo")
	testing.expect(t, u1 && u2 && !u3, "Edit/Undo must undo Play steps and lock pre-Play steps while playing")
	r1, _ := menu.invoke_path("Edit/Redo")
	r2, _ := menu.invoke_path("Edit/Redo")
	testing.expect(t, r1 && r2 && _inv_setting == 7)

	simulate.stop()
	testing.expect_value(t, len(s.items), 2)
	testing.expect(t, undo.apply_undo(s) && _inv_setting == 0, "Play non-scene step survives Stop")

	played := engine.sm_scene_get_active()
	restored := _inv_light_in(played, s_lid)
	testing.expect(t, restored != nil && restored.intensity == 123, "Stop must restore pre-Play value")
	testing.expect(t, undo.apply_undo(s), "pre-Play step undoes on restored played copy")
	restored = _inv_light_in(played, s_lid)
	testing.expect(t, restored != nil && restored.intensity == 55, "undo must apply to played copy")
	other := _inv_light_in(first, f_lid)
	testing.expect(t, other != nil && other.intensity == 999, "first copy must remain untouched")
}

// -----------------------------------------------------------------------------
// 5. IronLane Job System V2 Concurrency, DAG Fences, Priority, & Commit Isolation
// -----------------------------------------------------------------------------
@(private = "file")
_inv_par_write :: proc(start_idx, end_idx: int, userdata: rawptr) {
	buf := (cast(^[]int)userdata)^
	for i in start_idx ..< end_idx do buf[i] = i * 3 + 7
}

@(private = "file")
_Inv_Nested_Ctx :: struct { grid: []int, cols: int }

@(private = "file")
_inv_nested_inner :: proc(start_idx, end_idx: int, raw: rawptr) {
	row := (cast(^[]int)raw)^
	for x in start_idx ..< end_idx do row[x] = x * 11 + 3
}

@(private = "file")
_inv_nested_outer :: proc(start_idx, end_idx: int, raw: rawptr) {
	ctx := cast(^_Inv_Nested_Ctx)raw
	for y in start_idx ..< end_idx {
		row := ctx.grid[y * ctx.cols : (y + 1) * ctx.cols]
		engine.job_parallel_for(ctx.cols, 16, _inv_nested_inner, &row)
	}
}

@(private = "file")
_inv_concurrent_par_job :: proc(raw: rawptr) {
	buf := (cast(^[]int)raw)^
	engine.job_parallel_for(len(buf), 16, _inv_par_write, &buf)
}

@(private = "file")
_Inv_DAG_State :: struct {
	a_done, b_seq, c_seq, late_seq, broken: i32,
}

@(private = "file")
_inv_dag_a :: proc(raw: rawptr) { intrinsics.atomic_add_explicit(&(cast(^_Inv_DAG_State)raw).a_done, 1, .Release) }
@(private = "file")
_inv_dag_b :: proc(raw: rawptr) {
	st := cast(^_Inv_DAG_State)raw
	if intrinsics.atomic_load_explicit(&st.a_done, .Acquire) != 32 do intrinsics.atomic_store_explicit(&st.broken, 1, .Release)
	intrinsics.atomic_store_explicit(&st.b_seq, 1, .Release)
}
@(private = "file")
_inv_dag_c :: proc(raw: rawptr) {
	st := cast(^_Inv_DAG_State)raw
	if intrinsics.atomic_load_explicit(&st.b_seq, .Acquire) != 1 do intrinsics.atomic_store_explicit(&st.broken, 1, .Release)
	intrinsics.atomic_store_explicit(&st.c_seq, 1, .Release)
}
@(private = "file")
_inv_dag_late :: proc(raw: rawptr) { intrinsics.atomic_store_explicit(&(cast(^_Inv_DAG_State)raw).late_seq, 1, .Release) }

@(private = "file")
_inv_slow_bg :: proc(raw: rawptr) {
	time.sleep(15 * time.Millisecond)
	intrinsics.atomic_add_explicit(cast(^i32)raw, 1, .Release)
}

@(private = "file")
_Inv_Commit_Ctx :: struct { main_tid, commit_count, tid_mismatches: i32 }

@(private = "file")
_inv_commit_cb :: proc(raw: rawptr) {
	ctx := cast(^_Inv_Commit_Ctx)raw
	if i32(sync.current_thread_id()) != ctx.main_tid do intrinsics.atomic_add_explicit(&ctx.tid_mismatches, 1, .Relaxed)
	intrinsics.atomic_add_explicit(&ctx.commit_count, 1, .Relaxed)
}

@(private = "file")
_inv_scratch_commit_job :: proc(raw: rawptr) {
	tmp := make([]u8, 4096, context.temp_allocator)
	for &b in tmp do b = 0xAA
	free_all(context.temp_allocator)
	engine.job_commit_main(_inv_commit_cb, raw)
}

@(test)
test_invariant_ironlane_jobs_v2_nested_dag_priority_and_commit_isolation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	engine.job_system_init(4)
	defer engine.job_system_shutdown()
	engine.job_system_reset_telemetry()

	// 1. Nested + 4 concurrent parallel_for
	ROWS :: 8; COLS :: 128
	grid: [ROWS * COLS]int
	nctx := _Inv_Nested_Ctx{grid = grid[:], cols = COLS}
	engine.job_parallel_for(ROWS, 1, _inv_nested_outer, &nctx)
	for y in 0 ..< ROWS do for x in 0 ..< COLS do testing.expect_value(t, grid[y * COLS + x], x * 11 + 3)

	LEN :: 256
	b0, b1, b2, b3: [LEN]int
	s0, s1, s2, s3 := b0[:], b1[:], b2[:], b3[:]
	cf: engine.Job_Fence
	engine.job_dispatch(_inv_concurrent_par_job, &s0, &cf)
	engine.job_dispatch(_inv_concurrent_par_job, &s1, &cf)
	engine.job_dispatch(_inv_concurrent_par_job, &s2, &cf)
	engine.job_dispatch(_inv_concurrent_par_job, &s3, &cf)
	engine.job_wait(&cf)
	for i in 0 ..< LEN {
		exp := i * 3 + 7
		testing.expect(t, b0[i] == exp && b1[i] == exp && b2[i] == exp && b3[i] == exp)
	}
	testing.expect_value(t, engine.job_system_telemetry().par_slot_fallbacks, u64(0))

	// 2. Fence DAG continuations (dispatch_after before and after completion)
	st: _Inv_DAG_State
	fa, fb, fc, fd: engine.Job_Fence
	for _ in 0 ..< 32 do engine.job_dispatch(_inv_dag_a, &st, &fa)
	engine.job_dispatch_after(&fa, _inv_dag_b, &st, &fb)
	engine.job_dispatch_after(&fb, _inv_dag_c, &st, &fc)
	engine.job_wait(&fc)
	testing.expect(t, st.a_done == 32 && st.b_seq == 1 && st.c_seq == 1 && st.broken == 0)
	engine.job_dispatch_after(&fc, _inv_dag_late, &st, &fd)
	engine.job_wait(&fd)
	testing.expect_value(t, st.late_seq, i32(1))

	// 3. Priority lane isolation (.Frame not starved by .Background)
	bg_done: i32
	bg_fence: engine.Job_Fence
	for _ in 0 ..< 6 do engine.job_dispatch(_inv_slow_bg, &bg_done, &bg_fence, lane = .Background)
	pdata: [256]int
	pview := pdata[:]
	t0 := time.tick_now()
	engine.job_parallel_for(256, 32, _inv_par_write, &pview, lane = .Frame)
	testing.expect(t, time.duration_milliseconds(time.tick_since(t0)) < 25.0, ".Frame must not be starved by .Background")
	engine.job_wait(&bg_fence, assist_bg = true)
	testing.expect_value(t, bg_done, i32(6))

	// 4. Main commit queue + worker scratch isolation
	canary := strings.clone("HAATI_CANARY_ALIVE_987654321", context.temp_allocator)
	cctx := _Inv_Commit_Ctx{main_tid = i32(sync.current_thread_id())}
	mf: engine.Job_Fence
	for _ in 0 ..< 8 do engine.job_dispatch(_inv_scratch_commit_job, &cctx, &mf)
	engine.job_wait(&mf)
	testing.expect_value(t, canary, "HAATI_CANARY_ALIVE_987654321")
	testing.expect_value(t, cctx.commit_count, i32(0))
	testing.expect_value(t, engine.job_flush_commits(), 8)
	testing.expect(t, cctx.commit_count == 8 && cctx.tid_mismatches == 0)
}

// -----------------------------------------------------------------------------
// 6. Sandbox Crash Recovery, Circuit Breaker, Bad-Free Lock Safety, & NaN Scrub
// -----------------------------------------------------------------------------
@(private = "file")
_Inv_Nested_State :: struct { outer_after_inner, inner_tripped: bool }

@(private = "file")
_inv_inner_trap_c :: proc "c" (_arg: rawptr) {
	c := runtime.default_context()
	c.assertion_failure_proc = crash_journal.sandbox_assertion_failure_proc
	context = c
	assert(false, "inner synthetic assertion fault")
}

@(private = "file")
_inv_outer_sandbox_c :: proc "c" (arg: rawptr) {
	st := (^_Inv_Nested_State)(arg)
	c := runtime.default_context()
	c.assertion_failure_proc = crash_journal.sandbox_assertion_failure_proc
	context = c
	fault, inner_ok := crash_journal.sandbox_exec(_inv_inner_trap_c, nil)
	if !inner_ok && fault.occurred do st.inner_tripped = true
	st.outer_after_inner = true
}

when ODIN_OS == .Windows {
	@(private = "file", optimization_mode = "none")
	_inv_trigger_veh :: proc "c" (_arg: rawptr) {
		bad_ptr := (^u32)(uintptr(0x10))
		intrinsics.volatile_store(bad_ptr, u32(0xDEAD))
	}
}

@(test)
test_invariant_sandbox_crash_recovery_breaker_and_nan_scrub :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	defer engine.subsystem_rearm_all()

	// 1. Nested sandbox Layer-1 assertion + Layer-2 VEH
	ns: _Inv_Nested_State
	outer_f, outer_ok := crash_journal.sandbox_exec(_inv_outer_sandbox_c, &ns)
	testing.expect(t, outer_ok && !outer_f.occurred && ns.inner_tripped && ns.outer_after_inner)
	when ODIN_OS == .Windows {
		veh_f, veh_ok := crash_journal.sandbox_exec(_inv_trigger_veh, nil)
		testing.expect(t, !veh_ok && veh_f.occurred && veh_f.code == u32(0xC0000005))
	}

	// 2. Tracking_Allocator bad_free inside sandbox without mutex deadlock
	{
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, runtime.default_allocator(), runtime.default_allocator())
		defer mem.tracking_allocator_destroy(&track)
		track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array

		unowned := new(int, runtime.default_allocator())
		defer free(unowned, runtime.default_allocator())
		Thunk :: struct { ctx: runtime.Context, tr: ^mem.Tracking_Allocator, ptr: ^int }
		th := Thunk{ctx = context, tr = &track, ptr = unowned}
		bad_proc :: proc "c" (arg: rawptr) {
			p := (^Thunk)(arg)
			context = p.ctx
			context.allocator = mem.tracking_allocator(p.tr)
			free(p.ptr)
		}
		_, bok := crash_journal.sandbox_exec(bad_proc, &th)
		testing.expect(t, bok && len(track.bad_free_array) == 1)
		tracked := mem.tracking_allocator(&track)
		follow := new(int, tracked)
		testing.expect(t, follow != nil)
		free(follow, tracked)
	}

	// 3. Subsystem circuit breaker + downstream freeze + isolation
	engine.subsystem_rearm_all()
	engine.subsystem_run_guarded("animation", "tick", 0.016, proc(_: f32) { assert(false, "synthetic trip") })
	testing.expect(t, engine.subsystem_is_frozen_or_tripped("animation"))
	testing.expect(t, engine.subsystem_is_frozen_or_tripped("control_rig"))
	testing.expect(t, !engine.subsystem_is_frozen_or_tripped("audio"))
	engine.subsystem_rearm_all()
	testing.expect(t, !engine.subsystem_is_frozen_or_tripped("control_rig") && engine.subsystem_tripped_count() == 0)

	// 4. World NaN/Inf transform scrubber + component NaN survive serialize + [0x5b, 0xf8] guard
	tc := new(TestCtx)
	defer free(tc)
	setup(tc, "")
	context.user_ptr = &tc.uc
	defer teardown(tc)

	rootH := engine.Transform_Handle(tc.scene.root.handle)
	healthyH := engine.transform_new("HealthyNode", rootH)
	htr := engine.pool_get(&tc.world.transforms, engine.Handle(healthyH))
	if htr != nil do htr.position = {1.25, -2.5, 3.75}

	badH := engine.transform_new("ScrubNode", rootH)
	tr := engine.pool_get(&tc.world.transforms, engine.Handle(badH))
	if tr != nil {
		tr.position = {math.nan_f32(), 4.0, math.inf_f32(1)}
		tr.rotation = {math.nan_f32(), 0, 0, 1}
		tr.scale    = {math.nan_f32(), math.inf_f32(-1), 2.5}
	}
	repaired := engine.world_scrub_non_finite_transforms(tc.uc.world)
	testing.expect(t, repaired >= 1)
	if tr != nil {
		testing.expect(t, !math.is_nan(tr.position.x) && !math.is_inf(tr.position.z))
		testing.expect_value(t, tr.rotation, engine.QUAT_IDENTITY)
		testing.expect(t, abs(tr.scale.x - 1.0) < 0.01 && abs(tr.scale.z - 2.5) < 0.01)
	}
	if htr != nil do testing.expect_value(t, htr.position, [3]f32{1.25, -2.5, 3.75})

	_, lt := engine.transform_get_or_add_comp(badH, engine.Light)
	if lt != nil do lt.intensity = math.nan_f32()
	bytes, sok := engine.scene_serialize(tc.scene)
	testing.expect(t, sok && len(bytes) > 0)
	if sok {
		defer delete(bytes)
		dec: engine.SceneFile
		defer engine.scene_file_destroy(&dec)
		testing.expect(t, engine.scene_file_unmarshal(bytes, &dec) == nil)
	}
	bad := [2]u8{0x5b, 0xf8}
	bad_sf: engine.SceneFile
	defer engine.scene_file_destroy(&bad_sf)
	testing.expect(t, engine.scene_file_unmarshal(bad[:], &bad_sf) != nil)
}

// -----------------------------------------------------------------------------
// 7. Visual Script & Code Studio Safety Gates (Hazards, Loop Fuse, -vet-unused, Buf Resize, UAF)
// -----------------------------------------------------------------------------
@(test)
test_invariant_visual_script_and_code_studio_safety_gates :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	defer engine.visual_script_reset_runtime_state()
	defer cs.shutdown_checker()

	// 1. Unsafe rawptr & static hazard predictor
	aligned_u64: u64 = 0x1234
	ok_ptr, _ := hot.validate_raw_ptr(&aligned_u64, align_of(u64))
	testing.expect(t, ok_ptr)
	hazard_code := `package p
bad :: proc() -> []f32 {
	a := [4]f32{1, 2, 3, 4}
	return a[:]
}
bad2 :: proc() {
	x := make([dynamic]f32)
	s := x[0:]
	append(&x, 1)
	_ = s
	p := rawptr(uintptr(0x1234))
	_ = p
}
`
	diags := cs.predict_unsafe_odin_hazards(hazard_code, "haz.odin", context.temp_allocator)
	saw_stack, saw_app, saw_cast: bool
	for d in diags {
		if strings.contains(d.message, "stack-local array") do saw_stack = true
		if strings.contains(d.message, "append(&x)") do saw_app = true
		if strings.contains(d.message, "rawptr(uintptr") || strings.contains(d.message, "raw integer") do saw_cast = true
	}
	testing.expect(t, saw_stack && saw_app && saw_cast, "hazard predictor must flag stack slice, append invalidation, and rawptr(uintptr)")

	// 2. Infinite loop fuse + transpiler -vet-unused compile gate
	{
		tc := new(TestCtx)
		defer free(tc)
		setup(tc, "")
		context.user_ptr = &tc.uc
		defer teardown(tc)

		g: engine.Visual_Graph
		g.name = strings.clone("inv_fuse_vet")
		defer engine.vg_destroy_graph(&g)
		append(&g.variables, engine.VG_Var_Decl{name = strings.clone("iters"), pin_type = .Float})
		evt := engine.vg_add_node(&g, .Event_Init, {0, 0})
		fl := engine.vg_add_node(&g, .For_Loop, {120, 0})
		n_fl := engine.vg_find_node(&g, fl)
		engine.vg_configure_for_loop(&g, n_fl, .Condition, "")
		n_fl.inputs[1].default_bool = true

		get_it := engine.vg_add_node(&g, .Get_Variable, {240, -60}, "iters")
		engine.vg_find_node(&g, get_it).outputs[0].pin_type = .Float
		add_1 := engine.vg_add_node(&g, .Math_Float, {360, -60})
		engine.vg_find_node(&g, add_1).math_op = .Add
		engine.vg_find_node(&g, add_1).inputs[1].default_f32 = 1.0
		set_it := engine.vg_add_node(&g, .Set_Variable, {480, 0}, "iters")
		engine.vg_find_node(&g, set_it).inputs[1].pin_type = .Float
		append(&g.wires,
			engine.VG_Wire{from_uid = evt, from_pin = 0, to_uid = fl, to_pin = 0},
			engine.VG_Wire{from_uid = fl, from_pin = 0, to_uid = set_it, to_pin = 0},
			engine.VG_Wire{from_uid = get_it, from_pin = 0, to_uid = add_1, to_pin = 0},
			engine.VG_Wire{from_uid = add_1, from_pin = 0, to_uid = set_it, to_pin = 1},
		)
		tH := engine.transform_new("InvFuseEnt")
		_ = engine.visual_script_get_entity_var_ptr(tH, 0)
		bb := engine.visual_script_get_entity_bb(tH)
		engine.vg_sync_blackboard(&g, bb)
		engine.vg_eval_event_live(&g, bb, tH, 0.016, .Event_Init)
		testing.expect(t, bb.loop_fuse_tripped_uid == fl && int(bb.slots[0].val_f32) == engine.VG_MAX_LOOP_ITERATIONS)
		engine.visual_script_reset_loop_fuse(tH)
		testing.expect(t, bb.loop_fuse_tripped_uid == 0)

		raw_src, _ := vs.transpile_graph_to_odin(&g, context.temp_allocator)
		iso_src, _ := strings.replace(raw_src, "package hot_scripts", "package inv_vet_test", 1, context.temp_allocator)
		base_tmp, _ := os.temp_directory(context.temp_allocator)
		tmp_dir, _ := filepath.join({base_tmp, "haati_inv_vet_gate"}, context.temp_allocator)
		_ = os.make_directory(tmp_dir)
		tmp_file, _ := filepath.join({tmp_dir, "vet.odin"}, context.temp_allocator)
		log_file, _ := filepath.join({tmp_dir, "vet.log"}, context.temp_allocator)
		defer { _ = os.remove(tmp_file); _ = os.remove(log_file); _ = os.remove(tmp_dir) }
		testing.expect(t, os.write_entire_file(tmp_file, transmute([]u8)iso_src) == nil)

		repo_root := engine.resolve_repo_root(context.temp_allocator)
		odin_exe  := engine.resolve_odin_binary(context.temp_allocator)
		args := [?]string{odin_exe, "check", tmp_dir, "-no-entry-point", "-vet-unused", "-collection:haati=haati", "-collection:moonhug=haati", "-ignore-unknown-attributes"}
		bg, started := engine.bg_process_start_to_file(repo_root, args[:], nil, log_file)
		testing.expect(t, started)
		exited, code := engine.bg_process_wait(&bg)
		testing.expect(t, exited && code == 0, "transpiled graph must pass odin check -vet-unused")
	}

	// 3. Code Studio CallbackResize no exponential growth / i32 overflow
	{
		buf := make([]byte, cs.STUDIO_MIN_BUF_CAP, runtime.default_allocator())
		defer delete(buf, runtime.default_allocator())
		seed := "c : f32 = 10"
		copy(buf[:len(seed)], seed)
		buf[len(seed)] = 0
		for i in 0 ..< 40 {
			ptr, sz := cs.handle_ide_buf_resize(&buf, len(seed) + i, len(buf), cs.STUDIO_MIN_BUF_CAP)
			testing.expect(t, ptr != nil && sz == i32(cs.STUDIO_MIN_BUF_CAP) && len(buf) == cs.STUDIO_MIN_BUF_CAP)
		}
	}

	// 4. Async checker normalized path heap lifetime (no temp_allocator UAF)
	cs.set_problem_check_delay_sec(0.05)
	defer cs.set_problem_check_delay_sec(0.9)
	defer cs.set_checker_dirty_overlays(nil)
	for i in 0 ..< 5 {
		base_tmp, _ := os.temp_dir(context.temp_allocator)
		ov, _  := filepath.join({base_tmp, "Haati_Inv_Check", fmt.tprintf("ov_%d.bodin", i)}, context.temp_allocator)
		sub, _ := filepath.join({base_tmp, "Haati_Inv_Check", fmt.tprintf("main_%d.bodin", i)}, context.temp_allocator)
		cs.set_checker_dirty_overlays([]cs.Dirty_File_Overlay{{abs_path = ov, code = "package hot_scripts\n", is_bodin = true}})
		cs.submit_async_check("package hot_scripts\n", false, "", false, sub)
		free_all(context.temp_allocator)
		poison := make([]u8, 8192, context.temp_allocator)
		mem.set(raw_data(poison), 0xAA, len(poison))
		snap := cs.read_checker_snapshot(context.temp_allocator)
		testing.expect(t, utf8.valid_string(snap.summary_label))
	}
}

// -----------------------------------------------------------------------------
// 8. Asset Catalog Closure, Failed-Import Rollback, & Overwatch V2 TIDs
// -----------------------------------------------------------------------------
@(test)
test_invariant_asset_catalog_closure_failed_import_and_overwatch_tids :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Catalog dependency closure + unknown boot scene & version mismatch rejection
	{
		src_dir :: "haati/tests/fixtures/_inv_catalog_closure"
		used :: src_dir + "/used.png"
		unused :: src_dir + "/unused.png"
		res_dir :: src_dir + "/" + catalog.RESOURCES_DIR
		by_path :: res_dir + "/by_path.png"
		scene :: src_dir + "/boot.scene"
		data_dir :: src_dir + "_data"
		os.make_directory(src_dir)
		os.make_directory(res_dir)
		defer { _remove_tree(src_dir); _remove_tree(data_dir); _remove_tree("library") }

		png, rerr := os.read_entire_file("haati/tests/fixtures/textures/circle-256.png", context.temp_allocator)
		testing.expect(t, rerr == nil)
		if rerr == nil {
			_ = os.write_entire_file(used, png)
			_ = os.write_entire_file(by_path, png)
			other := make([]byte, len(png) + 1, context.temp_allocator)
			copy(other, png)
			_ = os.write_entire_file(unused, other)
			_ = os.write_entire_file(scene, transmute([]byte)string("{}"))

			asset_pipeline.asset_pipeline_init()
			engine.asset_db_init(src_dir)
			for p in ([]string{used, unused, by_path}) do _ = asset_pipeline.asset_pipeline_import_asset(p)
			used_guid, _ := engine.asset_db_get_guid(used)
			unused_guid, _ := engine.asset_db_get_guid(unused)
			by_path_guid, _ := engine.asset_db_get_guid(by_path)
			scene_txt := strings.concatenate({"{\"sprite\": {\"guid\": \"", uuid.to_string(used_guid, context.temp_allocator), "\"}}"}, context.temp_allocator)
			_ = os.write_entire_file(scene, transmute([]byte)scene_txt)
			testing.expect(t, engine.asset_catalog_write())
			engine.asset_db_shutdown()

			testing.expect(t, !catalog.export_from("library/catalog.json", data_dir, boot_scene = "assets/missing.scene"),
				"export must reject unknown boot scene")
			testing.expect(t, catalog.export_from("library/catalog.json", data_dir, boot_scene = scene))
			_remove_tree(src_dir); _remove_tree("library")

			testing.expect(t, engine.asset_db_init_from_catalog(data_dir + "/catalog.json"))
			_, has_used := engine.asset_db_get_path(used_guid)
			_, has_unused := engine.asset_db_get_path(unused_guid)
			_, has_bp := engine.asset_db_get_path(by_path_guid)
			engine.asset_db_shutdown()
			testing.expect(t, has_used && !has_unused && has_bp, "catalog closure must ship referenced + resources, drop unreferenced")
		}

		// Future catalog version rejection
		ver_cat := data_dir + "_ver.json"
		defer _ = os.remove(ver_cat)
		stale := catalog.File{version = catalog.VERSION + 1}
		if dm, merr := json.marshal(stale, {spec = .JSON}, context.temp_allocator); merr == nil {
			_ = os.write_entire_file(ver_cat, dm)
			testing.expect(t, !engine.asset_db_init_from_catalog(ver_cat), "future catalog version must be rejected")
		}
	}

	// 2. Failed shader import keeps last good artifact (when shader toolchain is present)
	if asset_pipeline._have_shader_toolchain() {
		src_dir :: "haati/tests/fixtures/_inv_shader_rollback"
		glsl :: src_dir + "/probe.glsl"
		os.make_directory(src_dir)
		defer { _remove_tree(src_dir); _remove_tree("library") }
		if data, rerr := os.read_entire_file("haati/tests/fixtures/shaders/test.glsl", context.temp_allocator); rerr == nil {
			_ = os.write_entire_file(glsl, data)
			asset_pipeline.asset_pipeline_init()
			asset_pipeline.asset_pipeline_ensure_import_meta(glsl)
			if md, mr := os.read_entire_file(glsl + ".meta", context.temp_allocator); mr == nil {
				Meta :: struct { guid: string }
				meta: Meta
				if json.unmarshal(md, &meta, allocator = context.temp_allocator) == nil {
					if rg, pe := uuid.read(meta.guid); pe == nil {
						guid := engine.Asset_GUID(rg)
						if asset_pipeline.asset_pipeline_import_asset(glsl) {
							if p1, ok1 := engine.asset_pipeline_artifact_path(guid); ok1 {
								p1_c := strings.clone(p1, context.temp_allocator)
								_ = os.write_entire_file(glsl, transmute([]u8)string("not valid glsl {"))
								testing.expect(t, !asset_pipeline.asset_pipeline_import_asset(glsl))
								p2, ok2 := engine.asset_pipeline_artifact_path(guid)
								testing.expect(t, ok2 && p2 == p1_c && os.exists(p2), "failed shader import must preserve last good artifact")
							}
						}
					}
				}
			}
		}
	}

	// 3. Overwatch V2 publishes main and worker OS TIDs into SHM header
	testing.expect(t, !engine.overwatch_hooks_extended())
	engine.job_system_init(2)
	defer engine.job_system_shutdown()
	deadline := time.tick_now()
	got_tids := false
	for time.duration_milliseconds(time.tick_since(deadline)) < 500.0 {
		js := engine.job_system_telemetry()
		if js.num_workers >= 2 && js.worker_tids[0] != 0 && js.worker_tids[1] != 0 {
			got_tids = true
			break
		}
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, got_tids, "job workers must publish non-zero OS TIDs")

	shm_name := fmt.tprintf("Local\\Haati_OW_Inv_TIDs_%d", os.get_pid())
	mapped_shm, ext_ok := engine.overwatch_extend_hooks(shm_name, "logs/overwatch", 16.6667)
	testing.expect(t, ext_ok)
	if ext_ok {
		defer if engine.overwatch_hooks_extended() do engine.overwatch_retract_hooks("Inv TID test cleanup")
		defer ow.raw_shm_unlink(mapped_shm)
		engine.overwatch_frame_begin()
		engine.overwatch_frame_end(0.016, false)
		if m, mok := ow.shm_open(mapped_shm); mok && m.block != nil {
			defer ow.shm_close(&m)
			testing.expect(t, m.block.header.main_thread_id != 0 && m.block.header.worker_count >= 2)
		}
	}
}

@(test)
test_time_scale_override_clear_and_pause_restore :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer common.teardown(tc)

	defer engine.reset_time_scale()

	// 1. Runtime override of 0.0 must yield back to authored time_settings.time_scale once cleared.
	engine.set_time_scale(0.0)
	testing.expect_value(t, engine.time_scale(), f32(0.0))
	engine.time_settings.time_scale = 1.0
	engine.clear_time_scale_override()
	testing.expect_value(t, engine.time_scale(), f32(1.0))

	// 2. Starting Play with a frozen time_scale (0.0) must unfreeze to 1.0, toggle_pause must toggle cleanly,
	//    and Stop must clear any runtime time_scale(0.0) set during Play.
	dummy_hosts := [1]simulate.Host{{name = "TestHost"}}
	simulate.install(simulate.Hooks{}, dummy_hosts[:])
	defer simulate.shutdown()

	engine.set_time_scale(0.0)
	testing.expect(t, simulate.start(), "simulate.start must succeed with dummy host")
	testing.expect_value(t, simulate.state(), simulate.State.Running)
	testing.expect_value(t, engine.time_scale(), f32(1.0))

	simulate.toggle_pause()
	testing.expect_value(t, simulate.state(), simulate.State.Paused)
	simulate.toggle_pause()
	testing.expect_value(t, simulate.state(), simulate.State.Running)

	engine.set_time_scale(0.0)
	simulate.stop()
	testing.expect_value(t, simulate.state(), simulate.State.Stopped)
	testing.expect_value(t, engine.time_scale(), f32(1.0))
}
