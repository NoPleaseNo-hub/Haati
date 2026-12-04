package physics_sdf

// Stress Benchmark Suite: Strict XPBD SDF vs Fast/Speculative SDF (Self-Contained, Zero External Engine Deps).
//
// Runs in complete isolation across 7 scenarios tailored to Haati's CSG / Voxel / .fmesh workload:
// 1. Hexagonal CSG Balls in Container Scaling (64 -> 128 -> 256 -> 512 -> 1024)
// 2. Live Voxel SDF Blast & Plane-Slice Destruction (Zero Collider Rebuild!)
// 3. Faker Mesh (.fmesh) Concave Arch & Carved-Hole Accuracy
// 4. Helical Threaded Bolt & Nut Gravity Screw-Down Interlocking
// 5. 1,000 Raycasts Post-Destruction Latency & Accuracy
// 6. 1,024 Particles + Hanging Ropes over Blasted Voxel Terrain
// 7. Async Double-Buffered Pipeline Overhead (N=256 Hex CSG)

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "core:time"

SDF_Bench_Row :: struct {
	scenario:       string,
	sdf_avg_ms:     f64,
	sdf_p95_ms:     f64,
	sdf_max_ms:     f64,
	fast_avg_ms:    f64,
	sdf_rebuild_ms: f64,
	sdf_passed:     bool,
	notes:          string,
}

SDF_Bench_Report :: struct {
	rows:                   [dynamic]SDF_Bench_Row,
	sdf_max_hex_balls:      int,
	fast_sdf_max_hex_balls: int,
	nut_drop_y:             f32,
	nut_spin_deg:           f32,
	summary_text:           string,
}

sdf_bench_report_destroy :: proc(r: ^SDF_Bench_Report, alloc := context.allocator) {
	if r == nil do return
	for &row in r.rows {
		delete(row.scenario, alloc)
		delete(row.notes, alloc)
	}
	delete(r.rows)
	if len(r.summary_text) > 0 do delete(r.summary_text, alloc)
}

// ----------------------------------------------------------------------------
// Self-Contained Benchmark Voxel Grid (Backs SDF_Voxel_Grid_View cleanly)
// ----------------------------------------------------------------------------

@(private = "file")
_BENCH_VOXEL_LEN :: SDF_VOXEL_PTS * SDF_VOXEL_PTS * SDF_VOXEL_PTS

@(private = "file")
_Bench_Voxel_Grid :: struct {
	origin:         [3]f32,
	voxel_size:     f32,
	cut_aabb_min:   [3]f32,
	cut_aabb_max:   [3]f32,
	has_cuts:       bool,
	surface_bricks: [216]u64,
	cut_bricks:     [216]u64,
	sdf:            [_BENCH_VOXEL_LEN]i8,
	cut_sdf:        [_BENCH_VOXEL_LEN]i8,
}

@(private = "file")
_bench_voxel_view :: proc(g: ^_Bench_Voxel_Grid) -> SDF_Voxel_Grid_View {
	if g == nil do return {}
	return SDF_Voxel_Grid_View{
		origin         = &g.origin,
		voxel_size     = &g.voxel_size,
		cut_aabb_min   = &g.cut_aabb_min,
		cut_aabb_max   = &g.cut_aabb_max,
		has_cuts       = &g.has_cuts,
		surface_bricks = g.surface_bricks[:],
		cut_bricks     = g.cut_bricks[:],
		sdf            = g.sdf[:],
		cut_sdf        = g.cut_sdf[:],
	}
}

@(private = "file")
_bench_voxel_quantize :: #force_inline proc(d, inv_scale: f32) -> i8 {
	return i8(clamp(int(math.round(d * inv_scale)), -127, 127))
}

