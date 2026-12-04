package physics_sdf_editor

// Interactive "Macklin Physics Lab" Editor Window & Live 3D Visual Sandbox.
// Self-contained leaf editor module (zero physics3d / cad_csg dependencies).

import "base:runtime"
import "core:fmt"
import "core:math"
import im "haati:external/odin-imgui"
import gizmos "haati:engine/gizmos"
import "haati:editor/widgets"
import wnd "haati:editor/window"
import physics_sdf "haati:packages/physics_sdf"

@(private = "file")
_Sandbox_Preset :: enum i32 {
	None            = 0,
	Hex_Basin       = 1,
	Ropes_Particles = 2,
	Faker_Mesh_Arch = 3,
	Nut_And_Bolt    = 4,
	Hinge_Slider    = 5,
}

@(private = "file")
_LAB_VOXEL_LEN :: physics_sdf.SDF_VOXEL_PTS * physics_sdf.SDF_VOXEL_PTS * physics_sdf.SDF_VOXEL_PTS

@(private = "file")
_Lab_Voxel_Grid :: struct {
	origin:         [3]f32,
	voxel_size:     f32,
	cut_aabb_min:   [3]f32,
	cut_aabb_max:   [3]f32,
	has_cuts:       bool,
	surface_bricks: [216]u64,
	cut_bricks:     [216]u64,
	sdf:            [_LAB_VOXEL_LEN]i8,
	cut_sdf:        [_LAB_VOXEL_LEN]i8,
}

@(private = "file")
_lab: struct {
	has_report:    bool,
	report:        physics_sdf.SDF_Bench_Report,
	arena_balls:   i32,
	arena_world:   ^physics_sdf.SDF_World,
	async_runner:  ^physics_sdf.SDF_Async_Runner,
	preset:        _Sandbox_Preset,
	arena_running: bool,
	use_fast_mode: bool,
	use_async:     bool,
	draw_contacts: bool,
	owned_bms:     [dynamic]^physics_sdf.SDF_Brickmap,
	owned_grids:   [dynamic]^_Lab_Voxel_Grid,
	carve_count:   int,
}

