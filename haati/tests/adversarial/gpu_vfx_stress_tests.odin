package adversarial_tests

// =============================================================================
// AAA GPU-Only SDF Particle Stress & Bottleneck Benchmark Suite
// =============================================================================
// Boots a real headless SDL3/Vulkan GPU device once, bakes a real enclosed
// 10m x 8m x 10m 2-cascade 3D World SDF room, and executes 4 heavy workloads:
//   1. 64K SDF bouncing sparks + 0-latency GPU sub-spawns + async contact ring
//   2. 64K spatial-hash Boids P2P + stage timing breakdown
//   3. 1,024 independent 64-node glowing ribbons + HDR indirect render pass
//   4. 250K full-pool bottleneck torture (SDF + Spatial Hash P2P + HDR Render)

import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"
import cs "haati:editor/code_studio"
import engine "haati:engine"
import gfx "haati:engine/gfx"
import vfx_bench "haati:engine_editor/vfx_bench"
import hot "haati:engine/hot_api"
import cad_csg "haati:packages/cad_csg"
import physics3d "haati:packages/physics3d"
import pg "haati:packages/haati_demos"
import common "haati:tests/common"

@(private = "file")
_print_benchmark_report :: proc(r: vfx_bench.Benchmark_Result) {
	fmt.printf(
		"\n[GPU_VFX BENCH] %s | steps=%d avg=%.3f ms p95=%.3f ms max=%.3f ms | %.2fM p/s | alive=%d coll=%d sub=%d p2p=%d contacts=%d ribbons=%d hash=%d(ovfl=%d)\n",
		r.name,
		r.steps_executed,
		r.avg_frame_ms,
		r.p95_frame_ms,
		r.max_frame_ms,
		r.particles_per_sec / 1_000_000.0,
		r.telemetry.alive_count,
		r.telemetry.collisions,
		r.telemetry.sub_spawns,
		r.telemetry.p2p_pairs,
		r.contacts_received,
		r.telemetry.active_ribbons,
		r.telemetry.hash_inserts,
		r.telemetry.hash_overflows,
	)
	if r.bottleneck_count > 0 {
		fmt.printf("  Ranked GPU Stage Bottlenecks:\n")
		for i in 0 ..< r.bottleneck_count {
			st := r.ranked_bottlenecks[i]
			fmt.printf("    #%d %-36s : %7.3f ms (%5.1f%%)\n", i + 1, st.stage, st.ms, st.pct)
		}
	}
}

