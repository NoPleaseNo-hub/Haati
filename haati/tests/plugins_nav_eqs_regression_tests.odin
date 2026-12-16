package tests

// =============================================================================
// Plugins, Physics (2D/3D/SDF), CSG, NavMesh, EQS, Audio, Text & Rig Regression Suite
// =============================================================================

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import b2 "vendor:box2d"

import engine "haati:engine"
import ai "haati:engine/ai"
import gfx "haati:engine/gfx"
import hot "haati:engine/hot_api"
import audio "haati:packages/audio"
import cad_csg "haati:packages/cad_csg"
import crig "haati:packages/control_rig"
import p2d "haati:packages/physics2d"
import p3d "haati:packages/physics3d"
import sdf "haati:packages/physics_sdf"
import seq "haati:packages/sequencer"
import seq_core "haati:packages/sequencer/core"
import seq_scripts "haati:packages/sequencer/scripts"
import seq_tweens "haati:packages/sequencer/tweens"
import text "haati:packages/text"
import common "haati:tests/common"

@(private = "file")
_plug_tmp_dir :: proc(tag: string) -> string {
	base_tmp, _ := os.temp_directory(context.temp_allocator)
	dir, _ := filepath.join({base_tmp, fmt.tprintf("haati_%s_%d", tag, os.get_pid())}, context.temp_allocator)
	common.remove_tree(dir)
	_ = os.make_directory_all(dir)
	return dir
}

@(private = "file")
_append_quad_mesh :: proc(verts: ^[dynamic]gfx.Vertex, inds: ^[dynamic]u32, p0, p1, p2, p3: [3]f32) {
	n := linalg.normalize0(linalg.cross(p1 - p0, p2 - p0))
	base := u32(len(verts))
	append(verts,
		gfx.Vertex{position = p0, normal = n, color = {1, 1, 1, 1}},
		gfx.Vertex{position = p1, normal = n, color = {1, 1, 1, 1}},
		gfx.Vertex{position = p2, normal = n, color = {1, 1, 1, 1}},
		gfx.Vertex{position = p3, normal = n, color = {1, 1, 1, 1}},
	)
	append(inds, base, base + 1, base + 2, base, base + 2, base + 3)
}

@(test)
test_phase1_physics3d_write_lock_guard_is_thread_local :: proc(t: ^testing.T) {
	Worker_State :: struct { saw_write_locked, done: bool }
	ws: Worker_State

	took := p3d.physics_write_lock()
	testing.expect(t, took && p3d.physics_is_write_locked_on_current_thread(), "main thread must hold physics write lock")

	th := thread.create_and_start_with_poly_data(&ws, proc(s: ^Worker_State) {
		s.saw_write_locked = p3d.physics_is_write_locked_on_current_thread()
		sync.atomic_store_explicit(&s.done, true, .Release)
	})
	thread.join(th)
	thread.destroy(th)

	p3d.physics_write_unlock(took)
	testing.expect(t, !p3d.physics_is_write_locked_on_current_thread(), "current thread must clear write lock on unlock")
	testing.expect(t, !ws.saw_write_locked, "worker thread MUST NOT observe main thread's write-lock guard")
}

@(test)
test_phase1_rig_math_yxz_yaw_pitch_clamping :: proc(t: ^testing.T) {
	yaw_target := [3]f32{math.sin(math.to_radians(f32(80.0))), 0.0, math.cos(math.to_radians(f32(80.0)))}
	q_yaw := crig.look_at_clamped({0, 0, 0}, yaw_target, {0, 1, 0}, engine.QUAT_IDENTITY, 30.0, 5.0)
	y_rad, p_rad, _ := linalg.euler_angles_from_quaternion(engine.quat_to_native(q_yaw), .YXZ)
	y_deg, p_deg := abs(math.to_degrees(y_rad)), abs(math.to_degrees(p_rad))
	testing.expectf(t, abs(y_deg - 30.0) < 1.5 && p_deg < 1.5, "horizontal clamp expected yaw~30 pitch~0 (got %.2f, %.2f)", y_deg, p_deg)

	pitch_target := [3]f32{0.0, math.sin(math.to_radians(f32(60.0))), math.cos(math.to_radians(f32(60.0)))}
	q_pitch := crig.look_at_clamped({0, 0, 0}, pitch_target, {0, 1, 0}, engine.QUAT_IDENTITY, 5.0, 30.0)
	y2_rad, p2_rad, _ := linalg.euler_angles_from_quaternion(engine.quat_to_native(q_pitch), .YXZ)
	y2_deg, p2_deg := abs(math.to_degrees(y2_rad)), abs(math.to_degrees(p2_rad))
	testing.expectf(t, abs(p2_deg - 30.0) < 1.5 && y2_deg < 1.5, "vertical clamp expected pitch~30 yaw~0 (got %.2f, %.2f)", y2_deg, p2_deg)
}

