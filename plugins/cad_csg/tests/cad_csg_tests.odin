package cad_csg_tests

import "core:math"
import "core:math/linalg"
import "core:testing"
import "haati:engine"
import gfx "haati:engine/gfx"
import common "haati:tests/common"
import cad_csg "haati:packages/cad_csg"
import cad_ed "haati:packages/cad_csg/editor"
import physics3d "haati:packages/physics3d"
import sdf "haati:packages/physics_sdf"

@(test)
cad_csg_small_radius_high_jaggedness_blast_no_plank_or_cube_loss_test :: proc(t: ^testing.T) {
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer common.teardown(tc)

	cube, c_ok := cad_csg.csg_make_primitive_convex(.Box, {0, 4.0, 0}, {8.0, 8.0, 8.0})
	testing.expect(t, c_ok, "8m x 8m x 8m cube should build")
	hulls := make([dynamic]cad_csg.CSG_Convex, 0, 64)
	append(&hulls, cube)
	defer {
		for &h in hulls do cad_csg.convex_destroy(&h)
		delete(hulls)
	}

	blast_pts := [6][3]f32{
		{ 0.0, 4.0, 4.00},
		{ 1.2, 4.0, 4.24}, // 1cm grazing hit on +Z face
		{-1.2, 3.5, 4.23}, // 2cm grazing hit on +Z face
		{ 0.0, 7.99, 4.00},
		{ 2.5, 5.0, 4.00},
		{-2.5, 2.5, 4.00},
	}

	for pt, i in blast_pts {
		cutter, b_ok := cad_csg.csg_make_blast_convex(pt, 0.25, u32(i + 1) * 997, 0.35)
		testing.expect(t, b_ok, "Small-radius (0.25m) high-jaggedness (0.35) blast polyhedron must always build")
		if b_ok {
			cad_csg.convex_list_subtract(&hulls, cutter)
			cad_csg.convex_destroy(&cutter)
		}
	}

	testing.expect(t, len(hulls) > 1, "Small blasts on the +Z face must carve craters into the 8x8 cube")

	lo := [3]f32{max(f32), max(f32), max(f32)}
	hi := [3]f32{-max(f32), -max(f32), -max(f32)}
	total_vol: f32 = 0
	for h in hulls {
		lo.x = min(lo.x, h.aabb_min.x); lo.y = min(lo.y, h.aabb_min.y); lo.z = min(lo.z, h.aabb_min.z)
		hi.x = max(hi.x, h.aabb_max.x); hi.y = max(hi.y, h.aabb_max.y); hi.z = max(hi.z, h.aabb_max.z)
		ext := h.aabb_max - h.aabb_min
		total_vol += ext.x * ext.y * ext.z
	}
	testing.expect(t, lo.x <= -3.95 && hi.x >= 3.95 && lo.y <= 0.05 && hi.y >= 7.95 && lo.z <= -3.95 && hi.z >= 3.95, "8x8x8 outer bounds must remain intact after small surface blasts")
	testing.expect(t, total_vol >= 8.0 * 8.0 * 8.0 * 0.95, "Small 0.25m surface blasts must never rip 8m planks through the cube or delete large volume")
}

@(test)
test_csg_raycast_world_after_brush_removal_without_recompile :: proc(t: ^testing.T) {
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer common.teardown(tc)
	defer cad_ed.release_cad_mode_memory_cache()

	tH := engine.transform_new("CSG_Raycast_Stale_Test", {})
	_, comp := engine.transform_add_comp(tH, .CSGVolume)
	vol := cast(^cad_csg.CSGVolume)comp
	testing.expect(t, vol != nil, "CSGVolume should be added")
	if vol == nil do return

	_ = cad_csg.csg_volume_add_brush(vol, "Base", .Add, .Box, {0, 1.0, 0}, {4.0, 2.0, 4.0})
	_ = cad_csg.csg_volume_add_brush(vol, "Top",  .Add, .Box, {0, 3.0, 0}, {2.0, 2.0, 2.0})
	cad_csg.csg_volume_rebuild(vol)
	testing.expect(t, vol.compiled && len(vol.brush_aabbs) == 2 && len(vol.brushes) == 2, "Volume should compile with 2 brush_aabbs")

	// Simulate an Inspector element removal that shrinks vol.brushes before vol.compiled is invalidated.
	last := pop(&vol.brushes)
	if len(last.name) > 0 do delete(last.name)
	if last.profile_points != nil do delete(last.profile_points)
	testing.expect(t, vol.compiled && len(vol.brush_aabbs) == 2 && len(vol.brushes) == 1, "Pre-condition: stale brush_aabbs mismatch")

	ray := engine.Ray{origin = {0, 10.0, 0}, direction = {0, -1.0, 0}}
	_, _, _, hit_vol, hit_b_idx, hit_ok := cad_csg.csg_raycast_world(ray)
	testing.expect(t, hit_ok && hit_vol == vol, "csg_raycast_world should rebuild safely and hit remaining brush")
	testing.expect(t, len(vol.brush_aabbs) == len(vol.brushes), "brush_aabbs must resync with brushes")
	testing.expect(t, hit_b_idx >= 0 && hit_b_idx < len(vol.brushes), "hit_brush_idx must be in bounds of vol.brushes")
}