@(private = "file")
_bench_voxel_update_masks :: proc(g: ^_Bench_Voxel_Grid) {
	PTS :: SDF_VOXEL_PTS
	for bz in 0 ..< SDF_VOXEL_BRICK_DIM {
		for by in 0 ..< SDF_VOXEL_BRICK_DIM {
			for bx in 0 ..< SDF_VOXEL_BRICK_DIM {
				b_idx := (bz * SDF_VOXEL_BRICK_DIM + by) * SDF_VOXEL_BRICK_DIM + bx
				sm: u64 = 0
				cm: u64 = 0
				for lz in 0 ..< 4 {
					z := (bz << 2) + lz
					for ly in 0 ..< 4 {
						y := (by << 2) + ly
						for lx in 0 ..< 4 {
							x := (bx << 2) + lx
							p00 := (z * PTS + y) * PTS + x
							p10 := p00 + PTS
							p01 := p00 + PTS * PTS
							p11 := p01 + PTS
							s_has_neg, s_has_pos := false, false
							c_has_pos := false
							corners := [8]int{p00, p00 + 1, p10, p10 + 1, p01, p01 + 1, p11, p11 + 1}
							for idx in corners {
								if g.sdf[idx] <= 0 do s_has_neg = true
								if g.sdf[idx] >= 0 do s_has_pos = true
								if g.has_cuts && g.cut_sdf[idx] > 0 do c_has_pos = true
							}
							bit := u64(1) << (uint(lz) << 4 | uint(ly) << 2 | uint(lx))
							if s_has_neg && s_has_pos do sm |= bit
							if c_has_pos do cm |= bit
						}
					}
				}
				g.surface_bricks[b_idx] = sm
				g.cut_bricks[b_idx]     = cm
			}
		}
	}
}

@(private = "file")
_bench_voxel_init_box :: proc(he, bmin, bmax: [3]f32, alloc := context.allocator) -> ^_Bench_Voxel_Grid {
	g := new(_Bench_Voxel_Grid, alloc)
	span := max(bmax.x - bmin.x, max(bmax.y - bmin.y, bmax.z - bmin.z))
	g.voxel_size = span / f32(SDF_VOXEL_RES)
	g.origin = bmin
	g.cut_aabb_min = {1e30, 1e30, 1e30}
	g.cut_aabb_max = {-1e30, -1e30, -1e30}
	scale := max(g.voxel_size * 2.5, 0.02)
	inv_scale := 127.0 / scale
	PTS :: SDF_VOXEL_PTS
	for iz in 0 ..< PTS {
		pz := g.origin.z + f32(iz) * g.voxel_size
		for iy in 0 ..< PTS {
			py := g.origin.y + f32(iy) * g.voxel_size
			for ix in 0 ..< PTS {
				px := g.origin.x + f32(ix) * g.voxel_size
				idx := (iz * PTS + iy) * PTS + ix
				d, _ := sdf_eval_box({px, py, pz}, he)
				g.sdf[idx] = _bench_voxel_quantize(d, inv_scale)
				g.cut_sdf[idx] = -127
			}
		}
	}
	_bench_voxel_update_masks(g)
	return g
}

@(private = "file")
_bench_voxel_carve_sphere :: proc(g: ^_Bench_Voxel_Grid, center: [3]f32, radius: f32) {
	if g == nil do return
	scale := max(g.voxel_size * 2.5, 0.02)
	inv_scale := 127.0 / scale
	PTS :: SDF_VOXEL_PTS
	pad := radius + scale
	g.has_cuts = true
	g.cut_aabb_min = {
		min(g.cut_aabb_min.x, center.x - pad),
		min(g.cut_aabb_min.y, center.y - pad),
		min(g.cut_aabb_min.z, center.z - pad),
	}
	g.cut_aabb_max = {
		max(g.cut_aabb_max.x, center.x + pad),
		max(g.cut_aabb_max.y, center.y + pad),
		max(g.cut_aabb_max.z, center.z + pad),
	}
	for iz in 0 ..< PTS {
		pz := g.origin.z + f32(iz) * g.voxel_size
		for iy in 0 ..< PTS {
			py := g.origin.y + f32(iy) * g.voxel_size
			for ix in 0 ..< PTS {
				px := g.origin.x + f32(ix) * g.voxel_size
				idx := (iz * PTS + iy) * PTS + ix
				diff := [3]f32{px - center.x, py - center.y, pz - center.z}
				dist := math.sqrt(diff.x * diff.x + diff.y * diff.y + diff.z * diff.z)
				// Solid sphere blast: hole_sdf < 0 outside blast, hole_sdf > 0 inside blast
				cut_d := radius - dist
				q_cut := _bench_voxel_quantize(cut_d, inv_scale)
				if q_cut > g.cut_sdf[idx] do g.cut_sdf[idx] = q_cut
				// Carve out solid SDF: max(sdf, cut_d)
				q_cur := f32(g.sdf[idx]) * (scale / 127.0)
				if cut_d > q_cur do g.sdf[idx] = _bench_voxel_quantize(cut_d, inv_scale)
			}
		}
	}
	_bench_voxel_update_masks(g)
}

