package tests

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

import "../engine"
import gfx "../engine/gfx"
import "haati:engine_editor/asset_pipeline"

@(private = "file")
_mat4_max_abs_diff :: proc(a, b: matrix[4, 4]f32) -> f32 {
	best: f32 = 0
	for r in 0 ..< 4 {
		for c in 0 ..< 4 {
			d := abs(a[r, c] - b[r, c])
			if d > best do best = d
		}
	}
	return best
}

@(private = "file")
_build_synthetic_rigmesh3_blob :: proc(alloc := context.allocator) -> ([]u8, engine.Mesh_Artifact_Header) {
	names := "Hips\x00Spine\x00"
	hdr := engine.Mesh_Artifact_Header{
		vertex_count     = 1,
		index_count      = 3,
		submesh_count    = 1,
		aabb_min         = {-0.5, 0.0, -0.5},
		aabb_max         = {0.5, 1.5, 0.5},
		joint_count      = 2,
		joint_name_bytes = u32(len(names)),
		morph_count      = 0,
	}
	copy(hdr.magic[:], engine.MESH_ARTIFACT_MAGIC)

	v_bytes := int(hdr.vertex_count) * size_of(gfx.Vertex)
	i_bytes := int(hdr.index_count) * size_of(u32)
	s_bytes := int(hdr.submesh_count) * size_of(engine.Mesh_Submesh)
	skin_bytes := engine._mesh_skin_bytes(hdr)
	total := size_of(engine.Mesh_Artifact_Header) + v_bytes + i_bytes + s_bytes + skin_bytes

	buf := make([]u8, total, alloc)
	off := 0
	mem.copy_non_overlapping(raw_data(buf[off:]), &hdr, size_of(engine.Mesh_Artifact_Header))
	off += size_of(engine.Mesh_Artifact_Header)

	v := gfx.Vertex{position = {0, 1, 0}, normal = {0, 1, 0}, color = {255, 255, 255, 255}}
	mem.copy_non_overlapping(raw_data(buf[off:]), &v, size_of(gfx.Vertex))
	off += v_bytes

	inds := [3]u32{0, 0, 0}
	mem.copy_non_overlapping(raw_data(buf[off:]), &inds[0], size_of(inds))
	off += i_bytes

	sub := engine.Mesh_Submesh{first_index = 0, index_count = 3}
	mem.copy_non_overlapping(raw_data(buf[off:]), &sub, size_of(engine.Mesh_Submesh))
	off += s_bytes

	sv := engine.Mesh_Skin_Vertex{joints = {0, 0, 0, 0}, weights = {1, 0, 0, 0}}
	mem.copy_non_overlapping(raw_data(buf[off:]), &sv, size_of(engine.Mesh_Skin_Vertex))
	off += size_of(engine.Mesh_Skin_Vertex)

	ibs := [2]matrix[4, 4]f32{linalg.MATRIX4F32_IDENTITY, linalg.MATRIX4F32_IDENTITY}
	mem.copy_non_overlapping(raw_data(buf[off:]), &ibs[0], size_of(ibs))
	off += size_of(ibs)

	r_pos := [2][3]f32{{0, 0, 0}, {0, 0.5, 0}}
	mem.copy_non_overlapping(raw_data(buf[off:]), &r_pos[0], size_of(r_pos))
	off += size_of(r_pos)

	r_rot := [2][4]f32{{0, 0, 0, 1}, {0, 0, 0, 1}}
	mem.copy_non_overlapping(raw_data(buf[off:]), &r_rot[0], size_of(r_rot))
	off += size_of(r_rot)

	r_scl := [2][3]f32{{1, 1, 1}, {1, 1, 1}}
	mem.copy_non_overlapping(raw_data(buf[off:]), &r_scl[0], size_of(r_scl))
	off += size_of(r_scl)

	pars := [2]i16{-1, 0}
	mem.copy_non_overlapping(raw_data(buf[off:]), &pars[0], size_of(pars))
	off += size_of(pars)

	topo := [2]u16{0, 1}
	mem.copy_non_overlapping(raw_data(buf[off:]), &topo[0], size_of(topo))
	off += size_of(topo)

	mem.copy_non_overlapping(raw_data(buf[off:]), raw_data(names), len(names))
	return buf, hdr
}

