package tests

// =============================================================================
// Round 11 Comprehensive Regression Suite:
//   - R11-1: NTFS Junction detection (`os_entry_is_dir`), File Explorer `is_link`
//            navigation guard, & SDF joint/island solver sleep isolation.
//   - R11-2: Lumen dark-room leak seal, emissive contact-ring fix, shadow-terminator
//            normal bias, & triplanar `sludge_gel.glsl` shader contracts.
//   - R11-3: `PhysicsRope3D` `-Y` hang + `eff_dt` restraint tension, watertight
//            Mesh Stamp CSG (`u8` quality 1..255), & 64-bit BFS floating-island extraction.
//   - R11-4: Composable Movement Primitives (`move.*`, V22 C-ABI spatial sweeps,
//            `NavMeshAgent` decoupled steering) & complete `CharacterController3D` purge.
//   - R11-5: Native `fold_map_set_scope` full-file scoped IDE, plugin junction
//            diagnostic aliasing, lossless Blueprint Tunnel Body preservation, &
//            hardened scalar AST lifter (`nil` guard).
// =============================================================================

import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import "core:testing"

import cc "haati:editor/code_canvas"
import cs "haati:editor/code_studio"
import fe "haati:editor/file_explorer"
import vs "haati:editor/visual_script"
import engine "haati:engine"
import "haati:engine/move"
import cad_csg "haati:packages/cad_csg"
import p3d "haati:packages/physics3d"
import sdf "haati:packages/physics_sdf"

@(test)
test_r11_1_ntfs_junction_detection_and_file_explorer_link :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Real plugin junction `haati/packages/haati_demos` must be detected as a directory
	//    via shared `engine.os_entry_is_dir` (even on Windows where `lstat` reports `.Symlink`).
	junc_path := "haati/packages/haati_demos"
	if os.exists(junc_path) {
		fi, err := os.lstat(junc_path, context.temp_allocator)
		testing.expect(t, err == nil, "lstat on haati/packages/haati_demos should succeed")
		if err == nil {
			defer os.file_info_delete(fi, context.temp_allocator)
			testing.expect(t, engine.os_entry_is_dir(fi.type, junc_path), "os_entry_is_dir must return true for plugin NTFS junction")
		}
	}

	// 2. `file_explorer.read_dir_items` on `haati/packages` must classify `haati_demos`
	//    as a navigable directory (`is_dir == true`) AND preserve `is_link == true` on Windows junctions.
	if os.exists("haati/packages") {
		items := fe.read_dir_items("haati/packages", false, context.temp_allocator)
		found_demos := false
		for it in items {
			if it.name == "haati_demos" {
				found_demos = true
				testing.expect(t, it.is_dir, "File Explorer must classify haati_demos junction as is_dir=true so clicking navigates in-panel instead of launching Explorer")
				when ODIN_OS == .Windows {
					testing.expect(t, it.is_link, "File Explorer should tag Windows NTFS junctions with is_link=true")
				}
				break
			}
		}
		testing.expect(t, found_demos, "haati_demos must appear in haati/packages directory listing")
	}
}

@(test)
test_r11_2_lumen_emissive_and_sludge_shader_contracts :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	check_contains :: proc(t: ^testing.T, path: string, needle: string, msg: string) {
		raw, err := os.read_entire_file(path, context.temp_allocator)
		testing.expectf(t, err == nil, "failed to read %s", path)
		if err != nil do return
		testing.expectf(t, strings.contains(string(raw), needle), "%s: %s missing %q", msg, path, needle)
	}

	// 1. Dark-room light-leak seal: air-safe ray origin + shadow march + tight GI sky probe occlusion
	check_contains(t, "haati/engine/gfx/shaders/brickmap_common.glsl", "bm_safe_ray_origin", "brickmap air-safe ray origin")
	check_contains(t, "haati/engine/gfx/shaders/brickmap_common.glsl", "segment_brickmap_visible", "brickmap air-safe shadow march")
	check_contains(t, "haati/engine/gfx/shaders/lumen_sp_gather.frag.glsl", "dark_calm", "Lumen gather dark-area Geomerics damping")
	check_contains(t, "haati/engine/gfx/shaders/lumen_sp_gather.frag.glsl", "plane_sig", "Lumen gather tight plane-distance bilateral weight")
	check_contains(t, "haati/engine/gfx/shaders/sdfgi_apply.frag.glsl", "trace_brickmap_local_contact", "SDFGI apply unexposed face seal")
	check_contains(t, "haati/engine/gfx/shaders/lumen_temporal.frag.glsl", "clamp_slack", "Lumen temporal dark-room variance clamp")

	// 2. Shadow-terminator quadratic normal-offset bias + smooth geometric horizon falloff
	check_contains(t, "haati/engine/gfx/shaders/lighting_common.glsl", "normal_offset", "shadow terminator quadratic grazing normal-offset bias")
	check_contains(t, "haati/engine/gfx/shaders/pbr_surface.glsl", "geom_horizon", "smooth geometric horizon falloff eliminating shadow terminator & contact rings")

	// 3. Triplanar portal sludge shader + compiled built-in Lumen/SDFGI SPIR-V binaries
	check_contains(t, "plugins/haati_demos/assets/shaders/sludge_gel.glsl", "triplanar", "sludge_gel triplanar organic gradient")
	testing.expect(t, os.exists("haati/engine/gfx/shaders/compiled/lumen_sp_gather.frag.spv"), "compiled lumen_sp_gather.frag.spv must exist")
	testing.expect(t, os.exists("haati/engine/gfx/shaders/compiled/sdfgi_apply.frag.spv"), "compiled sdfgi_apply.frag.spv must exist")
}