@(test)
test_csg_frustum_cull_and_chunk_upload_skips_redundant_unified_mesh :: proc(t: ^testing.T) {
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer common.teardown(tc)
	defer cad_ed.release_cad_mode_memory_cache()

	cad_csg.csg_render_collector_init()

	near_h := cad_ed.spawn_separate_csg_primitive_volume(.Box, {2.0, 2.0, 2.0}, {0, 0, -10.0})
	behind_h := cad_ed.spawn_separate_csg_primitive_volume(.Box, {2.0, 2.0, 2.0}, {0, 0, 50.0})
	_, vol_near := engine.transform_get_comp(near_h, cad_csg.CSGVolume)
	_, vol_behind := engine.transform_get_comp(behind_h, cad_csg.CSGVolume)
	testing.expect(t, vol_near != nil && vol_behind != nil, "both CSG volumes must spawn")
	if vol_near == nil || vol_behind == nil do return

	cad_csg.csg_volume_upload_gpu_now(vol_near)
	cad_csg.csg_volume_upload_gpu_now(vol_behind)

	testing.expect(t, !engine.mesh_is_cached(vol_near.mesh_guid), "healthy per-chunk upload should skip duplicate unified vol.mesh_guid upload")
	near_chunk_cached := false
	for _, ch in vol_near.chunks {
		if ch != nil && len(ch.indices) > 0 && engine.mesh_is_cached(ch.chunk_mesh_guid) {
			near_chunk_cached = true
		}
	}
	testing.expect(t, near_chunk_cached, "at least one CSG chunk mesh must be cached")

	view_m := linalg.matrix4_look_at_f32([3]f32{0, 0, 0}, [3]f32{0, 0, -1}, [3]f32{0, 1, 0})
	proj_m := gfx.matrix4_perspective_z01(math.to_radians(f32(60.0)), 1.0, 0.1, 100.0)
	view := engine.render_view_make(view_m, proj_m, 800, 800, engine.RENDER_LAYER_ALL, .Game)

	cmds := make([dynamic]engine.Render_Command, 0, 16, context.temp_allocator)
	engine.render_collect_commands(view, &cmds, meshes = false, canvases = false)

	saw_near := false
	saw_behind := false
	for c in cmds {
		if c.owner == near_h do saw_near = true
		if c.owner == behind_h do saw_behind = true
	}
	testing.expect(t, saw_near, "in-frustum CSG volume must emit chunk draw commands")
	testing.expect(t, !saw_behind, "behind-camera CSG volume chunk must be frustum-culled")
}