@(test)
test_phase1_rigmesh3_parse_and_corruption_guards :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	testing.expect_value(t, size_of(engine.Mesh_Artifact_Header), 56)
	testing.expect_value(t, engine.MESH_ARTIFACT_MAGIC, "RIGMESH3")

	prev_alloc := context.allocator
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, prev_alloc)
	defer mem.tracking_allocator_destroy(&track)
	context.allocator = mem.tracking_allocator(&track)
	defer context.allocator = prev_alloc
	{

		blob, base_hdr := _build_synthetic_rigmesh3_blob(context.allocator)
		defer delete(blob)
		testing.expect(t, uintptr(raw_data(blob)) % 4 == 0, "blob buffer must satisfy 4-byte alignment")

		// 1. Valid RIGMESH3 parses cleanly.
		hdr, verts, inds, subs, ok := engine._mesh_artifact_parse(blob)
		testing.expect(t, ok && len(verts) == 1 && len(inds) == 3 && len(subs) == 1, "valid RIGMESH3 must parse")
		sv, sok := engine._mesh_artifact_parse_skin(blob, hdr)
		testing.expect(t, sok && len(sv.inverse_binds) == 2 && len(sv.topo_order) == 2, "valid RIGMESH3 skin view must parse")

		// 2. Stale MHMESH2 magic must fail.
		bad_magic := make([]u8, len(blob))
		defer delete(bad_magic)
		copy(bad_magic, blob)
		copy(bad_magic[0:8], "MHMESH2\x00")
		_, _, _, _, ok_magic := engine._mesh_artifact_parse(bad_magic)
		testing.expect(t, !ok_magic, "legacy MHMESH2 magic must fail RIGMESH3 parser")

		// 3. Non-zero reserved morph_count must fail.
		bad_morph := make([]u8, len(blob))
		defer delete(bad_morph)
		copy(bad_morph, blob)
		morph_hdr := base_hdr
		morph_hdr.morph_count = 1
		mem.copy_non_overlapping(raw_data(bad_morph), &morph_hdr, size_of(engine.Mesh_Artifact_Header))
		_, _, _, _, ok_morph := engine._mesh_artifact_parse(bad_morph)
		_, sok_morph := engine._mesh_artifact_parse_skin(bad_morph, morph_hdr)
		testing.expect(t, !ok_morph && !sok_morph, "non-zero reserved morph_count must be rejected")

		// Offsets to trailing parent_indices, topo_order, names.
		base_skin_off := size_of(engine.Mesh_Artifact_Header) +
			int(base_hdr.vertex_count) * size_of(gfx.Vertex) +
			int(base_hdr.index_count) * size_of(u32) +
			int(base_hdr.submesh_count) * size_of(engine.Mesh_Submesh) +
			int(base_hdr.vertex_count) * size_of(engine.Mesh_Skin_Vertex) +
			2 * size_of(matrix[4, 4]f32) +
			2 * size_of([3]f32) +
			2 * size_of([4]f32) +
			2 * size_of([3]f32)
		par_off := base_skin_off
		topo_off := par_off + 2 * size_of(i16)
		names_off := topo_off + 2 * size_of(u16)

		// 4. Child appearing before parent in topo_order must fail.
		bad_topo := make([]u8, len(blob))
		defer delete(bad_topo)
		copy(bad_topo, blob)
		rev_topo := [2]u16{1, 0}
		mem.copy_non_overlapping(raw_data(bad_topo[topo_off:]), &rev_topo[0], size_of(rev_topo))
		_, _, _, _, ok_topo := engine._mesh_artifact_parse(bad_topo)
		_, sok_topo := engine._mesh_artifact_parse_skin(bad_topo, base_hdr)
		testing.expect(t, !ok_topo && !sok_topo, "non-topological topo_order must fail validation")

		// 5. Out-of-range parent index must fail.
		bad_par := make([]u8, len(blob))
		defer delete(bad_par)
		copy(bad_par, blob)
		oos_par := [2]i16{-1, 5}
		mem.copy_non_overlapping(raw_data(bad_par[par_off:]), &oos_par[0], size_of(oos_par))
		_, _, _, _, ok_par := engine._mesh_artifact_parse(bad_par)
		_, sok_par := engine._mesh_artifact_parse_skin(bad_par, base_hdr)
		testing.expect(t, !ok_par && !sok_par, "out-of-range parent index must fail validation")

		// 6. Mismatched NUL count in joint names blob must fail.
		bad_names := make([]u8, len(blob))
		defer delete(bad_names)
		copy(bad_names, blob)
		one_nul := "Hips_Spinx\x00"
		mem.copy_non_overlapping(raw_data(bad_names[names_off:]), raw_data(one_nul), len(one_nul))
		_, _, _, _, ok_names := engine._mesh_artifact_parse(bad_names)
		_, sok_names := engine._mesh_artifact_parse_skin(bad_names, base_hdr)
		testing.expect(t, !ok_names && !sok_names, "mismatched NUL count in joint names must fail validation")
	}

	testing.expectf(t, len(track.allocation_map) == 0, "expected 0 leaks in RIGMESH3 parse test, got %d", len(track.allocation_map))
	testing.expectf(t, len(track.bad_free_array) == 0, "expected 0 bad frees in RIGMESH3 parse test, got %d", len(track.bad_free_array))
}