@(test)
test_gpu_vfx_aaa_stress_suite :: proc(t: ^testing.T) {
	ok_init := gfx.init("Haati GPU VFX Stress", 128, 128, show = false)
	testing.expect(t, ok_init, "headless gfx.init must succeed for real Vulkan/GPU particle benchmark")
	if !ok_init do return
	defer gfx.shutdown()

	ok_sdf := vfx_bench.bake_benchmark_sdf_room()
	testing.expect(t, ok_sdf, "bake_benchmark_sdf_room must succeed")

	// 1. 64K SDF Bouncing Sparks + 0-Latency GPU Sub-Emitters + Async Contact Ring
	r_sparks := vfx_bench.run_headless_benchmark(vfx_bench.Benchmark_Config{
		name            = "64K SDF Sparks + Sub-Emitters + Contacts",
		particle_count  = 65536,
		steps           = 28,
		warmup_steps    = 14,
		dt              = 1.0 / 60.0,
		p2p_mode        = .None,
		sdf_mode        = .Bounce,
		render_mode     = .Sprite,
		blend_mode      = .Additive,
		sub_emit_count  = 4,
		report_contacts = true,
		profile_stages  = false,
		measure_render  = false,
	})
	_print_benchmark_report(r_sparks)
	testing.expect(t, r_sparks.ok, "64K SDF sparks benchmark must complete")
	testing.expect(t, r_sparks.telemetry.alive_count > 0, "64K SDF sparks must have live particles")
	testing.expect(t, r_sparks.telemetry.collisions > 0, "64K sparks in enclosed SDF room must trigger real GPU SDF collisions")
	testing.expect(t, r_sparks.telemetry.sub_spawns > 0, "SDF collisions must trigger 0-latency GPU sub-spawns")
	testing.expect(t, r_sparks.contacts_received > 0, "async contact ring must receive real SDF impact events")

	// 2. 64K Spatial-Hash Boids P2P + Stage Profile
	r_boids := vfx_bench.run_headless_benchmark(vfx_bench.Benchmark_Config{
		name            = "64K Spatial-Hash Boids P2P",
		particle_count  = 65536,
		steps           = 16,
		warmup_steps    = 6,
		dt              = 1.0 / 60.0,
		p2p_mode        = .Boids,
		sdf_mode        = .Bounce,
		render_mode     = .Sprite,
		blend_mode      = .Additive,
		neighbor_radius = 0.75,
		max_neighbors   = 12,
		sub_emit_count  = 0,
		report_contacts = false,
		profile_stages  = true,
		measure_render  = false,
	})
	_print_benchmark_report(r_boids)
	testing.expect(t, r_boids.ok, "64K Boids benchmark must complete")
	testing.expect(t, r_boids.telemetry.hash_inserts > 0, "spatial hash must index active P2P particles")
	testing.expect(t, r_boids.telemetry.p2p_pairs > 0, "2x2x2 spatial hash lookup must find real P2P neighbor pairs")

	// 3. 1,024 Independent 64-Node Glowing Ribbons + HDR Indirect Render
	r_ribbons := vfx_bench.run_headless_benchmark(vfx_bench.Benchmark_Config{
		name           = "1,024 Ribbons + HDR Indirect Render",
		particle_count = 1024,
		ribbon_count   = 1024,
		steps          = 16,
		warmup_steps   = 6,
		dt             = 1.0 / 60.0,
		p2p_mode       = .None,
		sdf_mode       = .Bounce,
		render_mode    = .Ribbon,
		blend_mode     = .Additive,
		profile_stages = false,
		measure_render = true,
		render_width   = 1280,
		render_height  = 720,
	})
	_print_benchmark_report(r_ribbons)
	testing.expect(t, r_ribbons.ok, "1,024 ribbons HDR render benchmark must complete")
	testing.expect(t, r_ribbons.telemetry.active_ribbons == 1024, "all 1,024 ribbons must remain active and scheduled for indirect draw")

	// 4. 250K Full-Pool Bottleneck Torture (SDF + Spatial Hash Fluid P2P + HDR Render)
	r_torture := vfx_bench.run_headless_benchmark(vfx_bench.Benchmark_Config{
		name            = "250K Full-Pool SDF + Fluid P2P + HDR Render",
		particle_count  = 250000,
		steps           = 16,
		warmup_steps    = 4,
		dt              = 1.0 / 60.0,
		p2p_mode        = .Fluid,
		sdf_mode        = .Bounce,
		render_mode     = .Sprite,
		blend_mode      = .Additive,
		neighbor_radius = 0.72,
		max_neighbors   = 12,
		sub_emit_count  = 0,
		report_contacts = false,
		profile_stages  = true,
		measure_render  = true,
		render_width    = 1280,
		render_height   = 720,
	})
	_print_benchmark_report(r_torture)
	testing.expect(t, r_torture.ok, "250K full-pool torture benchmark must complete")
	testing.expect(t, r_torture.telemetry.alive_count >= 200000, "250K pool must stay active through torture run")
}