@(private = "file")
_bench_voxel_clip_x :: proc(g: ^_Bench_Voxel_Grid, x_thresh: f32, keep_less_than: bool) {
	if g == nil do return
	scale := max(g.voxel_size * 2.5, 0.02)
	inv_scale := 127.0 / scale
	PTS :: SDF_VOXEL_PTS
	for iz in 0 ..< PTS {
		for iy in 0 ..< PTS {
			for ix in 0 ..< PTS {
				px := g.origin.x + f32(ix) * g.voxel_size
				idx := (iz * PTS + iy) * PTS + ix
				plane_d := (px - x_thresh) if keep_less_than else (x_thresh - px)
				q_cur := f32(g.sdf[idx]) * (scale / 127.0)
				if plane_d > q_cur do g.sdf[idx] = _bench_voxel_quantize(plane_d, inv_scale)
			}
		}
	}
	_bench_voxel_update_masks(g)
}

@(private = "file")
_stats_from_samples :: proc(samples: []f64) -> (avg, p95, mx: f64) {
	if len(samples) == 0 do return 0, 0, 0
	tmp := make([]f64, len(samples), context.temp_allocator)
	copy(tmp, samples)
	slice.sort(tmp)
	sum := f64(0)
	for v in tmp do sum += v
	avg = sum / f64(len(tmp))
	p95_idx := clamp(int(math.floor(f64(len(tmp) - 1) * 0.95)), 0, len(tmp) - 1)
	p95 = tmp[p95_idx]
	mx = tmp[len(tmp) - 1]
	return
}

// ----------------------------------------------------------------------------
// Scenario 1: Hexagonal CSG Balls Filling a Concave Basin Container
// ----------------------------------------------------------------------------

@(private = "file")
_bench_hex_balls_scaling :: proc(report: ^SDF_Bench_Report, alloc := context.allocator) {
	counts := [5]int{64, 128, 256, 512, 1024}
	FAIL_STEP_MS :: f64(50.0)
	SIM_STEPS :: 90
	DT :: f32(1.0 / 60.0)

	planes := sdf_gen_hex_ball_planes(0.22, alloc)
	defer delete(planes)
	hex_cp := sdf_convex_proxy_from_planes(planes[:], alloc)
	if hex_cp == nil do return
	defer sdf_convex_proxy_destroy(hex_cp, alloc)

	sdf_alive := true
	fast_alive := true

	for n in counts {
		if !sdf_alive && !fast_alive do break

		sdf_samples := make([dynamic]f64, 0, SIM_STEPS, alloc)
		fast_samples := make([dynamic]f64, 0, SIM_STEPS, alloc)
		defer { delete(sdf_samples); delete(fast_samples) }

		wall_pos := [5][3]f32{{0, -0.25, 0}, {-2.2, 1.0, 0}, {2.2, 1.0, 0}, {0, 1.0, -2.2}, {0, 1.0, 2.2}}
		wall_he  := [5][3]f32{{2.4, 0.25, 2.4}, {0.2, 1.25, 2.4}, {0.2, 1.25, 2.4}, {2.0, 1.25, 0.2}, {2.0, 1.25, 0.2}}

		run_sdf_variant :: proc(
			cfg:      SDF_World_Config,
			n:        int,
			wall_pos: [5][3]f32,
			wall_he:  [5][3]f32,
			hex_cp:   ^SDF_Convex_Proxy,
			samples:  ^[dynamic]f64,
			alloc     := context.allocator,
		) -> (tunneled: int, avg_bp, avg_np, avg_sol: f64) {
			sw := sdf_world_create(cfg, alloc)
			sdf_world_reserve(sw, n + 8, max(n * 8, 2048))
			for i in 0 ..< 5 {
				sdf_add_box(sw, wall_pos[i], wall_he[i], quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)), .Static)
			}
			cols := 6
			for i in 0 ..< n {
				ix := i % cols
				iz := (i / cols) % cols
				iy := i / (cols * cols)
				px := (f32(ix) - 2.5) * 0.56 + f32((iy & 1)) * 0.08
				pz := (f32(iz) - 2.5) * 0.56 + f32((ix & 1)) * 0.05
				py := 0.8 + f32(iy) * 0.54
				sdf_add_convex_proxy(sw, hex_cp, false, {px, py, pz}, quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)), .Dynamic, 1.0)
			}
			sdf_world_optimize_broadphase(sw)
			sum_bp, sum_np, sum_sol := f64(0), f64(0), f64(0)
			for _ in 0 ..< SIM_STEPS {
				sdf_world_step(sw, DT)
				append(samples, sw.stats.step_ms)
				sum_bp  += sw.stats.broadphase_ms
				sum_np  += sw.stats.narrowphase_ms
				sum_sol += sw.stats.solver_ms
				free_all(context.temp_allocator)
			}
			avg_bp  = sum_bp / f64(SIM_STEPS)
			avg_np  = sum_np / f64(SIM_STEPS)
			avg_sol = sum_sol / f64(SIM_STEPS)
			for &b in sw.bodies {
				if b.active && b.body_type == .Dynamic && b.pos.y < -1.0 {
					tunneled += 1
				}
			}
			sdf_world_destroy(sw, alloc)
			return
		}

		sdf_tunneled, fast_tunneled := 0, 0
		bp_ms, np_ms, sol_ms := f64(0), f64(0), f64(0)
		if sdf_alive {
			cfg := sdf_default_config()
			cfg.substeps = 4
			sdf_tunneled, bp_ms, np_ms, sol_ms = run_sdf_variant(cfg, n, wall_pos, wall_he, hex_cp, &sdf_samples, alloc)
		}
		if fast_alive {
			cfg := sdf_fast_config()
			fast_tunneled, _, _, _ = run_sdf_variant(cfg, n, wall_pos, wall_he, hex_cp, &fast_samples, alloc)
		}

		sa, sp, sm := _stats_from_samples(sdf_samples[:])
		fa, fp, fm := _stats_from_samples(fast_samples[:])
		s_ok := sdf_alive && (sa <= FAIL_STEP_MS) && (sdf_tunneled == 0)
		f_ok := fast_alive && (fa <= FAIL_STEP_MS) && (fast_tunneled == 0)
		if s_ok do report.sdf_max_hex_balls = n
		if f_ok do report.fast_sdf_max_hex_balls = n
		if !s_ok do sdf_alive = false
		if !f_ok do fast_alive = false

		append(&report.rows, SDF_Bench_Row{
			scenario    = fmt.aprintf("Hex CSG Container N=%d", n, allocator = alloc),
			sdf_avg_ms  = sa, sdf_p95_ms = sp, sdf_max_ms = sm,
			fast_avg_ms = fa,
			sdf_passed  = s_ok && f_ok,
			notes       = fmt.aprintf("Fast=%.2f/%.2f/%.2fms BP/NP/SOL=%.2f/%.2f/%.2f t=%d/%d",
				fa, fp, fm, bp_ms, np_ms, sol_ms, sdf_tunneled, fast_tunneled, allocator = alloc),
		})
	}
}

