package tests

// =============================================================================
// Editor, Binary Undo/Redo, Clipboard, Inspector, Simulate & Material Studio Regression Suite
// =============================================================================

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"

import "../engine"
import "../editor"
import clip "haati:editor/clipboard"
import file_exp "haati:editor/file_explorer"
import inspector "haati:editor/inspector"
import mat_studio "haati:editor/material_studio"
import simulate "haati:editor/simulate"
import undo "haati:editor/undo"
import wnd "haati:editor/window"
import common "common"

@(test)
test_r2_1_union_tag_no_oob_neighbor_smash :: proc(t: ^testing.T) {
	Small_Union :: union { i32, f32 }
	Guarded_Struct :: struct { u: Small_Union, sentinel: u64 }
	SENTINEL :: u64(0xDEAD_BEEF_CAFE_BABE)
	gs := Guarded_Struct{u = i32(42), sentinel = SENTINEL}
	ti := runtime.type_info_base(type_info_of(Small_Union))
	uinfo, ok_u := ti.variant.(^runtime.Type_Info_Union)
	testing.expect(t, ok_u && uinfo.tag_type != nil, "Small_Union must expose Type_Info_Union with tag_type")
	if !ok_u do return

	tag_ptr := rawptr(uintptr(&gs.u) + uintptr(uinfo.tag_offset))
	inspector.union_set_variant(&gs.u, tag_ptr, uinfo^, 1, record_undo = false)
	testing.expectf(t, gs.sentinel == SENTINEL, "union_set_variant corrupted adjacent sentinel! got 0x%016x", gs.sentinel)
	_, is_f32 := gs.u.(f32)
	testing.expect(t, is_f32, "union_set_variant(index=1) must activate second variant (f32)")

	inspector.union_set_variant(&gs.u, tag_ptr, uinfo^, -1, record_undo = false)
	testing.expectf(t, gs.sentinel == SENTINEL, "nil switch corrupted sentinel! got 0x%016x", gs.sentinel)
	testing.expect(t, gs.u == nil, "union_set_variant(index=-1) must set union to nil")
}

@(test)
test_r2_3_write_json_value_atomic_on_invalid_json :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	engine.register_pointer_type(string)
	live := strings.clone("preserve_me")
	defer delete(live)

	testing.expect(t, !undo.write_json_value(&live, typeid_of(string), transmute([]byte)string("{not valid json"), nil, quiet = true), "invalid JSON must return false")
	testing.expect_value(t, live, "preserve_me")

	testing.expect(t, undo.write_json_value(&live, typeid_of(string), transmute([]byte)string(`"updated_ok"`), nil, quiet = true), "valid JSON must succeed")
	testing.expect_value(t, live, "updated_ok")
}

@(test)
test_r2_3_undo_push_discard_and_group_guards :: proc(t: ^testing.T) {
	s: undo.Undo_Stack
	undo.init(&s)
	defer undo.destroy(&s)

	undo.begin_group_command(&s, "Outer")
	testing.expect_value(t, len(s.txn_stack), 1)

	undo.set_recording(&s, false)
	cmd := undo.Command(undo.Value_Command{
		old_json = transmute([]byte)strings.clone("1"),
		new_json = transmute([]byte)strings.clone("2"),
	})
	undo.push(&s, cmd, "Discarded")
	undo.end_group_command(&s, "SpuriousEnd")
	undo.abort_group_command(&s)
	testing.expect_value(t, len(s.txn_stack), 1)

	undo.set_recording(&s, true)
	undo.abort_group_command(&s)
	testing.expect_value(t, len(s.txn_stack), 0)
}

@(private = "file")
_r2_3_mock_asset_ptr: rawptr

@(private = "file")
_r2_3_mock_asset_lookup :: proc(_: engine.Asset_GUID, _: undo.Doc_Kind) -> rawptr {
	return _r2_3_mock_asset_ptr
}

