package editor

import "core:fmt"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import "../engine"
import "../engine/gfx"
import vfx_bench "haati:engine_editor/vfx_bench"
import im "haati:external/odin-imgui"

@(private = "file")
_vfx_prof_state: struct {
	bench_particle_count: i32,
	bench_measure_render: bool,
	bench_enable_sdf:     bool,
	bench_enable_p2p:     bool,
	init_done:            bool,
}

@(editor_window={id="gpu_vfx_profiler", title="GPU VFX Profiler", icon="TUNE", width=780, height=640})
gpu_vfx_profiler_window_draw :: proc() {
	if !_vfx_prof_state.init_done {
		_vfx_prof_state.init_done            = true
		_vfx_prof_state.bench_particle_count = 250000
		_vfx_prof_state.bench_measure_render = true
		_vfx_prof_state.bench_enable_sdf     = true
		_vfx_prof_state.bench_enable_p2p     = true
	}

	p := thm.palette()
	widgets.text_coloredf(p.accent, "%s  Haati GPU-Only AAA SDF Particle Profiler", icons.ICON_MD_TUNE)
	im.TextDisabledUnformatted("262K GPU-resident pool | 65536x8 spatial hash P2P | 2-cascade World SDF | Non-blocking triple-buffered readback")
	im.Separator()

	tel := gfx.gpu_particles_last_telemetry()
	pool_frac := clamp(f32(tel.alive_count) / f32(gfx.VFX_MAX_PARTICLES), 0.0, 1.0)
	im.ProgressBar(pool_frac, {-1, 20}, fmt.ctprintf("GPU Pool Alive: %d / %d (%.1f%%)", tel.alive_count, gfx.VFX_MAX_PARTICLES, f32(pool_frac) * 100.0))

	if im.BeginTable("##vfx_live_stats", 4, im.TableFlags_BordersInnerV | im.TableFlags_RowBg) {
		im.TableNextRow()
		im.TableSetColumnIndex(0); widgets.textf("Sprite Add: %d", tel.sprite_add_drawn)
		im.TableSetColumnIndex(1); widgets.textf("Sprite Alpha: %d", tel.sprite_alpha_drawn)
		im.TableSetColumnIndex(2); widgets.textf("Smoke Plumes: %d", tel.smoke_drawn)
		im.TableSetColumnIndex(3); widgets.textf("Active Ribbons: %d", tel.active_ribbons)

		im.TableNextRow()
		im.TableSetColumnIndex(0); widgets.textf("SDF Collisions: %d", tel.collisions)
		im.TableSetColumnIndex(1); widgets.textf("GPU Sub-Spawns: %d", tel.sub_spawns)
		im.TableSetColumnIndex(2); widgets.textf("P2P Checks: %d", tel.p2p_pairs)
		im.TableSetColumnIndex(3); widgets.textf("Hash Inserts/Ovfl: %d / %d", tel.hash_inserts, tel.hash_overflows)

		im.TableNextRow()
		im.TableSetColumnIndex(0); widgets.textf("Free Stack: %d", tel.dead_count)
		im.TableSetColumnIndex(1); widgets.textf("Contacts/Frame: %d", tel.contact_count)
		im.TableSetColumnIndex(2); widgets.textf("Total Contacts: %d", engine.gpu_vfx_total_contacts())
		im.TableSetColumnIndex(3); im.TextDisabledUnformatted("CPU Sim Fallback: None (GPU Only)")
		im.EndTable()
	}

	im.Spacing()
	im.Separator()
	widgets.text_coloredf(p.accent, "Volumetric Smoke & World Radiance Tuning")
	dens, rad_b, scatter_g := gfx.gpu_particles_get_volumetric_tuning()
	changed := false
	if im.SliderFloat("Smoke Density", &dens, 0.1, 4.0, "%.2f") do changed = true
	if im.SliderFloat("SDF Radiance Boost", &rad_b, 0.0, 4.0, "%.2f") do changed = true
	if im.SliderFloat("Forward Scatter (HG g)", &scatter_g, -0.7, 0.8, "%.2f") do changed = true
	if changed {
		gfx.gpu_particles_set_volumetric_tuning(dens, rad_b, scatter_g)
	}

	im.Spacing()
	im.Separator()
	widgets.text_coloredf(p.accent, "Live GPU Stress Presets (Active Scene)")
	if im.Button(fmt.ctprintf("%s 64K SDF Sparks", icons.ICON_MD_PLAY_ARROW)) {
		vfx_bench.spawn_stress_scene_preset(0)
	}
	im.SameLine()
	if im.Button(fmt.ctprintf("%s 64K Boids + Heat Smoke", icons.ICON_MD_PLAY_ARROW)) {
		vfx_bench.spawn_stress_scene_preset(1)
	}
	im.SameLine()
	if im.Button(fmt.ctprintf("%s 1,024 Ribbons", icons.ICON_MD_PLAY_ARROW)) {
		vfx_bench.spawn_stress_scene_preset(2)
	}
	im.SameLine()
	if im.Button("Clear GPU Pool") {
		engine.gpu_vfx_clear_all()
	}

	im.Spacing()
	im.Separator()
	widgets.text_coloredf(p.accent, "Measured Hardware GPU Bottleneck Analyzer")
	im.SliderInt("Benchmark Particle Count", &_vfx_prof_state.bench_particle_count, 4096, gfx.VFX_MAX_PARTICLES, "%d")
	im.Checkbox("Enable 2-Cascade World SDF Collision", &_vfx_prof_state.bench_enable_sdf)
	im.SameLine()
	im.Checkbox("Enable Spatial-Hash P2P", &_vfx_prof_state.bench_enable_p2p)
	im.SameLine()
	im.Checkbox("Include HDR Indirect Render", &_vfx_prof_state.bench_measure_render)

	if im.Button(fmt.ctprintf("%s Run Differential GPU Stage Benchmark", icons.ICON_MD_PLAY_ARROW), {-1, 28}) {
		_ = vfx_bench.bake_benchmark_sdf_room()
		_ = vfx_bench.run_headless_benchmark(vfx_bench.Benchmark_Config{
			name            = "Profiler Interactive GPU Torture",
			particle_count  = u32(_vfx_prof_state.bench_particle_count),
			steps           = 12,
			warmup_steps    = 2,
			dt              = 1.0 / 60.0,
			p2p_mode        = _vfx_prof_state.bench_enable_p2p ? .Fluid : .None,
			sdf_mode        = _vfx_prof_state.bench_enable_sdf ? .Bounce : .None,
			render_mode     = .Sprite,
			blend_mode      = .Additive,
			neighbor_radius = 0.72,
			max_neighbors   = 12,
			sub_emit_count  = 2,
			report_contacts = true,
			profile_stages  = true,
			measure_render  = _vfx_prof_state.bench_measure_render,
			render_width    = 1280,
			render_height   = 720,
		})
	}

	bench := vfx_bench.last_benchmark()
	if bench.ok {
		im.Spacing()
		widgets.textf(
			"Last Run (%s): Avg %.2f ms | P95 %.2f ms | Max %.2f ms | %.2f M particles/s",
			bench.name, bench.avg_frame_ms, bench.p95_frame_ms, bench.max_frame_ms, bench.particles_per_sec / 1_000_000.0,
		)
		if bench.bottleneck_count > 0 && im.BeginTable("##vfx_bottlenecks", 4, im.TableFlags_Borders | im.TableFlags_RowBg) {
			im.TableSetupColumn("Rank", {.WidthFixed}, 44)
			im.TableSetupColumn("GPU Stage", {.WidthStretch})
			im.TableSetupColumn("Time (ms)", {.WidthFixed}, 85)
			im.TableSetupColumn("Share", {.WidthFixed}, 120)
			im.TableHeadersRow()
			for i in 0 ..< bench.bottleneck_count {
				st := bench.ranked_bottlenecks[i]
				im.TableNextRow()
				im.TableSetColumnIndex(0); widgets.textf("#%d", i + 1)
				im.TableSetColumnIndex(1); im.TextUnformatted(fmt.ctprintf("%s", st.stage))
				im.TableSetColumnIndex(2); widgets.textf("%.3f", st.ms)
				im.TableSetColumnIndex(3)
				im.ProgressBar(f32(clamp(st.pct / 100.0, 0.0, 1.0)), {-1, 14}, fmt.ctprintf("%.1f%%", st.pct))
			}
			im.EndTable()
		}
	}
}