// ----------------------------------------------------------------------------
// Scenario 2: Live Voxel Blasts + Plane Slices (Zero Rebuild Spike!)
// ----------------------------------------------------------------------------

@(private = "file")
_bench_blast_and_slice :: proc(report: ^SDF_Bench_Report, alloc := context.allocator) {
	STEPS :: 120
	DT :: f32(1.0 / 60.0)
	N_BALLS :: 64

	sdf_grid := _bench_voxel_init_box({4.0, 0.5, 4.0}, {-4, -0.5, -4}, {4, 0.5, 4}, alloc)
	defer free(sdf_grid, alloc)

	planes := sdf_gen_hex_ball_planes(0.22, alloc)
	defer delete(planes)
	hex_cp := sdf_convex_proxy_from_planes(planes[:], alloc)
	if hex_cp == nil do return
	defer sdf_convex_proxy_destroy(hex_cp, alloc)

	cfg := sdf_default_config()
	cfg.substeps = 4
	sw := sdf_world_create(cfg, alloc)
	defer sdf_world_destroy(sw, alloc)
	_ = sdf_add_voxel_grid(sw, _bench_voxel_view(sdf_grid), {0, 0, 0})

	sdf_ball_ids := make([]u32, N_BALLS, alloc)
	defer delete(sdf_ball_ids, alloc)
	for i in 0 ..< N_BALLS {
		ix := i % 8
		iz := i / 8
		sdf_ball_ids[i] = sdf_add_convex_proxy(sw, hex_cp, false, {(f32(ix) - 3.5) * 0.8, 1.2, (f32(iz) - 3.5) * 0.8}, quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)), .Dynamic, 1.0)
	}

	sdf_step_ms := make([dynamic]f64, 0, STEPS, alloc)
	defer delete(sdf_step_ms)
	sdf_reb_ms := f64(0)
	for step in 0 ..< STEPS {
		if step >= 15 && step < 90 && (step % 3 == 0) {
			bi := (step - 15) / 3
			bx := (f32(bi % 5) - 2.0) * 1.1
			bz := (f32((bi / 5) % 5) - 2.0) * 1.1
			t_r := time.tick_now()
			_bench_voxel_carve_sphere(sdf_grid, {bx, 0.0, bz}, 1.05)
			sdf_notify_csg_carved(sw, {bx, 0.0, bz}, 1.05)
			sdf_reb_ms += time.duration_milliseconds(time.tick_since(t_r))
		}
		if step == 40 || step == 80 {
			t_r := time.tick_now()
			_bench_voxel_clip_x(sdf_grid, 2.4 if step == 40 else -2.4, step == 40)
			sdf_notify_csg_carved(sw, {0, 0, 0}, 5.0)
			sdf_reb_ms += time.duration_milliseconds(time.tick_since(t_r))
		}
		sdf_world_step(sw, DT)
		append(&sdf_step_ms, sw.stats.step_ms)
		free_all(context.temp_allocator)
	}
	sdf_fallen := 0
	for bid in sdf_ball_ids {
		if sw.bodies[bid].pos.y < -0.5 do sdf_fallen += 1
	}

	sa, sp, sm := _stats_from_samples(sdf_step_ms[:])
	append(&report.rows, SDF_Bench_Row{
		scenario       = strings.clone("Voxel Blast + Slice (27 cuts)", alloc),
		sdf_avg_ms     = sa, sdf_p95_ms = sp, sdf_max_ms = sm,
		sdf_rebuild_ms = sdf_reb_ms,
		sdf_passed     = sdf_fallen > 0,
		notes          = fmt.aprintf("Fallen thru holes: %d/%d", sdf_fallen, N_BALLS, allocator = alloc),
	})
}

