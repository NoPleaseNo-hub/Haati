package tests

// =============================================================================
// Round 10 Regression Suite:
//   1. Reflection Probe Sky Default & Directional Ambient Priority + Unused DLL Purge
//   2. Dynamic NavMesh Obstacle Move Tracking, Small-Island Pruning & Contour Simplification
//   3. Screen-Space Fluid Rendering (.Liquid / .Liquid_Gel) Presets & Sub-Template Guard
//   4. Non-Recursive VFX Impact Callback -> Gameplay Event Bus
// =============================================================================

import "core:math"
import "core:math/linalg"
import "core:os"
import "core:testing"

import engine "haati:engine"
import gfx "haati:engine/gfx"
import hot "haati:engine/hot_api"
import hs "haati:hot_scripts"

@(private = "file")
_r10_make_box_mesh :: proc(hx, hy, hz: f32, alloc := context.temp_allocator) -> ([dynamic]gfx.Vertex, [dynamic]u32) {
	verts := make([dynamic]gfx.Vertex, 0, 24, alloc)
	inds  := make([dynamic]u32, 0, 36, alloc)
	w := [4]u8{255, 255, 255, 255}
	faces := [6][5][3]f32{
		{{-hx, -hy,  hz}, { hx, -hy,  hz}, { hx,  hy,  hz}, {-hx,  hy,  hz}, { 0,  0,  1}},
		{{ hx, -hy, -hz}, {-hx, -hy, -hz}, {-hx,  hy, -hz}, { hx,  hy, -hz}, { 0,  0, -1}},
		{{ hx, -hy,  hz}, { hx, -hy, -hz}, { hx,  hy, -hz}, { hx,  hy,  hz}, { 1,  0,  0}},
		{{-hx, -hy, -hz}, {-hx, -hy,  hz}, {-hx,  hy,  hz}, {-hx,  hy, -hz}, {-1,  0,  0}},
		{{-hx,  hy,  hz}, { hx,  hy,  hz}, { hx,  hy, -hz}, {-hx,  hy, -hz}, { 0,  1,  0}},
		{{-hx, -hy, -hz}, { hx, -hy, -hz}, { hx, -hy,  hz}, {-hx, -hy,  hz}, { 0, -1,  0}},
	}
	uvs := [4][2]f32{{0, 1}, {1, 1}, {1, 0}, {0, 0}}
	for f in faces {
		bv := u32(len(verts))
		for k in 0 ..< 4 {
			append(&verts, gfx.Vertex{position = f[k], normal = f[4], uv = uvs[k], color = w})
		}
		append(&inds, bv + 0, bv + 1, bv + 2, bv + 0, bv + 2, bv + 3)
	}
	return verts, inds
}

@(test)
test_r10_probe_defaults_directional_ambient_and_unused_dll_purged :: proc(t: ^testing.T) {
	// 1. Unused 9.45 MB libshaderc_shared.dll must stay purged (glslc is statically linked).
	testing.expect(t, !os.exists("tools/shader_tools/libshaderc_shared.dll"), "unused libshaderc_shared.dll must not exist")

	// 2. Default reflection probe void mode must be .Auto_From_Sun (dark sunless rooms stay black, sunlit outdoors reflect sky).
	testing.expect_value(t, engine.gi_probe_settings.void_mode, engine.Void_Environment_Mode.Auto_From_Sun)

	// 3. scene_collect_lights must prefer Directional light ambient even when a Point light with ambient=0 precedes it.
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	root := engine.Transform_Handle(tc.scene.root.handle)

	pt_h := engine.transform_new("PointFirst", root)
	_, pt_raw := engine.transform_add_comp(pt_h, .Light)
	pt := cast(^engine.Light)pt_raw
	pt.type = .Point
	pt.intensity = 2.5
	pt.range = 10.0
	pt.ambient = 0.0

	sun_h := engine.transform_new("SunSecond", root)
	_, sun_raw := engine.transform_add_comp(sun_h, .Light)
	sun := cast(^engine.Light)sun_raw
	sun.type = .Directional
	sun.intensity = 2.6
	sun.ambient = 0.07

	buf: [8]gfx.Light
	cnt, amb := engine.scene_collect_lights(buf[:])
	testing.expect_value(t, cnt, 2)
	testing.expectf(t, abs(amb - 0.07) < 1e-4, "expected Directional ambient 0.07 despite Point light at index 0, got %.4f", amb)
}