@(test)
test_csg_watertight_manifold_no_missing_corner_triangles :: proc(t: ^testing.T) {
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer common.teardown(tc)
	defer cad_ed.release_cad_mode_memory_cache()

	_count_open_edges :: proc(vol: ^cad_csg.CSGVolume) -> (tri_cnt: int, open_edges: int) {
		Q_Pt :: [3]i32
		Edge :: struct { a, b: Q_Pt }
		q :: #force_inline proc(p: [3]f32) -> Q_Pt {
			return {i32(math.round(p.x * 1000.0)), i32(math.round(p.y * 1000.0)), i32(math.round(p.z * 1000.0))}
		}
		edge_counts := make(map[Edge]int, 512, context.temp_allocator)
		for _, ch in vol.chunks {
			if ch == nil || len(ch.indices) < 3 do continue
			for i := 0; i + 2 < len(ch.indices); i += 3 {
				tri_cnt += 1
				p0 := q(ch.verts[ch.indices[i]].position)
				p1 := q(ch.verts[ch.indices[i + 1]].position)
				p2 := q(ch.verts[ch.indices[i + 2]].position)
				for e in ([3]Edge{{p0, p1}, {p1, p2}, {p2, p0}}) {
					edge_counts[e] += 1
				}
			}
		}
		for e, c in edge_counts {
			rev := Edge{e.b, e.a}
			rc := edge_counts[rev]
			if rc != c {
				open_edges += abs(c - rc)
			}
		}
		return tri_cnt, open_edges
	}

	slab_h := cad_ed.spawn_separate_csg_primitive_volume(.Box, {20.0, 2.0, 20.0}, {0, -1.0, 0})
	_, slab_vol := engine.transform_get_comp(slab_h, cad_csg.CSGVolume)
	testing.expect(t, slab_vol != nil, "slab CSGVolume must spawn")
	if slab_vol != nil {
		tris, open := _count_open_edges(slab_vol)
		testing.expectf(t, tris >= 12 && open == 0, "multi-chunk slab must be watertight manifold (tris=%d open=%d)", tris, open)
	}

	room_h := cad_ed.spawn_separate_csg_primitive_volume(.Box, {8.0, 4.0, 8.0}, {0, 2.0, 0})
	_, room_vol := engine.transform_get_comp(room_h, cad_csg.CSGVolume)
	if room_vol != nil {
		_ = cad_csg.csg_volume_add_brush(room_vol, "Inner_Hollow", .Subtract, .Box, {0, 0, 0}, {6.8, 3.0, 6.8})
		_ = cad_csg.csg_volume_add_brush(room_vol, "Door_Cut", .Subtract, .Box, {0, -0.3, 3.6}, {2.2, 2.4, 2.0})
		cad_csg.csg_volume_rebuild(room_vol)
		tris, open := _count_open_edges(room_vol)
		testing.expectf(t, tris > 24 && open == 0, "carved room with T-junctions must have zero corner holes (tris=%d open=%d)", tris, open)
	}

	blk_h := cad_ed.spawn_separate_csg_primitive_volume(.Box, {4.0, 4.0, 4.0}, {12.0, 2.0, 0})
	_, blk_vol := engine.transform_get_comp(blk_h, cad_csg.CSGVolume)
	if blk_vol != nil {
		_ = cad_csg.csg_volume_add_brush(blk_vol, "Cyl_Cut", .Subtract, .Cylinder, {1.5, 0, 1.5}, {2.5, 5.0, 2.5}, yaw_deg = 25.0)
		cad_csg.csg_volume_rebuild(blk_vol)
		tris, open := _count_open_edges(blk_vol)
		testing.expectf(t, tris > 12 && open == 0, "diagonal cylinder subtract must remain watertight (tris=%d open=%d)", tris, open)
	}
}