@(test)
test_phase1_rigmesh3_glb_import_and_fk_bind_pose :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Shared bone normalizer & hash checks.
	testing.expect_value(t, engine.mesh_normalize_bone_name("mixamorig:Left_UpLeg", context.temp_allocator), "leftupleg")
	testing.expect_value(t, engine.mesh_normalize_bone_name("DEF-spine.001", context.temp_allocator), "spine001")

	src_dir :: "haati/tests/fixtures/_phase1_rigmesh3"
	glb_path :: src_dir + "/UAL1_Standard.glb"
	_ = os.make_directory(src_dir)
	defer {
		engine.asset_db_shutdown()
		_remove_tree(src_dir)
		_remove_tree("library")
	}

	glb_bytes, rerr := os.read_entire_file("core_components/essentials/assets/meshes/characters/UAL1_Standard.glb", context.temp_allocator)
	testing.expect(t, rerr == nil && len(glb_bytes) > 0, "UAL1_Standard.glb fixture must exist")
	if rerr != nil do return
	testing.expect(t, os.write_entire_file(glb_path, glb_bytes) == nil)

	asset_pipeline.asset_pipeline_init()
	engine.asset_db_init(src_dir)
	testing.expect(t, asset_pipeline.asset_pipeline_import_asset(glb_path), "UAL1_Standard.glb import at scale=1 must succeed")

	uid, gok := engine.asset_db_get_guid(glb_path)
	testing.expect(t, gok, "imported UAL1_Standard.glb must have GUID")
	guid := engine.Asset_GUID(uid)

	// Verify raw artifact starts with RIGMESH3 magic.
	art_path := engine._artifact_path(uid)
	defer delete(art_path)
	art_blob, aerr := os.read_entire_file(art_path, context.temp_allocator)
	testing.expect(t, aerr == nil && len(art_blob) >= size_of(engine.Mesh_Artifact_Header))
	if aerr == nil && len(art_blob) >= 8 {
		testing.expect_value(t, string(art_blob[0:8]), engine.MESH_ARTIFACT_MAGIC)
	}

	// Headless load + explicit persistent allocator leak check for mesh_load_skeleton.
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	{
		track_alloc := mem.tracking_allocator(&track)
		jn_own, ib_own, sk_own, ok_own := engine.mesh_load_skeleton(guid, 0, track_alloc)
		testing.expect(t, ok_own && len(jn_own) > 0, "persistent mesh_load_skeleton must succeed")
		for n in jn_own do delete(n, track_alloc)
		delete(jn_own, track_alloc)
		delete(ib_own, track_alloc)
		engine.skeleton_data_destroy(&sk_own, track_alloc)
	}
	testing.expectf(t, len(track.allocation_map) == 0, "expected 0 leaks from mesh_load_skeleton/skeleton_data_destroy, got %d", len(track.allocation_map))
	testing.expectf(t, len(track.bad_free_array) == 0, "expected 0 bad frees from mesh_load_skeleton, got %d", len(track.bad_free_array))

	// Temp-allocated skeleton verification at scale = 1.0.
	jn1, ib1, sk1, ok1 := engine.mesh_load_skeleton(guid, 0, context.temp_allocator)
	testing.expect(t, ok1 && len(jn1) > 10, "UAL1_Standard must carry full humanoid skeleton")
	j_cnt := len(jn1)
	testing.expect_value(t, len(ib1), j_cnt)
	testing.expect_value(t, len(sk1.parent_indices), j_cnt)
	testing.expect_value(t, len(sk1.topo_order), j_cnt)
	testing.expect_value(t, len(sk1.rest_local_pos), j_cnt)
	testing.expect_value(t, len(sk1.rest_local_rot), j_cnt)
	testing.expect_value(t, len(sk1.rest_local_scale), j_cnt)
	testing.expect_value(t, len(sk1.joint_name_hashes), j_cnt)
	testing.expect_value(t, len(sk1.joint_norm_hashes), j_cnt)

	rank1 := make([]int, j_cnt, context.temp_allocator)
	for pos in 0 ..< j_cnt {
		rank1[sk1.topo_order[pos]] = pos
	}
	for i in 0 ..< j_cnt {
		testing.expect_value(t, sk1.joint_name_hashes[i], engine.mesh_hash_lower_fnv1a64(jn1[i]))
		testing.expect_value(t, sk1.joint_norm_hashes[i], engine.mesh_hash_fnv1a64(engine.mesh_normalize_bone_name(jn1[i], context.temp_allocator)))
		if p := int(sk1.parent_indices[i]); p >= 0 {
			testing.expect(t, rank1[p] < rank1[i], "parent joint must precede child in topo_order")
		}
	}

	fk1 := make([]matrix[4, 4]f32, j_cnt, context.temp_allocator)
	max_bind_err_1x: f32 = 0
	for ji_u16 in sk1.topo_order {
		ji := int(ji_u16)
		p := int(sk1.parent_indices[ji])
		local_m := engine.trs_matrix(sk1.rest_local_pos[ji], sk1.rest_local_rot[ji], sk1.rest_local_scale[ji])
		fk1[ji] = (fk1[p] * local_m) if p >= 0 else local_m
		err := _mat4_max_abs_diff(fk1[ji] * ib1[ji], linalg.MATRIX4F32_IDENTITY)
		if err > max_bind_err_1x do max_bind_err_1x = err
	}
	testing.expectf(t, max_bind_err_1x < 1e-2, "scale=1.0 FK * inverse_bind must match identity, max_err=%.6f", max_bind_err_1x)

	// Re-import at import scale = 2.0 and verify S_u * M * S_u^{-1} scales FK world positions 2x cleanly.
	cfg, sok_cfg := engine.asset_pipeline_get_settings(glb_path, context.temp_allocator)
	testing.expect(t, sok_cfg && cfg.data != nil)
	if ms_val, is_ms := cfg.(engine.MeshSettings); is_ms {
		ms := ms_val
		ms.scale = 2.0
		testing.expect(t, asset_pipeline.asset_pipeline_save_settings(glb_path, ms), "saving scale=2.0 MeshSettings must succeed")
		engine.asset_pipeline_meta_cache_evict(glb_path)
		testing.expect(t, asset_pipeline.asset_pipeline_reimport(glb_path), "reimport UAL1_Standard.glb at scale=2.0 must succeed")
	}

	jn2, ib2, sk2, ok2 := engine.mesh_load_skeleton(guid, 0, context.temp_allocator)
	testing.expect(t, ok2 && len(jn2) == j_cnt, "scale=2.0 skeleton joint count must match")
	fk2 := make([]matrix[4, 4]f32, j_cnt, context.temp_allocator)
	max_bind_err_2x: f32 = 0
	max_scale_pos_err: f32 = 0
	for ji_u16 in sk2.topo_order {
		ji := int(ji_u16)
		p := int(sk2.parent_indices[ji])
		local_m := engine.trs_matrix(sk2.rest_local_pos[ji], sk2.rest_local_rot[ji], sk2.rest_local_scale[ji])
		fk2[ji] = (fk2[p] * local_m) if p >= 0 else local_m
		err := _mat4_max_abs_diff(fk2[ji] * ib2[ji], linalg.MATRIX4F32_IDENTITY)
		if err > max_bind_err_2x do max_bind_err_2x = err
		pos_diff := linalg.length(fk2[ji][3].xyz - fk1[ji][3].xyz * 2.0)
		if pos_diff > max_scale_pos_err do max_scale_pos_err = pos_diff
	}
	testing.expectf(t, max_bind_err_2x < 1e-2, "scale=2.0 FK * inverse_bind must match identity, max_err=%.6f", max_bind_err_2x)
	testing.expectf(t, max_scale_pos_err < 1e-3, "scale=2.0 FK world translations must equal 2x scale=1.0, max_err=%.6f", max_scale_pos_err)
}

