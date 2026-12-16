package vfx_bench

// Editor/test-only GPU VFX benchmark harness, enclosed SDF room baker, and
// stress scene preset launcher. Relocated out of `haati/engine` & `haati/engine/gfx`
// so shipping standalone `app` binaries carry zero profiler/benchmark overhead.

import "core:math"
import "core:slice"
import "haati:engine"
import "haati:engine/gfx"
import sdl "vendor:sdl3"

Benchmark_Config :: struct {
	name:            string,
	particle_count:  u32,
	ribbon_count:    u32,
	steps:           i32,
	warmup_steps:    i32,
	dt:              f32,
	p2p_mode:        gfx.Vfx_P2P_Mode,
	sdf_mode:        gfx.Vfx_Sdf_Mode,
	render_mode:     gfx.Vfx_Render_Mode,
	blend_mode:      gfx.Vfx_Blend_Mode,
	neighbor_radius: f32,
	max_neighbors:   f32,
	sub_emit_count:  f32,
	report_contacts: bool,
	profile_stages:  bool,
	measure_render:  bool,
	render_width:    i32,
	render_height:   i32,
}

Stage_Cost :: struct {
	stage: string,
	ms:    f64,
	pct:   f64,
}

Benchmark_Result :: struct {
	ok:                 bool,
	name:               string,
	steps_executed:     i32,
	total_ms:           f64,
	avg_frame_ms:       f64,
	p95_frame_ms:       f64,
	max_frame_ms:       f64,
	particles_per_sec:  f64,
	telemetry:          gfx.Gpu_Vfx_Telemetry,
	contacts_received:  i32,
	spawn_clear_ms:     f64,
	hash_build_ms:      f64,
	sim_baseline_ms:    f64,
	sim_sdf_extra_ms:   f64,
	sim_p2p_extra_ms:   f64,
	finalize_ms:        f64,
	render_ms:          f64,
	ranked_bottlenecks: [6]Stage_Cost,
	bottleneck_count:   int,
}

@(private = "file") _last_result: Benchmark_Result
@(private = "file") _preset_seed: u32 = 1

last_benchmark :: proc() -> Benchmark_Result {
	return _last_result
}

bake_benchmark_sdf_room :: proc() -> bool {
	obbs := [6]gfx.SDF_OBB{
		{center_pad = {0, -0.5, 0, 0},  axis_x_hx = {1, 0, 0, 6.0}, axis_y_hy = {0, 1, 0, 0.5}, axis_z_hz = {0, 0, 1, 6.0}, albedo_rough = {0.4, 0.4, 0.4, 0.7}},
		{center_pad = {0, 8.5, 0, 0},   axis_x_hx = {1, 0, 0, 6.0}, axis_y_hy = {0, 1, 0, 0.5}, axis_z_hz = {0, 0, 1, 6.0}, albedo_rough = {0.35, 0.35, 0.35, 0.8}},
		{center_pad = {5.5, 4.0, 0, 0}, axis_x_hx = {1, 0, 0, 0.5}, axis_y_hy = {0, 1, 0, 4.5}, axis_z_hz = {0, 0, 1, 6.0}, albedo_rough = {0.45, 0.42, 0.40, 0.7}},
		{center_pad = {-5.5, 4.0, 0, 0}, axis_x_hx = {1, 0, 0, 0.5}, axis_y_hy = {0, 1, 0, 4.5}, axis_z_hz = {0, 0, 1, 6.0}, albedo_rough = {0.45, 0.42, 0.40, 0.7}},
		{center_pad = {0, 4.0, 5.5, 0}, axis_x_hx = {1, 0, 0, 6.0}, axis_y_hy = {0, 1, 0, 4.5}, axis_z_hz = {0, 0, 1, 0.5}, albedo_rough = {0.45, 0.42, 0.40, 0.7}},
		{center_pad = {0, 4.0, -5.5, 0}, axis_x_hx = {1, 0, 0, 6.0}, axis_y_hy = {0, 1, 0, 4.5}, axis_z_hz = {0, 0, 1, 0.5}, albedo_rough = {0.45, 0.42, 0.40, 0.7}},
	}
	return gfx.sdf_bake_standalone_obbs(obbs[:], {-12, -4, -12}, 0.25, {-48, -16, -48}, 1.0)
}