// ----------------------------------------------------------------------------
// Scenario 3: Faker Mesh (.fmesh) Concave Arch & Carved-Hole Accuracy
// ----------------------------------------------------------------------------

@(private = "file")
_bench_fmesh_accuracy :: proc(report: ^SDF_Bench_Report, alloc := context.allocator) {
	av, ai := sdf_gen_concave_arch_mesh(2.4, 2.2, 1.2, 1.2, 1.45, alloc)
	defer { delete(av); delete(ai) }

	bm := sdf_bake_mesh_brickmap(av[:], ai[:], 32, 3.0, true, alloc)
	defer sdf_brickmap_destroy(bm, alloc)

	cut_grid := _bench_voxel_init_box({1.24, 1.14, 0.64}, {-1.24, -1.14, -0.64}, {1.24, 1.14, 0.64}, alloc)
	defer free(cut_grid, alloc)

	cfg := sdf_default_config()
	cfg.substeps = 4
	sw := sdf_world_create(cfg, alloc)
	defer sdf_world_destroy(sw, alloc)
	_ = sdf_add_faker_mesh(sw, bm, _bench_voxel_view(cut_grid), {0, 0, 0})
	b_arch := sdf_add_sphere(sw, {0, -0.5, 1.4}, 0.22, .Dynamic)
	sw.bodies[b_arch].use_gravity = false
	sw.bodies[b_arch].vel = {0, 0, -4.0}
	for _ in 0 ..< 45 {
		sdf_world_step(sw, 1.0 / 60.0)
		free_all(context.temp_allocator)
	}
	sdf_arch_pass := sw.bodies[b_arch].pos.z < -0.7

	t_carve := time.tick_now()
	_bench_voxel_carve_sphere(cut_grid, {0, 0.75, 0}, 0.65)
	carve_ms := time.duration_milliseconds(time.tick_since(t_carve))
	b_drop := sdf_add_sphere(sw, {0, 1.55, 0}, 0.20, .Dynamic)
	t_f0 := time.tick_now()
	for _ in 0 ..< 60 {
		sdf_world_step(sw, 1.0 / 60.0)
		free_all(context.temp_allocator)
	}
	step_ms := time.duration_milliseconds(time.tick_since(t_f0)) / 60.0
	sdf_carve_pass := sw.bodies[b_drop].pos.y < 0.2

	append(&report.rows, SDF_Bench_Row{
		scenario       = strings.clone(".fmesh Concave Arch + Carved Hole", alloc),
		sdf_avg_ms     = step_ms,
		sdf_rebuild_ms = carve_ms,
		sdf_passed     = sdf_arch_pass && sdf_carve_pass,
		notes          = fmt.aprintf("arch=%v carve=%v", sdf_arch_pass, sdf_carve_pass, allocator = alloc),
	})
}

// ----------------------------------------------------------------------------
// Scenario 4: Helical Nut-and-Bolt Gravity Screw-Down Interlocking
// ----------------------------------------------------------------------------