@(test)
test_proving_ground_sdf_vfx_sanctuary_and_odin_examples :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer {
		engine.gpu_vfx_clear_all()
		engine.visual_script_reset_runtime_state()
		pg.proving_ground_unload_procedural_assets()
		common.teardown(tc)
	}

	root_h := engine.Transform_Handle(tc.scene.root.handle)
	sanctuary_ent := engine.transform_new("TestVFXSanctuary", root_h)
	comp := pg.SDFVFXSanctuary{
		owner       = sanctuary_ent,
		seed        = 42,
		include_sun = true,
	}
	pg.pg_btn_vfx_build(&comp)
	testing.expect(t, comp.has_built, "SDFVFXSanctuary build must mark has_built")

	emitter_count := 0
	sample_owner: engine.Transform_Handle
	if p := engine.g_p_u__v_f_x__emitters(&tc.world); p != nil {
		it := engine.pool_iterator(p)
		for em, _ in engine.pool_next(&it) {
			emitter_count += 1
			if !engine.pool_valid(&tc.world.transforms, engine.Handle(sample_owner)) {
				sample_owner = em.owner
			}
		}
	}
	testing.expectf(t, emitter_count >= 6, "SDF VFX Sanctuary must spawn >= 6 GPU_VFX_Emitter entities (got %d)", emitter_count)
	testing.expect(t, engine.pool_valid(&tc.world.transforms, engine.Handle(sample_owner)), "must capture a valid GPU_VFX_Emitter owner handle")

	runner_count := 0
	if p := engine.visual_script_runners(&tc.world); p != nil {
		it := engine.pool_iterator(p)
		for _, _ in engine.pool_next(&it) {
			runner_count += 1
		}
	}
	testing.expectf(t, runner_count >= 6, "SDF VFX Sanctuary must attach >= 6 VisualScriptRunner entities (got %d)", runner_count)

	csg_count := 0
	if p := cad_csg.c_s_g_volumes(&tc.world); p != nil {
		it := engine.pool_iterator(p)
		for _, _ in engine.pool_next(&it) {
			csg_count += 1
		}
	}
	testing.expectf(t, csg_count >= 1, "SDF VFX Sanctuary must spawn >= 1 CSGVolume collider/splitter (got %d)", csg_count)

	tick_procs := [?]string{
		"vfx_sdf_plasma_cascade_tick",
		"vfx_sdf_thermal_hearth_tick",
		"vfx_sdf_ribbon_helix_tick",
		"vfx_sdf_boids_flock_tick",
		"vfx_sdf_boids_lure_tick",
		"vfx_sdf_fluid_fountain_tick",
	}
	for pname in tick_procs {
		frame: hot.Hot_Call_Frame
		frame.inputs[2].pin_type = .Float
		frame.inputs[3].pin_type = .Vec3
		ok := engine.hot_proc_invoke(pname, sample_owner, 0.016, &frame)
		testing.expectf(t, ok, "registered @(hot_proc) '%s' must invoke cleanly", pname)
	}

	impact_frame: hot.Hot_Call_Frame
	impact_frame.inputs[0].pin_type = .Vec3
	impact_frame.inputs[0].val_vec3 = {1.0, 2.0, 3.0}
	impact_frame.inputs[1].pin_type = .Vec3
	impact_frame.inputs[1].val_vec3 = {0.0, 1.0, 0.0}
	impact_frame.inputs[2].pin_type = .Float
	impact_frame.inputs[2].val_f32 = 12.0
	ok_imp := engine.hot_proc_invoke("vfx_on_sdf_cascade_impact", sample_owner, 0.016, &impact_frame)
	testing.expect(t, ok_imp, "registered @(hot_proc) 'vfx_on_sdf_cascade_impact' must invoke cleanly")

	pg.pg_btn_vfx_clear(&comp)
	testing.expect(t, !comp.has_built, "SDFVFXSanctuary clear must reset has_built")
	after_clear := 0
	if p := engine.g_p_u__v_f_x__emitters(&tc.world); p != nil {
		it := engine.pool_iterator(p)
		for _, _ in engine.pool_next(&it) {
			after_clear += 1
		}
	}
	testing.expectf(t, after_clear == 0, "proving_ground_clear must destroy spawned emitters (remaining=%d)", after_clear)

	eng_r := engine.engine_root(context.temp_allocator)
	tmp_dir, _ := filepath.join({eng_r, "builds", fmt.tprintf("_vfx_ex_chk_%d", os.get_pid())}, context.temp_allocator)
	defer _ = os.remove_all(tmp_dir)

	written := pg.proving_ground_export_vfx_odin_examples(tmp_dir)
	testing.expectf(t, written == 5, "proving_ground_export_vfx_odin_examples must write all 5 files (wrote %d)", written)

	ok_chk, code, log_txt := common.run_odin_check_pkg_dir(tmp_dir)
	testing.expectf(t, ok_chk, "exported VFX .odin examples failed `odin check -vet-unused` (exit=%d):\n%s", code, log_txt)
}