@(test)
test_r2_3_undo_session_reresolves_asset_doc :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	engine.register_pointer_type(i32)

	s: undo.Undo_Stack
	undo.init(&s)
	defer undo.destroy(&s)
	prev_s := undo.get()
	undo.install(&s)
	defer undo.install(prev_s)

	doc_v1 := new(i32)
	doc_v1^ = 10
	_r2_3_mock_asset_ptr = doc_v1
	undo.set_asset_doc_lookup(_r2_3_mock_asset_lookup)
	defer { undo.set_asset_doc_lookup(nil); _r2_3_mock_asset_ptr = nil }

	guid := engine.Asset_GUID{0 = 1, 1 = 2, 2 = 3, 3 = 4}
	sess := undo.edit_session_begin({undo.edit_target_asset(guid, typeid_of(i32))}, "Edit Asset")
	testing.expect(t, sess.active, "asset session should activate")

	free(doc_v1)
	doc_v2 := new(i32)
	defer free(doc_v2)
	doc_v2^ = 42
	_r2_3_mock_asset_ptr = doc_v2

	undo.edit_session_end(&sess)
	testing.expect_value(t, len(s.items), 1)
}

@(private = "file")
_R2_3_Inner :: struct { val: f32 }

@(private = "file")
_R2_3_Outer :: struct { header_guard: i64, inner: _R2_3_Inner }

@(test)
test_r2_3_nested_struct_field_reset_uses_peer_offset :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	a := _R2_3_Outer{header_guard = 777, inner = {val = 99.0}}
	b := _R2_3_Outer{header_guard = 888, inner = {val = 55.0}}

	prev_peers := inspector.multi_set_peers({inspector.Multi_Peer{base = &b}})
	defer inspector.multi_set_peers(prev_peers)

	nested_off := uintptr(&a.inner.val) - uintptr(&a)
	ok := inspector.field_reset_to_default(
		typeid_of(_R2_3_Inner), &a.inner.val, typeid_of(f32), 0,
		{&a.inner.val, typeid_of(f32), "inner.val"}, nested_off,
	)
	testing.expect(t, ok, "field_reset_to_default should succeed")
	testing.expect_value(t, a.inner.val, f32(0.0))
	testing.expect_value(t, b.inner.val, f32(0.0))
	testing.expect_value(t, b.header_guard, i64(888))
}

@(test)
test_r2_3_mat_graph_codegen_ops_and_glsl_keywords :: proc(t: ^testing.T) {
	cat: mat_studio.GLSL_Node_Catalog
	mat_studio.glsl_catalog_refresh(&cat, "", context.allocator)
	defer mat_studio.glsl_catalog_destroy(&cat)

	g: mat_studio.Mat_Graph_V2
	mat_studio.mat_graph_v2_init(&g, "R2Phase3Ops", context.allocator)
	defer mat_studio.mat_graph_v2_destroy(&g)

	_ = mat_studio.mat_graph_v2_add_surface_input(&g)
	out_id := mat_studio.mat_graph_v2_add_surface_output(&g)
	u_sample := mat_studio.mat_graph_v2_add_uniform_node(&g, "sample", .Float, {2.0, 0, 0, 0})
	u_layout := mat_studio.mat_graph_v2_add_uniform_node(&g, "layout", .Float, {-0.5, 0, 0, 0})

	t_div, ok_div := mat_studio.glsl_catalog_find(&cat, "mat_div3")
	t_pow, ok_pow := mat_studio.glsl_catalog_find(&cat, "mat_pow3_safe")
	t_lrp, ok_lrp := mat_studio.glsl_catalog_find(&cat, "mat_lerp3")
	testing.expect(t, ok_div && ok_pow && ok_lrp, "built-in mat_lib/math_ops.glsl functions must be auto-discovered")
	if !(ok_div && ok_pow && ok_lrp) do return

	n_div := mat_studio.mat_graph_v2_add_func_node(&g, t_div, {240, 100}, "div_res")
	n_pow := mat_studio.mat_graph_v2_add_func_node(&g, t_pow, {440, 100}, "pow_res")
	n_lrp := mat_studio.mat_graph_v2_add_func_node(&g, t_lrp, {640, 100}, "lrp_res")

	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, u_sample, 0, n_div, 0))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, u_layout, 0, n_div, 1))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, n_div, 0, n_pow, 0))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, u_sample, 0, n_pow, 1))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, n_pow, 0, n_lrp, 0))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, u_layout, 0, n_lrp, 1))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, n_lrp, 0, out_id, mat_studio.SURF_OUT_PIN_ALBEDO))

	glsl, ok, err := mat_studio.mat_v2_emit_glsl(&g, &cat, context.temp_allocator)
	testing.expectf(t, ok, "mat_v2_emit_glsl failed: %s", err)
	testing.expect(t, strings.contains(glsl, "p_sample"), "GLSL keyword 'sample' must be prefixed p_sample")
	testing.expect(t, strings.contains(glsl, "p_layout"), "GLSL keyword 'layout' must be prefixed p_layout")
	testing.expect(t, strings.contains(glsl, `#include "mat_lib/math_ops.glsl"`), "must include mat_lib/math_ops.glsl")
	testing.expect(t, strings.contains(glsl, "mat_div3("), "must call mat_div3 from catalog")
	testing.expect(t, strings.contains(glsl, "mat_pow3_safe("), "must call mat_pow3_safe from catalog")
	testing.expect(t, strings.contains(glsl, "mat_lerp3("), "must call mat_lerp3 from catalog")
}