@(test)
test_r10_navmesh_dynamic_move_small_island_prune_and_contour_simplify :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	engine.mesh_cache_init()
	defer engine.mesh_cache_shutdown()
	engine.job_system_init()
	defer engine.nav_tiled_reset()
	defer engine.navmesh_clear_active()

	FLOOR_GUID  :: engine.Asset_GUID{0x10, 0x0A, 0x01, 0x01, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x01}
	PILLAR_GUID :: engine.Asset_GUID{0x10, 0x0A, 0x01, 0x02, 0x4D, 0x91, 0x4B, 0x28, 0x9E, 0x63, 0x1C, 0x8A, 0x50, 0xF2, 0xD9, 0x02}

	fv, fi := _r10_make_box_mesh(12.0, 0.25, 12.0, context.temp_allocator)
	engine.mesh_upsert_procedural(FLOOR_GUID, fv[:], fi[:], nil, true, false)
	defer engine.mesh_remove_procedural(FLOOR_GUID, false)

	pv, pi := _r10_make_box_mesh(0.65, 1.0, 0.65, context.temp_allocator)
	engine.mesh_upsert_procedural(PILLAR_GUID, pv[:], pi[:], nil, true, false)
	defer engine.mesh_remove_procedural(PILLAR_GUID, false)

	root := engine.Transform_Handle(tc.scene.root.handle)

	// Static floor slab (top at y = 0.0)
	floor_h := engine.transform_new("R10_Floor", root)
	engine.transform_set_world_position(floor_h, {0, -0.25, 0})
	if _, mf := engine.transform_add_comp(floor_h, .MeshFilter); mf != nil {
		(cast(^engine.MeshFilter)mf).mesh = engine.PPtr{guid = FLOOR_GUID}
	}
	if _, mr := engine.transform_add_comp(floor_h, .MeshRenderer); mr != nil {
		(cast(^engine.MeshRenderer)mr).enabled = true
	}

	// Static rotated 1.3m x 2.0m x 1.3m pillar at {3.0, 1.0, 3.0} (top at y = 2.0)
	pillar_h := engine.transform_new("R10_Static_Pillar", root)
	engine.transform_set_world_position(pillar_h, {3.0, 1.0, 3.0})
	engine.transform_set_world_rotation(pillar_h, engine.quat_from_euler_xyz(0, 35.0, 0))
	if _, mf := engine.transform_add_comp(pillar_h, .MeshFilter); mf != nil {
		(cast(^engine.MeshFilter)mf).mesh = engine.PPtr{guid = PILLAR_GUID}
	}
	if _, mr := engine.transform_add_comp(pillar_h, .MeshRenderer); mr != nil {
		(cast(^engine.MeshRenderer)mr).enabled = true
	}

	// Dynamic obstacle at {-3.0, 1.0, 3.0} MUST NOT carve a hole in the static NavMesh
	dyn_h := engine.transform_new("R10_Dynamic_Crate", root)
	engine.transform_set_world_position(dyn_h, {-3.0, 1.0, 3.0})
	if _, mf := engine.transform_add_comp(dyn_h, .MeshFilter); mf != nil {
		(cast(^engine.MeshFilter)mf).mesh = engine.PPtr{guid = PILLAR_GUID}
	}
	if _, mr := engine.transform_add_comp(dyn_h, .MeshRenderer); mr != nil {
		r := cast(^engine.MeshRenderer)mr
		r.enabled = true
		r.mobility = .Dynamic
	}

	w := engine.ctx_world()
	baked := engine.nav_tiled_rebake_bounds_sync(w, {-10, -1, -10}, {10, 4, 10}, agent_radius = 0.35, max_slope_deg = 45.0)
	testing.expect(t, baked, "initial tiled navmesh bake must succeed")

	{
		nm := engine.navmesh_read_lock()
		defer engine.navmesh_read_unlock()
		testing.expect(t, nm != nil && len(nm.polys) > 0, "active navmesh must have walkable polygons")
		if nm != nil {
			// 1. Small-island pruning: ZERO walkable polygons sitting on top of the 1.3m pillar (y > 1.2)
			top_scrap_count := 0
			for &p in nm.polys {
				if p.center.y > 1.2 {
					top_scrap_count += 1
				}
			}
			testing.expect_value(t, top_scrap_count, 0)

			// 2. Contour simplification: a flat floor + 1 rotated box should NOT explode into hundreds of 0.25m stair-step quads
			testing.expectf(t, len(nm.polys) < 120, "contour-simplified tile mesh should stay compact (<120 polys), got %d", len(nm.polys))

			// 3. Static pillar at (3, 0, 3) carves a hole; dynamic crate at (-3, 0, 3) does NOT carve a hole
			_, hit_old, ok_old := engine.navmesh_find_nearest_point(nm, {3.0, 0.0, 3.0})
			if ok_old {
				d_old := linalg.length([2]f32{hit_old.x - 3.0, hit_old.z - 3.0})
				testing.expectf(t, d_old > 0.60, "static pillar center (3,3) must be carved out (nearest walkable dist=%.3f)", d_old)
			}
			_, hit_dyn, ok_dyn := engine.navmesh_find_nearest_point(nm, {-3.0, 0.0, 3.0})
			testing.expect(t, ok_dyn, "floor under .Dynamic crate must remain walkable")
			if ok_dyn {
				d_dyn := linalg.length([2]f32{hit_dyn.x - (-3.0), hit_dyn.z - 3.0})
				testing.expectf(t, d_dyn < 0.25, ".Dynamic crate must not carve NavMesh hole (dist=%.3f)", d_dyn)
			}
		}
	}

	// 4. Prime obstacle tracker baseline, then move the static pillar from {3,1,3} -> {-4,1,-4}
	engine.nav_tiled_sync_dynamic_obstacles(w, immediate = true)
	engine.transform_set_world_position(pillar_h, {-4.0, 1.0, -4.0})
	engine.nav_tiled_sync_dynamic_obstacles(w, immediate = true)
	testing.expect(t, engine.nav_tiled_has_pending_work(), "moving a static obstacle must dirty affected NavMesh tiles")

	engine.nav_tiled_flush_all()
	{
		nm2 := engine.navmesh_read_lock()
		defer engine.navmesh_read_unlock()
		testing.expect(t, nm2 != nil && len(nm2.polys) > 0, "rebuilt navmesh after move must be valid")
		if nm2 != nil {
			// Old pillar spot (3, 0, 3) MUST now be healed (walkable!)
			_, healed, ok_healed := engine.navmesh_find_nearest_point(nm2, {3.0, 0.0, 3.0})
			testing.expect(t, ok_healed, "old pillar position (3,3) must heal after pillar moves away")
			if ok_healed {
				d_heal := linalg.length([2]f32{healed.x - 3.0, healed.z - 3.0})
				testing.expectf(t, d_heal < 0.25, "old pillar spot (3,3) should be walkable again (dist=%.3f)", d_heal)
			}
			// New pillar spot (-4, 0, -4) MUST now be carved out!
			_, carved, ok_carved := engine.navmesh_find_nearest_point(nm2, {-4.0, 0.0, -4.0})
			if ok_carved {
				d_carve := linalg.length([2]f32{carved.x - (-4.0), carved.z - (-4.0)})
				testing.expectf(t, d_carve > 0.60, "new pillar spot (-4,-4) must be carved out (dist=%.3f)", d_carve)
			}
		}
	}

	// 5. Deleting the static pillar must dirty & heal its hole even with immediate = false!
	engine.transform_destroy(pillar_h)
	engine.nav_tiled_sync_dynamic_obstacles(w, immediate = false)
	testing.expect(t, engine.nav_tiled_has_pending_work(), "deleting a static obstacle must immediately dirty affected NavMesh tiles")
	engine.nav_tiled_flush_all()
	{
		nm3 := engine.navmesh_read_lock()
		defer engine.navmesh_read_unlock()
		testing.expect(t, nm3 != nil && len(nm3.polys) > 0, "rebuilt navmesh after delete must be valid")
		if nm3 != nil {
			_, healed_del, ok_del := engine.navmesh_find_nearest_point(nm3, {-4.0, 0.0, -4.0})
			testing.expect(t, ok_del, "deleted pillar spot (-4,-4) must heal")
			if ok_del {
				d_del := linalg.length([2]f32{healed_del.x - (-4.0), healed_del.z - (-4.0)})
				testing.expectf(t, d_del < 0.25, "deleted pillar spot (-4,-4) should be walkable again (dist=%.3f)", d_del)
			}
		}
	}
}