@(private = "file")
_bench_nut_and_bolt :: proc(report: ^SDF_Bench_Report, alloc := context.allocator) {
	bv, bi := sdf_gen_threaded_bolt_mesh(0.24, 0.34, 0.28, 5.0, 24, alloc)
	nv, ni := sdf_gen_threaded_nut_mesh(0.305, 0.405, 0.62, 0.28, 1.5, 24, alloc)
	defer { delete(bv); delete(bi); delete(nv); delete(ni) }

	bolt_bm := sdf_bake_mesh_brickmap(bv[:], bi[:], 48, 3.0, true, alloc)
	nut_bm  := sdf_bake_mesh_brickmap(nv[:], ni[:], 40, 3.0, true, alloc)
	defer { sdf_brickmap_destroy(bolt_bm, alloc); sdf_brickmap_destroy(nut_bm, alloc) }

	cfg := sdf_default_config()
	cfg.substeps = 10
	cfg.contact_margin = 0.002
	cfg.max_contacts_per_pair = 16
	sw := sdf_world_create(cfg, alloc)
	defer sdf_world_destroy(sw, alloc)

	_ = sdf_add_mesh_sdf(sw, bolt_bm, false, {0, 0, 0}, quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)), .Static)
	sw.bodies[0].static_friction = 0.02
	sw.bodies[0].dynamic_friction = 0.02

	start_y := f32(0.28)
	nut_id := sdf_add_mesh_sdf(sw, nut_bm, false, {0, start_y, 0}, quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)), .Dynamic, 2.0)
	sw.bodies[nut_id].static_friction = 0.02
	sw.bodies[nut_id].dynamic_friction = 0.02
	sw.bodies[nut_id].restitution = 0.0
	sw.bodies[nut_id].linear_damping = 0.05
	sw.bodies[nut_id].angular_damping = 0.05

	STEPS :: 240
	DT :: f32(1.0 / 60.0)
	sdf_times := make([dynamic]f64, 0, STEPS, alloc)
	defer delete(sdf_times)
	accum_yaw := f32(0)
	prev_rot := sw.bodies[nut_id].rot
	for _ in 0 ..< STEPS {
		sdf_world_step(sw, DT)
		append(&sdf_times, sw.stats.step_ms)
		cur_rot := sw.bodies[nut_id].rot
		dq := cur_rot * conj(prev_rot)
		dy := 2.0 * math.atan2(jmag(dq), abs(real(dq)))
		if real(dq) < 0 do dy = -dy
		accum_yaw += dy
		prev_rot = cur_rot
		free_all(context.temp_allocator)
	}
	drop_y := start_y - sw.bodies[nut_id].pos.y
	spin_deg := math.to_degrees(abs(accum_yaw))
	report.nut_drop_y = drop_y
	report.nut_spin_deg = spin_deg

	sa, sp, sm := _stats_from_samples(sdf_times[:])
	sdf_ok := drop_y > 0.20 && spin_deg > 180.0

	append(&report.rows, SDF_Bench_Row{
		scenario   = strings.clone("Helical Nut & Bolt (Gravity)", alloc),
		sdf_avg_ms = sa, sdf_p95_ms = sp, sdf_max_ms = sm,
		sdf_passed = sdf_ok,
		notes      = fmt.aprintf("drop=%.2fm spin=%.0fdeg", drop_y, spin_deg, allocator = alloc),
	})
}

// ----------------------------------------------------------------------------
// Scenario 5: 1,000 Raycasts Post-Destruction
// ----------------------------------------------------------------------------

@(private = "file")
_bench_raycasts :: proc(report: ^SDF_Bench_Report, alloc := context.allocator) {
	RAYS :: 1000
	grid := _bench_voxel_init_box({4.0, 0.5, 4.0}, {-4, -0.5, -4}, {4, 0.5, 4}, alloc)
	defer free(grid, alloc)
	_bench_voxel_carve_sphere(grid, {0, 0, 0}, 1.4)

	sw := sdf_world_create(sdf_default_config(), alloc)
	defer sdf_world_destroy(sw, alloc)
	_ = sdf_add_voxel_grid(sw, _bench_voxel_view(grid), {0, 0, 0})

	sdf_hits := 0
	t_s0 := time.tick_now()
	for i in 0 ..< RAYS {
		rx := (f32(i % 32) - 15.5) * 0.22
		rz := (f32(i / 32) - 15.5) * 0.22
		if _, ok := sdf_raycast(sw, {rx, 4.0, rz}, {0, -1, 0}, 10.0); ok {
			sdf_hits += 1
		}
	}
	sdf_ms := time.duration_milliseconds(time.tick_since(t_s0))

	append(&report.rows, SDF_Bench_Row{
		scenario   = strings.clone("1,000 Raycasts Post-Blast", alloc),
		sdf_avg_ms = sdf_ms,
		sdf_passed = sdf_hits > 0 && sdf_hits < RAYS,
		notes      = fmt.aprintf("Hits=%d/%d (total ms)", sdf_hits, RAYS, allocator = alloc),
	})
}