@(test)
test_phase3_csg_exact_signed_tet_volume_and_centroid :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	cube, ok_cube := cad_csg.csg_make_primitive_convex(.Box, {0.5, 0.5, 0.5}, {1.0, 1.0, 1.0})
	defer cad_csg.convex_destroy(&cube)
	testing.expect(t, ok_cube && abs(cube.volume - 1.0) < 1e-4 && linalg.length(cube.centroid - [3]f32{0.5, 0.5, 0.5}) < 1e-4, "unit cube exact volume/centroid")

	inv_s2 := f32(1.0 / math.SQRT_TWO)
	prism := cad_csg.CSG_Convex{planes = make([dynamic]cad_csg.CSG_Plane, 0, 5)}
	defer cad_csg.convex_destroy(&prism)
	append(&prism.planes,
		cad_csg.CSG_Plane{normal = {-1, 0, 0}, dist = 0.0},
		cad_csg.CSG_Plane{normal = {0, -1, 0}, dist = 0.0},
		cad_csg.CSG_Plane{normal = {0, 0, -1}, dist = 0.0},
		cad_csg.CSG_Plane{normal = {0, 1, 0}, dist = 1.0},
		cad_csg.CSG_Plane{normal = {inv_s2, 0, inv_s2}, dist = inv_s2},
	)
	testing.expect(t, cad_csg.convex_rebuild_bounds_and_prune(&prism), "triangular prism rebuild")
	testing.expect(t, abs(prism.volume - 0.5) < 1e-4 && linalg.length(prism.centroid - [3]f32{1.0 / 3.0, 0.5, 1.0 / 3.0}) < 1e-4, "prism exact volume/centroid")

	inv_s3 := f32(1.0 / math.sqrt(f32(3.0)))
	tet := cad_csg.CSG_Convex{planes = make([dynamic]cad_csg.CSG_Plane, 0, 4)}
	defer cad_csg.convex_destroy(&tet)
	append(&tet.planes,
		cad_csg.CSG_Plane{normal = {-1, 0, 0}, dist = -10.0},
		cad_csg.CSG_Plane{normal = {0, -1, 0}, dist = -20.0},
		cad_csg.CSG_Plane{normal = {0, 0, -1}, dist = -30.0},
		cad_csg.CSG_Plane{normal = {inv_s3, inv_s3, inv_s3}, dist = 61.0 * inv_s3},
	)
	testing.expect(t, cad_csg.convex_rebuild_bounds_and_prune(&tet), "translated tet rebuild")
	testing.expect(t, abs(tet.volume - (1.0 / 6.0)) < 1e-4 && linalg.length(tet.centroid - [3]f32{10.25, 20.25, 30.25}) < 1e-4, "tet exact volume/centroid")
}

@(test)
test_phase3_navmesh_diagonal_wall_ramp_and_multistory_bridge :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)
	defer engine.nav_tiled_reset()
	defer engine.navmesh_clear_active()

	engine.nav_tiled_reset()
	engine.navmesh_clear_active()

	verts := make([dynamic]gfx.Vertex, 0, 64)
	inds  := make([dynamic]u32, 0, 96)
	defer { delete(verts); delete(inds) }

	_append_quad_mesh(&verts, &inds, {0, 0, 0}, {0, 0, 14}, {14, 0, 14}, {14, 0, 0})
	_append_quad_mesh(&verts, &inds, {2, 0, 2}, {10, 0, 10}, {10, 3, 10}, {2, 3, 2})
	_append_quad_mesh(&verts, &inds, {10, 0, 1}, {10, 0, 5}, {14, 2.0, 5}, {14, 2.0, 1})
	_append_quad_mesh(&verts, &inds, {1, 3.5, 9}, {1, 3.5, 13}, {6, 3.5, 13}, {6, 3.5, 9})

	m_guid := engine.Asset_GUID{0x33, 0xCA, 0xFE, 0xBA, 0xBE, 0x03, 0x00, 0x01, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88}
	engine.mesh_upsert_procedural(m_guid, verts[:], inds[:], keep_cpu_buffers = true, mark_sdf_dirty = false)
	defer engine.mesh_remove_procedural(m_guid, mark_sdf_dirty = false)

	geo_h := engine.transform_new("Phase3_Nav_Arena", engine.Transform_Handle(tc.scene.root.handle))
	_, mf_ptr := engine.transform_add_comp(geo_h, .MeshFilter)
	(cast(^engine.MeshFilter)mf_ptr).mesh.guid = m_guid
	_, mr_ptr := engine.transform_add_comp(geo_h, .MeshRenderer)
	(cast(^engine.MeshRenderer)mr_ptr).enabled = true

	testing.expect(t, engine.nav_tiled_rebake_bounds_sync(&tc.world, {-1, -1, -1}, {15, 5, 15}, agent_radius = 0.25, max_slope_deg = 45.0), "nav rebake")
	nm := engine.navmesh_read_lock()
	defer engine.navmesh_read_unlock()
	testing.expect(t, nm != nil && len(nm.polys) > 0, "baked navmesh must produce walkable polygons")
	if nm == nil do return

	_, open_nw, ok_nw := engine.navmesh_find_nearest_point(nm, {3.0, 0.0, 8.0})
	testing.expect(t, ok_nw && linalg.length(open_nw - [3]f32{3.0, 0.0, 8.0}) < 0.35, "floor at (3,0,8) must remain walkable")
	_, open_se, ok_se := engine.navmesh_find_nearest_point(nm, {8.0, 0.0, 3.0})
	testing.expect(t, ok_se && linalg.length(open_se - [3]f32{8.0, 0.0, 3.0}) < 0.35, "floor at (8,0,3) must remain walkable")
	_, wall_near, ok_wall := engine.navmesh_find_nearest_point(nm, {6.0, 0.0, 6.0})
	testing.expect(t, !ok_wall || linalg.length([2]f32{wall_near.x - 6.0, wall_near.z - 6.0}) >= 0.20, "diagonal wall (6,0,6) must be carved out")

	has_ramp_poly, has_ground_under_bridge, has_upper_bridge: bool
	for p in nm.polys {
		if !p.walkable do continue
		if p.center.x >= 10.5 && p.center.x <= 13.5 && p.center.z >= 1.5 && p.center.z <= 4.5 && p.center.y >= 0.45 && p.center.y <= 1.65 {
			has_ramp_poly = true
		}
		min_x := min(p.verts[0].x, min(p.verts[1].x, p.verts[2].x))
		max_x := max(p.verts[0].x, max(p.verts[1].x, p.verts[2].x))
		min_z := min(p.verts[0].z, min(p.verts[1].z, p.verts[2].z))
		max_z := max(p.verts[0].z, max(p.verts[1].z, p.verts[2].z))
		if 3.5 >= min_x - 0.1 && 3.5 <= max_x + 0.1 && 11.0 >= min_z - 0.1 && 11.0 <= max_z + 0.1 {
			if abs(p.center.y - 0.0) < 0.25 do has_ground_under_bridge = true
			if abs(p.center.y - 3.5) < 0.25 do has_upper_bridge = true
		}
	}
	testing.expect(t, has_ramp_poly, "walkable ramp 0->2m must preserve nav polys")
	testing.expect(t, has_ground_under_bridge && has_upper_bridge, "multi-story ground + 3.5m bridge must both exist")
}

