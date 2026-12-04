package cad_csg_tests

import "core:math"
import "core:math/linalg"
import "core:testing"
import "haati:engine"
import gfx "haati:engine/gfx"
import common "haati:tests/common"
import cad_csg "haati:packages/cad_csg"
import cad_ed "haati:packages/cad_csg/editor"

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