@(private = "file")
_R3_Packed_Flags :: bit_field u32 {
	a: u8   | 4,
	b: u16  | 12,
	c: bool | 1,
	d: u16  | 15,
}

@(private = "file")
_R3_Complex_State :: struct {
	name:   string,
	flags:  _R3_Packed_Flags,
	scores: map[string]i32,
	tags:   [dynamic]string,
}

@(private = "file")
_r3_destroy_complex_state :: proc(st: ^_R3_Complex_State) {
	if st.name != "" do delete(st.name)
	for k in st.scores do delete(k)
	delete(st.scores)
	for s in st.tags do delete(s)
	delete(st.tags)
	st^ = {}
}

@(test)
test_r3_3_zero_json_binary_undo_maps_slices_and_bitfields :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	st := _R3_Complex_State{
		name = strings.clone("alpha"), flags = {a = 5, b = 1024, c = true, d = 77},
		scores = make(map[string]i32), tags = make([dynamic]string),
	}
	st.scores[strings.clone("hp")] = 100
	append(&st.tags, strings.clone("hero"))
	defer _r3_destroy_complex_state(&st)

	before_bin := undo.capture_json(&st, typeid_of(_R3_Complex_State))
	defer delete(before_bin)
	testing.expect(t, engine.binary_snapshot_is_tagged(before_bin), "undo.capture_json must emit HTSNP001 binary snapshot")

	st2 := _R3_Complex_State{name = strings.clone("alpha"), flags = {a = 5, b = 1024, c = true, d = 77}, scores = make(map[string]i32), tags = make([dynamic]string)}
	st2.scores[strings.clone("zeta")] = 2; st2.scores[strings.clone("alpha_k")] = 1; append(&st2.tags, strings.clone("hero"))
	defer _r3_destroy_complex_state(&st2)

	st3 := _R3_Complex_State{name = strings.clone("alpha"), flags = {a = 5, b = 1024, c = true, d = 77}, scores = make(map[string]i32), tags = make([dynamic]string)}
	st3.scores[strings.clone("alpha_k")] = 1; st3.scores[strings.clone("zeta")] = 2; append(&st3.tags, strings.clone("hero"))
	defer _r3_destroy_complex_state(&st3)

	bin2 := undo.capture_json(&st2, typeid_of(_R3_Complex_State)); defer delete(bin2)
	bin3 := undo.capture_json(&st3, typeid_of(_R3_Complex_State)); defer delete(bin3)
	testing.expect(t, slice.equal(bin2, bin3), "canonical sorted map binary snapshots must match regardless of insertion order")

	us: undo.Undo_Stack
	undo.init(&us); defer undo.destroy(&us)
	prev_u := undo.get(); undo.install(&us); defer undo.install(prev_u)

	sess := undo.edit_session_begin({undo.Edit_Target{
		kind = .Raw, raw_ptr = &st, raw_tid = typeid_of(_R3_Complex_State), field_ptr = &st, field_tid = typeid_of(_R3_Complex_State),
	}}, "Mutate Complex State")

	delete(st.name); st.name = strings.clone("beta")
	st.flags.a = 11; st.flags.c = false; st.flags.d = 999
	st.scores[strings.clone("mp")] = 50
	append(&st.tags, strings.clone("boss"))
	undo.edit_session_end(&sess)

	testing.expect(t, undo.apply_undo(&us), "undo must succeed")
	testing.expect_value(t, st.name, "alpha")
	testing.expect_value(t, st.flags.a, u8(5))
	testing.expect_value(t, st.flags.b, u16(1024))
	testing.expect_value(t, st.flags.c, true)
	testing.expect_value(t, st.flags.d, u16(77))
	testing.expect_value(t, len(st.scores), 1)
	testing.expect_value(t, st.scores["hp"], i32(100))
	testing.expect(t, "mp" not_in st.scores, "undo must remove newly inserted map key")
	testing.expect_value(t, len(st.tags), 1)
	testing.expect_value(t, st.tags[0], "hero")

	testing.expect(t, undo.apply_redo(&us), "redo must succeed")
	testing.expect_value(t, st.name, "beta")
	testing.expect_value(t, st.flags.a, u8(11))
	testing.expect_value(t, st.flags.c, false)
	testing.expect_value(t, st.flags.d, u16(999))
	testing.expect_value(t, len(st.scores), 2)
	testing.expect_value(t, st.scores["mp"], i32(50))
	testing.expect_value(t, len(st.tags), 2)
	testing.expect_value(t, st.tags[1], "boss")
	undo.clear(&us)
}