@(test)
test_phase1_skinned_submit_palette_bounds_and_cull_sort :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	tc := test_ctx_begin("")
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	owner := engine.transform_new("SkinnedSubmitActor")
	_, comp_ptr := engine.transform_add_comp(owner, .SkinnedMeshRenderer)
	smr := cast(^engine.SkinnedMeshRenderer)comp_ptr
	testing.expect(t, smr != nil, "SkinnedMeshRenderer component must attach")
	if smr == nil do return

	testing.expect_value(t, smr.posed_frame, max(u64))
	testing.expect_value(t, smr.external_palette_frame, max(u64))

	synth_mesh := engine.Mesh{
		aabb_min      = {-0.5, 0.0, -0.5},
		aabb_max      = {0.5, 2.0, 0.5},
		inverse_binds = make([]matrix[4, 4]f32, 2, context.temp_allocator),
		joint_names   = []string{"Hips", "Spine"},
	}
	synth_mesh.inverse_binds[0] = linalg.MATRIX4F32_IDENTITY
	synth_mesh.inverse_binds[1] = linalg.MATRIX4F32_IDENTITY

	palette := [2]matrix[4, 4]f32{
		engine.trs_matrix({10, 0, -5}, {0, 0, 0, 1}, {1, 1, 1}),
		engine.trs_matrix({10, 1, -5}, {0, 0, 0, 1}, {1, 1, 1}),
	}
	test_guid := engine.Asset_GUID{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
	testing.expect(t, engine.skinned_mesh_submit_palette(smr, &synth_mesh, test_guid, 0, palette[:]), "skinned_mesh_submit_palette must succeed headlessly")
	testing.expect(t, smr.posed_ok, "posed_ok must be true after submit")
	testing.expect_value(t, smr.posed_frame, gfx.frame_index)
	testing.expect_value(t, smr.external_palette_frame, gfx.frame_index)
	testing.expect(t, abs(smr.posed_min.x - 9.5) < 1e-4 && abs(smr.posed_max.x - 10.5) < 1e-4, "submitted world bounds X must match translated AABB")
	testing.expect(t, abs(smr.posed_min.z - (-5.5)) < 1e-4 && abs(smr.posed_max.z - (-4.5)) < 1e-4, "submitted world bounds Z must match translated AABB")
	// Repeat identical palette call preserves state cleanly.
	testing.expect(t, engine.skinned_mesh_submit_palette(smr, &synth_mesh, test_guid, 0, palette[:]), "repeat identical palette submit must succeed")

	// Frustum cull on skinned Draw_Mesh using has_world_bounds + identity model.
	v_mat := linalg.matrix4_look_at_f32([3]f32{0, 0, 0}, [3]f32{0, 0, -1}, [3]f32{0, 1, 0})
	p_mat := linalg.matrix4_perspective_f32(math.to_radians(f32(60.0)), 16.0 / 9.0, 0.1, 100.0)
	rv := engine.render_view_make(v_mat, p_mat, 1280, 720, ~u32(0))
	testing.expect(t, rv.has_frustum, "perspective render_view_make must produce valid frustum")

	dummy_gpu: gfx.Mesh
	in_cmd := engine.Render_Command{
		owner = owner,
		variant = engine.Draw_Mesh{
			mesh             = test_guid,
			model            = linalg.MATRIX4F32_IDENTITY,
			skinned          = &dummy_gpu,
			has_world_bounds = true,
			world_bounds_min = {-1, -1, -11},
			world_bounds_max = {1, 1, -9},
		},
	}
	out_cmd := engine.Render_Command{
		owner = owner,
		variant = engine.Draw_Mesh{
			mesh             = test_guid,
			model            = linalg.MATRIX4F32_IDENTITY,
			skinned          = &dummy_gpu,
			has_world_bounds = true,
			world_bounds_min = {-1, -1, 9},
			world_bounds_max = {1, 1, 11},
		},
	}
	in_list := [2]engine.Render_Command{in_cmd, out_cmd}
	filtered := make([dynamic]engine.Render_Command, 0, 2, context.temp_allocator)
	engine.render_filter_probe_commands(rv, in_list[:], &filtered)
	testing.expect_value(t, len(filtered), 1)
	if len(filtered) == 1 {
		dm := filtered[0].variant.(engine.Draw_Mesh)
		testing.expect(t, dm.world_bounds_max.z < 0, "only in-frustum skinned character must survive probe filter")
	}

	// Sort skinned Draw_Mesh commands by world_bounds center distance (not identity origin {0,0,0}).
	mat_guid := engine.Asset_GUID{9, 9, 9, 9, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1}
	mats := []engine.Asset_GUID{mat_guid}
	far_cmd := engine.Render_Command{
		owner = owner,
		variant = engine.Draw_Mesh{
			mesh             = test_guid,
			materials        = mats,
			model            = linalg.MATRIX4F32_IDENTITY,
			skinned          = &dummy_gpu,
			has_world_bounds = true,
			world_bounds_min = {-1, -1, -21},
			world_bounds_max = {1, 1, -19},
		},
	}
	near_cmd := engine.Render_Command{
		owner = owner,
		variant = engine.Draw_Mesh{
			mesh             = test_guid,
			materials        = mats,
			model            = linalg.MATRIX4F32_IDENTITY,
			skinned          = &dummy_gpu,
			has_world_bounds = true,
			world_bounds_min = {-1, -1, -5},
			world_bounds_max = {1, 1, -3},
		},
	}
	sort_cmds := [2]engine.Render_Command{far_cmd, near_cmd}
	engine.render_sort_commands(sort_cmds[:], [3]f32{0, 0, 0})
	first_dm := sort_cmds[0].variant.(engine.Draw_Mesh)
	testing.expect(t, first_dm.world_bounds_max.z > -5.0, fmt.tprintf("nearer skinned mesh (z=-4) must sort before farther mesh (z=-20), got max.z=%.2f", first_dm.world_bounds_max.z))
}

@(test)
test_phase1_skin_shader_palette_offset_baked :: proc(t: ^testing.T) {
	msl_bytes, err := os.read_entire_file("haati/engine/gfx/shaders/compiled/skin.comp.msl", context.temp_allocator)
	testing.expect(t, err == nil, "compiled skin.comp.msl must exist")
	if err == nil {
		testing.expect(t, strings.contains(string(msl_bytes), "palette_offset"), "skin.comp.msl must contain batched palette_offset parameter")
	}
}