spawn_stress_scene_preset :: proc(preset_id: int) {
	engine.gpu_vfx_clear_all()
	_ = bake_benchmark_sdf_room()

	em := gfx.Gpu_Vfx_Emitter{
		pos_radius    = {0, 4.0, 0, 1.8},
		dir_spread    = {0, 1.0, 0, 1.2},
		vel_life      = {4.0, 12.0, 3.5, 6.0},
		size_rot      = {0.14, 0.05, 0.28, 0.8},
		color_start   = {2.8, 1.15, 0.25, 1.0},
		color_end     = {0.4, 0.12, 0.9, 0.0},
		physics       = {9.81, 0.22, 0.72, 0.14},
		turbulence    = {3.2, 0.8, 0.3, 1.8},
		sdf_params    = {f32(gfx.Vfx_Sdf_Mode.Bounce), 0.08, 1, 0},
		p2p_params    = {f32(gfx.Vfx_P2P_Mode.None), 0.72, 4.5, 2.2},
		p2p_extra     = {1.4, 12, f32(engine.GPU_VFX_USER_SLOTS), 3},
		render_params = {f32(gfx.Vfx_Render_Mode.Sprite), f32(gfx.Vfx_Blend_Mode.Additive), 1, 0},
		flags         = {1, 255, 0, 0},
	}

	spawn_total := 65536
	switch preset_id {
	case 0:
		em.sdf_params.x = f32(gfx.Vfx_Sdf_Mode.Bounce)
	case 1:
		em.physics.x       = 0.0
		em.p2p_params.x    = f32(gfx.Vfx_P2P_Mode.Boids)
		em.attractor_pos   = {0, 3.0, 0, 3.5}
		em.color_start     = {0.4, 1.9, 3.2, 1.0}
		em.color_end       = {0.8, 0.3, 2.4, 0.0}
		em.p2p_extra.z     = f32(engine.GPU_VFX_USER_SLOTS + 4)
		em.p2p_extra.w     = 1
	case 2:
		spawn_total        = gfx.VFX_MAX_RIBBONS
		em.physics.x       = 0.0
		em.vel_life        = {5.0, 10.0, 8.0, 12.0}
		em.size_rot        = {0.22, 0.04, 0, 0}
		em.turbulence.x    = 8.0
		em.attractor_pos   = {0, 3.5, 0, 5.5}
		em.render_params.x = f32(gfx.Vfx_Render_Mode.Ribbon)
		em.p2p_extra.z     = -1
		em.p2p_extra.w     = 0
	}

	gfx.gpu_particles_queue_emitter(255, em)
	rem := spawn_total
	for rem > 0 {
		b := min(rem, 16384)
		_preset_seed += 1
		gfx.gpu_particles_queue_spawn(gfx.Gpu_Vfx_Spawn_Req{
			pos_speed    = {0, 4.0, 0, -1},
			dir          = {0, 1, 0},
			count        = u32(b),
			col_override = {0, 0, 0, -1},
			meta         = {255, _preset_seed, transmute(u32)f32(1.5), 0},
		})
		rem -= b
	}
	gfx.gpu_particles_step(1.0 / 60.0, 0, {0.4, 0, 0.1}, true)
}