@(test)
test_r11_3_rope_eff_dt_tension_and_csg_mesh_stamp_island_detachment :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. SDF Cable `eff_dt` restraint tension must be physically scaled (not inflated 64x by h^2)
	//    and `sim_version` must increment when active.
	sw := sdf.sdf_world_create(sdf.sdf_fast_config(), context.allocator)
	defer sdf.sdf_world_destroy(sw, context.allocator)

	payload_id := sdf.sdf_add_sphere(sw, {0, 2.0, 0}, 0.25, .Dynamic, 76.0) // ~5 kg sphere
	cable_id := sdf.sdf_add_cable(
		sw,
		start_pos      = {0, 4.0, 0},
		end_pos        = {0, 2.0, 0},
		segments       = 12,
		total_length   = 2.0,
		radius         = 0.03,
		mass_per_meter = 0.5,
		start_body     = sdf.SDF_INVALID_BODY,
		end_body       = payload_id,
		pin_start      = true,
		pin_end        = true,
		break_tension  = 0.0,
	)
	testing.expect(t, sdf.sdf_cable_is_valid(sw, cable_id), "cable must be created validly")
	v0 := sw.cables[cable_id].sim_version
	for _ in 0 ..< 30 {
		sdf.sdf_world_step(sw, 1.0 / 60.0)
	}
	cb := &sw.cables[cable_id]
	testing.expect(t, cb.sim_version > v0, "active cable sim_version must advance across simulation steps")
	max_t := len(cb.strands) > 0 ? cb.strands[0].last_max_tension : f32(0.0)
	// Weight of ~5 kg payload is ~49 N; with eff_dt fix, tension stays well below 500 N (old h^2 bug spiked > 3000 N).
	testing.expectf(t, max_t < 500.0 && !math.is_nan(max_t), "cable tension should be physical (~50N), got %.2f N", max_t)
	// Payload must remain supported by the cable near y ~ 2.0 (not falling endlessly).
	testing.expectf(t, sw.bodies[payload_id].pos.y > 1.5, "cable must restrain attached rigidbody payload, got y=%.3f", sw.bodies[payload_id].pos.y)

	// 2. Watertight CSG carve + 64-bit BFS floating-island extraction:
	//    Carve cleanly right through the middle of a tall column anchored at the floor;
	//    the severed upper half must detach into `out_islands`!
	col_hull, col_ok := cad_csg.csg_make_primitive_convex(.Box, {0, 0, 0}, {1.6, 4.0, 1.6}, alloc = context.allocator)
	testing.expect(t, col_ok, "box primitive convex hull must build")
	defer cad_csg.convex_destroy(&col_hull)

	hulls := [1]cad_csg.CSG_Convex{col_hull}
	g := cad_csg.csg_voxel64_init_from_hulls(hulls[:], {-0.8, -2.0, -0.8}, {0.8, 2.0, 0.8}, context.allocator)
	testing.expect(t, g != nil, "64^3 voxel grid must initialize from box hull")
	if g == nil do return
	defer cad_csg.csg_voxel64_free(g)

	// Slice through y = 0 with a box Mesh Stamp (quality = 200 -> crisp cut, deferring crumb prune so we extract explicitly).
	dirty := cad_csg.csg_voxel64_carve_stamp(
		g,
		.Box,
		{0, 0, 0},
		quaternion128(1),
		{1.5, 0.45, 1.5},
		quality           = 200,
		seed              = 7,
		jaggedness        = 0.0,
		defer_crumb_prune = true,
	)
	testing.expect(t, dirty > 0 && g.has_cuts, "box Mesh Stamp must carve through column")

	islands := make([dynamic]cad_csg.CSG_Detached_Island, 0, 4, context.allocator)
	defer {
		for &isl in islands {
			for &h in isl.hulls do cad_csg.convex_destroy(&h)
			delete(isl.hulls)
		}
		delete(islands)
	}
	modified := cad_csg.csg_voxel64_extract_floating_islands(
		g,
		nil,
		anchor_min_y       = -2.0,
		has_floor_anchor   = true,
		neighbor_face_mask = 0,
		min_island_voxels  = 16,
		out_islands        = &islands,
		alloc              = context.allocator,
	)
	testing.expect(t, modified, "severed upper column must trigger floating-island extraction")
	testing.expectf(t, len(islands) == 1, "expected 1 detached upper island, got %d", len(islands))
	if len(islands) >= 1 {
		testing.expect(t, islands[0].local_com.y > 0.4, "detached island COM must be in the severed upper half")
		testing.expect(t, len(islands[0].hulls) >= 1, "detached island must generate valid convex collision hull(s)")
	}
}