@(test)
test_sliced_csg_volume_keeps_exact_convex_and_rests_flat :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer common.teardown(tc)
	defer cad_ed.release_cad_mode_memory_cache()
	defer physics3d.physics_shutdown()

	sw := physics3d.physics_world_sdf()
	testing.expect(t, sw != nil, "physics_world_sdf must initialize")
	if sw == nil do return
	_ = sdf.sdf_add_plane(sw, {0, 1, 0}, 0.0)

	check_body_exact_convex :: proc(t: ^testing.T, sw: ^sdf.SDF_World, vol: ^cad_csg.CSGVolume, label: string) -> u32 {
		testing.expectf(t, physics3d.is_body_valid(vol.dynamic_body), "%s must have valid dynamic_body", label)
		if !physics3d.is_body_valid(vol.dynamic_body) do return sdf.SDF_INVALID_BODY
		sid := physics3d.body_id_to_sdf(vol.dynamic_body)
		b := &sw.bodies[sid]
		if b.shape.kind == .CSG_Convex {
			testing.expect(t, b.shape.convex != nil && len(b.shape.convex.planes) >= 4, "CSG_Convex proxy must have >= 4 planes")
		} else if b.shape.kind == .Compound && b.shape.compound != nil {
			testing.expectf(t, !b.shape.compound.is_cube_array, "%s must NOT downgrade to coarse Cube_Array on clean slice", label)
			has_convex := false
			for &sub in b.shape.compound.subs {
				if sub.shape.kind == .CSG_Convex do has_convex = true
				if sub.shape.kind == .Box {
					testing.expectf(t, sub.shape.radius <= 0.001, "%s must NOT use rolling mini-ball bevel radius=%v", label, sub.shape.radius)
				}
			}
			testing.expectf(t, has_convex, "%s compound must contain exact CSG_Convex collider", label)
		} else if b.shape.kind == .Box {
			testing.expectf(t, false, "%s regressed to Box fallback instead of CSG_Convex (radius=%v)", label, b.shape.radius)
		} else {
			testing.expectf(t, false, "%s unexpected shape kind=%v (expected CSG_Convex)", label, b.shape.kind)
		}
		return sid
	}

	// Exercise BOTH a large 1.0m block AND a small 0.36m block (which used to downgrade to tier==1 mini-ball!)
	sizes := [2]f32{1.0, 0.36}
	xs    := [2]f32{-3.0, 3.0}
	sids  := make([dynamic]u32, 0, 4)
	defer delete(sids)

	for i in 0 ..< 2 {
		sz := sizes[i]
		px := xs[i]
		th := cad_ed.spawn_separate_csg_primitive_volume(.Box, {sz, sz, sz}, {px, sz * 0.5 + 0.05, 0})
		_, vol := engine.transform_get_comp(th, cad_csg.CSGVolume)
		testing.expect(t, vol != nil, "CSGVolume must spawn")
		if vol == nil do continue
		vol.is_dynamic_rigidbody = true
		cad_csg.csg_volume_rebuild(vol)
		cad_csg.csg_volume_sync_colliders_only(vol)

		spawned := make([dynamic]engine.Transform_Handle, 0, 2, context.temp_allocator)
		cnt := cad_csg.csg_volume_clip_by_plane(vol, {0, 1, 0}, 0.0, .Split_Both, 0.01, out_spawned = &spawned)
		testing.expectf(t, cnt > 0 && len(spawned) == 1, "Split_Both must cleave dynamic CSG box into 2 halves (cnt=%d)", cnt)
		if len(spawned) == 1 {
			_, vol_back := engine.transform_get_comp(th, cad_csg.CSGVolume)
			_, vol_top  := engine.transform_get_comp(spawned[0], cad_csg.CSGVolume)
			testing.expect(t, vol_back != nil && vol_top != nil, "Both halves must carry CSGVolume")
			if vol_back != nil && vol_top != nil {
				sb := check_body_exact_convex(t, sw, vol_back, "CSG Back")
				sf := check_body_exact_convex(t, sw, vol_top, "CSG Front")
				if sdf.sdf_body_is_valid(sw, sb) do append(&sids, sb)
				if sdf.sdf_body_is_valid(sw, sf) do append(&sids, sf)
			}
		}
	}

	testing.expect(t, len(sids) == 4, "All 4 sliced halves must have active SDF dynamic bodies")
	for _ in 0 ..< 120 {
		sdf.sdf_world_step(sw, 1.0 / 60.0)
		free_all(context.temp_allocator)
	}
	for sid, idx in sids {
		b := sw.bodies[sid]
		testing.expectf(t, !math.is_nan(b.pos.y) && b.pos.y >= 0.04,
			"Sliced CSG half[%d] sid=%d must stay resting on/above floor y=0 (pos=%v)", idx, sid, b.pos)
		testing.expectf(t, linalg.length(b.ang_vel) < 0.5,
			"Sliced CSG half must settle flat without rolling away like a ball (ang_vel=%v)", b.ang_vel)
	}
}