@(test)
test_phase3_eqs_ring_slab_wrap_eviction_no_corruption :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	engine.eqs_reset()
	defer engine.eqs_reset()

	NUM_QUERIES :: 24
	CANDS_PER_Q :: 2048
	tag_gen :: proc(desc: ^hot.Hot_EQS_Query_Desc, _: rawptr, out_points: ^[dynamic][3]f32) {
		tag := f32(desc.seed)
		for i in 0 ..< CANDS_PER_Q do append(out_points, [3]f32{tag, f32(i), tag * 2.0})
	}
	tag_scorer :: proc(desc: ^hot.Hot_EQS_Query_Desc, pt: [3]f32, _: rawptr) -> (f32, bool) {
		return f32(desc.seed) + pt.y * 1e-4, true
	}

	qids: [NUM_QUERIES]u64
	for qi in 0 ..< NUM_QUERIES {
		desc := hot.Hot_EQS_Query_Desc{generator = .Custom_Proc, run_mode = .All_Sorted, max_results = CANDS_PER_Q, seed = u32(qi + 100)}
		qids[qi] = engine.eqs_submit_query(desc, custom_gen = tag_gen, custom_scorer = tag_scorer)
		engine.eqs_flush_all()
	}

	_, ok_first := engine.eqs_get_result(qids[0])
	testing.expect(t, !ok_first, "overwritten earliest EQS query must be evicted")

	live_checked := 0
	for qi in (NUM_QUERIES - 10) ..< NUM_QUERIES {
		res, ok := engine.eqs_get_result(qids[qi])
		testing.expectf(t, ok, "recent EQS query %d must remain intact", qi)
		if !ok do continue
		live_checked += 1
		pts, scs := ai.eqs_result_points(&res), ai.eqs_result_scores(&res)
		exp_tag := f32(qi + 100)
		testing.expect(t, len(pts) == CANDS_PER_Q && len(scs) == CANDS_PER_Q &&
			pts[0].x == exp_tag && pts[CANDS_PER_Q - 1].x == exp_tag &&
			abs(scs[0] - (exp_tag + f32(CANDS_PER_Q - 1) * 1e-4)) < 1e-2, "recent EQS slab must stay uncorrupted")
	}
	testing.expect_value(t, live_checked, 10)
}

@(test)
test_phase3_physics_sdf_sat_cylinder_cache_and_dt_damping :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	alloc := runtime.default_allocator()

	{
		cfg := sdf.sdf_fast_config(); cfg.use_multithreading = false
		sw := sdf.sdf_world_create(cfg, alloc); defer sdf.sdf_world_destroy(sw, alloc)
		_ = sdf.sdf_add_box(sw, {0, -0.5, 0}, {10, 0.5, 10}, body_type = .Static)

		planes_14: [14][4]f32
		planes_14[0] = {0, 1, 0, 0.5}; planes_14[1] = {0, -1, 0, 0.5}
		for i in 0 ..< 12 {
			a := f32(i) * (math.TAU / 12.0)
			planes_14[2 + i] = {math.cos(a), 0, math.sin(a), 0.45}
		}
		cp14 := sdf.sdf_convex_proxy_from_planes(planes_14[:], alloc); defer sdf.sdf_convex_proxy_destroy(cp14, alloc)
		tilt_q := linalg.normalize(linalg.quaternion_from_euler_angles_f32(0.0, 0.35, 0.25, .YXZ))
		prism_id := sdf.sdf_add_convex_proxy(sw, cp14, false, {-2.0, 0.75, 0}, tilt_q, .Dynamic, 1.0)
		cyl_id   := sdf.sdf_add_cylinder(sw, {2.0, 0.65, 0}, 0.35, 0.45, tilt_q, .Dynamic, 1.0)

		for _ in 0 ..< 120 { sdf.sdf_world_step(sw, 1.0 / 60.0); free_all(context.temp_allocator) }
		testing.expectf(t, sw.bodies[prism_id].pos.y >= 0.30 && sw.bodies[prism_id].pos.y <= 0.80, "14-plane prism y=%.4f", sw.bodies[prism_id].pos.y)
		testing.expectf(t, sw.bodies[cyl_id].pos.y >= 0.25 && sw.bodies[cyl_id].pos.y <= 0.70, "Cylinder y=%.4f", sw.bodies[cyl_id].pos.y)
	}

	{
		cfg := sdf.sdf_fast_config(); cfg.use_multithreading = false
		sw := sdf.sdf_world_create(cfg, alloc); defer sdf.sdf_world_destroy(sw, alloc)
		s0 := sdf.sdf_add_box(sw, {-3, 0, 0}, {0.5, 0.5, 0.5}, body_type = .Static)
		_  = sdf.sdf_add_box(sw, { 0, 0, 0}, {0.5, 0.5, 0.5}, body_type = .Static)
		_  = sdf.sdf_add_box(sw, { 3, 0, 0}, {0.5, 0.5, 0.5}, body_type = .Static)
		_  = sdf.sdf_add_sphere(sw, {0, 0.8, 0}, 0.3, .Dynamic)

		sdf.sdf_broadphase_collect_pairs(sw, 1.0 / 60.0)
		sig1 := sw._bp_static_sig
		testing.expect(t, sig1 != 0 && sw._bp_static_count == 3 && len(sw._bp_static_entries) == 3, "static BP cache populates")
		sdf.sdf_broadphase_collect_pairs(sw, 1.0 / 60.0)
		testing.expect_value(t, sw._bp_static_sig, sig1)

		sw.bodies[s0].pos.x = 6.0
		sdf.sdf_update_body_world_aabb(&sw.bodies[s0])
		sdf.sdf_broadphase_collect_pairs(sw, 1.0 / 60.0)
		testing.expect(t, sw._bp_static_sig != sig1, "mutating static body AABB must invalidate BP cache")
		last_e := sw._bp_static_entries[len(sw._bp_static_entries) - 1]
		testing.expect(t, last_e.id == s0 && abs(last_e.min_a - 5.5) < 0.05, "rebuilt static SAP entry must reflect moved AABB")
	}

	{
		cfg := sdf.sdf_fast_config(); cfg.use_multithreading = false
		w60  := sdf.sdf_world_create(cfg, alloc); w120 := sdf.sdf_world_create(cfg, alloc)
		defer { sdf.sdf_world_destroy(w60, alloc); sdf.sdf_world_destroy(w120, alloc) }

		b60_id  := sdf.sdf_add_box(w60,  {0, 0.5, 0}, {0.5, 0.5, 0.5}, body_type = .Dynamic)
		b120_id := sdf.sdf_add_box(w120, {0, 0.5, 0}, {0.5, 0.5, 0.5}, body_type = .Dynamic)
		init_chatter :: proc(b: ^sdf.SDF_Body) {
			b.sleep_in_contact = true; b.sleep_anchor_valid = true
			b.sleep_anchor_pos = b.pos; b.sleep_anchor_rot = b.rot
			b.prev_pos = b.pos; b.prev_rot = b.rot
			b.vel = {0.02, 0.0, 0.0}; b.ang_vel = {0.0, 0.20, 0.0}
			b.sleep_prev_v2 = linalg.length2(b.vel); b.sleep_prev_w2 = linalg.length2(b.ang_vel)
			b.sleep_prev_w = -b.ang_vel
		}
		init_chatter(&w60.bodies[b60_id]); init_chatter(&w120.bodies[b120_id])
		_, _ = sdf.sdf_update_world_sleep_states(w60, 1.0 / 60.0, 1.0 / 60.0, true)
		_, _ = sdf.sdf_update_world_sleep_states(w120, 1.0 / 120.0, 1.0 / 120.0, true)
		w120.bodies[b120_id].sleep_prev_w = -w120.bodies[b120_id].ang_vel
		_, _ = sdf.sdf_update_world_sleep_states(w120, 1.0 / 120.0, 1.0 / 120.0, true)
		testing.expect(t, abs(w60.bodies[b60_id].vel.x - w120.bodies[b120_id].vel.x) < 1e-4 &&
			abs(w60.bodies[b60_id].ang_vel.y - w120.bodies[b120_id].ang_vel.y) < 1e-4, "sleep chatter damping must be dt-independent")
	}
}