@(test)
test_r11_4_composable_movement_primitives_and_controller_purge :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Pure Group A kinematics math primitives (`haati:engine/move`)
	proj := move.project_on_plane({3.0, -4.0, 0.0}, {0.0, 1.0, 0.0})
	testing.expect(t, linalg.length(proj - [3]f32{3.0, 0.0, 0.0}) < 1e-4, "move.project_on_plane strips vertical component")

	slope_n := linalg.normalize([3]f32{0.0, 0.8660254, -0.5})
	reor := move.reorient_on_slope({0.0, 0.0, 5.0}, {0.0, 1.0, 0.0}, slope_n)
	testing.expectf(t, math.abs(linalg.length(reor) - 5.0) < 1e-3 && math.abs(linalg.dot(reor, slope_n)) < 1e-3,
		"move.reorient_on_slope must preserve speed and lie tangent to slope (got %v)", reor)

	fric := move.apply_friction({6.0, -2.0, 0.0}, {0.0, 1.0, 0.0}, 5.0, 1.0, 0.1)
	testing.expect(t, fric.x < 6.0 && fric.x > 0.0 && math.abs(fric.y - (-2.0)) < 1e-4,
		"move.apply_friction slows horizontal velocity while preserving vertical velocity")

	acc := move.apply_wish_accel({0, 0, 0}, {1, 0, 0}, {0, 1, 0}, 8.0, 10.0, 0.05)
	testing.expect(t, acc.x > 0.0 && acc.x <= 8.0, "move.apply_wish_accel accelerates along wish_dir")

	jb: move.Jump_Buffer_State
	testing.expect(t, !move.step_jump_timers(&jb, false, true, 0.12, 0.15, 0.016), "buffered midair jump waits for ground")
	testing.expect(t, move.step_jump_timers(&jb, true, false, 0.12, 0.15, 0.016), "buffered jump fires on touchdown")
	testing.expect(t, !move.step_jump_timers(&jb, true, false, 0.12, 0.15, 0.016), "consumed jump buffer does not double-fire")

	hover_f := move.compute_hover_force(0.4, 1.0, -0.5, 100.0, 10.0, 500.0)
	testing.expect(t, hover_f > 60.0 && hover_f <= 500.0, "hover spring-damper produces positive lift when compressed")
	testing.expect_value(t, move.compute_hover_force(1.2, 1.0, 0.0, 100.0, 10.0, 500.0), f32(0.0))

	wf, wcomp := move.compute_wheel_forces(0.3, 0.35, 0.6, 800.0, 40.0, {2.0, 0.0, -5.0}, {0, 0, -1}, {1, 0, 0}, 200.0, 30.0, 0.016)
	testing.expect(t, wcomp > 0.45 && wf.y > 0.0 && wf.x < 0.0 && wf.z < 0.0, "wheel suspension computes +Y lift, lateral grip opposing +X drift, and -Z forward drive")

	// 2. Group B swept spatial primitives inside a live SDF_World (dual-plane crease + step-up)
	sw := sdf.sdf_world_create(sdf.sdf_fast_config(), context.allocator)
	defer sdf.sdf_world_destroy(sw, context.allocator)

	// Floor at y = 0, wall at x = 2, second wall at z = 2 forming a 90-degree crease corner!
	_ = sdf.sdf_add_box(sw, {0, -0.5, 0}, {20, 0.5, 20}, body_type = .Static)
	_ = sdf.sdf_add_box(sw, {2.5, 1.5, 0}, {0.5, 2.0, 20}, body_type = .Static)
	_ = sdf.sdf_add_box(sw, {0, 1.5, 2.5}, {20, 2.0, 0.5}, body_type = .Static)
	// 0.3m stair step at z = -3
	_ = sdf.sdf_add_box(sw, {0, 0.15, -4.0}, {3.0, 0.15, 1.0}, body_type = .Static)
	sdf.sdf_world_step(sw, 1.0 / 60.0) // populate SAP broadphase

	cap := sdf.SDF_Move_Shape{kind = .Capsule, radius = 0.35, half_height = 0.55, up_axis = {0, 1, 0}, skin_width = 0.02}
	probe := sdf.sdf_probe_surface(sw, {0, 0.92, 0}, cap, {0, -1, 0}, 0.25, 45.0, sdf.MASK_ALL)
	testing.expect(t, probe.hit && probe.walkable && probe.normal.y > 0.95, "sdf_probe_surface detects walkable floor")

	// Collide & slide diagonally into the 90-degree corner at (2, 2): must NOT penetrate either wall!
	slide := sdf.sdf_collide_and_slide(
		sw,
		{1.5, 0.95, 1.5},
		{10.0, 0.0, 10.0},
		cap,
		sdf.SDF_Slide_Config{max_bounces = 4, max_slope_deg = 45.0, mask = sdf.MASK_ALL, lock_up_on_wall = true},
		0.2,
	)
	testing.expect(t, slide.hit_wall, "sliding into 90-degree walls must register wall hit")
	testing.expectf(t, slide.new_pos.x <= 1.66 && slide.new_pos.z <= 1.66, "dual-plane crease must prevent tunneling into (2,2) corner (pos=%v)", slide.new_pos)

	// Step up onto the 0.3m stair at z = -3.0 (from z = -2.55 moving -Z)
	step_pos, stepped := sdf.sdf_try_step_up(sw, {0, 0.92, -2.55}, {0, 0, -0.7}, cap, 0.45, 45.0, sdf.MASK_ALL)
	testing.expect(t, stepped && step_pos.y > 1.15 && step_pos.z < -2.9, "sdf_try_step_up climbs 0.3m stair cleanly")

	// 3. Complete `CharacterController3D` deletion + auto-indexed `bp_catalog_generated.odin` verification
	testing.expect(t, !os.exists("plugins/physics3d/component_CharacterController3D.odin"), "component_CharacterController3D.odin must remain deleted")
	testing.expect(t, !os.exists("core_components/physics_sdf/sdf_character.odin"), "sdf_character.odin must remain deleted")
	cat_bytes, cat_err := os.read_entire_file("haati/engine/bp_catalog_generated.odin", context.temp_allocator)
	testing.expect(t, cat_err == nil, "bp_catalog_generated.odin must exist")
	if cat_err == nil {
		cat_str := string(cat_bytes)
		testing.expect(t, strings.contains(cat_str, `import_path = "haati:engine/move"`) && strings.contains(cat_str, "move.collide_and_slide("),
			"bp_catalog_generated.odin must auto-index haati:engine/move collide_and_slide")
		testing.expect(t, strings.contains(cat_str, `import_path = "haati:engine/phys"`) && strings.contains(cat_str, "phys.raycast("),
			"bp_catalog_generated.odin must auto-index haati:engine/phys raycast")
		testing.expect(t, strings.contains(cat_str, `import_path = "haati:engine/csg"`) && strings.contains(cat_str, "csg.mesh_stamp("),
			"bp_catalog_generated.odin must auto-index haati:engine/csg mesh_stamp")
		testing.expect(t, strings.contains(cat_str, `import_path = "haati:engine/vfx"`) && strings.contains(cat_str, "vfx.emit_burst("),
			"bp_catalog_generated.odin must auto-index haati:engine/vfx emit_burst")
		testing.expect(t, strings.contains(cat_str, `import_path = "haati:engine/audio"`) && strings.contains(cat_str, "audio.play_spatial_3d("),
			"bp_catalog_generated.odin must auto-index haati:engine/audio play_spatial_3d")
		testing.expect(t, !strings.contains(cat_str, "CharacterController3D"), "bp_catalog_generated.odin must not reference deleted CharacterController3D")
	}

	// 4. `physics3d` exposes read lock/unlock alongside write lock/unlock
	took_rl := p3d.physics_read_lock()
	p3d.physics_read_unlock(took_rl)
}