@(test)
test_sliced_hybrid_analytic_prims_partitions_untouched_and_csg_cut_zone :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer common.teardown(tc)
	defer cad_ed.release_cad_mode_memory_cache()
	defer physics3d.physics_shutdown()

	sw := physics3d.physics_world_sdf()
	testing.expect(t, sw != nil, "physics_world_sdf must initialize")
	if sw == nil do return

	th := engine.transform_new("Hybrid_MultiPrim_Test", {})
	engine.transform_set_world_position(th, {0, 2.0, 0})
	_, comp := engine.transform_add_comp(th, .CSGVolume)
	vol := cast(^cad_csg.CSGVolume)comp
	testing.expect(t, vol != nil, "CSGVolume must be added")
	if vol == nil do return

	vol.is_dynamic_rigidbody = true
	_ = cad_csg.csg_volume_add_brush(vol, "Body", .Add, .Box, {0, 0, 0}, {4.0, 1.0, 1.0})
	// Simulate high-detail/curved untouched left & right ends + straddling middle primitive
	append(&vol.analytic_prims,
		cad_csg.CSG_Analytic_Prim{kind = .Sphere, local_pos = {-1.4, 0, 0}, local_rot = {0, 0, 0, 1}, radius = 0.45},
		cad_csg.CSG_Analytic_Prim{kind = .Box,    local_pos = { 0.0, 0, 0}, local_rot = {0, 0, 0, 1}, half_extents = {0.4, 0.4, 0.4}},
		cad_csg.CSG_Analytic_Prim{kind = .Sphere, local_pos = { 1.4, 0, 0}, local_rot = {0, 0, 0, 1}, radius = 0.45},
	)
	cad_csg.csg_volume_rebuild(vol)
	cad_csg.csg_volume_sync_colliders_only(vol)

	spawned := make([dynamic]engine.Transform_Handle, 0, 2, context.temp_allocator)
	cnt := cad_csg.csg_volume_clip_by_plane(vol, {1, 0, 0}, 0.0, .Split_Both, 0.01, out_spawned = &spawned)
	testing.expect(t, cnt > 0 && len(spawned) == 1, "Slicing multi-primitive CSGVolume must split into 2 halves")
	if len(spawned) != 1 do return

	_, vol_front := engine.transform_get_comp(spawned[0], cad_csg.CSGVolume)
	testing.expect(t, vol.has_been_sliced && vol_front != nil && vol_front.has_been_sliced,
		"Both sliced halves must mark has_been_sliced")
	if vol_front == nil do return

	testing.expectf(t, len(vol.analytic_prims) == 1 && vol.analytic_prims[0].kind == .Sphere,
		"Back half must retain untouched left Sphere primitive (got %d)", len(vol.analytic_prims))
	testing.expectf(t, len(vol_front.analytic_prims) == 1 && vol_front.analytic_prims[0].kind == .Sphere,
		"Front half must retain untouched right Sphere primitive (got %d)", len(vol_front.analytic_prims))

	verify_hybrid_body :: proc(t: ^testing.T, sw: ^sdf.SDF_World, v: ^cad_csg.CSGVolume, side: string) {
		testing.expectf(t, physics3d.is_body_valid(v.dynamic_body), "%s hybrid body must be valid", side)
		if !physics3d.is_body_valid(v.dynamic_body) do return
		b := &sw.bodies[physics3d.body_id_to_sdf(v.dynamic_body)]
		testing.expectf(t, b.shape.kind == .Compound && b.shape.compound != nil,
			"%s hybrid collider must be Compound (Primitives + CSG_Convex)", side)
		if b.shape.compound == nil do return
		saw_sphere, saw_convex := false, false
		for &sub in b.shape.compound.subs {
			if sub.shape.kind == .Sphere do saw_sphere = true
			if sub.shape.kind == .CSG_Convex do saw_convex = true
		}
		testing.expectf(t, saw_sphere && saw_convex,
			"%s hybrid compound must combine untouched O(1) Sphere AND sliced CSG_Convex cut zone", side)
	}
	verify_hybrid_body(t, sw, vol, "Back")
	verify_hybrid_body(t, sw, vol_front, "Front")
}