@(test)
test_r3_3_zero_json_clipboard_copy_paste_roundtrip :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)
	clip.init(); defer clip.shutdown()

	src := _R3_Complex_State{name = strings.clone("copied"), flags = {a = 7, b = 321, c = true, d = 42}, scores = make(map[string]i32), tags = make([dynamic]string)}
	src.scores[strings.clone("dmg")] = 55; append(&src.tags, strings.clone("fire"))
	defer _r3_destroy_complex_state(&src)

	dst := _R3_Complex_State{name = strings.clone("original"), flags = {a = 1, b = 2, c = false, d = 3}, scores = make(map[string]i32), tags = make([dynamic]string)}
	dst.scores[strings.clone("old_key")] = 999; append(&dst.tags, strings.clone("old_tag"))
	defer _r3_destroy_complex_state(&dst)

	testing.expect(t, clip.copy(&src), "clipboard.copy must succeed")
	testing.expect(t, clip.can_paste(typeid_of(_R3_Complex_State)), "clipboard must recognize copied type")
	testing.expect(t, clip.paste(&dst), "binary clipboard paste must succeed")

	testing.expect_value(t, dst.name, "copied")
	testing.expect_value(t, dst.flags.a, u8(7))
	testing.expect_value(t, dst.flags.b, u16(321))
	testing.expect_value(t, dst.flags.c, true)
	testing.expect_value(t, dst.flags.d, u16(42))
	testing.expect_value(t, len(dst.scores), 1)
	testing.expect_value(t, dst.scores["dmg"], i32(55))
	testing.expect(t, "old_key" not_in dst.scores, "clipboard paste must replace map cleanly")
	testing.expect_value(t, len(dst.tags), 1)
	testing.expect_value(t, dst.tags[0], "fire")

	delete(src.tags[0]); src.tags[0] = strings.clone("mutated")
	testing.expect_value(t, dst.tags[0], "fire")
}

@(test)
test_r3_3_filename_safety_and_package_root_guard :: proc(t: ^testing.T) {
	for bad in ([?]string{"", "..", "../evil.scene", "foo/bar", "foo\\bar", "CON", "nul.scene", "bad."}) {
		testing.expectf(t, !engine.is_safe_filename_segment(bad), "unsafe filename %q must be rejected", bad)
	}
	testing.expect(t, engine.is_safe_filename_segment("My_Level_01.scene"), "valid filename must pass")
	san := engine.sanitize_filename_segment("../../CON:bad*.png", "fallback", context.temp_allocator)
	testing.expect(t, engine.is_safe_filename_segment(san), "sanitized segment must always be safe")

	testing.expect_value(t, editor.project_package_root_name("packages/foo"), "foo")
	testing.expect_value(t, editor.project_package_root_name("packages/foo/assets/a.mat"), "foo")
	testing.expect_value(t, editor.project_package_root_name("assets/a.mat"), "assets/a.mat")
}

