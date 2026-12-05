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
import "core:os"
import "core:path/filepath"
import "core:testing"
import engine "haati:engine"
import gfx "haati:engine/gfx"
import hot "haati:engine/hot_api"
import cad_csg "haati:packages/cad_csg"
import pg "haati:packages/proving_ground"
import common "haati:tests/common"

@(private = "file")
_print_benchmark_report :: proc(r: gfx.Gpu_Vfx_Benchmark_Result) {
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

	ok_sdf := gfx.gpu_particles_bake_benchmark_sdf_room()
	testing.expect(t, ok_sdf, "gpu_particles_bake_benchmark_sdf_room must succeed")

	// 1. 64K SDF Bouncing Sparks + 0-Latency GPU Sub-Emitters + Async Contact Ring
	r_sparks := gfx.gpu_particles_run_headless_benchmark(gfx.Gpu_Vfx_Benchmark_Config{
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
	r_boids := gfx.gpu_particles_run_headless_benchmark(gfx.Gpu_Vfx_Benchmark_Config{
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
	r_ribbons := gfx.gpu_particles_run_headless_benchmark(gfx.Gpu_Vfx_Benchmark_Config{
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
	r_torture := gfx.gpu_particles_run_headless_benchmark(gfx.Gpu_Vfx_Benchmark_Config{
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

	odin_bin, _ := filepath.join({eng_r, "tools", "odin", "odin.exe"}, context.temp_allocator)
	haati_dir, _ := filepath.join({eng_r, "haati"}, context.temp_allocator)
	chk_log, _ := filepath.join({tmp_dir, "chk.log"}, context.temp_allocator)
	haati_flag := fmt.tprintf("-collection:haati=%s", haati_dir)

	bp, started := engine.bg_process_start_to_file(
		eng_r,
		{odin_bin, "check", tmp_dir, haati_flag, "-no-entry-point", "-ignore-unknown-attributes", "-vet-unused"},
		nil,
		chk_log,
	)
	testing.expect(t, started, "bundled odin.exe check for exported VFX .odin examples must launch")
	exited, code := engine.bg_process_wait(&bp, 60000)
	log_raw, _ := os.read_entire_file(chk_log, context.temp_allocator)
	testing.expectf(t, exited && code == 0, "exported VFX .odin examples failed `odin check -vet-unused` (exit=%d):\n%s", code, string(log_raw))
}