@(test)
test_r2_5_ssfa_funnel_around_sharp_l_corner :: proc(t: ^testing.T) {
	verts := [][3]f32{{0, 0, 0}, {2, 0, 0}, {2, 0, 2}, {0, 0, 2}, {2, 0, 4}, {0, 0, 4}, {6, 0, 2}, {6, 0, 4}}
	inds := []u32{0, 2, 1, 0, 3, 2, 3, 4, 2, 3, 5, 4, 2, 4, 6, 6, 4, 7}

	nm, baked := engine.navmesh_bake_triangles(verts, inds, walkable_slope_deg = 45.0, allocator = runtime.default_allocator())
	defer engine.navmesh_destroy(&nm)
	testing.expect(t, baked && len(nm.polys) == 6, "L-corridor should bake 6 walkable triangles")

	path, ok := engine.navmesh_find_path(&nm, {1.0, 0.0, 0.3}, {5.5, 0.0, 2.3}, runtime.default_allocator(), agent_radius = 0.0)
	defer if path != nil do delete(path, runtime.default_allocator())

	testing.expect(t, ok && len(path) >= 3, "SSFA path around L-corner must have >= 3 waypoints")
	if len(path) >= 3 {
		for i in 0 ..< len(path) - 1 {
			for s in 1 ..< 16 {
				p := linalg.lerp(path[i], path[i + 1], f32(s) / 16.0)
				testing.expect(t, !(p.x > 2.05 && p.z < 1.95), "SSFA funnel must not cut through solid inner wall")
			}
		}
		has_corner := false
		for p in path[1 : len(path) - 1] {
			if abs(p.x - 2.0) < 0.05 && abs(p.z - 2.0) < 0.05 { has_corner = true; break }
		}
		testing.expect(t, has_corner, "SSFA path must tighten onto inner corner (2, 0, 2)")
	}
}

@(test)
test_r2_5_nav_agent_arrives_with_elevated_capsule_pivot :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	w := engine.ctx_world()
	tH := engine.transform_new("Agent")
	engine.transform_set_world_position(tH, {0.0, 1.0, 0.0})
	_, ptr := engine.transform_add_comp(tH, .NavMeshAgent)
	agent := cast(^engine.NavMeshAgent)ptr
	engine.reset_NavMeshAgent(agent)
	agent.stopping_distance = 0.25; agent.speed = 5.0; agent.is_flying = false

	testing.expect(t, engine.nav_agent_set_destination(w, tH, {0.1, 0.0, 0.0}), "nav_agent_set_destination")
	engine.nav_agents_update(1.0 / 60.0)
	testing.expect(t, engine.nav_agent_has_arrived(w, tH), "Ground NavMeshAgent with elevated pivot must arrive")
}

@(test)
test_r2_5_eqs_custom_scorer_runs_once_not_twice :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)
	defer engine.eqs_reset()

	call_count := i32(0)
	scorer_cb :: proc(_: ^hot.Hot_EQS_Query_Desc, _: [3]f32, ud: rawptr) -> (f32, bool) {
		sync.atomic_add(cast(^i32)ud, 1)
		return 1.0, true
	}
	gen_cb :: proc(_: ^hot.Hot_EQS_Query_Desc, _: rawptr, out_pts: ^[dynamic][3]f32) {
		append(out_pts, [3]f32{1, 0, 0}, [3]f32{2, 0, 0}, [3]f32{3, 0, 0}, [3]f32{4, 0, 0})
	}

	desc := hot.Hot_EQS_Query_Desc{generator = .Custom_Proc, run_mode = .All_Sorted, scorer_count = 1}
	desc.scorers[0] = hot.Hot_EQS_Scorer_Spec{kind = .Custom_Proc, weight = 1.0}
	qid := engine.eqs_submit_query(desc, nil, &call_count, gen_cb, scorer_cb)
	testing.expect(t, qid != 0, "eqs_submit_query should return nonzero id")
	engine.eqs_flush_all()
	testing.expect_value(t, sync.atomic_load(&call_count), i32(4))
}