@(test)
test_r10_ssfr_liquid_presets_and_non_recursive_vfx_contact :: proc(t: ^testing.T) {
	// 1. Liquid_Gel and Fluid_Splash presets must bind VFX_RENDER_LIQUID + cohesive P2P fluid mode
	//    and switching from .Boids_Swarm -> .Liquid_Gel must NOT bleed stale attractor_strength!
	em_gel: engine.GPU_VFX_Emitter
	engine.reset_GPU_VFX_Emitter(&em_gel)
	engine.gpu_vfx_apply_preset(&em_gel, .Boids_Swarm)
	testing.expect(t, em_gel.attractor_strength > 0.0, "Boids_Swarm sets attractor_strength")
	engine.gpu_vfx_apply_preset(&em_gel, .Liquid_Gel)
	testing.expect_value(t, em_gel.render_mode, gfx.Vfx_Render_Mode.Liquid)
	testing.expect_value(t, em_gel.p2p_mode, gfx.Vfx_P2P_Mode.Fluid)
	testing.expect_value(t, em_gel.attractor_strength, f32(0.0))
	testing.expect(t, em_gel.cohesion_or_buoyancy >= 4.0, "Liquid_Gel must enable strong cohesive surface tension")

	em_splash: engine.GPU_VFX_Emitter
	engine.reset_GPU_VFX_Emitter(&em_splash)
	engine.gpu_vfx_apply_preset(&em_splash, .Fluid_Splash)
	testing.expect_value(t, em_splash.render_mode, gfx.Vfx_Render_Mode.Liquid)

	// 2. vfx_on_sdf_cascade_impact must NEVER call vfx_emit_burst recursively; it emits a gameplay event instead.
	@(static) burst_called: int
	@(static) event_called: int
	@(static) last_speed: f32
	burst_called = 0
	event_called = 0
	last_speed   = 0

	fake_api: hot.Engine_Hot_API
	fake_api.vfx_emit_burst = proc "c" (_: hot.Hot_Entity, _: i32, _: [3]f32, _: bool) {
		burst_called += 1
	}
	fake_api.emit_gameplay_event = proc "c" (_: cstring, _, _: hot.Hot_Entity, vec: [4]f32, _: u32) -> hot.Hot_Gameplay_Tag {
		event_called += 1
		last_speed = vec.w
		return 1
	}

	frame: hot.Hot_Call_Frame
	frame.inputs[0] = hot.Hot_Slot{pin_type = .Vec3, val_vec3 = {1.0, 2.0, 3.0}}
	frame.inputs[1] = hot.Hot_Slot{pin_type = .Vec3, val_vec3 = {0.0, 1.0, 0.0}}
	frame.inputs[2] = hot.Hot_Slot{pin_type = .Float, val_f32 = 7.5}

	hs.vfx_on_sdf_cascade_impact(&fake_api, {}, 0.016, &frame)
	testing.expect_value(t, burst_called, 0)
	testing.expect_value(t, event_called, 1)
	testing.expect(t, math.abs(last_speed - 7.5) < 1e-4, "gameplay event must carry impact speed")
}