// ----------------------------------------------------------------------------
// Scenario 6: 1,024 Particles + Hanging Ropes over Blasted Voxel Terrain
// ----------------------------------------------------------------------------

@(private = "file")
_bench_particles_and_ropes :: proc(report: ^SDF_Bench_Report, alloc := context.allocator) {
	PARTICLES :: 1024
	STEPS     :: 90
	DT        :: f32(1.0 / 60.0)

	grid := _bench_voxel_init_box({4.0, 0.4, 4.0}, {-4, -0.4, -4}, {4, 0.4, 4}, alloc)
	defer free(grid, alloc)
	_bench_voxel_carve_sphere(grid, {0, 0, 0}, 1.3)

	sw := sdf_world_create(sdf_fast_config(), alloc)
	defer sdf_world_destroy(sw, alloc)
	_ = sdf_add_plane(sw, {0, 1, 0}, 0.0)
	_ = sdf_add_voxel_grid(sw, _bench_voxel_view(grid), {0, 1.5, 0})

	idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
	for i in 0 ..< 4 {
		sx := -2.2 + f32(i) * 1.4
		anc := sdf_add_box(sw, {sx, 3.8, -1.0}, {0.15, 0.15, 0.15}, idq, .Static)
		if i < 2 {
			box := sdf_add_box(sw, {sx + 0.7, 2.7, -1.0}, {0.20, 0.20, 0.20}, idq, .Dynamic, 1.2)
			_ = sdf_add_chain_between_bodies(sw, anc, {0, -0.15, 0}, box, {0, 0.20, 0}, 10, 0.03, 0.12, 1e-6)
		} else {
			_ = sdf_add_rope(sw, {sx, 3.8, 1.0}, {sx + 1.0, 3.8, 1.0}, 10, 0.03, 0.12, 1e-5, true, true)
		}
	}

	for i in 0 ..< PARTICLES {
		ix := i % 16
		iz := (i / 16) % 16
		iy := i / 256
		px := (f32(ix) - 7.5) * 0.28
		pz := (f32(iz) - 7.5) * 0.28
		py := 2.4 + f32(iy) * 0.35
		_ = sdf_add_particle(sw, {px, py, pz}, 0.045, 0.1, 0.35, 0.35)
	}

	samples := make([dynamic]f64, 0, STEPS, alloc)
	defer delete(samples)
	for _ in 0 ..< STEPS {
		sdf_world_step(sw, DT)
		append(&samples, sw.stats.step_ms)
		free_all(context.temp_allocator)
	}

	thru := 0
	floor_tunnel := 0
	for &p in sw.particles {
		if p.pos.y < 1.1 do thru += 1
		if p.pos.y < -0.15 do floor_tunnel += 1
	}

	sa, sp, sm := _stats_from_samples(samples[:])
	passed := (sa <= 25.0) && (thru > 0) && (floor_tunnel == 0)
	append(&report.rows, SDF_Bench_Row{
		scenario   = strings.clone("1024 Particles+4 Ropes (Blasted)", alloc),
		sdf_avg_ms = sa, sdf_p95_ms = sp, sdf_max_ms = sm,
		sdf_passed = passed,
		notes      = fmt.aprintf("Hole thru=%d/%d | Floor tunnel=%d", thru, PARTICLES, floor_tunnel, allocator = alloc),
	})
}

// ----------------------------------------------------------------------------
// Scenario 7: Async Double-Buffered Pipeline Overhead (N=256 Hex CSG)
// ----------------------------------------------------------------------------