@(test)
test_r3_p5_audio_biquad_8ch_seqlock_and_finite_guard :: proc(t: ^testing.T) {
	bq: audio.Audio_Atomic_Biquad
	audio.audio_biquad_publish_lowpass(&bq, true, 1200.0, 48000.0)
	st1 := bq.state
	testing.expect(t, (st1 & 0x8000_0000) != 0, "biquad should be enabled after publish")
	audio.audio_biquad_publish_lowpass(&bq, true, 1200.4, 48000.0)
	testing.expect_value(t, bq.state, st1)
	audio.audio_biquad_publish_lowpass(&bq, true, 900.0, 48000.0)
	testing.expect(t, bq.state != st1, "cutoff delta >= 1 Hz must publish new slot")

	buf: [64 * 8]f32
	for f in 0 ..< 64 {
		for ch in 0 ..< 8 do buf[f * 8 + ch] = 1.0 if (f & 1) == 0 else -1.0
	}
	audio.audio_biquad_process(&bq, buf[:], 8)
	for s in buf do testing.expect(t, !math.is_nan(s) && !math.is_inf(s, 0), "8ch filtered samples must stay finite")
	testing.expect(t, abs(buf[63 * 8 + 7]) < 0.95, "channel 7 must be attenuated by low-pass filter")

	bad := [8]f32{math.nan_f32(), 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5}
	audio.audio_biquad_process(&bq, bad[:], 8)
	recover := [8]f32{0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0.25}
	audio.audio_biquad_process(&bq, recover[:], 8)
	for s in recover do testing.expect(t, !math.is_nan(s) && !math.is_inf(s, 0), "biquad must recover cleanly after NaN")
}

@(test)
test_r3_p5_sdf_sphere_cast_plane_and_si_dof_locks :: proc(t: ^testing.T) {
	cfg := sdf.sdf_fast_config(); cfg.use_multithreading = false
	w := sdf.sdf_world_create(cfg); defer sdf.sdf_world_destroy(w)
	_ = sdf.sdf_add_plane(w, {0, 1, 0}, 0.0)

	hit_ov, ok_ov := sdf.sdf_sphere_cast(w, {0, 0.2, 0}, {0, 1, 0}, 0.5, 10.0)
	testing.expect(t, ok_ov && abs(hit_ov.distance) < 1e-5, "overlapping sphere cast against plane must hit at 0")
	_, ok_away := sdf.sdf_sphere_cast(w, {0, 2.0, 0}, {0, 1, 0}, 0.5, 10.0)
	testing.expect(t, !ok_away, "sphere cast pointing away from plane must miss")
	hit_dn, ok_dn := sdf.sdf_sphere_cast(w, {0, 2.0, 0}, {0, -1, 0}, 0.5, 10.0)
	testing.expect(t, ok_dn && abs(hit_dn.distance - 1.5) < 1e-3, "expected plane sphere cast distance 1.5")

	tilt := linalg.quaternion_angle_axis(f32(0.45), [3]f32{0, 0, 1})
	_ = sdf.sdf_add_box(w, {0, 0.3, 0}, {2.0, 0.2, 2.0}, tilt, .Static)
	bid := sdf.sdf_add_box(w, {0, 1.0, 0}, {0.3, 0.3, 0.3}, quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)), .Dynamic, 1.0)
	w.bodies[bid].dof_lock_pos = {true, false, true}
	w.bodies[bid].dof_lock_rot = {true, true, true}

	for _ in 0 ..< 45 do sdf.sdf_world_step(w, 1.0 / 60.0)
	b := &w.bodies[bid]
	testing.expect(t, abs(b.pos.x) < 1e-4 && abs(b.pos.z) < 1e-4 && linalg.length(b.ang_vel) < 1e-4, "SI solver must respect DOF locks")
}

@(test)
test_r3_p5_sdf_particles_pinned_collision_and_restitution :: proc(t: ^testing.T) {
	cfg := sdf.sdf_default_config(); cfg.use_multithreading = false; cfg.particle_self_collision = true
	w := sdf.sdf_world_create(cfg); defer sdf.sdf_world_destroy(w)
	_ = sdf.sdf_add_plane(w, {0, 1, 0}, 0.0)

	p0 := sdf.sdf_add_particle(w, {0, 5.0, 0}, 0.2, 1.0, 0.0, 0.0)
	w.particles[p0].pinned = true; w.particles[p0].inv_mass = 0.0
	p1 := sdf.sdf_add_particle(w, {0.15, 5.0, 0}, 0.2, 1.0, 0.0, 0.0)
	w.particles[p1].use_gravity = false

	sdf.sdf_particles_solve(w, 1.0 / 60.0)
	testing.expect(t, abs(w.particles[p0].pos.x) < 1e-5 && w.particles[p1].pos.x >= 0.38, "pinned particle collision separation")

	p2 := sdf.sdf_add_particle(w, {3.0, 0.12, 0}, 0.1, 1.0, 0.8, 0.0)
	w.particles[p2].vel = {0, -5.0, 0}
	sdf.sdf_particles_predict(w, 1.0 / 60.0)
	sdf.sdf_particles_solve(w, 1.0 / 60.0)
	sdf.sdf_particles_derive_vel(w, 1.0 / 60.0)
	testing.expect(t, w.particles[p2].had_hit && w.particles[p2].vel.y > 2.0, "bouncy particle must bounce upward")
}

