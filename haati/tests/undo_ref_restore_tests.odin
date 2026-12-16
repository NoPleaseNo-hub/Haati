package tests

// Deleting a referenced transform and undoing the delete must re-resolve Ref_Local
// handles held by components OUTSIDE the restored subtree (using core engine
// SkinnedMeshRenderer.root_bone — zero dependency on demo plugins).

import undo "haati:editor/undo"
import "haati:engine"
import common "haati:tests/common"

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
_SKINNED_MESH_RENDERER_GUID :: "5f2e77c4-8a3b-4d19-9e06-1c7b4a2f3d85"

@(test)
test_undo_delete_restores_refs_outside_subtree :: proc(t: ^testing.T) {
	dir := "haati/tests/_test_undo_outside_ref"
	os.make_directory(dir)
	path := strings.concatenate({dir, "/rig.scene"}, context.temp_allocator)
	meta := strings.concatenate({dir, "/rig.scene.meta"}, context.temp_allocator)
	defer { os.remove(path); os.remove(meta); os.remove(dir) }

	smr_json := fmt.tprintf(`{{"__type": "%s", "base": {{"local_id": 11, "enabled": true}}, "root_bone": {{"local_id": 2}}}}`, _SKINNED_MESH_RENDERER_GUID)
	smr_tlv, ok_smr := engine.tlv_from_json_bytes(transmute([]u8)smr_json, context.temp_allocator)
	testing.expect(t, ok_smr)
	sf := engine.SceneFile{
		root       = 1,
		transforms = make([dynamic]engine.Transform, context.temp_allocator),
		components = make([dynamic]engine.Scene_TLV, context.temp_allocator),
	}
	root_ch := make([dynamic]engine.Ref, context.temp_allocator)
	append(&root_ch, engine.Ref{pptr = {local_id = 2}})
	root_co := make([dynamic]engine.Owned, context.temp_allocator)
	append(&root_co, engine.Owned{local_id = 11})
	append(&sf.transforms,
		engine.Transform{local_id = 1, name = "Root", is_active = true, rotation = {0, 0, 0, 1}, scale = {1, 1, 1}, render_layer = 1, children = root_ch, components = root_co},
		engine.Transform{local_id = 2, name = "PelvisBone", is_active = true, position = {0, 1, 0}, rotation = {0, 0, 0, 1}, scale = {1, 1, 1}, render_layer = 1, parent = {pptr = {local_id = 1}}},
	)
	append(&sf.components, smr_tlv)
	bin, ok_b := engine.scene_binary_encode(&sf, context.temp_allocator)
	testing.expect(t, ok_b && os.write_entire_file(path, bin) == nil)
	testing.expect(t, os.write_entire_file(meta, transmute([]byte)string("guid = \"abcd1234-0000-4000-8000-0000000000a1\"\n")) == nil)

	engine.asset_db_init(dir)
	defer engine.asset_db_shutdown()
	defer engine.scene_lib_shutdown()

	tc := common.test_ctx_begin("")
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)

	s := new(undo.Undo_Stack)
	undo.init(s)
	undo.install(s)
	defer { undo.destroy(s); free(s) }

	loaded := engine.scene_load_single_path(path)
	testing.expect(t, loaded != nil, "scene loads")
	if loaded == nil do return
	tc.scene = loaded
	engine.sm_scene_set_active(loaded)

	w := engine.ctx_world()
	bone_h, bok := engine.bimap_get(&loaded.local_ids, engine.Local_ID(2))
	testing.expect(t, bok, "bone lid registered")
	if !bok do return

	find_smr :: proc(w: ^engine.World) -> ^engine.SkinnedMeshRenderer {
		it := engine.pool_iterator(engine.skinned_mesh_renderers(w))
		for smr, _ in engine.pool_next(&it) {
			return smr
		}
		return nil
	}
	smr := find_smr(w)
	testing.expect(t, smr != nil, "SkinnedMeshRenderer component loaded")
	if smr == nil do return
	testing.expect(t, smr.root_bone.handle == bone_h, "root_bone ref starts resolved")

	pre, pok := undo.record_delete_pre(engine.Transform_Handle(bone_h))
	testing.expect(t, pok, "delete_pre captured")
	defer if pok do undo.record_cleanup(&pre)
	engine.transform_destroy(engine.Transform_Handle(bone_h))
	undo.record_commit(&pre)

	testing.expect(t, !engine.pool_valid(&w.transforms, smr.root_bone.handle),
		"ref dangles while target is deleted")

	testing.expect(t, undo.apply_undo(s), "undo succeeded")

	restored_h, rok := undo.scene_find_transform_by_local_id(loaded, 2)
	testing.expect(t, rok, "bone restored under its recorded lid")
	smr2 := find_smr(w)
	testing.expect(t, smr2 != nil)
	if smr2 == nil do return
	testing.expect_value(t, smr2.root_bone.local_id, engine.Local_ID(2))
	testing.expect(t, smr2.root_bone.handle == restored_h && engine.pool_valid(&w.transforms, smr2.root_bone.handle),
		"root_bone ref must re-resolve to the restored transform")
}

