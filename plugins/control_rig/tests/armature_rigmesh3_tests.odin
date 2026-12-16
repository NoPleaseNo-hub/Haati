package control_rig_tests

import "core:math/linalg"
import "core:os"
import "core:strings"
import "core:testing"

import "haati:engine"
import "haati:engine_editor/asset_pipeline"
import control_rig "haati:packages/control_rig"
import common "haati:tests/common"

@(test)
test_phase1_armature_no_runtime_cgltf_import :: proc(t: ^testing.T) {
	src, err := os.read_entire_file("plugins/control_rig/component_armature_deformed_mesh.odin", context.temp_allocator)
	testing.expect(t, err == nil, "component_armature_deformed_mesh.odin must exist")
	if err == nil {
		text := string(src)
		testing.expect(t, !strings.contains(text, `"vendor:cgltf"`), "ArmatureDeformedMesh must have zero runtime vendor:cgltf imports")
		testing.expect(t, !strings.contains(text, "cgltf.parse_file"), "ArmatureDeformedMesh must have zero runtime cgltf.parse_file calls")
	}
}

@(test)
test_phase1_armature_spawn_and_reset_from_rigmesh3_headless :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	src_dir :: "haati/tests/fixtures/_phase1_ctrl_rigmesh3"
	glb_path :: src_dir + "/UAL1_Standard.glb"
	_ = os.make_directory(src_dir)
	defer {
		engine.asset_db_shutdown()
		common.remove_tree(src_dir)
		common.remove_tree("library")
	}

	glb_bytes, rerr := os.read_entire_file("core_components/essentials/assets/meshes/characters/UAL1_Standard.glb", context.temp_allocator)
	testing.expect(t, rerr == nil && len(glb_bytes) > 0, "UAL1_Standard.glb fixture must exist")
	if rerr != nil do return
	testing.expect(t, os.write_entire_file(glb_path, glb_bytes) == nil)

	tc := common.test_ctx_begin("")
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)

	asset_pipeline.asset_pipeline_init()
	engine.asset_db_init(src_dir)
	testing.expect(t, asset_pipeline.asset_pipeline_import_asset(glb_path), "UAL1_Standard.glb import must succeed")

	uid, gok := engine.asset_db_get_guid(glb_path)
	testing.expect(t, gok, "imported UAL1_Standard.glb must have GUID")
	mesh_guid := engine.Asset_GUID(uid)

	jn, _, skel, skel_ok := engine.mesh_load_skeleton(mesh_guid, 0, context.temp_allocator)
	testing.expect(t, skel_ok && len(jn) > 10, "headless mesh_load_skeleton must decode RIGMESH3")
	if !skel_ok || len(jn) == 0 do return

	owner := engine.transform_new("RigMesh3_Hero")
	_, comp_ptr := engine.transform_add_comp(owner, .ArmatureDeformedMesh)
	adm := cast(^control_rig.ArmatureDeformedMesh)comp_ptr
	testing.expect(t, adm != nil, "ArmatureDeformedMesh component must attach")
	if adm == nil do return

	adm.mesh = mesh_guid
	control_rig.armature_deformed_mesh_spawn_skeleton(adm)
	testing.expect(t, adm.root_bone.handle != {}, "spawn_skeleton must bind root_bone")

	// Measure max subtree depth under Armature to confirm true hierarchy (>= 3), not flat children.
	max_depth :: proc(w: ^engine.World, h: engine.Transform_Handle, d: int) -> int {
		tr := engine.pool_get(&w.transforms, engine.Handle(h))
		if tr == nil do return d
		best := d
		for ch in tr.children {
			cd := max_depth(w, engine.Transform_Handle(ch.handle), d + 1)
			if cd > best do best = cd
		}
		return best
	}
	root_h := engine.Transform_Handle(adm.root_bone.handle)
	depth := max_depth(&tc.world, root_h, 0)
	testing.expectf(t, depth >= 3, "spawned RIGMESH3 skeleton must preserve hierarchy depth >= 3, got %d", depth)

	// Pick a non-root bone with an embedded parent and verify TRS fidelity + bind-pose reset.
	target_ji := -1
	for i in 0 ..< len(jn) {
		if skel.parent_indices[i] >= 0 {
			target_ji = i
			break
		}
	}
	testing.expect(t, target_ji >= 0, "RIGMESH3 skeleton must contain child bones")
	if target_ji < 0 do return

	bone_h, found := engine.transform_find_descendant_by_name(root_h, jn[target_ji])
	testing.expect(t, found && bone_h != {}, "spawned hierarchy must contain child joint by name")
	if !found || bone_h == {} do return

	bt := engine.pool_get(&tc.world.transforms, engine.Handle(bone_h))
	testing.expect(t, bt != nil)
	if bt == nil do return

	testing.expect(t, linalg.length(bt.position - skel.rest_local_pos[target_ji]) < 1e-4, "spawned bone pos must match RIGMESH3 rest_local_pos")
	testing.expect(t, linalg.length(bt.rotation - skel.rest_local_rot[target_ji]) < 1e-4, "spawned bone rot must match RIGMESH3 rest_local_rot")

	// Perturb bone and invalidate posed_frame, then reset to bind pose from RIGMESH3.
	bt.position = {1.5, -2.0, 0.5}
	bt.rotation = {0, 0.70710677, 0, 0.70710677}
	adm.posed_frame = 42

	control_rig.armature_deformed_mesh_reset_bind_pose(adm)

	testing.expect_value(t, adm.posed_frame, max(u64))
	testing.expect(t, linalg.length(bt.position - skel.rest_local_pos[target_ji]) < 1e-4, "reset_bind_pose must restore RIGMESH3 rest_local_pos")
	testing.expect(t, linalg.length(bt.rotation - skel.rest_local_rot[target_ji]) < 1e-4, "reset_bind_pose must restore RIGMESH3 rest_local_rot")
}