@(test)
test_r3_p5_physics2d_zero_dt_clamp_and_disabled_ancestor_rb :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer { p2d.physics2d_shutdown(); test_ctx_end(tc) }

	root := engine.Transform_Handle(tc.scene.root.handle)
	t_kin := engine.transform_new("KinZero", root)
	_, rb_raw := engine.transform_add_comp(t_kin, .Rigidbody2D)
	rb := cast(^p2d.Rigidbody2D)rb_raw; rb.body_type = .Kinematic; rb.enabled = true
	_, bc_raw := engine.transform_add_comp(t_kin, .BoxCollider2D)
	bc := cast(^p2d.BoxCollider2D)bc_raw; bc.size = {0, 0}; bc.enabled = true

	t_parent := engine.transform_new("DisabledRBParent", root)
	_, prb_raw := engine.transform_add_comp(t_parent, .Rigidbody2D)
	(cast(^p2d.Rigidbody2D)prb_raw).enabled = false
	t_child := engine.transform_new("ChildCollider", t_parent)
	_, cbc_raw := engine.transform_add_comp(t_child, .BoxCollider2D)
	cbc := cast(^p2d.BoxCollider2D)cbc_raw; cbc.size = {1, 1}; cbc.enabled = true

	p2d.physics_step(0.0)
	p2d.physics_step(1.0 / 60.0)

	testing.expect(t, b2.Body_IsValid(rb.body) && b2.Shape_IsValid(bc.shape), "kinematic RB + clamped zero-size box valid")
	testing.expect(t, !b2.Body_IsValid(cbc.static_body) && !b2.Shape_IsValid(cbc.shape), "child of disabled RB must wait")
}

@(test)
test_r3_p5_control_rig_velocity_pose_extreme_yaw :: proc(t: ^testing.T) {
	dyn: crig.ControlRig_Dynamics
	pose := crig.Procedural_Pose{
		pelvis_rot = engine.QUAT_IDENTITY, chest_rot = engine.QUAT_IDENTITY, head_rot = engine.QUAT_IDENTITY,
		left_foot_rot = engine.QUAT_IDENTITY, right_foot_rot = engine.QUAT_IDENTITY, left_hand_rot = engine.QUAT_IDENTITY, right_hand_rot = engine.QUAT_IDENTITY,
	}
	_ = crig.dynamics_update(&dyn, pose, 1.0 / 60.0, 0.0, 40.0, 8.0, {0, 0, 0}, 0.0, 1.0)
	out_big := crig.dynamics_update(&dyn, pose, 1.0 / 60.0, 0.0, 40.0, 8.0, {0, 0, 0}, 1e20, 1.0)
	testing.expect(t, !math.is_nan(out_big.chest_rot.x) && !math.is_nan(out_big.chest_rot.w), "huge yaw must stay finite")
	out_nan := crig.dynamics_update(&dyn, pose, 1.0 / 60.0, 0.0, 40.0, 8.0, {0, 0, 0}, math.nan_f32(), 1.0)
	testing.expect(t, !math.is_nan(out_nan.chest_rot.x) && !math.is_nan(out_nan.chest_rot.w), "NaN yaw must stay finite")
}

@(test)
test_r3_p5_text_long_word_wrap_preserves_every_rune :: proc(t: ^testing.T) {
	fake := text.Backend{
		name = "mock",
		metrics = proc(_: engine.Asset_GUID, size_px: f32) -> (text.Line_Metrics, bool) { return {ascent = size_px, descent = size_px * 0.2}, true },
		glyph   = proc(_: engine.Asset_GUID, size_px: f32, _: rune) -> (text.Glyph, bool) { return {advance = 10.0, size = {8.0, size_px}}, true },
	}
	params := text.Layout_Params{size = 16.0, horizontal = .Left, vertical = .Top, wrap = true, overflow = .Overflow}
	quads := make([dynamic]text.Glyph_Quad); defer delete(quads)
	res := text.layout_text(&fake, params, "ABCDEFGHIJ", engine.Rect{size = {35.0, 200.0}}, &quads)
	testing.expect(t, res.ok && len(quads) == 10, "long word wrap must preserve all 10 runes")
}

@(test)
test_r3_p5_sequencer_tween_wrap_zero_quat_and_script_target :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)
	seq.register_builtin_tracks()

	root := engine.Transform_Handle(tc.scene.root.handle)
	target := engine.transform_new("Target", root)
	target_tr := engine.pool_get(&tc.world.transforms, engine.Handle(target))
	target_tr.is_active = false
	target_tr.rotation = {0, 0, 0, 0}

	sa := seq_scripts.ScriptSetActive{active = true}
	sctx := seq_core.Script_Ctx{target = engine.Ref_Local{handle = engine.Handle(target)}}
	seq_scripts.enter_ScriptSetActive(&sa, &sctx)
	testing.expect(t, target_tr.is_active, "ScriptSetActive must fall back to ctx.target")

	rtw := seq_tweens.TweenRotateLocalTo{to = {0, 0, 0, 0}}
	tctx := seq_core.Tween_Ctx{target = engine.Ref_Local{handle = engine.Handle(target)}}
	seq_tweens.evaluate_TweenRotateLocalTo(&rtw, 0.5, &tctx)
	testing.expect(t, !math.is_nan(target_tr.rotation.w) && abs(linalg.length(target_tr.rotation) - 1.0) < 1e-3, "zero quat normalized")

	dir_h := engine.transform_new("Director", root)
	_, dir_raw := engine.transform_add_comp(dir_h, .PlayableDirector)
	dir := cast(^seq.PlayableDirector)dir_raw; dir.wrap = .Loop
	trk_h := engine.transform_new("TweenTrack", dir_h)
	_, _ = engine.transform_add_comp(trk_h, .TimelineTrack)
	_, tt_raw := engine.transform_add_comp(trk_h, .TrackTween)
	(cast(^seq.TrackTween)tt_raw).target = engine.Ref_Local{handle = engine.Handle(target)}
	clip_h := engine.transform_new("TweenClip", trk_h)
	_, tc_raw := engine.transform_add_comp(clip_h, .TimelineClip)
	tclip := cast(^seq.TimelineClip)tc_raw; tclip.start = 0.5; tclip.duration = 0.5
	_, ct_raw := engine.transform_add_comp(clip_h, .ClipTween)
	append(&(cast(^seq.ClipTween)ct_raw).tweens, seq_tweens.TweenMoveLocalTo{to = {10, 0, 0}})

	target_tr.position = {0, 0, 0}
	seq.director_tick(dir, 0.9)
	testing.expect(t, target_tr.position.x > 7.5 && target_tr.position.x < 8.5, "mid-clip tween ~8")
	seq.director_tick(dir, 0.2)
	testing.expect(t, abs(target_tr.position.x - 10.0) < 1e-3, "loop-wrapped TrackTween clip must land at t=1.0")
	seq.director_stop(dir)
}