@(test)
test_r3_3_inspector_deep_reset_and_material_studio_binary_undo :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	cat: mat_studio.GLSL_Node_Catalog
	mat_studio.glsl_catalog_refresh(&cat, "", context.allocator)
	defer mat_studio.glsl_catalog_destroy(&cat)
	g: mat_studio.Mat_Graph_V2
	mat_studio.mat_graph_v2_make_default(&g, &cat, "DefaultUndoTest", context.allocator)
	defer mat_studio.mat_graph_v2_destroy(&g)
	testing.expect(t, len(g.nodes) >= 3, "default material graph must have >= 3 nodes")

	tH := engine.transform_new("Hero", engine.Transform_Handle(tc.scene.root.handle))
	owned_h, mr_raw := engine.transform_add_comp(tH, .MeshRenderer)
	mr := cast(^engine.MeshRenderer)mr_raw
	testing.expect(t, mr != nil, "MeshRenderer must attach")
	append(&mr.materials, engine.Asset_GUID{}, engine.Asset_GUID{})
	testing.expect_value(t, len(mr.materials), 2)

	undo.push_pooled_owner(owned_h.handle)
	defer undo.pop_owner()
	ok_rst := inspector.field_reset_to_default(
		typeid_of(engine.MeshRenderer), &mr.materials, typeid_of([dynamic]engine.Asset_GUID),
		offset_of(engine.MeshRenderer, materials), {&mr.materials, typeid_of([dynamic]engine.Asset_GUID), "materials"},
	)
	testing.expect(t, ok_rst, "field_reset_to_default must succeed")
	testing.expect_value(t, len(mr.materials), 0)
}

@(test)
test_r4_3_window_scales_static_key_no_corruption :: proc(t: ^testing.T) {
	wnd.set_window_scale("History", 1.25)
	testing.expect_value(t, wnd.get_window_scale("History"), f32(1.25))
	wnd.set_window_scale("History", 1.50)
	testing.expect_value(t, wnd.get_window_scale("History"), f32(1.50))
	wnd.reset_window_scale("History")
	testing.expect_value(t, wnd.get_window_scale("History"), f32(1.0))

	wnd.set_window_scale("Console", 1.15)
	bulk := make(map[string]f32, 2, context.temp_allocator)
	bulk["Console"] = 1.20
	bulk["Inspector"] = 1.30
	wnd.set_all_window_scales(bulk)
	testing.expect_value(t, wnd.get_window_scale("Inspector"), f32(1.30))
	wnd.reset_all_scales()
	testing.expect_value(t, wnd.get_window_scale("Console"), f32(1.0))
	wnd.shutdown()
}

@(test)
test_r4_3_edit_session_temp_label_survives_temp_reset :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	us: undo.Undo_Stack
	undo.init(&us); defer undo.destroy(&us)
	prev_u := undo.get(); undo.install(&us); defer undo.install(prev_u)

	node_h := engine.transform_new("GizmoTarget", engine.Transform_Handle(tc.scene.root.handle))
	tr := engine.pool_get(&tc.world.transforms, engine.Handle(node_h))
	testing.expect(t, tr != nil, "node transform must exist")

	tmp_label := fmt.tprintf("Move %s", "TargetPin")
	sess := undo.edit_session_begin({undo.edit_target_transform(node_h, &tr.position, typeid_of([3]f32))}, tmp_label)
	testing.expect(t, sess.active, "edit session must be active")

	free_all(context.temp_allocator)
	for i in 0 ..< 32 do _ = fmt.tprintf("XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX_%d", i)

	tr.position = {3, 4, 5}
	undo.edit_session_end(&sess)

	items := undo.entries(&us)
	testing.expect_value(t, len(items), 1)
	if len(items) == 1 do testing.expect_value(t, items[0].label, "Move TargetPin")

	undo.apply_undo(&us)
	tr = engine.pool_get(&tc.world.transforms, engine.Handle(node_h))
	testing.expect_value(t, tr.position, [3]f32{0, 0, 0})
}