@(private = "file")
_bench_async_pipeline :: proc(report: ^SDF_Bench_Report, alloc := context.allocator) {
	N :: 256
	STEPS :: 60
	DT :: f32(1.0 / 60.0)

	planes := sdf_gen_hex_ball_planes(0.22, alloc)
	defer delete(planes)
	hex_cp := sdf_convex_proxy_from_planes(planes[:], alloc)
	if hex_cp == nil do return
	defer sdf_convex_proxy_destroy(hex_cp, alloc)

	sw := sdf_world_create(sdf_fast_config(), alloc)
	defer sdf_world_destroy(sw, alloc)
	wall_pos := [5][3]f32{{0, -0.25, 0}, {-2.2, 1.0, 0}, {2.2, 1.0, 0}, {0, 1.0, -2.2}, {0, 1.0, 2.2}}
	wall_he  := [5][3]f32{{2.4, 0.25, 2.4}, {0.2, 1.25, 2.4}, {0.2, 1.25, 2.4}, {2.0, 1.25, 0.2}, {2.0, 1.25, 0.2}}
	for i in 0 ..< 5 {
		sdf_add_box(sw, wall_pos[i], wall_he[i], quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)), .Static)
	}
	for i in 0 ..< N {
		ix := i % 6
		iz := (i / 6) % 6
		iy := i / 36
		px := (f32(ix) - 2.5) * 0.56 + f32(iy & 1) * 0.08
		pz := (f32(iz) - 2.5) * 0.56 + f32(ix & 1) * 0.05
		py := 0.8 + f32(iy) * 0.54
		sdf_add_convex_proxy(sw, hex_cp, false, {px, py, pz}, quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)), .Dynamic, 1.0)
	}

	runner := sdf_async_create(sw, alloc)
	defer sdf_async_destroy(runner, alloc)

	main_samples := make([dynamic]f64, 0, STEPS, alloc)
	bg_samples := make([dynamic]f64, 0, STEPS, alloc)
	defer { delete(main_samples); delete(bg_samples) }

	for _ in 0 ..< STEPS {
		t_m := time.tick_now()
		_ = sdf_async_begin_step(runner, DT)
		append(&main_samples, time.duration_milliseconds(time.tick_since(t_m)))
		sdf_async_wait_and_swap(runner)
		append(&bg_samples, runner.last_async_ms)
	}

	tunneled := 0
	for &b in sw.bodies {
		if b.active && b.body_type == .Dynamic && b.pos.y < -1.0 do tunneled += 1
	}
	ma, mp, mm := _stats_from_samples(main_samples[:])
	ba, _, _ := _stats_from_samples(bg_samples[:])
	append(&report.rows, SDF_Bench_Row{
		scenario   = strings.clone("Async Double-Buffer (N=256)", alloc),
		sdf_avg_ms = ma, sdf_p95_ms = mp, sdf_max_ms = mm,
		sdf_passed = (ma < 2.0) && (tunneled == 0),
		notes      = fmt.aprintf("Main submit=%.3fms | Bg step=%.2fms | t=%d", ma, ba, tunneled, allocator = alloc),
	})
}

sdf_run_full_benchmark_suite :: proc(alloc := context.allocator) -> SDF_Bench_Report {
	report := SDF_Bench_Report{
		rows = make([dynamic]SDF_Bench_Row, 0, 16, alloc),
	}
	_bench_hex_balls_scaling(&report, alloc)
	_bench_blast_and_slice(&report, alloc)
	_bench_fmesh_accuracy(&report, alloc)
	_bench_nut_and_bolt(&report, alloc)
	_bench_raycasts(&report, alloc)
	_bench_particles_and_ropes(&report, alloc)
	_bench_async_pipeline(&report, alloc)

	sb := strings.builder_make(alloc)
	strings.write_string(&sb, "\n=== MACKLIN PHYSICS STRESS BENCHMARK ===\n")
	strings.write_string(&sb, fmt.tprintf("%-32s | %-18s | %-10s | %-6s | %s\n",
		"Scenario", "Strict avg/p95/max", "Rebuild ms", "Result", "Notes"))
	strings.write_string(&sb, "---------------------------------+--------------------+------------+--------+------------------------------\n")
	for row in report.rows {
		s_str := fmt.tprintf("%5.2f/%5.2f/%5.2f", row.sdf_avg_ms, row.sdf_p95_ms, row.sdf_max_ms)
		r_str := fmt.tprintf("%6.2f ms", row.sdf_rebuild_ms)
		tag   := "OK" if row.sdf_passed else "FAIL"
		strings.write_string(&sb, fmt.tprintf("%-32s | %-18s | %-10s | %-6s | %s\n", row.scenario, s_str, r_str, tag, row.notes))
	}
	strings.write_string(&sb, fmt.tprintf("Max Hex CSG Balls (<=50ms/step, 0 tunnel): StrictSDF=%d, FastSDF=%d\n",
		report.sdf_max_hex_balls, report.fast_sdf_max_hex_balls))
	strings.write_string(&sb, fmt.tprintf("Nut & Bolt Gravity Screw: drop=%.2fm, spin=%.1f deg\n", report.nut_drop_y, report.nut_spin_deg))
	report.summary_text = strings.to_string(sb)
	return report
}