@(test)
test_r3_p5_cad_csg_control_rig_cycle_broken :: proc(t: ^testing.T) {
	manifest, ok := os.read_entire_file("core_components/cad_csg/haati.plugin", context.temp_allocator)
	testing.expect(t, ok == nil && !strings.contains(string(manifest), "control_rig"), "cad_csg manifest must not depend on control_rig")
	for p in ([2]string{"core_components/cad_csg/editor/cad_csg_editor.odin", "core_components/cad_csg/editor/cad_mesh_editor.odin"}) {
		src, err := os.read_entire_file(p, context.temp_allocator)
		testing.expect(t, err == nil && !strings.contains(string(src), "packages/control_rig"), "cad_csg/editor must not hard-import control_rig")
	}
}

@(test)
test_r4_5_mhft_overflow_and_bounds :: proc(t: ^testing.T) {
	hdr := text.Font_Header{version = text.FONT_VERSION, sampling = 64.0, padding = 8.0, ascent = 50.0, descent = 14.0, line_gap = 2.0, atlas_w = 0xFFFF_FFFF, atlas_h = 0xFFFF_FFFF}
	copy(hdr.magic[:], text.FONT_MAGIC)
	f, ok := text.font_parse(mem.ptr_to_bytes(&hdr))
	testing.expect(t, !ok, ".mhft atlas overflow bomb rejected"); if ok do text.font_destroy(&f)

	hdr.atlas_w = 0; hdr.atlas_h = 64
	f2, ok2 := text.font_parse(mem.ptr_to_bytes(&hdr))
	testing.expect(t, !ok2, ".mhft zero atlas_w rejected"); if ok2 do text.font_destroy(&f2)

	hdr.atlas_w = 16; hdr.atlas_h = 16; hdr.glyph_count = 1
	buf := make([dynamic]u8, 0, size_of(text.Font_Header) + size_of(text.Font_Glyph) + 256, context.temp_allocator)
	append(&buf, ..mem.ptr_to_bytes(&hdr))
	bad_g := text.Font_Glyph{codepoint = 'A', x0 = 10, y0 = 2, x1 = 4, y1 = 8, advance = 10}
	append(&buf, ..mem.ptr_to_bytes(&bad_g))
	for _ in 0 ..< 256 do append(&buf, 0)
	f3, ok3 := text.font_parse(buf[:])
	testing.expect(t, !ok3, ".mhft inverted glyph rect rejected"); if ok3 do text.font_destroy(&f3)
}

@(test)
test_r4_5_fmesh_oom_enum_and_no_stale_fallback :: proc(t: ^testing.T) {
	dir := _plug_tmp_dir("r4_5_fmesh")
	defer common.remove_tree(dir)
	oom_path, _      := filepath.join({dir, "oom.fmesh"}, context.temp_allocator)
	bad_enum_path, _ := filepath.join({dir, "bad_enum.fmesh"}, context.temp_allocator)
	missing_path, _  := filepath.join({dir, "does_not_exist.fmesh"}, context.temp_allocator)

	arch := cad_csg.CSG_Faker_Binary_Archetype{
		v2 = cad_csg.CSG_Faker_Binary_Archetype_V2{
			magic = cad_csg.CSG_FAKER_BINARY_MAGIC, version = cad_csg.CSG_FAKER_BINARY_VERSION,
			mesh_scale = {1, 1, 1}, margin = 0.02, material_preset = .Concrete, hull_count = 0xFFFF_FFFF,
		},
		blast_resistance = 1.0,
	}
	_ = os.write_entire_file(oom_path, mem.ptr_to_bytes(&arch))
	_, ok_oom := cad_csg.csg_read_faker_binary_header(oom_path)
	testing.expect(t, !ok_oom, ".fmesh OOM hull_count rejected")
	testing.expect_value(t, cad_csg.csg_spawn_faker_mesh_from_binary({}, oom_path), engine.Transform_Handle{})

	arch.hull_count = 0; arch.material_preset = cad_csg.CSG_Material_Preset(250)
	_ = os.write_entire_file(bad_enum_path, mem.ptr_to_bytes(&arch))
	_, ok_enum := cad_csg.csg_read_faker_binary_header(bad_enum_path)
	testing.expect(t, !ok_enum, ".fmesh bad enum rejected")
	testing.expect_value(t, cad_csg.csg_spawn_faker_mesh_from_binary({}, missing_path), engine.Transform_Handle{})
}

@(test)
test_r4_5_audio_biquad_nan_denormal_and_sidechain :: proc(t: ^testing.T) {
	nan_f, inf_f := math.nan_f32(), math.inf_f32(1)
	coeffs := audio.audio_biquad_lowpass_coeffs(nan_f, 48000.0)
	testing.expect(t, !math.is_nan(coeffs.b0) && !math.is_nan(coeffs.a1), "biquad coeffs finite on NaN cutoff")

	z1, z2: [audio.AUDIO_MAX_CHANNELS]f32
	z1[0] = 1e-35; z2[0] = 1e-35
	pcm := [4]f32{nan_f, inf_f, 0.0, 0.0}
	audio.audio_biquad_process_interleaved(pcm[:], 2, coeffs, &z1, &z2)
	for s in pcm do testing.expect(t, !math.is_nan(s) && !math.is_inf(s, 0), "biquad output finite")
	testing.expect(t, z1[0] == 0.0 && z2[0] == 0.0, "biquad flushes denormals to zero")

	env := audio.audio_sidechain_step_envelope(0.0, inf_f, 0.016)
	env2 := audio.audio_sidechain_step_envelope(env, 0.0, 0.016)
	testing.expect(t, !math.is_nan(env) && !math.is_inf(env, 0) && !math.is_nan(env2) && !math.is_inf(env2, 0), "sidechain clamps +Inf")
	testing.expect_value(t, audio.audio_sidechain_duck_gain(nan_f), f32(1.0))
}