@(test)
test_r4_3_remove_component_undo_preserves_nested_owned :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	us: undo.Undo_Stack
	undo.init(&us); defer undo.destroy(&us)
	prev_u := undo.get(); undo.install(&us); defer undo.install(prev_u)

	node_h := engine.transform_new("PrefabChild", engine.Transform_Handle(tc.scene.root.handle))
	owned, raw := engine.transform_add_comp(node_h, .Camera)
	testing.expect(t, raw != nil, "Camera component must attach")
	cam := cast(^engine.Camera)raw
	cam.fov = 72.0
	cam.nested_owned = true

	undo.record_remove_component(node_h, owned.handle)
	_, after_rm := engine.transform_get_comp(node_h, engine.Camera)
	testing.expect(t, after_rm == nil, "Camera must be removed")

	undo.apply_undo(&us)
	_, restored := engine.transform_get_comp(node_h, engine.Camera)
	testing.expect(t, restored != nil, "Undo must restore Camera component")
	if restored != nil {
		testing.expect(t, restored.nested_owned, "Undo of Remove_Component must preserve CompData.nested_owned")
		testing.expect_value(t, restored.fov, f32(72.0))
	}
}

@(test)
test_r4_3_clipboard_paste_preserves_owner_and_local_id :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	root_h := engine.Transform_Handle(tc.scene.root.handle)
	a_h := engine.transform_new("CamA", root_h)
	b_h := engine.transform_new("CamB", root_h)
	_, raw_a := engine.transform_add_comp(a_h, .Camera)
	_, raw_b := engine.transform_add_comp(b_h, .Camera)
	testing.expect(t, raw_a != nil && raw_b != nil, "Both cameras must attach")

	cam_a := cast(^engine.Camera)raw_a
	cam_b := cast(^engine.Camera)raw_b
	cam_a.fov = 88.0; cam_b.fov = 45.0
	b_orig_lid := cam_b.local_id
	b_orig_owner := cam_b.owner

	testing.expect(t, clip.copy(cam_a), "clipboard copy must succeed")
	testing.expect(t, clip.paste_component_values(cam_b, typeid_of(engine.Camera), .Camera), "clipboard paste must succeed")
	testing.expect_value(t, cam_b.fov, f32(88.0))
	testing.expect_value(t, cam_b.owner, b_orig_owner)
	testing.expect_value(t, cam_b.local_id, b_orig_lid)
	clip.shutdown()
}

@(test)
test_r4_3_simulate_stop_restores_unloaded_active_and_unsaved_additive :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	_ = engine.transform_new("PrePlayHero", engine.Transform_Handle(tc.scene.root.handle))
	tc.scene.dirty = true
	orig_active_sid := tc.scene.session_id

	add_sc := engine.scene_new()
	testing.expect(t, add_sc != nil, "additive scene must create")
	engine.sm_scene_set_active(add_sc)
	engine.scene_ensure_root(add_sc)
	_ = engine.transform_new("UnsavedProp", engine.Transform_Handle(add_sc.root.handle))
	add_sc.dirty = true
	orig_add_sid := add_sc.session_id

	engine.sm_scene_set_active(tc.scene)
	testing.expect_value(t, engine.sm_loaded_scene_count(), 2)

	dummy_hosts := [1]simulate.Host{{name = "TestHost"}}
	simulate.install(simulate.Hooks{}, dummy_hosts[:])
	defer simulate.shutdown()

	testing.expect(t, simulate.start(), "simulate.start must succeed")
	engine.sm_scene_unload(add_sc)
	replacement_sc := engine.scene_new()
	engine.sm_scene_set_active(replacement_sc)
	engine.scene_ensure_root(replacement_sc)
	engine.sm_scene_unload(tc.scene)
	simulate.stop()

	testing.expect_value(t, engine.sm_loaded_scene_count(), 2)
	restored_active := engine.sm_scene_find_by_session_id(orig_active_sid)
	restored_add := engine.sm_scene_find_by_session_id(orig_add_sid)
	testing.expect(t, restored_active != nil && restored_add != nil, "unloaded scenes must be restored by simulate.stop()")
	testing.expect(t, engine.sm_scene_get_active() == restored_active, "restored active scene must be active again")
	if restored_active != nil {
		testing.expect(t, restored_active.dirty, "restored active scene must preserve dirty flag")
		r_tr := engine.pool_get(&tc.world.transforms, restored_active.root.handle)
		testing.expect(t, r_tr != nil && len(r_tr.children) == 1, "restored active scene must keep PrePlayHero")
	}
	if restored_add != nil {
		testing.expect(t, restored_add.dirty, "restored additive scene must preserve dirty flag")
		ar_tr := engine.pool_get(&tc.world.transforms, restored_add.root.handle)
		testing.expect(t, ar_tr != nil && len(ar_tr.children) == 1, "restored additive scene must keep UnsavedProp")
	}
	tc.scene = restored_active
}