@(test)
test_gpu_vfx_astronomical_spawn_rate_safety_clamp :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)

	ent := engine.transform_new("Hostile_Spark_Emitter", {})
	_, comp_ptr := engine.transform_add_comp(ent, .GPU_VFX_Emitter)
	comp := cast(^engine.GPU_VFX_Emitter)comp_ptr
	testing.expect(t, comp != nil, "GPU_VFX_Emitter must attach")
	if comp == nil do return
	comp.playing = true
	comp.burst_on_start = 1_000_000_000

	hostile_rates := [4]f32{1e12, 1e20, math.inf_f32(1), math.nan_f32()}
	for r in hostile_rates {
		comp.spawn_rate = r
		comp._burst_fired = false
		t0 := time.tick_now()
		engine.gpu_vfx_tick(1.0 / 60.0)
		ms := time.duration_milliseconds(time.tick_since(t0))
		testing.expectf(t, ms < 5.0, "hostile spawn_rate=%v + 1e9 burst MUST stay clamped (< 5 ms), took %.2f ms", r, ms)
		testing.expectf(t, !math.is_nan(comp._spawn_accum) && !math.is_inf(comp._spawn_accum, 0),
			"_spawn_accum must never become NaN/Inf (got %v)", comp._spawn_accum)
	}
}

@(test)
test_playtest_f9_flight_recorder_dump_and_ring_buffer :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)
	defer physics3d.physics_shutdown()

	cad_csg.csg_render_collector_init()
	_ = physics3d.physics_world_sdf()

	for i in 0 ..< 130 {
		engine.playtest_capture_record_frame(16.6 + f32(i % 5) * 0.1)
	}

	eng_r := engine.engine_root(context.temp_allocator)
	tmp_root, _ := filepath.join({eng_r, "builds", fmt.tprintf("_f9_cap_test_%d", os.get_pid())}, context.temp_allocator)
	_ = os.remove_all(tmp_root)
	defer _ = os.remove_all(tmp_root)

	ide_txt := cs.capture_active_ide_snapshot(context.temp_allocator)
	out_dir, ok := engine.playtest_capture_dump_now(ide_txt, "assets/scripts/test.bodin", tmp_root, context.temp_allocator)
	testing.expect(t, ok && out_dir != "", "playtest_capture_dump_now must succeed")
	if !ok do return

	for fname in ([3]string{"frame_ring.txt", "physics_csg_capture.txt", "ide_capture.txt"}) {
		fp, _ := filepath.join({out_dir, fname}, context.temp_allocator)
		raw, err := os.read_entire_file(fp, context.temp_allocator)
		testing.expectf(t, err == nil && len(raw) > 20, "F9 capture file %s must exist and be non-empty", fname)
		if fname == "frame_ring.txt" {
			testing.expect(t, strings.contains(string(raw), "120 samples"), "frame_ring.txt must cap rolling ring at 120 samples")
		}
		if fname == "physics_csg_capture.txt" {
			testing.expect(t, strings.contains(string(raw), "[Physics]") && strings.contains(string(raw), "[CSG]"),
				"physics_csg_capture.txt must contain both Physics and CSG provider sections")
		}
		if fname == "ide_capture.txt" {
			testing.expect(t, strings.contains(string(raw), "[CodeStudio]"), "ide_capture.txt must contain CodeStudio snapshot")
		}
	}
}