// Multi-object delete as ONE undo group, with a ref crossing between the two
// deleted subtrees: A's SkinnedMeshRenderer references sibling B. Deletes are
// recorded B-then-A so group revert restores A FIRST — its ref to B is dead at
// that moment and only scene-wide rebind after B's restore can bind it.
@(test)
test_undo_group_delete_restores_cross_subtree_refs :: proc(t: ^testing.T) {
	dir := "haati/tests/_test_undo_group_ref"
	os.make_directory(dir)
	path := strings.concatenate({dir, "/s.scene"}, context.temp_allocator)
	meta := strings.concatenate({dir, "/s.scene.meta"}, context.temp_allocator)
	defer { os.remove(path); os.remove(meta); os.remove(dir) }

	smr_json := fmt.tprintf(`{{"__type": "%s", "base": {{"local_id": 11, "enabled": true}}, "root_bone": {{"local_id": 3}}}}`, _SKINNED_MESH_RENDERER_GUID)
	smr_tlv, ok_smr := engine.tlv_from_json_bytes(transmute([]u8)smr_json, context.temp_allocator)
	testing.expect(t, ok_smr)
	sf := engine.SceneFile{
		root       = 1,
		transforms = make([dynamic]engine.Transform, context.temp_allocator),
		components = make([dynamic]engine.Scene_TLV, context.temp_allocator),
	}
	root_ch := make([dynamic]engine.Ref, context.temp_allocator)
	append(&root_ch, engine.Ref{pptr = {local_id = 2}}, engine.Ref{pptr = {local_id = 3}})
	a_co := make([dynamic]engine.Owned, context.temp_allocator)
	append(&a_co, engine.Owned{local_id = 11})
	append(&sf.transforms,
		engine.Transform{local_id = 1, name = "Root", is_active = true, rotation = {0, 0, 0, 1}, scale = {1, 1, 1}, render_layer = 1, children = root_ch},
		engine.Transform{local_id = 2, name = "A", is_active = true, rotation = {0, 0, 0, 1}, scale = {1, 1, 1}, render_layer = 1, parent = {pptr = {local_id = 1}}, components = a_co},
		engine.Transform{local_id = 3, name = "B", is_active = true, position = {1, 0, 0}, rotation = {0, 0, 0, 1}, scale = {1, 1, 1}, render_layer = 1, parent = {pptr = {local_id = 1}}},
	)
	append(&sf.components, smr_tlv)
	bin, ok_b := engine.scene_binary_encode(&sf, context.temp_allocator)
	testing.expect(t, ok_b && os.write_entire_file(path, bin) == nil)
	testing.expect(t, os.write_entire_file(meta, transmute([]byte)string("guid = \"abcd1234-0000-4000-8000-0000000000a2\"\n")) == nil)

	engine.asset_db_init(dir)
	defer engine.asset_db_shutdown()
	defer engine.scene_lib_shutdown()

	tc := common.test_ctx_begin("")
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)

	s := new(undo.Undo_Stack)
	undo.init(s)
	undo.install(s)
	defer { undo.destroy(s); free(s) }

	loaded := engine.scene_load_single_path(path)
	testing.expect(t, loaded != nil, "scene loads")
	if loaded == nil do return
	tc.scene = loaded
	engine.sm_scene_set_active(loaded)

	w := engine.ctx_world()
	aH, aok := engine.bimap_get(&loaded.local_ids, engine.Local_ID(2))
	bH, bok := engine.bimap_get(&loaded.local_ids, engine.Local_ID(3))
	testing.expect(t, aok && bok, "lids registered")
	if !aok || !bok do return

	find_smr :: proc(w: ^engine.World) -> ^engine.SkinnedMeshRenderer {
		it := engine.pool_iterator(engine.skinned_mesh_renderers(w))
		for smr, _ in engine.pool_next(&it) {
			return smr
		}
		return nil
	}
	smr := find_smr(w)
	testing.expect(t, smr != nil, "SkinnedMeshRenderer on A loaded")
	if smr == nil do return
	testing.expect(t, smr.root_bone.handle == bH, "cross-subtree ref starts resolved")

	g := undo.group_begin("Delete Selected")
	undo.record_delete(engine.Transform_Handle(bH))
	undo.record_delete(engine.Transform_Handle(aH))
	undo.group_commit(&g)
	undo.group_end(&g)

	testing.expect(t, find_smr(w) == nil, "SkinnedMeshRenderer gone with A")

	testing.expect(t, undo.apply_undo(s), "group undo succeeded")

	restored_b, rbok := undo.scene_find_transform_by_local_id(loaded, 3)
	testing.expect(t, rbok, "B restored under its lid")
	smr2 := find_smr(w)
	testing.expect(t, smr2 != nil, "SkinnedMeshRenderer restored with A")
	if smr2 == nil do return
	testing.expect_value(t, smr2.root_bone.local_id, engine.Local_ID(3))
	testing.expect(t, smr2.root_bone.handle == restored_b && engine.pool_valid(&w.transforms, smr2.root_bone.handle),
		"cross-subtree ref must re-resolve after group undo")
}