@(test)
test_r4_3_mat_editor_cycle_rejection :: proc(t: ^testing.T) {
	cat: mat_studio.GLSL_Node_Catalog
	mat_studio.glsl_catalog_refresh(&cat, "", context.allocator)
	defer mat_studio.glsl_catalog_destroy(&cat)
	g: mat_studio.Mat_Graph_V2
	mat_studio.mat_graph_v2_init(&g, "CycleTest", context.allocator)
	defer mat_studio.mat_graph_v2_destroy(&g)
	t_add, ok_add := mat_studio.glsl_catalog_find(&cat, "mat_add3")
	testing.expect(t, ok_add && t_add != nil, "mat_add3 must exist in catalog")
	if !ok_add do return
	id_a := mat_studio.mat_graph_v2_add_func_node(&g, t_add, {100, 100})
	id_b := mat_studio.mat_graph_v2_add_func_node(&g, t_add, {300, 100})
	testing.expect(t, id_a > 0 && id_b > 0, "material nodes must spawn")
	testing.expect(t, !mat_studio.mat_graph_v2_connect(&g, id_a, 0, id_a, 0), "self-cycle must be rejected")
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, id_a, 0, id_b, 0), "acyclic edge A -> B must succeed")
	testing.expect(t, !mat_studio.mat_graph_v2_connect(&g, id_b, 0, id_a, 0), "cyclic edge B -> A must be rejected")
}

@(test)
test_r4_3_history_format_binary_and_utf8_safe :: proc(t: ^testing.T) {
	bin := [16]u8{'H', 'T', 'S', 'N', 'P', '0', '0', '1', 0x00, 0x01, 0x00, 0xFF, 0x00, 0x42, 0x00, 0x07}
	formatted := editor.history_format_value_payload(bin[:], 512, context.temp_allocator)
	testing.expect_value(t, formatted, "<binary snapshot: 16 bytes>")
	testing.expect(t, !strings.contains_any(formatted, "\x00"), "formatted history payload must contain no NUL bytes")

	utf8_src := "éééééééééé"
	trunc := editor.history_format_value_payload(transmute([]u8)utf8_src, 5, context.temp_allocator)
	testing.expect(t, strings.has_prefix(trunc, "éé ..."), "UTF-8 truncation must land cleanly on rune boundary")
}

@(test)
test_r4_3_file_explorer_last_dir_plain_text :: proc(t: ^testing.T) {
	base_tmp, _ := os.temp_directory(context.temp_allocator)
	tmp_dir, _ := filepath.join({base_tmp, fmt.tprintf("haati_r4_3_fe_state_%d", os.get_pid())}, context.temp_allocator)
	_ = os.make_directory_all(tmp_dir)
	defer common.remove_tree(tmp_dir)

	state_file, _ := filepath.join({tmp_dir, "file_explorer_state.txt"}, context.temp_allocator)
	testing.expect(t, file_exp.fe_save_last_dir_to(state_file, tmp_dir), "fe_save_last_dir_to must succeed")

	raw, rerr := os.read_entire_file(state_file, context.temp_allocator)
	testing.expect(t, rerr == nil && len(raw) > 0 && raw[0] != '{', "state file must be plain text, not JSON")

	loaded := file_exp.fe_load_last_dir_from(state_file, "fallback", context.temp_allocator)
	norm_tmp, _ := strings.replace_all(tmp_dir, "\\", "/", context.temp_allocator)
	testing.expect_value(t, loaded, norm_tmp)
}