run_headless_benchmark :: proc(cfg: Benchmark_Config) -> Benchmark_Result {
	res := Benchmark_Result{name = cfg.name}
	dev := gfx.device()
	if dev == nil || !gfx.gpu_particles_bench_prepare() do return res

	em0 := gfx.Gpu_Vfx_Emitter{
		pos_radius    = {0, 4.0, 0, 1.8},
		dir_spread    = {0, 1.0, 0, 1.35},
		vel_life      = {4.0, 14.0, 4.0, 6.0},
		size_rot      = {0.14, 0.08, 0.25, 1.2},
		color_start   = {2.4, 0.85, 0.25, 1.0},
		color_end     = {0.45, 0.15, 0.85, 0.0},
		physics       = {9.81, 0.25, 0.72, 0.15},
		turbulence    = {3.5, 0.85, 0.2, 1.5},
		sdf_params    = {f32(cfg.sdf_mode), 0.08, cfg.report_contacts ? 1.0 : 0.0, 0},
		p2p_params    = {f32(cfg.p2p_mode), max(cfg.neighbor_radius, 0.55), 4.5, 2.2},
		p2p_extra     = {1.4, max(cfg.max_neighbors, 8.0), cfg.sub_emit_count > 0 ? 1.0 : -1.0, cfg.sub_emit_count},
		render_params = {f32(cfg.render_mode), f32(cfg.blend_mode), 1.0, 0},
		attractor_pos = {0, 2.0, 0, cfg.p2p_mode == .Boids ? 2.5 : 0.0},
		flags         = {1, 0, 0, 0},
	}
	em1 := gfx.Gpu_Vfx_Emitter{
		pos_radius    = {0, 0, 0, 0.1},
		dir_spread    = {0, 1, 0, 1.1},
		vel_life      = {2.0, 7.0, 0.5, 1.2},
		size_rot      = {0.06, 0.01, 0.35, 0},
		color_start   = {3.0, 1.8, 0.4, 1.0},
		color_end     = {1.0, 0.2, 0.05, 0.0},
		physics       = {9.81, 0.6, 0.4, 0.2},
		turbulence    = {1.2, 1.4, 0, 0.8},
		sdf_params    = {0, 0.05, 0, 0},
		p2p_params    = {0, 0.5, 0, 0},
		p2p_extra     = {0, 8, -1, 0},
		render_params = {f32(gfx.Vfx_Render_Mode.Sprite), f32(gfx.Vfx_Blend_Mode.Additive), 1.0, -1},
		flags         = {1, 1, 0, 0},
	}
	gfx.gpu_particles_queue_emitter(0, em0)
	gfx.gpu_particles_queue_emitter(1, em1)

	enqueue_particles :: proc(e_idx: u32, total: int) {
		rem := total
		seed: u32 = 101
		for rem > 0 {
			batch := min(rem, 16384)
			gfx.gpu_particles_queue_spawn(gfx.Gpu_Vfx_Spawn_Req{
				pos_speed    = {f32((seed % 7) - 3) * 0.4, 3.0, f32(((seed / 7) % 7) - 3) * 0.4, -1.0},
				dir          = {0, 1, 0},
				count        = u32(batch),
				col_override = {0, 0, 0, -1},
				meta         = {e_idx, seed, transmute(u32)f32(1.4), 0},
			})
			rem -= batch
			seed += 977
		}
	}

	target_total := clamp(int(cfg.particle_count), 1, gfx.VFX_MAX_PARTICLES)
	ribbon_n     := clamp(int(cfg.ribbon_count), 0, gfx.VFX_MAX_RIBBONS)
	if ribbon_n > 0 {
		em_rib := em0
		em_rib.render_params.x = f32(gfx.Vfx_Render_Mode.Ribbon)
		gfx.gpu_particles_queue_emitter(2, em_rib)
		enqueue_particles(2, ribbon_n)
	}
	if target_total > ribbon_n {
		enqueue_particles(0, target_total - ribbon_n)
	}

	rt_color, rt_albedo, rt_depth: ^sdl.GPUTexture
	if cfg.measure_render {
		rt_w := u32(max(cfg.render_width, 640))
		rt_h := u32(max(cfg.render_height, 360))
		hdr_fmt, depth_fmt := gfx.gpu_particles_bench_formats()
		rt_color  = sdl.CreateGPUTexture(dev, {type = .D2, format = hdr_fmt, usage = {.COLOR_TARGET}, width = rt_w, height = rt_h, layer_count_or_depth = 1, num_levels = 1})
		rt_albedo = sdl.CreateGPUTexture(dev, {type = .D2, format = .R8G8B8A8_UNORM, usage = {.COLOR_TARGET}, width = rt_w, height = rt_h, layer_count_or_depth = 1, num_levels = 1})
		rt_depth  = sdl.CreateGPUTexture(dev, {type = .D2, format = depth_fmt, usage = {.DEPTH_STENCIL_TARGET}, width = rt_w, height = rt_h, layer_count_or_depth = 1, num_levels = 1})
	}
	defer {
		if rt_color != nil  do sdl.ReleaseGPUTexture(dev, rt_color)
		if rt_albedo != nil do sdl.ReleaseGPUTexture(dev, rt_albedo)
		if rt_depth != nil  do sdl.ReleaseGPUTexture(dev, rt_depth)
	}

	dt := cfg.dt > 0 ? cfg.dt : f32(1.0 / 60.0)
	warmup := max(cfg.warmup_steps, 2)
	steps  := max(cfg.steps, 8)
	frame_times := make([]f64, steps)
	defer delete(frame_times)

	enable_sdf := cfg.sdf_mode != .None
	enable_p2p := cfg.p2p_mode != .None
	sub_en     := cfg.sub_emit_count > 0
	wind       := [3]f32{0.6, 0, 0.2}

	for w in 0 ..< warmup {
		if _, ok := gfx.gpu_particles_bench_step_sync(dt, f32(w) * dt, wind, sub_en, enable_sdf, enable_p2p, false, w == 0, nil, nil, nil); !ok {
			return res
		}
	}
	for s in 0 ..< steps {
		ms, ok := gfx.gpu_particles_bench_step_sync(dt, f32(warmup + s) * dt, wind, sub_en, enable_sdf, enable_p2p, s == steps - 1, false, rt_color, rt_albedo, rt_depth)
		if !ok do return res
		frame_times[s] = ms
		res.total_ms += ms
	}

	res.telemetry, res.contacts_received = gfx.gpu_particles_bench_readback()

	slice.sort(frame_times)
	res.avg_frame_ms = res.total_ms / f64(steps)
	p95_idx := clamp(int(math.floor(f64(steps - 1) * 0.95)), 0, int(steps) - 1)
	res.p95_frame_ms = frame_times[p95_idx]
	res.max_frame_ms = frame_times[steps - 1]
	res.steps_executed = steps
	if res.avg_frame_ms > 0 {
		res.particles_per_sec = f64(res.telemetry.alive_count) * (1000.0 / res.avg_frame_ms)
	}

	if cfg.profile_stages {
		c_ms, h_ms, b_ms, sdf_tot, p2p_tot, f_ms, r_ms := gfx.gpu_particles_bench_profile_stages(enable_sdf, enable_p2p, rt_color, rt_albedo, rt_depth)
		res.spawn_clear_ms   = c_ms
		res.hash_build_ms    = h_ms
		res.sim_baseline_ms  = b_ms
		eff_sdf              := enable_sdf ? sdf_tot : b_ms
		eff_p2p              := enable_p2p ? p2p_tot : eff_sdf
		res.sim_sdf_extra_ms = max(eff_sdf - b_ms, 0)
		res.sim_p2p_extra_ms = max(eff_p2p - eff_sdf, 0)
		res.finalize_ms      = f_ms
		res.render_ms        = r_ms

		stages := [6]Stage_Cost{
			{stage = "P2P Spatial Hash Neighbors", ms = res.sim_p2p_extra_ms},
			{stage = "World SDF Collision & Normals", ms = res.sim_sdf_extra_ms},
			{stage = "Sim Base Integration & Compaction", ms = res.sim_baseline_ms},
			{stage = "Spatial Hash Build", ms = res.hash_build_ms},
			{stage = "Indirect Raster Render Pass", ms = res.render_ms},
			{stage = "Clear / Finalize Indirect", ms = res.spawn_clear_ms + res.finalize_ms},
		}
		sum_ms: f64
		for st in stages do sum_ms += st.ms
		if sum_ms > 0 {
			for &st in stages do st.pct = (st.ms / sum_ms) * 100.0
		}
		slice.sort_by(stages[:], proc(a, b: Stage_Cost) -> bool { return a.ms > b.ms })
		res.ranked_bottlenecks = stages
		res.bottleneck_count = 6
	}

	res.ok = true
	_last_result = res
	return res
}