@(test)
test_r4_5_physics_sdf_zero_quat_null_empty_hull_and_tiny_h :: proc(t: ^testing.T) {
	w := sdf.sdf_world_create(sdf.sdf_fast_config())
	defer sdf.sdf_world_destroy(w)

	zero_q := quaternion128(0)
	bid := sdf.sdf_add_box(w, {0, 2, 0}, {0.5, 0.5, 0.5}, zero_q, .Dynamic)
	testing.expect(t, sdf.sdf_body_is_valid(w, bid))
	b := &w.bodies[bid]
	testing.expect(t, !math.is_nan(real(b.rot)) && abs(real(b.rot) - 1.0) < 1e-4, "zero quat normalized")
	sdf.sdf_body_set_pose(w, bid, {0, 3, 0}, zero_q)
	testing.expect(t, !math.is_nan(real(b.rot)) && abs(real(b.rot) - 1.0) < 1e-4, "sdf_body_set_pose zero quat normalized")

	testing.expect_value(t, sdf.sdf_add_convex_proxy(w, nil, false, {0, 0, 0}), sdf.SDF_INVALID_BODY)
	testing.expect_value(t, sdf.sdf_add_mesh_sdf(w, nil, false), sdf.SDF_INVALID_BODY)
	testing.expect_value(t, sdf.sdf_add_faker_mesh(w, nil), sdf.SDF_INVALID_BODY)

	empty_cp := new(sdf.SDF_Convex_Proxy)
	empty_id := sdf.sdf_add_convex_proxy(w, empty_cp, true, {0, 0, 0}, body_type = .Static)
	testing.expect(t, sdf.sdf_body_is_valid(w, empty_id))
	_, hit_empty := sdf.sdf_raycast(w, {0, 0, -5}, {0, 0, 1}, 20.0, sdf.MASK_ALL, bid)
	testing.expect(t, !hit_empty, "empty convex hull must not hit rays")
	_, _, nan_in := sdf.sdf_eval_convex_planes_inside(empty_cp, {math.nan_f32(), 0, 0})
	testing.expect(t, !nan_in, "NaN point never inside hull")

	cid := sdf.sdf_add_cable(w, {0, 5, 0}, {0, 3, 0}, 6, 2.0, 0.02, 0.5, sdf.SDF_INVALID_BODY, bid, true, true)
	testing.expect(t, cid != sdf.SDF_INVALID_BODY)
	_ = sdf.sdf_step_cables(w, 1e-25)
	sdf.sdf_solve_joints_positional(w, 1e-25)
	testing.expect(t, !math.is_nan(b.pos.y) && !math.is_nan(b.vel.y), "tiny dt must not produce NaN")

	sdf.sdf_remove_body(w, bid)
	testing.expect(t, !w.cables[cid].strands[0].pin_end && w.cables[cid].strands[0].end_body == sdf.SDF_INVALID_BODY, "sdf_remove_body detaches cable")
}

@(test)
test_r4_5_zero_gravity_preserved_2d_and_3d :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	p3d.physics_shutdown()
	p3d.set_gravity({0, 0, 0})
	defer { p3d.physics_shutdown(); p3d.set_gravity(p3d.GRAVITY_DEFAULT) }
	p3d.physics_step(1.0 / 60.0)
	g3, _ := p3d.physics_sample_gravity_at(&tc.world, {0, 0, 0})
	testing.expect_value(t, g3, [3]f32{0, 0, 0})

	p2d.physics2d_shutdown()
	p2d.set_gravity({0, 0})
	defer { p2d.physics2d_shutdown(); p2d.set_gravity(p2d.GRAVITY_DEFAULT) }
	testing.expect_value(t, b2.World_GetGravity(p2d.world()), [2]f32{0, 0})
}

@(test)
test_r4_5_control_rig_path_traversal_and_nan_math :: proc(t: ^testing.T) {
	dir, _ := filepath.join({"builds", fmt.tprintf("_r4_5_poses_%d", os.get_pid())}, context.temp_allocator)
	common.remove_tree(dir)
	_ = os.make_directory_all(dir)
	defer common.remove_tree(dir)
	ok_p, _  := filepath.join({dir, "ok.mhpose"}, context.temp_allocator)
	nan_p, _ := filepath.join({dir, "nan.mhpose"}, context.temp_allocator)

	prof := crig.hand_pose_builtin_fallback_get(.Fist)
	testing.expect(t, !crig.hand_pose_profile_save_to_folder(prof, "../escaped", dir), "traversal rejected")
	testing.expect(t, !crig.hand_pose_profile_save_to_folder(prof, "sub/escaped", dir), "slash rejected")

	testing.expect(t, crig.hand_pose_profile_save_to_folder(prof, "ok", dir))
	loaded, lok := crig.hand_pose_profile_load_from_disk(ok_p, context.allocator)
	testing.expect(t, lok)
	if lok {
		testing.expect_value(t, crig.hand_pose_profile_name(&loaded), "Fist")
	}

	bad_prof := prof; bad_prof.thumb_sweep = math.nan_f32()
	testing.expect(t, crig.hand_pose_profile_save_to_folder(bad_prof, "nan", dir))
	_, bad_ok := crig.hand_pose_profile_load_from_disk(nan_p, context.allocator)
	testing.expect(t, !bad_ok, ".mhpose with NaN rejected")

	testing.expect_value(t, crig.look_rotation({math.nan_f32(), 0, 0}, {0, 1, 0}), engine.QUAT_IDENTITY)
	testing.expect_value(t, crig.from_to_rotation({0, 0, 0}, {0, 1, 0}), engine.QUAT_IDENTITY)
	q3 := crig.look_at_clamped({0, 0, 0}, {0, 0, 1}, {0, 1, 0}, {0, 0, 0, 0}, 45, 45)
	testing.expect(t, !math.is_nan(q3.x) && !math.is_nan(q3.w), "look_at_clamped finite on zero base_rot")
}
