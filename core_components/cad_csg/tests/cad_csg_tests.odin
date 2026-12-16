package cad_csg_tests

import "core:math"
import "core:math/linalg"
import "core:testing"
import "haati:engine"
import gfx "haati:engine/gfx"
import common "haati:tests/common"
import cad_csg "haati:packages/cad_csg"
import cad_ed "haati:packages/cad_csg/editor"
import hooks "haati:editor/plugin_hooks"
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
	testing.expect(t, (.Compiled in vol.runtime_flags) && len(vol.brush_aabbs) == 2 && len(vol.brushes) == 2, "Volume should compile with 2 brush_aabbs")

	// Simulate an Inspector element removal that shrinks vol.brushes before vol.compiled is invalidated.
	last := pop(&vol.brushes)
	if len(last.name) > 0 do delete(last.name)
	if last.profile_points != nil do delete(last.profile_points)
	testing.expect(t, (.Compiled in vol.runtime_flags) && len(vol.brush_aabbs) == 2 && len(vol.brushes) == 1, "Pre-condition: stale brush_aabbs mismatch")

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
		vol.flags += {.Dynamic_Rigidbody}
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

	vol.flags += {.Dynamic_Rigidbody}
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
	testing.expect(t, (.Has_Been_Sliced in vol.flags) && vol_front != nil && (.Has_Been_Sliced in vol_front.flags),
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

	vol.flags += {.Dynamic_Rigidbody}
	vol.kind = .Faker_Mesh
	fk0 := cad_csg.csg_ensure_faker(vol)
	fk0.mesh_guid = mesh_guid
	fk0.mesh_scale = {1, 1, 1}
	_ = cad_csg.csg_volume_add_brush(vol, "FakerEnv", .Add, .Box, {0, 0, 0}, {1.08, 1.08, 1.08})
	cad_csg.csg_volume_rebuild(vol)
	cad_csg.csg_volume_sync_colliders_only(vol)

	spawned := make([dynamic]engine.Transform_Handle, 0, 2, context.temp_allocator)
	diag := f32(0.70710678)
	cnt := cad_csg.csg_volume_clip_by_plane(vol, {diag, diag, 0.0}, 0.0, .Split_Both, 0.01, out_spawned = &spawned)
	testing.expect(t, cnt > 0 && len(spawned) == 1, "Slicing dynamic .fmesh must produce 2 halves")
	if len(spawned) != 1 do return

	_, vol_front := engine.transform_get_comp(spawned[0], cad_csg.CSGVolume)
	testing.expect(t, vol_front != nil && len(cad_csg.csg_faker_slice_planes(vol)) == 1 && len(cad_csg.csg_faker_slice_planes(vol_front)) == 1,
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

// Verifies that arbitrary non-spherical `.fmesh` props are NEVER falsely collapsed into a simple Sphere
// AND that sliced `.fmesh` convex colliders strictly enclose 100% of surviving visual mesh vertices
// (preventing sliced visual corners from clipping into the floor).
@(test)
test_fmesh_wrap_rejects_false_sphere_and_encloses_sliced_visual_vertices :: proc(t: ^testing.T) {
	// 1. Irregular stepped L-prism cloud must NOT pass strict Sphere analytical auto-upgrade
	l_pts := [?] [3]f32{
		{-0.6, -0.5, -0.3}, { 0.6, -0.5, -0.3}, { 0.6, -0.1, -0.3}, {-0.1, -0.1, -0.3}, {-0.1, 0.5, -0.3}, {-0.6, 0.5, -0.3},
		{-0.6, -0.5,  0.3}, { 0.6, -0.5,  0.3}, { 0.6, -0.1,  0.3}, {-0.1, -0.1,  0.3}, {-0.1, 0.5,  0.3}, {-0.6, 0.5,  0.3},
	}
	fit_l, nrms_l, ok_l := cad_csg.csg_fit_analytic_primitive(l_pts[:], -1, 0.0)
	max_err_l := ok_l ? cad_csg.csg_analytic_prim_max_norm_err(fit_l, l_pts[:]) : f32(1e9)
	would_collapse_to_sphere := ok_l && fit_l.kind == .Sphere && nrms_l <= 0.012 && max_err_l <= 0.025
	testing.expectf(t, !would_collapse_to_sphere, "Stepped L-prism must never falsely collapse to a Sphere (kind=%v nrms=%.4f max_err=%.4f)", fit_l.kind, nrms_l, max_err_l)

	// 2. Dense procedural cube mesh wrapped as dynamic `.fmesh` and sliced diagonally:
	//    every surviving visual vertex must sit strictly inside the dynamic collider (zero visual floor clipping!)
	defer free_all(context.temp_allocator)
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer common.teardown(tc)
	defer cad_ed.release_cad_mode_memory_cache()
	defer physics3d.physics_shutdown()

	sw := physics3d.physics_world_sdf()
	testing.expect(t, sw != nil, "SDF world must initialize")
	if sw == nil do return

	// Build a subdivided box mesh (24+ vertices) so vertex containment is exercised across all corners
	verts := make([dynamic]gfx.Vertex, 0, 24, context.temp_allocator)
	inds  := make([dynamic]u32, 0, 36, context.temp_allocator)
	faces := [6][4][3]f32{
		{{-0.5,-0.5, 0.5}, { 0.5,-0.5, 0.5}, { 0.5, 0.5, 0.5}, {-0.5, 0.5, 0.5}},
		{{ 0.5,-0.5,-0.5}, {-0.5,-0.5,-0.5}, {-0.5, 0.5,-0.5}, { 0.5, 0.5,-0.5}},
		{{ 0.5,-0.5, 0.5}, { 0.5,-0.5,-0.5}, { 0.5, 0.5,-0.5}, { 0.5, 0.5, 0.5}},
		{{-0.5,-0.5,-0.5}, {-0.5,-0.5, 0.5}, {-0.5, 0.5, 0.5}, {-0.5, 0.5,-0.5}},
		{{-0.5, 0.5, 0.5}, { 0.5, 0.5, 0.5}, { 0.5, 0.5,-0.5}, {-0.5, 0.5,-0.5}},
		{{-0.5,-0.5,-0.5}, { 0.5,-0.5,-0.5}, { 0.5,-0.5, 0.5}, {-0.5,-0.5, 0.5}},
	}
	for f in faces {
		base := u32(len(verts))
		for p in f do append(&verts, gfx.Vertex{position = p, normal = {0, 1, 0}, color = {1, 1, 1, 1}})
		append(&inds, base, base + 1, base + 2, base, base + 2, base + 3)
	}
	m_guid := engine.Asset_GUID{0xF0, 0xCA, 0x11, 0x02, 0x55, 0xAA, 0x33, 0x11, 0x99, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22}
	engine.mesh_upsert_procedural(m_guid, verts[:], inds[:], keep_cpu_buffers = true, mark_sdf_dirty = false)
	defer engine.mesh_remove_procedural(m_guid, mark_sdf_dirty = false)

	h := engine.transform_new("FMesh_NoClip_Test", {})
	engine.transform_set_world_position(h, {0, 2.0, 0})
	_, vol_ptr := engine.transform_add_comp(h, .CSGVolume)
	vol := cast(^cad_csg.CSGVolume)vol_ptr
	cad_csg.reset_CSGVolume(vol)
	vol.kind = .Faker_Mesh
	fk1 := cad_csg.csg_ensure_faker(vol)
	fk1.mesh_guid  = m_guid
	fk1.mesh_scale = {1, 1, 1}
	vol.flags += {.Dynamic_Rigidbody}
	_ = cad_csg.csg_volume_add_brush(vol, "FakerEnv", .Add, .Box, {0, 0, 0}, {1.06, 1.06, 1.06})
	cad_csg.csg_volume_rebuild(vol)
	cad_csg.csg_volume_sync_colliders_only(vol)

	// Uncut cube .fmesh must NOT be wrapped as a Sphere!
	testing.expect(t, physics3d.is_body_valid(vol.dynamic_body), "Uncut dynamic .fmesh must have valid SDF body")
	if physics3d.is_body_valid(vol.dynamic_body) {
		u_sid := physics3d.body_id_to_sdf(vol.dynamic_body)
		testing.expectf(t, sw.bodies[u_sid].shape.kind != .Sphere, "Uncut cube .fmesh must NOT wrap as a simple Sphere (got %v)", sw.bodies[u_sid].shape.kind)
	}

	spawned := make([dynamic]engine.Transform_Handle, 0, 4, context.temp_allocator)
	diag := f32(0.70710678)
	_ = cad_csg.csg_volume_clip_by_plane(vol, {diag, diag, 0.0}, 0.0, .Split_Both, 0.01, out_spawned = &spawned)
	testing.expect(t, len(spawned) == 1, "Diagonal slice must spawn front piece")
	if len(spawned) != 1 do return

	_, vol_front := engine.transform_get_comp(spawned[0], cad_csg.CSGVolume)
	testing.expect(t, vol_front != nil && physics3d.is_body_valid(vol_front.dynamic_body), "Front sliced .fmesh must have valid dynamic body")
	if vol_front == nil || !physics3d.is_body_valid(vol_front.dynamic_body) do return

	// Every surviving visual corner of `vol_front` must lie inside its physics collider (`sd <= 0.005`)!
	fsid := physics3d.body_id_to_sdf(vol_front.dynamic_body)
	fb := &sw.bodies[fsid]
	outside_cnt := 0
	for v in verts {
		ploc := v.position + cad_csg.csg_faker_offset(vol_front)
		kept := true
		for sp in cad_csg.csg_faker_slice_planes(vol_front) {
			if sp.x * ploc.x + sp.y * ploc.y + sp.z * ploc.z - sp.w > 2e-3 {
				kept = false
				break
			}
		}
		if !kept do continue
		// Transform from Transform-origin local space to body CoM-centered local space
		p_body := ploc - fb.com_local
		sd, _ := sdf.sdf_eval_local(&fb.shape, p_body)
		if sd > 0.006 {
			outside_cnt += 1
		}
	}
	testing.expectf(t, outside_cnt == 0, "Every surviving visual vertex of sliced .fmesh must be enclosed by its SDF collider (outside=%d)", outside_cnt)
}

@(test)
test_r8_dop26_all_eight_octants_distinct_and_unit :: proc(t: ^testing.T) {
	dirs := cad_csg.CSG_DOP26_DIRS
	octant_mask: u8 = 0
	for d, i in dirs {
		len_d := linalg.length(d)
		testing.expectf(t, abs(len_d - 1.0) < 1e-4, "CSG_DOP26_DIRS[%d] must be unit-length (got %.6f)", i, len_d)
		for j in i + 1 ..< len(dirs) {
			dot_ij := linalg.dot(d, dirs[j])
			testing.expectf(t, dot_ij < 0.999, "CSG_DOP26_DIRS[%d] and [%d] must not be duplicates (dot=%.5f)", i, j, dot_ij)
		}
		if abs(d.x) > 0.5 && abs(d.y) > 0.5 && abs(d.z) > 0.5 {
			bit: u8 = (d.x > 0 ? 1 : 0) | (d.y > 0 ? 2 : 0) | (d.z > 0 ? 4 : 0)
			octant_mask |= (u8(1) << bit)
		}
	}
	testing.expectf(t, octant_mask == 0xFF, "CSG_DOP26_DIRS must cover all 8 diagonal octants (mask=0x%02X)", octant_mask)
}

@(test)
test_cad_box_and_spline_commit_auto_ensures_active_scene :: proc(t: ^testing.T) {
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer common.teardown(tc)
	defer cad_ed.release_cad_mode_memory_cache()
	defer cad_ed.deactivate_cad_tool()
	prev_vp_mode := hooks.rig_get_viewport_mode()
	defer hooks.rig_set_viewport_mode(prev_vp_mode)

	// Reproduce empty-viewport boot / rejected-scene state: NO active scene loaded!
	engine.sm_scene_set_active(nil)
	testing.expect(t, engine.sm_scene_get_active() == nil, "Precondition: no active scene")

	// 1. CAD Box commit must auto-create an active untitled scene and spawn a compiled CSGVolume
	cad_ed.activate_cad_tool(.Box_Primitive)
	cad_ed.cad_commit_box_draft({0.0, 0.0}, {4.0, 3.0}, 2.0, .Add, .Box)
	sc := engine.sm_scene_get_active()
	testing.expect(t, sc != nil, "CAD Box commit must auto-create an active untitled scene when none is loaded")
	testing.expect(t, !cad_ed.is_cad_tool_busy(), "CAD Box commit must reset busy/draft state to Idle")

	// Count compiled CSGVolumes and confirm non-empty triangulated chunks + render commands
	box_vols := 0
	box_verts := 0
	it1 := engine.pool_iterator(cad_csg.csg_volumes(engine.ctx_world()))
	for vol, _ in engine.pool_next(&it1) {
		if vol == nil || !vol.enabled do continue
		box_vols += 1
		testing.expect(t, .Compiled in vol.runtime_flags, "Committed CAD Box CSGVolume must be compiled")
		for _, ch in vol.chunks {
			if ch != nil do box_verts += len(ch.verts)
		}
	}
	testing.expectf(t, box_vols == 1, "Expected 1 CSGVolume after CAD Box commit, got %d", box_vols)
	testing.expectf(t, box_verts > 0, "Committed CAD Box CSGVolume must have triangulated vertices (got %d)", box_verts)

	// 2. Unload the Box scene and clear active scene again, then verify CAD Spline 3-point triangle (H=+1.0m) commits cleanly!
	engine.sm_scene_unload(sc)
	engine.sm_scene_set_active(nil)
	testing.expect(t, engine.sm_scene_get_active() == nil, "Precondition: no active scene before CAD Spline commit")

	tri := [3]cad_csg.CSG_Profile_Point{
		{uv = {-3.0, -2.0}},
		{uv = { 3.0, -2.0}},
		{uv = { 2.0,  2.5}},
	}
	cad_ed.activate_cad_tool(.Spline_Poly_Sketch)
	cad_ed.cad_commit_spline_draft(tri[:], 1.0, .Add, wall_strip = false)
	sc2 := engine.sm_scene_get_active()
	testing.expect(t, sc2 != nil, "CAD Spline commit must auto-create an active untitled scene when none is loaded")
	testing.expect(t, !cad_ed.is_cad_tool_busy(), "CAD Spline commit must clear sketch points and reset draft_stage to Idle")

	spline_vols := 0
	spline_verts := 0
	it2 := engine.pool_iterator(cad_csg.csg_volumes(engine.ctx_world()))
	for vol, _ in engine.pool_next(&it2) {
		if vol == nil || !vol.enabled do continue
		spline_vols += 1
		testing.expect(t, .Compiled in vol.runtime_flags, "Committed CAD Spline CSGVolume must be compiled")
		testing.expect(t, len(vol.brushes) == 1 && vol.brushes[0].primitive == .Profile_2D, "Spline brush must be Profile_2D")
		for _, ch in vol.chunks {
			if ch != nil do spline_verts += len(ch.verts)
		}
	}
	testing.expectf(t, spline_vols == 1, "Expected 1 CSGVolume after CAD Spline commit, got %d", spline_vols)
	testing.expectf(t, spline_verts > 0, "Committed CAD Spline CSGVolume must have triangulated vertices (got %d)", spline_verts)

	cmds := make([dynamic]engine.Render_Command, 0, 8, context.temp_allocator)
	cad_csg.csg_collect_render_commands(engine.Render_View{layer_mask = max(u32)}, &cmds)
	testing.expectf(t, len(cmds) > 0, "Committed CAD Spline CSGVolume must emit render draw commands (got %d)", len(cmds))

	// 3. Subtract (-Cut) with no target volume selected/hovered must NOT strand Spline in Extruding_Height!
	engine.inspector_set_active_selection({})
	cad_ed.cad_commit_spline_draft(tri[:], -1.0, .Subtract, wall_strip = false)
	testing.expect(t, !cad_ed.is_cad_tool_busy(), "CAD Spline -Cut without a target volume must reset cleanly instead of sticking in Extruding_Height")

	if sc2 != nil do engine.sm_scene_unload(sc2)
}

@(test)
test_voxel64_fcsg_seam_inset_and_detached_shell_clip :: proc(t: ^testing.T) {
	// 1. Two adjacent convex hulls meeting seamlessly along x = 0 (like a convex-decomposed floor slab).
	h_left, ok_l  := cad_csg.csg_make_primitive_convex(.Box, {-1.0, 0.5, 0.0}, {2.0, 1.0, 4.0})
	h_right, ok_r := cad_csg.csg_make_primitive_convex(.Box, { 1.0, 0.5, 0.0}, {2.0, 1.0, 4.0})
	testing.expect(t, ok_l && ok_r, "Expected both slab halves to build")
	defer cad_csg.convex_destroy(&h_left)
	defer cad_csg.convex_destroy(&h_right)

	hulls := [2]cad_csg.CSG_Convex{h_left, h_right}
	g := cad_csg.csg_voxel64_init_fcsg_from_hulls(hulls[:], {-2.0, 0.0, -2.0}, {2.0, 1.0, 2.0}, context.allocator)
	testing.expect(t, g != nil, "Failed to init 2-hull fcsg grid")
	defer cad_csg.csg_voxel64_free(g)

	// Carve a spherical crater right on the top face (y=1.0) straddling the x=0 internal hull seam!
	_ = cad_csg.csg_voxel64_carve_blast(g, {0.0, 1.0, 0.0}, 0.65, 1, 0.0)

	verts := make([dynamic]gfx.Vertex, 0, 512)
	indices := make([dynamic]u32, 0, 1024)
	subs := make([dynamic]engine.Mesh_Submesh, 0, 4)
	defer delete(verts)
	defer delete(indices)
	defer delete(subs)

	cad_csg.csg_voxel64_triangulate_fcsg_chunk(g, nil, &verts, &indices, &subs)
	testing.expectf(t, len(subs) >= 2 && subs[1].index_count > 0, "Expected crater submesh 1 to have triangles (subs=%d)", len(subs))

	// Check submesh 1 (crater):
	// (a) No crater vertex may protrude above top face y=1.0 (positive clip inset prevents red staircase z-fighting).
	// (b) Crater mesh spans cleanly across the x=0 seam (both x < -0.25 and x > +0.25, plus triangles crossing x=0).
	s1_start := int(subs[1].first_index)
	s1_end   := s1_start + int(subs[1].index_count)
	max_y := f32(-1e30)
	min_x := f32( 1e30)
	max_x := f32(-1e30)
	seam_crossing_tris := 0
	for ti := s1_start; ti + 2 < s1_end; ti += 3 {
		v0 := verts[indices[ti + 0]].position
		v1 := verts[indices[ti + 1]].position
		v2 := verts[indices[ti + 2]].position
		for p in ([3][3]f32{v0, v1, v2}) {
			if p.y > max_y do max_y = p.y
			if p.x < min_x do min_x = p.x
			if p.x > max_x do max_x = p.x
		}
		if min(v0.x, min(v1.x, v2.x)) < -0.005 && max(v0.x, max(v1.x, v2.x)) > 0.005 {
			seam_crossing_tris += 1
		}
	}
	testing.expectf(t, max_y <= 1.0001, "Crater triangles must stay flush/below top face y=1.0 (got max_y=%.4f)", max_y)
	testing.expectf(t, min_x < -0.25 && max_x > 0.25, "Crater must span both sides of x=0 seam (min_x=%.3f, max_x=%.3f)", min_x, max_x)
	testing.expectf(t, seam_crossing_tris > 0, "Internal hull seam must not slice crater triangles in half (crossing=%d)", seam_crossing_tris)

	// 2. Slice a single box completely in half and detach the smaller island -> zero hollow outer shell triangles left in detached zone!
	box_h, ok_b := cad_csg.csg_make_primitive_convex(.Box, {0.0, 0.5, 0.0}, {4.0, 1.0, 2.0})
	testing.expect(t, ok_b, "Expected box hull to build")
	defer cad_csg.convex_destroy(&box_h)
	box_slice := [1]cad_csg.CSG_Convex{box_h}
	g2 := cad_csg.csg_voxel64_init_fcsg_from_hulls(box_slice[:], {-2.0, 0.0, -1.0}, {2.0, 1.0, 1.0}, context.allocator)
	testing.expect(t, g2 != nil, "Failed to init box fcsg grid")
	defer cad_csg.csg_voxel64_free(g2)

	// Carve a deep vertical trench at x = +0.5 separating the right tip [x in +0.8..+2.0] from the larger left body [-2.0..+0.2].
	_ = cad_csg.csg_voxel64_carve_stamp(
		g2,
		.Box,
		{0.5, 0.5, 0.0},
		linalg.QUATERNIONF32_IDENTITY,
		{0.35, 1.2, 1.5},
		255,
		1,
		0.0,
		defer_crumb_prune = true,
	)
	islands := make([dynamic]cad_csg.CSG_Detached_Island, 0, 4)
	defer {
		for &isl in islands {
			for &h in isl.hulls do cad_csg.convex_destroy(&h)
			delete(isl.hulls)
		}
		delete(islands)
	}
	extracted := cad_csg.csg_voxel64_extract_floating_islands(g2, nil, 0, false, 0, 24, &islands)
	testing.expect(t, extracted, "Expected detached right island to be extracted from box")

	clear(&verts); clear(&indices); clear(&subs)
	cad_csg.csg_voxel64_triangulate_fcsg_chunk(g2, nil, &verts, &indices, &subs)
	testing.expect(t, len(subs) >= 1, "Expected outer shell submesh 0")

	// Verify ZERO outer-shell triangles remain in the detached right island's region (x > 1.15)!
	s0_start := int(subs[0].first_index)
	s0_end   := s0_start + int(subs[0].index_count)
	lingering_shell_tris := 0
	for ti := s0_start; ti + 2 < s0_end; ti += 3 {
		c := (verts[indices[ti + 0]].position + verts[indices[ti + 1]].position + verts[indices[ti + 2]].position) / 3.0
		if c.x > 1.15 {
			lingering_shell_tris += 1
		}
	}
	testing.expectf(t, lingering_shell_tris == 0, "Detached island must not leave hollow paper-thin outer shell ribbons (found %d tris at x>1.15)", lingering_shell_tris)
}

@(test)
test_bend_deform_supports_many_uses_and_preserves_normals :: proc(t: ^testing.T) {
	testing.expect(t, sdf.SDF_MAX_BEND_WARPS >= 16, "SDF_MAX_BEND_WARPS must support at least 16 bends")
	testing.expect(t, gfx.DEFORM_MAX_STAMPS >= 32, "DEFORM_MAX_STAMPS must support at least 32 deform stamps")

	// Verify cumulative bend angle past 90 degrees (> 1.57 rad) works without clamping at old 1.35 rad (~5 clicks)
	// and preserves right-handed outward normals on CPU deformation.
	st := cad_csg.CSG_Soft_Deform_Stamp{
		local_pos     = {0, 0, 0},
		local_normal  = {0, 1, 0},
		bend_axis     = {1, 0, 0},
		radius        = 1.0,
		plastic_depth = 2.0, // 2.0 rad (~115 deg, > 90 deg)
		mode          = .Bend_Beam,
	}
	warp, ok := cad_csg.csg_deform_stamp_to_bend_warp(st)
	testing.expect(t, ok, "Bend stamp should convert to bend warp")
	testing.expectf(t, warp.max_angle > 1.9, "Bend warp should allow >1.9 rad bend (got %.3f)", warp.max_angle)

	vol := cad_csg.CSGVolume{flags = {.Soft_Deform}}
	vol.soft_deform_stamps = make([dynamic]cad_csg.CSG_Soft_Deform_Stamp, 0, 1)
	defer delete(vol.soft_deform_stamps)
	append(&vol.soft_deform_stamps, st)

	// Point on the top face (n0 = +Y) far past the 115-degree downward bend hinge (x = 2.0):
	// rotating +Y by 115 deg around Z moves normal to dot(n', +Y) < 0 (cos 115 deg < 0).
	rest := [1]gfx.Vertex{{position = {2.0, 0.2, 0.0}, normal = {0, 1, 0}, color = {255, 255, 255, 255}}}
	def_v, _, _ := cad_csg.csg_build_deformed_vertex_buffer(&vol, rest[:], context.temp_allocator)
	testing.expect(t, len(def_v) == 1, "Expected 1 deformed vertex")
	testing.expectf(t, def_v[0].normal.y < -0.1, "115-degree bent top face normal must rotate past horizontal without flipping back (got n=%v)", def_v[0].normal)
}