@(private = "file")
_lab_voxel_view :: proc(g: ^_Lab_Voxel_Grid) -> physics_sdf.SDF_Voxel_Grid_View {
	if g == nil do return {}
	return physics_sdf.SDF_Voxel_Grid_View{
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
_lab_voxel_update_masks :: proc(g: ^_Lab_Voxel_Grid) {
	PTS :: physics_sdf.SDF_VOXEL_PTS
	for bz in 0 ..< physics_sdf.SDF_VOXEL_BRICK_DIM {
		for by in 0 ..< physics_sdf.SDF_VOXEL_BRICK_DIM {
			for bx in 0 ..< physics_sdf.SDF_VOXEL_BRICK_DIM {
				b_idx := (bz * physics_sdf.SDF_VOXEL_BRICK_DIM + by) * physics_sdf.SDF_VOXEL_BRICK_DIM + bx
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
							s_neg, s_pos, c_pos := false, false, false
							corners := [8]int{p00, p00 + 1, p10, p10 + 1, p01, p01 + 1, p11, p11 + 1}
							for idx in corners {
								if g.sdf[idx] <= 0 do s_neg = true
								if g.sdf[idx] >= 0 do s_pos = true
								if g.has_cuts && g.cut_sdf[idx] > 0 do c_pos = true
							}
							bit := u64(1) << (uint(lz) << 4 | uint(ly) << 2 | uint(lx))
							if s_neg && s_pos do sm |= bit
							if c_pos do cm |= bit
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
_lab_voxel_init_box :: proc(he, bmin, bmax: [3]f32, alloc: runtime.Allocator) -> ^_Lab_Voxel_Grid {
	g := new(_Lab_Voxel_Grid, alloc)
	span := max(bmax.x - bmin.x, max(bmax.y - bmin.y, bmax.z - bmin.z))
	g.voxel_size = span / f32(physics_sdf.SDF_VOXEL_RES)
	g.origin = bmin
	g.cut_aabb_min = {1e30, 1e30, 1e30}
	g.cut_aabb_max = {-1e30, -1e30, -1e30}
	inv_scale := 127.0 / max(g.voxel_size * 2.5, 0.02)
	PTS :: physics_sdf.SDF_VOXEL_PTS
	for iz in 0 ..< PTS {
		pz := g.origin.z + f32(iz) * g.voxel_size
		for iy in 0 ..< PTS {
			py := g.origin.y + f32(iy) * g.voxel_size
			for ix in 0 ..< PTS {
				px := g.origin.x + f32(ix) * g.voxel_size
				idx := (iz * PTS + iy) * PTS + ix
				d, _ := physics_sdf.sdf_eval_box({px, py, pz}, he)
				g.sdf[idx] = i8(clamp(int(math.round(d * inv_scale)), -127, 127))
				g.cut_sdf[idx] = -127
			}
		}
	}
	_lab_voxel_update_masks(g)
	return g
}

@(private = "file")
_lab_voxel_carve_sphere :: proc(g: ^_Lab_Voxel_Grid, center: [3]f32, radius: f32) {
	if g == nil do return
	scale := max(g.voxel_size * 2.5, 0.02)
	inv_scale := 127.0 / scale
	PTS :: physics_sdf.SDF_VOXEL_PTS
	pad := radius + scale
	g.has_cuts = true
	g.cut_aabb_min = {min(g.cut_aabb_min.x, center.x - pad), min(g.cut_aabb_min.y, center.y - pad), min(g.cut_aabb_min.z, center.z - pad)}
	g.cut_aabb_max = {max(g.cut_aabb_max.x, center.x + pad), max(g.cut_aabb_max.y, center.y + pad), max(g.cut_aabb_max.z, center.z + pad)}
	for iz in 0 ..< PTS {
		pz := g.origin.z + f32(iz) * g.voxel_size
		for iy in 0 ..< PTS {
			py := g.origin.y + f32(iy) * g.voxel_size
			for ix in 0 ..< PTS {
				px := g.origin.x + f32(ix) * g.voxel_size
				idx := (iz * PTS + iy) * PTS + ix
				diff := [3]f32{px - center.x, py - center.y, pz - center.z}
				dist := math.sqrt(diff.x * diff.x + diff.y * diff.y + diff.z * diff.z)
				cut_d := radius - dist
				q_cut := i8(clamp(int(math.round(cut_d * inv_scale)), -127, 127))
				if q_cut > g.cut_sdf[idx] do g.cut_sdf[idx] = q_cut
				q_cur := f32(g.sdf[idx]) * (scale / 127.0)
				if cut_d > q_cur do g.sdf[idx] = i8(clamp(int(math.round(cut_d * inv_scale)), -127, 127))
			}
		}
	}
	_lab_voxel_update_masks(g)
}

@(phase={key=EditorInit, order=2, mode=Editor})
physics_sdf_editor_init :: proc() {
	_lab.arena_balls = 64
	_lab.use_fast_mode = true
	_lab.draw_contacts = false
}

@(private = "file")
_clear_sandbox :: proc() {
	alloc := runtime.default_allocator()
	if _lab.async_runner != nil {
		physics_sdf.sdf_async_destroy(_lab.async_runner, alloc)
		_lab.async_runner = nil
	}
	if _lab.arena_world != nil {
		physics_sdf.sdf_world_destroy(_lab.arena_world, alloc)
		_lab.arena_world = nil
	}
	for bm in _lab.owned_bms do physics_sdf.sdf_brickmap_destroy(bm, alloc)
	clear(&_lab.owned_bms)
	for g in _lab.owned_grids do free(g, alloc)
	clear(&_lab.owned_grids)
	_lab.preset = .None
	_lab.arena_running = false
	_lab.carve_count = 0
}

@(phase={key=Shutdown, mode=Editor})
physics_sdf_editor_shutdown :: proc() {
	alloc := runtime.default_allocator()
	if _lab.has_report {
		physics_sdf.sdf_bench_report_destroy(&_lab.report, alloc)
		_lab.has_report = false
	}
	_clear_sandbox()
	delete(_lab.owned_bms)
	delete(_lab.owned_grids)
}

@(private = "file")
_load_sandbox_preset :: proc(p: _Sandbox_Preset) {
	_clear_sandbox()
	alloc := runtime.default_allocator()
	cfg := physics_sdf.sdf_fast_config() if _lab.use_fast_mode else physics_sdf.sdf_default_config()
	if p == .Nut_And_Bolt {
		cfg = physics_sdf.sdf_default_config()
		cfg.substeps = 10
		cfg.contact_margin = 0.002
		cfg.max_contacts_per_pair = 16
	}
	w := physics_sdf.sdf_world_create(cfg, alloc)
	_lab.arena_world = w
	_lab.preset = p
	_lab.arena_running = true

	idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))

	switch p {
	case .None:
	case .Hex_Basin:
		_ = physics_sdf.sdf_add_box(w, {0, -0.25, 0}, {2.4, 0.25, 2.4}, idq, .Static)
		_ = physics_sdf.sdf_add_box(w, {-2.2, 1.0, 0}, {0.2, 1.25, 2.4}, idq, .Static)
		_ = physics_sdf.sdf_add_box(w, { 2.2, 1.0, 0}, {0.2, 1.25, 2.4}, idq, .Static)
		_ = physics_sdf.sdf_add_box(w, {0, 1.0, -2.2}, {2.0, 1.25, 0.2}, idq, .Static)
		_ = physics_sdf.sdf_add_box(w, {0, 1.0,  2.2}, {2.0, 1.25, 0.2}, idq, .Static)
		planes := physics_sdf.sdf_gen_hex_ball_planes(0.22, alloc)
		defer delete(planes)
		hex_cp := physics_sdf.sdf_convex_proxy_from_planes(planes[:], alloc)
		if hex_cp != nil {
			n := int(_lab.arena_balls)
			for i in 0 ..< n {
				ix := i % 6
				iz := (i / 6) % 6
				iy := i / 36
				px := (f32(ix) - 2.5) * 0.56 + f32(iy & 1) * 0.08
				pz := (f32(iz) - 2.5) * 0.56 + f32(ix & 1) * 0.05
				py := 0.8 + f32(iy) * 0.54
				_ = physics_sdf.sdf_add_convex_proxy(w, hex_cp, i == 0, {px, py, pz}, idq, .Dynamic, 1.0)
			}
		}

	case .Ropes_Particles:
		_ = physics_sdf.sdf_add_plane(w, {0, 1, 0}, 0.0)
		grid := _lab_voxel_init_box({3.0, 0.4, 3.0}, {-3, -0.4, -3}, {3, 0.4, 3}, alloc)
		append(&_lab.owned_grids, grid)
		_lab_voxel_carve_sphere(grid, {0, 0, 0}, 1.0)
		_ = physics_sdf.sdf_add_voxel_grid(w, _lab_voxel_view(grid), {0, 1.5, 0})
		for side in 0 ..< 2 {
			sx := -1.2 + f32(side) * 2.4
			anchor := physics_sdf.sdf_add_box(w, {sx, 3.8, 0}, {0.15, 0.15, 0.15}, idq, .Static)
			weight := physics_sdf.sdf_add_box(w, {sx + 0.8, 2.7, 0.2}, {0.22, 0.22, 0.22}, idq, .Dynamic, 1.5)
			_ = physics_sdf.sdf_add_chain_between_bodies(w, anchor, {0, -0.15, 0}, weight, {0, 0.22, 0}, 10, 0.035, 0.12, 1e-6)
		}
		for i in 0 ..< 160 {
			fx := (f32(i % 16) - 7.5) * 0.18
			fz := (f32((i / 16) % 10) - 4.5) * 0.18
			fy := 2.6 + f32(i / 160) * 0.4
			_ = physics_sdf.sdf_add_particle(w, {fx, fy, fz}, 0.05, 0.1, 0.45, 0.3)
		}

	case .Faker_Mesh_Arch:
		_ = physics_sdf.sdf_add_plane(w, {0, 1, 0}, -1.5)
		av, ai := physics_sdf.sdf_gen_concave_arch_mesh(2.4, 2.2, 1.2, 1.2, 1.45, alloc)
		defer { delete(av); delete(ai) }
		bm := physics_sdf.sdf_bake_mesh_brickmap(av[:], ai[:], 32, 3.0, true, alloc)
		append(&_lab.owned_bms, bm)
		cut_grid := _lab_voxel_init_box({1.24, 1.14, 0.64}, {-1.24, -1.14, -0.64}, {1.24, 1.14, 0.64}, alloc)
		append(&_lab.owned_grids, cut_grid)
		_ = physics_sdf.sdf_add_faker_mesh(w, bm, _lab_voxel_view(cut_grid), {0, 0, 0})
		for i in 0 ..< 8 {
			_ = physics_sdf.sdf_add_sphere(w, {(f32(i % 4) - 1.5) * 0.25, 1.5 + f32(i / 4) * 0.5, 0}, 0.18, .Dynamic)
		}

	case .Nut_And_Bolt:
		bv, bi := physics_sdf.sdf_gen_threaded_bolt_mesh(0.24, 0.34, 0.28, 5.0, 24, alloc)
		nv, ni := physics_sdf.sdf_gen_threaded_nut_mesh(0.305, 0.405, 0.62, 0.28, 1.5, 24, alloc)
		defer { delete(bv); delete(bi); delete(nv); delete(ni) }
		bolt_bm := physics_sdf.sdf_bake_mesh_brickmap(bv[:], bi[:], 48, 3.0, true, alloc)
		nut_bm := physics_sdf.sdf_bake_mesh_brickmap(nv[:], ni[:], 40, 3.0, true, alloc)
		append(&_lab.owned_bms, bolt_bm)
		append(&_lab.owned_bms, nut_bm)
		bolt_id := physics_sdf.sdf_add_mesh_sdf(w, bolt_bm, false, {0, 0, 0}, idq, .Static)
		w.bodies[bolt_id].static_friction = 0.02
		w.bodies[bolt_id].dynamic_friction = 0.015
		nut_id := physics_sdf.sdf_add_mesh_sdf(w, nut_bm, false, {0, 0.28, 0}, idq, .Dynamic, 2.0)
		w.bodies[nut_id].static_friction = 0.02
		w.bodies[nut_id].dynamic_friction = 0.015

	case .Hinge_Slider:
		_ = physics_sdf.sdf_add_plane(w, {0, 1, 0}, -2.0)
		piv := physics_sdf.sdf_add_box(w, {-1.2, 2.5, 0}, {0.2, 0.2, 0.2}, idq, .Static)
		arm := physics_sdf.sdf_add_box(w, {-0.2, 2.5, 0}, {0.8, 0.15, 0.15}, idq, .Dynamic, 1.0)
		_ = physics_sdf.sdf_add_hinge_joint(w, piv, arm, {0.2, 0, 0}, {-0.8, 0, 0}, {0, 0, 1}, {0, 0, 1})
		rail := physics_sdf.sdf_add_box(w, {1.5, 2.2, 0}, {0.15, 0.15, 0.15}, idq, .Static)
		cart := physics_sdf.sdf_add_box(w, {1.5, 1.4, 0}, {0.3, 0.3, 0.3}, idq, .Dynamic, 1.0)
		_ = physics_sdf.sdf_add_slider_joint(w, rail, cart, {0, 0, 0}, {0, 0, 0}, {0, 1, 0}, {0, 1, 0}, -1.2, 0.2, true)
	}

	_lab.async_runner = physics_sdf.sdf_async_create(w, alloc)
}

@(phase={key=DebugDraw, order=5, mode=Editor})
physics_sdf_editor_tick :: proc() {
	if _lab.arena_world == nil do return
	if _lab.arena_running {
		if _lab.use_async && _lab.async_runner != nil {
			_ = physics_sdf.sdf_async_try_swap(_lab.async_runner)
			_ = physics_sdf.sdf_async_begin_step(_lab.async_runner, 1.0 / 60.0)
		} else {
			physics_sdf.sdf_world_step(_lab.arena_world, 1.0 / 60.0)
		}
	}
	gizmos.with_channel(.Editor)
	physics_sdf.sdf_debug_draw_world(_lab.arena_world, _lab.draw_contacts)
}

@(menu_item={path="Tools/Physics/Macklin Physics Lab", order=50})
physics_sdf_lab_open :: proc() {
	wnd.open("physics_sdf_lab")
}

@(editor_window={id="physics_sdf_lab", title="Macklin Physics Lab", icon="SCIENCE", width=720, height=680})
physics_sdf_lab_draw :: proc() {
	alloc := runtime.default_allocator()

	widgets.textf("Macklin Physics — Benchmark & 3D Sandbox")
	im.Separator()

	widgets.textf("Live 3D Visual Simulation Sandbox (renders in Scene View):")
	if im.Button("Hex Basin")        do _load_sandbox_preset(.Hex_Basin)
	im.SameLine()
	if im.Button("Ropes + Particles") do _load_sandbox_preset(.Ropes_Particles)
	im.SameLine()
	if im.Button(".fmesh Arch")     do _load_sandbox_preset(.Faker_Mesh_Arch)
	im.SameLine()
	if im.Button("Nut & Bolt")      do _load_sandbox_preset(.Nut_And_Bolt)
	im.SameLine()
	if im.Button("Hinge & Slider")  do _load_sandbox_preset(.Hinge_Slider)

	if _lab.arena_world != nil {
		if im.Button("Pause" if _lab.arena_running else "Play") {
			_lab.arena_running = !_lab.arena_running
		}
		im.SameLine()
		if im.Button("Step 1 Frame") {
			_lab.arena_running = false
			if _lab.async_runner != nil do physics_sdf.sdf_async_wait_and_swap(_lab.async_runner)
			physics_sdf.sdf_world_step(_lab.arena_world, 1.0 / 60.0)
		}
		im.SameLine()
		if im.Button("Carve Blast Hole") && len(_lab.owned_grids) > 0 {
			if _lab.async_runner != nil do physics_sdf.sdf_async_wait_and_swap(_lab.async_runner)
			_lab_voxel_carve_sphere(_lab.owned_grids[0], {0, 0.75, 0}, 0.65)
			physics_sdf.sdf_notify_csg_carved(_lab.arena_world, {0, 0.75, 0}, 1.2)
			_lab.carve_count += 1
		}
		im.SameLine()
		if im.Button("Clear Sandbox") {
			_clear_sandbox()
		}

		if im.Checkbox("Fast/Speculative Mode", &_lab.use_fast_mode) && _lab.arena_world != nil {
			_lab.arena_world.config.speculative_narrowphase = _lab.use_fast_mode
			_lab.arena_world.config.pos_iterations = 1 if _lab.use_fast_mode else 2
			_lab.arena_world.config.compliance = 1e-5 if _lab.use_fast_mode else 0.0
		}
		im.SameLine()
		im.Checkbox("Async Double-Buffer", &_lab.use_async)
		im.SameLine()
		im.Checkbox("Draw Contacts", &_lab.draw_contacts)

		if _lab.arena_world != nil {
			st := _lab.async_runner.read_stats if (_lab.use_async && _lab.async_runner != nil) else _lab.arena_world.stats
			widgets.textf("Live Step: %.2f ms | Bodies: %d (Sleep: %d) | Particles: %d | Joints: %d | Contacts: %d",
				st.step_ms, st.active_bodies, st.sleeping_bodies, st.active_particles, st.active_joints, st.reduced_contacts)
		}
	}

	im.Separator()
	sub := i32(physics_sdf.physics_sdf_settings.substeps)
	if im.SliderInt("XPBD Substeps", &sub, 1, 16) {
		physics_sdf.physics_sdf_settings.substeps = int(sub)
	}
	im.SameLine()
	im.Checkbox("Multithreaded (JobSystem)", &physics_sdf.physics_sdf_settings.use_multithreading)

	im.Separator()
	if im.Button("Run Full SDF Stress Benchmark", {280, 32}) {
		if _lab.has_report {
			physics_sdf.sdf_bench_report_destroy(&_lab.report, alloc)
		}
		_lab.report = physics_sdf.sdf_run_full_benchmark_suite(alloc)
		_lab.has_report = true
	}
	im.SliderInt("Arena Hex Balls", &_lab.arena_balls, 16, 256)

	im.Separator()
	if _lab.has_report {
		widgets.textf("Max Hex CSG Balls (<=50ms/step, 0 tunnel): StrictSDF = %d | FastSDF = %d",
			_lab.report.sdf_max_hex_balls, _lab.report.fast_sdf_max_hex_balls)
		widgets.textf("Helical Nut & Bolt (Gravity Screw): Drop = %.3f m | Spin = %.1f deg",
			_lab.report.nut_drop_y, _lab.report.nut_spin_deg)

		flags := im.TableFlags_Borders | im.TableFlags_RowBg | im.TableFlags_Resizable | im.TableFlags_ScrollY
		if im.BeginTable("##SDFBenchTable", 5, flags, {0, 260}) {
			im.TableSetupColumn("Scenario", {}, 210)
			im.TableSetupColumn("Strict avg/p95/max", {}, 130)
			im.TableSetupColumn("Reb ms", {}, 75)
			im.TableSetupColumn("Pass", {}, 55)
			im.TableSetupColumn("Notes", {}, 250)
			im.TableHeadersRow()

			for row in _lab.report.rows {
				im.TableNextRow()
				im.TableSetColumnIndex(0)
				im.TextUnformatted(fmt.ctprintf("%s", row.scenario))
				im.TableSetColumnIndex(1)
				im.TextUnformatted(fmt.ctprintf("%.2f / %.2f / %.2f", row.sdf_avg_ms, row.sdf_p95_ms, row.sdf_max_ms))
				im.TableSetColumnIndex(2)
				im.TextUnformatted(fmt.ctprintf("%.2f", row.sdf_rebuild_ms))
				im.TableSetColumnIndex(3)
				im.TextUnformatted("OK" if row.sdf_passed else "NO")
				im.TableSetColumnIndex(4)
				im.TextUnformatted(fmt.ctprintf("%s", row.notes))
			}
			im.EndTable()
		}

		if len(_lab.report.summary_text) > 0 {
			widgets.copyable_code_block("sdf_bench_copy", _lab.report.summary_text)
		}
	} else {
		widgets.text_disabledf("Click 'Run Full SDF Stress Benchmark' to run the SDF engine stress suite.")
	}
}