@(test)
test_r11_5_scoped_ide_junction_alias_tunnel_lossless_and_lifter_guard :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Plugin junction diagnostic aliasing (`haati/packages/<pkg>/...` <-> `plugins/<pkg>/...`)
	testing.expect(t,
		cs.diagnostic_matches_active_file(
			"C:/Repo/Haati_Engine/haati/packages/physics3d/movement_primitives.odin",
			"C:/Repo/Haati_Engine/plugins/physics3d/movement_primitives.odin",
		),
		"diagnostic_matches_active_file must match haati/packages/<pkg> against plugins/<pkg>",
	)
	testing.expect(t,
		!cs.diagnostic_matches_active_file(
			"C:/Repo/Haati_Engine/haati/packages/physics3d/other.odin",
			"C:/Repo/Haati_Engine/plugins/physics3d/movement_primitives.odin",
		),
		"diagnostic_matches_active_file must still reject sibling files in the same package",
	)

	// 2. Native `fold_map_set_scope` full-file viewport clamping
	fm: cc.Fold_Map
	cc.fold_map_init(&fm, context.allocator)
	defer cc.fold_map_destroy(&fm)

	cc.fold_map_set_scope(&fm, true, 12, 18, 40)
	testing.expect_value(t, cc.fold_map_visual_count(&fm), 7)
	testing.expect_value(t, cc.fold_map_visual_to_logical(&fm, 0), 12)
	testing.expect_value(t, cc.fold_map_visual_to_logical(&fm, 6), 18)
	testing.expect_value(t, cc.fold_map_logical_to_visual(&fm, 15), 3)

	// 3. Lossless Blueprint Tunnel transpilation: a Custom_Proc_Entry with `proc_use_odin_body = true`
	//    and an interior `Odin_Function_Node` body card must emit its REAL Odin body, NEVER `return false`!
	g: engine.Visual_Graph
	g.name = strings.clone("R11TunnelLossless")
	defer engine.vg_destroy_graph(&g)

	en_uid := engine.vg_add_node(&g, .Custom_Proc_Entry, {0, 0}, "compute_thrust")
	if en := engine.vg_find_node(&g, en_uid); en != nil {
		en.is_pure = true
		en.proc_use_odin_body = true
		delete(en.odin_body)
		en.odin_body = strings.clone("return 42.0")
		_ = engine.vg_custom_proc_add_param_ex(&g, en_uid, "x", .Float)
	}
	ret_uid := engine.vg_add_node(&g, .Proc_Return, {360, 0}, "compute_thrust")
	if rn := engine.vg_find_node(&g, ret_uid); rn != nil {
		append(&rn.inputs, engine.VG_Pin_Def{name = strings.clone("result"), pin_type = .Float})
	}
	body_uid := engine.vg_add_node(&g, .Odin_Function_Node, {180, 0}, "compute_thrust (Odin Body)")
	if bn := engine.vg_find_node(&g, body_uid); bn != nil {
		delete(bn.owner_proc)
		bn.owner_proc = strings.clone("compute_thrust")
		delete(bn.odin_body)
		bn.odin_body  = strings.clone("return x * 2.5 + 1.0")
	}
	src := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "test_pkg")
	testing.expectf(t, strings.contains(src, "return x * 2.5 + 1.0"),
		"lossless proc_use_odin_body must emit interior Odin Body Card source; got:\n%s", src)
	testing.expectf(t, !strings.contains(src, "return false"),
		"lossless proc_use_odin_body must NEVER emit bogus `return false`; got:\n%s", src)

	// 4. Hardened `_is_liftable_scalar_expr` must NOT lift `w == nil` into a broken scalar `Math_Expr` pin!
	odin_nil_src := `package test_pkg
on_tick :: proc(dt: f32) {
	w := (^int)(nil)
	if w == nil {
		return
	}
}
`
	lifted: engine.Visual_Graph
	defer engine.vg_destroy_graph(&lifted)
	_, lifted_ok := engine.vg_lift_odin_source_to_graph(&lifted, odin_nil_src, "NilGuardTest", context.temp_allocator)
	testing.expect(t, lifted_ok, "vg_lift_odin_source_to_graph must succeed on valid Odin nil check")
	for n in lifted.nodes {
		if n.kind == .Math_Expr {
			testing.expectf(t, !strings.contains(n.math_expr, "nil"),
				"AST lifter must NOT lift `nil` pointer comparison into scalar Math_Expr (got %q)", n.math_expr)
		}
	}
}