@(test)
test_sliced_faker_mesh_builds_exact_convex_with_cut_plane_vertices :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer common.teardown(tc)
	defer cad_ed.release_cad_mode_memory_cache()
	defer physics3d.physics_shutdown()

	sw := physics3d.physics_world_sdf()
	testing.expect(t, sw != nil, "physics_world_sdf must initialize")
	if sw == nil do return
	_ = sdf.sdf_add_plane(sw, {0, 1, 0}, 0.0)

	// Build a watertight 1m x 1m x 1m procedural cube CPU mesh and register it as a Faker Mesh source.
	v_pos := [8][3]f32{
		{-0.5, -0.5, -0.5}, { 0.5, -0.5, -0.5}, { 0.5,  0.5, -0.5}, {-0.5,  0.5, -0.5},
		{-0.5, -0.5,  0.5}, { 0.5, -0.5,  0.5}, { 0.5,  0.5,  0.5}, {-0.5,  0.5,  0.5},
	}
	verts: [8]gfx.Vertex
	for p, i in v_pos {
		verts[i] = gfx.Vertex{position = p, normal = linalg.normalize0(p), color = {1, 1, 1, 1}}
	}
	inds := [36]u32{
		0, 2, 1, 0, 3, 2, // -Z
		4, 5, 6, 4, 6, 7, // +Z
		0, 1, 5, 0, 5, 4, // -Y
		2, 3, 7, 2, 7, 6, // +Y
		0, 4, 7, 0, 7, 3, // -X
		1, 2, 6, 1, 6, 5, // +X
	}
	mesh_guid := engine.Asset_GUID{0xAA, 0xBB, 0xCC, 0xDD, 0x01, 0x02, 0x03, 0x04, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88}
	_, up_ok := engine.mesh_upsert_procedural(mesh_guid, verts[:], inds[:], keep_cpu_buffers = true, mark_sdf_dirty = false)
	testing.expect(t, up_ok, "Procedural cube CPU mesh upsert must succeed")
	defer engine.mesh_remove_procedural(mesh_guid, mark_sdf_dirty = false)

	bm := cad_csg.csg_get_or_bake_faker_mesh_sdf(mesh_guid)
	testing.expect(t, bm != nil, "Faker mesh brickmap must bake from procedural CPU mesh")
	if bm == nil do return

	th := engine.transform_new("Faker_Slice_Test", {})
	engine.transform_set_world_position(th, {0, 0.75, 0})
	_, comp := engine.transform_add_comp(th, .CSGVolume)
	vol := cast(^cad_csg.CSGVolume)comp
	testing.expect(t, vol != nil, "CSGVolume must be added")
	if vol == nil do return

	vol.is_dynamic_rigidbody = true
	vol.is_faker_mesh = true
	vol.faker_mesh_guid = mesh_guid
	vol.faker_mesh_scale = {1, 1, 1}
	_ = cad_csg.csg_volume_add_brush(vol, "FakerEnv", .Add, .Box, {0, 0, 0}, {1.08, 1.08, 1.08})
	cad_csg.csg_volume_rebuild(vol)
	cad_csg.csg_volume_sync_colliders_only(vol)

	spawned := make([dynamic]engine.Transform_Handle, 0, 2, context.temp_allocator)
	diag := f32(0.70710678)
	cnt := cad_csg.csg_volume_clip_by_plane(vol, {diag, diag, 0.0}, 0.0, .Split_Both, 0.01, out_spawned = &spawned)
	testing.expect(t, cnt > 0 && len(spawned) == 1, "Slicing dynamic .fmesh must produce 2 halves")
	if len(spawned) != 1 do return

	_, vol_front := engine.transform_get_comp(spawned[0], cad_csg.CSGVolume)
	testing.expect(t, vol_front != nil && len(vol.faker_slice_planes) == 1 && len(vol_front.faker_slice_planes) == 1,
		"Both .fmesh halves must carry exact cut plane equations")
	if vol_front == nil do return

	verify_fmesh_convex :: proc(t: ^testing.T, sw: ^sdf.SDF_World, v: ^cad_csg.CSGVolume, side: string) -> u32 {
		testing.expectf(t, physics3d.is_body_valid(v.dynamic_body), "%s .fmesh dynamic_body must be valid", side)
		if !physics3d.is_body_valid(v.dynamic_body) do return sdf.SDF_INVALID_BODY
		sid := physics3d.body_id_to_sdf(v.dynamic_body)
		b := &sw.bodies[sid]
		if b.shape.kind == .CSG_Convex {
			testing.expect(t, b.shape.convex != nil && len(b.shape.convex.planes) >= 5, "Sliced .fmesh CSG_Convex must preserve cut face")
		} else if b.shape.kind == .Compound && b.shape.compound != nil {
			testing.expectf(t, !b.shape.compound.is_cube_array, "%s sliced .fmesh must NOT force coarse Cube_Array", side)
			has_convex := false
			for &sub in b.shape.compound.subs {
				if sub.shape.kind == .CSG_Convex do has_convex = true
			}
			testing.expectf(t, has_convex, "%s sliced .fmesh compound must use CSG_Convex", side)
		} else {
			testing.expectf(t, false, "%s sliced .fmesh must build CSG_Convex (got kind=%v)", side, b.shape.kind)
		}
		return sid
	}

	sb := verify_fmesh_convex(t, sw, vol, "Back")
	sf := verify_fmesh_convex(t, sw, vol_front, "Front")
	for _ in 0 ..< 120 {
		sdf.sdf_world_step(sw, 1.0 / 60.0)
		free_all(context.temp_allocator)
	}
	if sdf.sdf_body_is_valid(sw, sb) {
		testing.expectf(t, !math.is_nan(sw.bodies[sb].pos.y) && sw.bodies[sb].pos.y >= 0.05,
			"Sliced .fmesh Back half must stay atop floor (y=%.4f)", sw.bodies[sb].pos.y)
	}
	if sdf.sdf_body_is_valid(sw, sf) {
		testing.expectf(t, !math.is_nan(sw.bodies[sf].pos.y) && sw.bodies[sf].pos.y >= 0.05,
			"Sliced .fmesh Front half must stay atop floor (y=%.4f)", sw.bodies[sf].pos.y)
	}
}
