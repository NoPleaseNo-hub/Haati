package haati_demos

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:strings"
import cad_csg "haati:packages/cad_csg"
import engine "haati:engine"
import core "haati:engine/core"
import physics3d "haati:packages/physics3d"

@(component={max=16, menu="Testing/Proving Ground Director"})
@(typ_guid={guid = "e4c9a123-7b4d-4f19-a8c2-9d3b1e5f7c21"})
ProvingGroundDirector :: struct {
	using base: engine.CompData,

	seed:                       u32  `decor:tooltip(desc="Deterministic PRNG seed for terrain, props, and patrol routes.")`,
	map_half_extent:            f32  `decor:range(80, 300) decor:tooltip(desc="Half-extent (meters) of the open Helldivers-scale battlefield (default 180 = 360m x 360m).")`,
	enable_pbr_pavilion:        bool `decor:tooltip(desc="District 0: 5x5 Metallic x Roughness spheres + 1:1 CSG parity walls & probe alcove.")`,
	enable_light_bunker:        bool `decor:tooltip(desc="District 1: Sealed 0.25m thin-wall dark bunker, sunlit slits, isolated Spot/Point bays, CSM ruler.")`,
	enable_destruction_outpost: bool `decor:tooltip(desc="District 2: CSG64 destructible compound, live PhysicsRope3D chain gantry, sliceable .fmesh metals & emissive cores.")`,
	enable_open_battlefield:    bool `decor:tooltip(desc="District 3: Parallel 16-sector 360m battlefield, NavInvoker streaming & patrolling NavMeshAgents.")`,
	enable_vfx_sanctuary:       bool `decor:tooltip(desc="District 4: SDF GPU VFX Sanctuary — Plasma Staircase, Heat-Smoke Chimney, Helix Ribbons, Boids Aviary & Hydro-SDF Basin.")`,
	enable_sky_sun:             bool `decor:tooltip(desc="Spawn calibrated directional Sun light for outdoor shadows and sky IBL.")`,
	auto_build_on_play:         bool `decor:tooltip(desc="Automatically generate missing districts via Jobs V2 when Entering Play Mode.")`,
	spawn_budget_per_frame:     i32  `decor:range(4, 256) decor:tooltip(desc="Max staged ECS entities committed per frame during async Jobs V2 streaming.")`,
	tour_speed_mps:             f32  `decor:range(2, 60) decor:tooltip(desc="Camera flythrough speed (meters/sec) along the Overwatch benchmark tour spline.")`,
	tour_active:                bool `decor:tooltip(desc="Enable automated Catmull-Rom Overwatch camera flythrough across all 5 districts.")`,

	build_in_flight:            bool `json:"-" inspect:"-"`,
	has_built:                  bool `json:"-" inspect:"-"`,
	active_gen:                 u32  `json:"-" inspect:"-"`,
	tour_t:                     f32  `json:"-" inspect:"-"`,
	tour_last_wp:               i32  `json:"-" inspect:"-"`,
	stats_meshes:               i32  `json:"-" inspect:"-"`,
	stats_csgs:                 i32  `json:"-" inspect:"-"`,
	stats_lights:               i32  `json:"-" inspect:"-"`,
	stats_probes:               i32  `json:"-" inspect:"-"`,
	stats_agents:               i32  `json:"-" inspect:"-"`,
	stats_vfx:                  i32  `json:"-" inspect:"-"`,
}

reset_ProvingGroundDirector :: proc(comp: ^ProvingGroundDirector) {
	cleanup_ProvingGroundDirector(comp)
	comp.seed                       = 421337
	comp.map_half_extent            = 180.0
	comp.enable_pbr_pavilion        = true
	comp.enable_light_bunker        = true
	comp.enable_destruction_outpost = true
	comp.enable_open_battlefield    = true
	comp.enable_vfx_sanctuary       = true
	comp.enable_sky_sun             = true
	comp.auto_build_on_play         = true
	comp.spawn_budget_per_frame     = 24
	comp.tour_speed_mps             = 16.0
	comp.tour_active                = false
	comp.tour_last_wp               = -1
}

cleanup_ProvingGroundDirector :: proc(comp: ^ProvingGroundDirector) {
	if comp == nil do return
	engine.comp_zero(comp)
}

on_destroy_ProvingGroundDirector :: proc(comp: ^ProvingGroundDirector) {
	_ = comp
}

// Composable District Components (drop any individual district onto an empty scene to test in isolation!)

@(component={max=16, menu="Testing/District: PBR & Reflection Pavilion"})
@(typ_guid={guid = "b1f2d3c4-5a6b-4789-9c0d-1e2f3a4b5c01"})
PBRCalibrationPavilion :: struct {
	using base:         engine.CompData,
	seed:               u32,
	include_sun:        bool,
	auto_build_on_play: bool,
	has_built:          bool `json:"-" inspect:"-"`,
}

reset_PBRCalibrationPavilion :: proc(comp: ^PBRCalibrationPavilion) {
	engine.comp_zero(comp)
	comp.seed               = 101
	comp.include_sun        = true
	comp.auto_build_on_play = true
}

cleanup_PBRCalibrationPavilion :: proc(comp: ^PBRCalibrationPavilion) {
	if comp != nil do engine.comp_zero(comp)
}

@(component={max=16, menu="Testing/District: Light Respect & Shadow Bunker"})
@(typ_guid={guid = "b1f2d3c4-5a6b-4789-9c0d-1e2f3a4b5c02"})
LightRespectBunker :: struct {
	using base:         engine.CompData,
	seed:               u32,
	include_sun:        bool,
	auto_build_on_play: bool,
	has_built:          bool `json:"-" inspect:"-"`,
}

reset_LightRespectBunker :: proc(comp: ^LightRespectBunker) {
	engine.comp_zero(comp)
	comp.seed               = 202
	comp.include_sun        = true
	comp.auto_build_on_play = true
}

cleanup_LightRespectBunker :: proc(comp: ^LightRespectBunker) {
	if comp != nil do engine.comp_zero(comp)
}

@(component={max=16, menu="Testing/District: Destruction & Slicing Outpost"})
@(typ_guid={guid = "b1f2d3c4-5a6b-4789-9c0d-1e2f3a4b5c03"})
DestructionSlicingOutpost :: struct {
	using base:         engine.CompData,
	seed:               u32,
	include_sun:        bool,
	auto_build_on_play: bool,
	has_built:          bool `json:"-" inspect:"-"`,
}

reset_DestructionSlicingOutpost :: proc(comp: ^DestructionSlicingOutpost) {
	engine.comp_zero(comp)
	comp.seed               = 303
	comp.include_sun        = true
	comp.auto_build_on_play = true
}

cleanup_DestructionSlicingOutpost :: proc(comp: ^DestructionSlicingOutpost) {
	if comp != nil do engine.comp_zero(comp)
}

@(component={max=16, menu="Testing/District: Open Battlefield Stress Zone"})
@(typ_guid={guid = "b1f2d3c4-5a6b-4789-9c0d-1e2f3a4b5c04"})
BattlefieldStressArena :: struct {
	using base:         engine.CompData,
	seed:               u32,
	map_half_extent:    f32 `decor:range(80, 300)`,
	include_sun:        bool,
	auto_build_on_play: bool,
	has_built:          bool `json:"-" inspect:"-"`,
}

reset_BattlefieldStressArena :: proc(comp: ^BattlefieldStressArena) {
	engine.comp_zero(comp)
	comp.seed               = 404
	comp.map_half_extent    = 180.0
	comp.include_sun        = true
	comp.auto_build_on_play = true
}

cleanup_BattlefieldStressArena :: proc(comp: ^BattlefieldStressArena) {
	if comp != nil do engine.comp_zero(comp)
}

@(component={max=16, menu="Testing/District: SDF GPU VFX Sanctuary"})
@(typ_guid={guid = "b1f2d3c4-5a6b-4789-9c0d-1e2f3a4b5c05"})
SDFVFXSanctuary :: struct {
	using base:         engine.CompData,
	seed:               u32,
	include_sun:        bool,
	auto_build_on_play: bool,
	has_built:          bool `json:"-" inspect:"-"`,
}

reset_SDFVFXSanctuary :: proc(comp: ^SDFVFXSanctuary) {
	engine.comp_zero(comp)
	comp.seed               = 505
	comp.include_sun        = false
	comp.auto_build_on_play = true
}

cleanup_SDFVFXSanctuary :: proc(comp: ^SDFVFXSanctuary) {
	if comp != nil do engine.comp_zero(comp)
}

// =============================================================================
// INSPECTOR BUTTONS
// =============================================================================

@(inspector_button={label="Build World (Jobs V2)", row=0})
pg_btn_build_async :: proc(dir: ^ProvingGroundDirector) {
	if dir != nil do proving_ground_build_async(dir)
}

@(inspector_button={label="Build Instant", row=0})
pg_btn_build_sync :: proc(dir: ^ProvingGroundDirector) {
	if dir != nil do proving_ground_build_sync(dir)
}

@(inspector_button={label="Clear World", row=1})
pg_btn_clear :: proc(dir: ^ProvingGroundDirector) {
	if dir != nil do proving_ground_clear(dir.owner)
}

@(inspector_button={label="Toggle Overwatch Tour", row=1})
pg_btn_toggle_tour :: proc(dir: ^ProvingGroundDirector) {
	if dir == nil do return
	dir.tour_active = !dir.tour_active
	if dir.tour_active {
		_ = _pg_ensure_tour_camera(dir.owner)
	}
}

@(inspector_button={label="Export .mat Library", row=2})
pg_btn_export_mats :: proc(dir: ^ProvingGroundDirector) {
	_ = dir
	proving_ground_ensure_assets()
	_ = proving_ground_export_mat_files()
}

@(inspector_button={label="Export VFX .odin Examples", row=2})
pg_btn_export_vfx_examples :: proc(dir: ^ProvingGroundDirector) {
	_ = dir
	_ = proving_ground_export_vfx_odin_examples()
}

@(inspector_button={label="Build District", row=0})
pg_btn_pbr_build :: proc(c: ^PBRCalibrationPavilion) {
	if c == nil do return
	req := _PG_Build_Request{seed = c.seed, enable_pbr = true, enable_sky_sun = c.include_sun}
	_pg_build_owner_sync(c.owner, req)
	c.has_built = true
}

@(inspector_button={label="Clear", row=0})
pg_btn_pbr_clear :: proc(c: ^PBRCalibrationPavilion) {
	if c == nil do return
	proving_ground_clear(c.owner)
	c.has_built = false
}

@(inspector_button={label="Build District", row=0})
pg_btn_bunker_build :: proc(c: ^LightRespectBunker) {
	if c == nil do return
	req := _PG_Build_Request{seed = c.seed, enable_bunker = true, enable_sky_sun = c.include_sun}
	_pg_build_owner_sync(c.owner, req)
	c.has_built = true
}

@(inspector_button={label="Clear", row=0})
pg_btn_bunker_clear :: proc(c: ^LightRespectBunker) {
	if c == nil do return
	proving_ground_clear(c.owner)
	c.has_built = false
}

@(inspector_button={label="Build District", row=0})
pg_btn_outpost_build :: proc(c: ^DestructionSlicingOutpost) {
	if c == nil do return
	req := _PG_Build_Request{seed = c.seed, enable_destruction = true, enable_sky_sun = c.include_sun}
	_pg_build_owner_sync(c.owner, req)
	c.has_built = true
}

@(inspector_button={label="Clear", row=0})
pg_btn_outpost_clear :: proc(c: ^DestructionSlicingOutpost) {
	if c == nil do return
	proving_ground_clear(c.owner)
	c.has_built = false
}

@(inspector_button={label="Build District", row=0})
pg_btn_battle_build :: proc(c: ^BattlefieldStressArena) {
	if c == nil do return
	req := _PG_Build_Request{seed = c.seed, map_half_extent = c.map_half_extent, enable_battlefield = true, enable_sky_sun = c.include_sun}
	_pg_build_owner_sync(c.owner, req)
	c.has_built = true
}

@(inspector_button={label="Clear", row=0})
pg_btn_battle_clear :: proc(c: ^BattlefieldStressArena) {
	if c == nil do return
	proving_ground_clear(c.owner)
	c.has_built = false
}

@(inspector_button={label="Build District", row=0})
pg_btn_vfx_build :: proc(c: ^SDFVFXSanctuary) {
	if c == nil do return
	req := _PG_Build_Request{seed = c.seed, enable_vfx_sanctuary = true, enable_sky_sun = c.include_sun}
	_pg_build_owner_sync(c.owner, req)
	c.has_built = true
}

@(inspector_button={label="Clear", row=0})
pg_btn_vfx_clear :: proc(c: ^SDFVFXSanctuary) {
	if c == nil do return
	proving_ground_clear(c.owner)
	c.has_built = false
}

@(inspector_button={label="Export VFX .odin Examples", row=1})
pg_btn_vfx_export_examples :: proc(c: ^SDFVFXSanctuary) {
	_ = c
	_ = proving_ground_export_vfx_odin_examples()
}

// =============================================================================
// STREAMING COMMIT QUEUE, JOBS V2 COORDINATION, PATROL & OVERWATCH TOUR
// =============================================================================

_PG_Commit_Cursor :: struct {
	job:            ^_PG_Build_Job,
	group_idx:      int, // 0..4 = districts, 5..20 = sectors
	csg_idx:        int,
	mesh_idx:       int,
	light_idx:      int,
	probe_idx:      int,
	inv_idx:        int,
	agent_idx:      int,
	chain_idx:      int,
	vfx_idx:        int,
	water_idx:      int,
	root_parent:    engine.Transform_Handle,
	district_roots: [5]engine.Transform_Handle,
	emitted_dist:   [5]bool,
	total_spawned:  i32,
}

_PG_Patrol_Entry :: struct {
	owner:  engine.Transform_Handle,
	goal_a: [3]f32,
	goal_b: [3]f32,
	to_b:   bool,
}

@(private = "file")
_pg_fence: core.Job_Fence

@(private = "file")
_pg_gen_counter: u32

@(private = "file")
_pg_shutting_down: bool

@(private = "file")
_pg_pending_queues: [dynamic]_PG_Commit_Cursor

@(private = "file")
_pg_patrols: [dynamic]_PG_Patrol_Entry

@(private = "file")
_pg_worker_entry :: proc(user_data: rawptr) {
	job := cast(^_PG_Build_Job)user_data
	if job == nil do return
	_pg_build_worker_parallel(job, &_pg_fence, _pg_on_job_ready_main)
}

@(private = "file")
_pg_on_job_ready_main :: proc(user_data: rawptr) {
	job := cast(^_PG_Build_Job)user_data
	if job == nil do return

	if _pg_shutting_down {
		_pg_free_build_job(job)
		return
	}

	w := engine.ctx_world()
	if w == nil || !engine.pool_valid(&w.transforms, engine.Handle(job.target_tH)) {
		_pg_free_build_job(job)
		return
	}

	if _, dir := get_comp(job.target_tH, ProvingGroundDirector); dir != nil {
		if dir.active_gen != job.gen {
			_pg_free_build_job(job)
			return
		}
	}

	alloc := runtime.default_allocator()
	if _pg_pending_queues == nil {
		_pg_pending_queues = make([dynamic]_PG_Commit_Cursor, 0, 2, alloc)
	}
	append(&_pg_pending_queues, _PG_Commit_Cursor{
		job         = job,
		root_parent = job.target_tH,
	})
}

_pg_look_rotation :: proc(pos, target: [3]f32) -> [4]f32 {
	fwd := linalg.normalize0(target - pos)
	if linalg.length2(fwd) < 1e-6 do return {0, 0, 0, 1}
	bz := -fwd // Light & Camera forward is -Z
	up_ref := [3]f32{0, 1, 0} if abs(bz.y) < 0.96 else [3]f32{0, 0, 1}
	bx := linalg.normalize0(linalg.cross(up_ref, bz))
	by := linalg.normalize0(linalg.cross(bz, bx))
	m := matrix[3, 3]f32{
		bx.x, by.x, bz.x,
		bx.y, by.y, bz.y,
		bx.z, by.z, bz.z,
	}
	return engine.quat_from_native(linalg.quaternion_from_matrix3_f32(m))
}

_pg_district_root_name :: proc(d: PG_District_Kind) -> string {
	switch d {
	case .PBR_Pavilion:         return "District0_PBR_Reflection_Pavilion"
	case .Light_Respect_Bunker: return "District1_Light_Respect_Bunker"
	case .Destruction_Outpost:  return "District2_Destruction_Slicing_Outpost"
	case .Open_Battlefield:     return "District3_Helldivers_Battlefield"
	case .SDF_VFX_Sanctuary:    return "District4_SDF_VFX_Sanctuary"
	}
	return "District"
}

_pg_attach_runner_script :: proc(h: engine.Transform_Handle, proc_name: string, param_a, param_b: f32) {
	if h == {} || proc_name == "" do return
	if _, r_raw := engine.transform_add_comp(h, .VisualScriptRunner); r_raw != nil {
		r := cast(^engine.VisualScriptRunner)r_raw
		engine.reset_VisualScriptRunner(r)
		if r.graph_path != "" {
			delete(r.graph_path)
			r.graph_path = ""
		}
		if r.compiled_proc_name != "" {
			delete(r.compiled_proc_name)
		}
		r.compiled_proc_name = strings.clone(proc_name)
		r.live_preview       = false
		r.param_a            = param_a
		r.param_b            = param_b
	}
}

_pg_get_or_spawn_district_root :: proc(c: ^_PG_Commit_Cursor, d: PG_District_Kind) -> engine.Transform_Handle {
	idx := int(d)
	if c.district_roots[idx] != {} do return c.district_roots[idx]
	h := engine.transform_new(_pg_district_root_name(d), c.root_parent)
	c.district_roots[idx] = h
	return h
}

_pg_spawn_csg_spec :: proc(parent: engine.Transform_Handle, spec: _PG_CSG_Vol_Spec) -> engine.Transform_Handle {
	h := engine.transform_new(spec.name, parent)
	if h == {} do return {}
	engine.transform_set_world_position(h, spec.pos)
	if spec.rot_euler_deg != {} {
		q := engine.quat_from_euler_xyz(spec.rot_euler_deg.x, spec.rot_euler_deg.y, spec.rot_euler_deg.z)
		engine.transform_set_world_rotation(h, q)
	}
	if w := engine.ctx_world(); w != nil {
		if tr := engine.pool_get(&w.transforms, engine.Handle(h)); tr != nil && spec.scale != {} {
			tr.scale = spec.scale
		}
	}

	_, vraw := engine.transform_add_comp(h, .CSGVolume)
	vol := cast(^cad_csg.CSGVolume)vraw
	if vol != nil {
		cad_csg.reset_CSGVolume(vol)
		vol.chunk_size             = spec.chunk_size > 2.0 ? spec.chunk_size : 12.0
		vol.custom_material_guid   = spec.custom_mat
		vol.faker_cut_material_guid= spec.cut_mat
		vol.material_preset        = spec.material_preset
		vol.destruction_backend    = spec.destruction_backend
		cad_csg.csg_set_flag(vol, .Dynamic_Rigidbody,   spec.is_dynamic_rb)
		cad_csg.csg_set_flag(vol, .Cast_Planar_Shadows, spec.cast_shadows)
		if spec.is_faker_mesh {
			vol.kind = .Faker_Mesh
			fk := cad_csg.csg_ensure_faker(vol)
			fk.mesh_guid     = spec.faker_mesh_guid
			fk.material_guid = spec.custom_mat
			cad_csg.csg_set_flag(vol, .Faker_Hide_Outer_Shell, spec.faker_hide_outer_shell)
			vol.flags += {.Faker_Split_On_Slice, .Faker_Transfer_Dents}
		}
		for b in spec.brushes {
			_ = cad_csg.csg_volume_add_brush(
				vol, b.name, b.op, b.primitive, b.center, b.size,
				b.yaw_deg, b.color, b.destructible, b.anchored,
				b.uv_scale > 0.001 ? b.uv_scale : 0.5,
			)
		}
		cad_csg.csg_volume_rebuild(vol)
	}
	return h
}

_pg_spawn_mesh_spec :: proc(parent: engine.Transform_Handle, spec: _PG_Mesh_Spec) -> engine.Transform_Handle {
	h := engine.transform_new(spec.name, parent)
	if h == {} do return {}
	engine.transform_set_world_position(h, spec.pos)
	if spec.rot_euler_deg != {} {
		q := engine.quat_from_euler_xyz(spec.rot_euler_deg.x, spec.rot_euler_deg.y, spec.rot_euler_deg.z)
		engine.transform_set_world_rotation(h, q)
	}
	if w := engine.ctx_world(); w != nil {
		if tr := engine.pool_get(&w.transforms, engine.Handle(h)); tr != nil && spec.scale != {} {
			tr.scale = spec.scale
		}
	}
	if _, mf_raw := engine.transform_add_comp(h, .MeshFilter); mf_raw != nil {
		mf := cast(^engine.MeshFilter)mf_raw
		mf.mesh = engine.PPtr{guid = spec.mesh_guid, local_id = 0}
	}
	if _, mr_raw := engine.transform_add_comp(h, .MeshRenderer); mr_raw != nil {
		mr := cast(^engine.MeshRenderer)mr_raw
		mr.enabled = true
		mr.cast_shadows = spec.cast_shadows
		if spec.is_dynamic_rb {
			mr.mobility = .Dynamic
		}
		append(&mr.materials, spec.mat_guid)
	}
	if spec.is_dynamic_rb {
		if _, rb_raw := engine.transform_add_comp(h, .Rigidbody); rb_raw != nil {
			rb := cast(^physics3d.Rigidbody)rb_raw
			rb.use_gravity = true
			rb.interpolate = true
		}
	}
	if spec.has_box_col {
		if _, bc_raw := engine.transform_add_comp(h, .BoxCollider); bc_raw != nil {
			bc := cast(^physics3d.BoxCollider)bc_raw
			bc.size = spec.col_size
		}
	} else if spec.is_sphere_col {
		if _, sc_raw := engine.transform_add_comp(h, .SphereCollider); sc_raw != nil {
			sc := cast(^physics3d.SphereCollider)sc_raw
			sc.radius = spec.col_radius
		}
	}
	if spec.script_proc != "" {
		_pg_attach_runner_script(h, spec.script_proc, spec.script_param_a, spec.script_param_b)
	}
	return h
}

_pg_spawn_vfx_spec :: proc(parent: engine.Transform_Handle, spec: _PG_VFX_Spec) -> engine.Transform_Handle {
	h := engine.transform_new(spec.name, parent)
	if h == {} do return {}
	engine.transform_set_world_position(h, spec.pos)
	if _, vraw := engine.transform_add_comp(h, .GPU_VFX_Emitter); vraw != nil {
		em := cast(^engine.GPU_VFX_Emitter)vraw
		engine.reset_GPU_VFX_Emitter(em)
		engine.gpu_vfx_apply_preset(em, spec.preset)
		if spec.use_custom_tuning {
			em.spawn_rate               = spec.spawn_rate
			em.burst_on_start           = spec.burst_on_start
			em.spawn_radius             = spec.spawn_radius
			em.life_min                 = spec.life_min
			em.life_max                 = spec.life_max
			em.world_direction          = spec.world_direction
			em.cone_spread_deg          = spec.cone_spread_deg
			em.speed_min                = spec.speed_min
			em.speed_max                = spec.speed_max
			em.size_start               = spec.size_start
			em.size_end                 = spec.size_end
			em.velocity_stretch         = spec.velocity_stretch
			em.color_start              = spec.color_start
			em.color_end                = spec.color_end
			em.gravity                  = spec.gravity
			em.drag                     = spec.drag
			em.curl_amp                 = spec.curl_amp
			em.curl_freq                = spec.curl_freq
			em.wind_multiplier          = spec.wind_multiplier
			em.heat_emission            = spec.heat_emission
			em.attractor_position       = spec.attractor_pos
			em.attractor_strength       = spec.attractor_strength
			em.sdf_mode                 = spec.sdf_mode
			em.particle_radius          = spec.particle_radius
			em.bounce_restitution       = spec.bounce_restitution
			em.slide_friction           = spec.slide_friction
			em.sub_emit_preset          = spec.sub_emit_preset
			em.sub_emit_count           = spec.sub_emit_count
			em.p2p_mode                 = spec.p2p_mode
			em.neighbor_radius          = spec.neighbor_radius
			em.separation_strength      = spec.separation_strength
			em.alignment_or_heat_absorb = spec.alignment_or_heat_absorb
			em.cohesion_or_buoyancy     = spec.cohesion_or_buoyancy
			em.max_neighbors            = spec.max_neighbors > 0 ? spec.max_neighbors : 12
		}
		em.report_contacts    = spec.report_contacts
		if len(em.contact_event_proc) > 0 do delete(em.contact_event_proc)
		em.contact_event_proc = len(spec.contact_event_proc) > 0 ? strings.clone(spec.contact_event_proc) : ""
		em._last_preset       = em.preset
	}
	if spec.script_proc != "" {
		_pg_attach_runner_script(h, spec.script_proc, spec.script_param_a, spec.script_param_b)
	}
	return h
}

_pg_spawn_water_spec :: proc(parent: engine.Transform_Handle, spec: _PG_Water_Spec) -> engine.Transform_Handle {
	h := engine.transform_new(spec.name, parent)
	if h == {} do return {}
	engine.transform_set_world_position(h, spec.pos)
	if _, wraw := engine.transform_add_comp(h, .WaterSurface); wraw != nil {
		ws := cast(^engine.WaterSurface)wraw
		engine.reset_WaterSurface(ws)
		ws.size           = spec.size
		ws.subdivisions   = spec.subdivisions
		ws.wave_amplitude = spec.wave_amplitude
		ws.wave_frequency = spec.wave_frequency
		ws.choppiness     = spec.choppiness
		ws.flow_direction = spec.flow_direction
		ws.flow_speed     = spec.flow_speed
		if spec.foam_width > 0    do ws.foam_width    = spec.foam_width
		if spec.foam_strength > 0 do ws.foam_strength = spec.foam_strength
	}
	return h
}

_pg_spawn_light_spec :: proc(parent: engine.Transform_Handle, spec: _PG_Light_Spec) -> engine.Transform_Handle {
	h := engine.transform_new(spec.name, parent)
	if h == {} do return {}
	engine.transform_set_world_position(h, spec.pos)
	engine.transform_set_world_rotation(h, _pg_look_rotation(spec.pos, spec.look_target))
	if _, l_raw := engine.transform_add_comp(h, .Light); l_raw != nil {
		l := cast(^engine.Light)l_raw
		l.type             = spec.type
		l.color            = spec.color
		l.intensity        = spec.intensity
		l.range            = spec.range > 0 ? spec.range : 10.0
		l.spot_angle       = spec.spot_angle > 0 ? spec.spot_angle : 45.0
		l.inner_spot_angle = spec.inner_spot_angle > 0 ? spec.inner_spot_angle : 25.0
		l.ambient          = spec.ambient
		l.cast_shadows     = spec.cast_shadows
		l.shadow_strength  = spec.shadow_strength
	}
	return h
}

_pg_spawn_probe_spec :: proc(parent: engine.Transform_Handle, spec: _PG_Probe_Spec) -> engine.Transform_Handle {
	h := engine.transform_new(spec.name, parent)
	if h == {} do return {}
	engine.transform_set_world_position(h, spec.pos)
	if _, p_raw := engine.transform_add_comp(h, .ReflectionProbe); p_raw != nil {
		pr := cast(^engine.ReflectionProbe)p_raw
		pr.intensity        = spec.intensity
		pr.influence_radius = spec.influence_radius
		pr.box_projection   = spec.box_projection
		pr.box_extents      = spec.box_extents
		pr.priority         = spec.priority
		pr.update_mode      = .On_Awake_And_Dirty
		pr.diffuse_gi_boost = spec.diffuse_gi_boost
	}
	return h
}

_pg_spawn_nav_invoker :: proc(parent: engine.Transform_Handle, spec: _PG_Nav_Invoker_Spec) -> engine.Transform_Handle {
	h := engine.transform_new(spec.name, parent)
	if h == {} do return {}
	engine.transform_set_world_position(h, spec.pos)
	if _, n_raw := engine.transform_add_comp(h, .NavInvoker); n_raw != nil {
		nv := cast(^engine.NavInvoker)n_raw
		nv.generation_radius = spec.generation_radius
		nv.removal_radius    = spec.removal_radius
		nv.enable_3d_volume  = false
	}
	return h
}

_pg_spawn_nav_agent :: proc(parent: engine.Transform_Handle, spec: _PG_Nav_Agent_Spec) -> engine.Transform_Handle {
	h := engine.transform_new(spec.name, parent)
	if h == {} do return {}
	engine.transform_set_world_position(h, spec.pos)
	if _, mf_raw := engine.transform_add_comp(h, .MeshFilter); mf_raw != nil {
		mf := cast(^engine.MeshFilter)mf_raw
		mf.mesh = engine.PPtr{guid = PROVING_PILLAR_GUID, local_id = 0}
	}
	if _, mr_raw := engine.transform_add_comp(h, .MeshRenderer); mr_raw != nil {
		mr := cast(^engine.MeshRenderer)mr_raw
		mr.enabled = true
		mr.cast_shadows = true
		mr.mobility = .Dynamic
		append(&mr.materials, spec.beacon_mat)
	}
	if w := engine.ctx_world(); w != nil {
		if tr := engine.pool_get(&w.transforms, engine.Handle(h)); tr != nil {
			tr.scale = {0.7, 1.8, 0.7}
		}
		if _, ag_raw := engine.transform_add_comp(h, .NavMeshAgent); ag_raw != nil {
			ag := cast(^engine.NavMeshAgent)ag_raw
			ag.speed             = spec.speed
			ag.radius            = spec.radius
			ag.stopping_distance = 0.65
			ag.auto_orient       = true
			ag.invoker_radius    = 24.0
			_ = engine.nav_agent_set_destination(w, h, spec.goal_a)
		}
	}
	if _pg_patrols == nil {
		_pg_patrols = make([dynamic]_PG_Patrol_Entry, 0, 16, runtime.default_allocator())
	}
	append(&_pg_patrols, _PG_Patrol_Entry{
		owner  = h,
		goal_a = spec.goal_a,
		goal_b = spec.goal_b,
		to_b   = true,
	})
	return h
}

_pg_spawn_chain_spec :: proc(parent: engine.Transform_Handle, spec: _PG_Chain_Spec) -> engine.Transform_Handle {
	payload_h := _pg_spawn_mesh_spec(parent, _PG_Mesh_Spec{
		name          = spec.payload_name,
		district      = spec.district,
		mesh_guid     = spec.payload_mesh,
		mat_guid      = spec.payload_mat,
		pos           = spec.payload_pos,
		scale         = spec.payload_scale,
		cast_shadows  = true,
		has_box_col   = !spec.is_sphere_payload,
		col_size      = {1.0, 1.0, 1.0},
		is_dynamic_rb = true,
		is_sphere_col = spec.is_sphere_payload,
		col_radius    = 0.5,
	})

	anchor_h := engine.transform_new(spec.name, parent)
	if anchor_h == {} do return payload_h
	engine.transform_set_world_position(anchor_h, spec.anchor_pos)
	if _, r_raw := engine.transform_add_comp(anchor_h, .PhysicsRope3D); r_raw != nil {
		rope := cast(^physics3d.PhysicsRope3D)r_raw
		physics3d.reset_PhysicsRope3D(rope)
		rope.enabled           = true
		rope.pin_start         = true
		rope.pin_end           = true
		rope.visual_style      = .Chain_Links
		rope.material_preset   = .Iron_Chain
		rope.material          = PG_MAT_BRUSHED_STEEL_GUID
		rope.tint              = {0.72, 0.75, 0.80, 1.0}
		rope.thickness         = spec.thickness > 0 ? spec.thickness : 0.045
		rope.length            = spec.length > 0 ? spec.length : 2.5
		rope.segments          = spec.segments > 0 ? spec.segments : 16
		rope.cuttable          = true
		rope.collide_with_world = true
		rope.enable_wrapping   = true
		rope.cast_shadows      = true
		if payload_h != {} {
			rope.end_body   = engine.make_transform_ref(payload_h)
			rope.end_offset = {0, spec.payload_scale.y * 0.5, 0}
		}
	}
	return anchor_h
}

// Advances one commit cursor by `budget` entities (`budget <= 0` flushes everything). Returns `true` when finished.
_pg_advance_commit_cursor :: proc(c: ^_PG_Commit_Cursor, budget: i32) -> bool {
	if c == nil || c.job == nil do return true
	w := engine.ctx_world()
	if w == nil || !engine.pool_valid(&w.transforms, engine.Handle(c.root_parent)) {
		return true
	}

	proving_ground_ensure_assets()

	_, dir := get_comp(c.root_parent, ProvingGroundDirector)

	left := budget > 0 ? int(budget) : int(1000000)

	for c.group_idx < 21 && left > 0 {
		stage: ^_PG_District_Stage
		dk: PG_District_Kind
		if c.group_idx < 5 {
			stage = &c.job.stages[c.group_idx]
			dk    = PG_District_Kind(c.group_idx)
		} else {
			stage = &c.job.sectors[c.group_idx - 5]
			dk    = .Open_Battlefield
		}

		total_items := len(stage.csg) + len(stage.meshes) + len(stage.lights) + len(stage.probes) + len(stage.invokers) + len(stage.agents) + len(stage.chains) + len(stage.vfx) + len(stage.waters)
		if total_items == 0 {
			c.group_idx += 1
			continue
		}

		parent := _pg_get_or_spawn_district_root(c, dk)

		for c.csg_idx < len(stage.csg) && left > 0 {
			_ = _pg_spawn_csg_spec(parent, stage.csg[c.csg_idx])
			c.csg_idx += 1
			c.total_spawned += 1
			if dir != nil do dir.stats_csgs += 1
			left -= 1
		}
		for stage.meshes != nil && c.mesh_idx < len(stage.meshes) && left > 0 {
			_ = _pg_spawn_mesh_spec(parent, stage.meshes[c.mesh_idx])
			c.mesh_idx += 1
			c.total_spawned += 1
			if dir != nil do dir.stats_meshes += 1
			left -= 1
		}
		for c.light_idx < len(stage.lights) && left > 0 {
			_ = _pg_spawn_light_spec(parent, stage.lights[c.light_idx])
			c.light_idx += 1
			c.total_spawned += 1
			if dir != nil do dir.stats_lights += 1
			left -= 1
		}
		for c.probe_idx < len(stage.probes) && left > 0 {
			_ = _pg_spawn_probe_spec(parent, stage.probes[c.probe_idx])
			c.probe_idx += 1
			c.total_spawned += 1
			if dir != nil do dir.stats_probes += 1
			left -= 1
		}
		for c.inv_idx < len(stage.invokers) && left > 0 {
			_ = _pg_spawn_nav_invoker(parent, stage.invokers[c.inv_idx])
			c.inv_idx += 1
			c.total_spawned += 1
			left -= 1
		}
		for c.agent_idx < len(stage.agents) && left > 0 {
			_ = _pg_spawn_nav_agent(parent, stage.agents[c.agent_idx])
			c.agent_idx += 1
			c.total_spawned += 1
			if dir != nil do dir.stats_agents += 1
			left -= 1
		}
		for stage.chains != nil && c.chain_idx < len(stage.chains) && left > 0 {
			_ = _pg_spawn_chain_spec(parent, stage.chains[c.chain_idx])
			c.chain_idx += 1
			c.total_spawned += 1
			left -= 1
		}
		for stage.vfx != nil && c.vfx_idx < len(stage.vfx) && left > 0 {
			_ = _pg_spawn_vfx_spec(parent, stage.vfx[c.vfx_idx])
			c.vfx_idx += 1
			c.total_spawned += 1
			if dir != nil do dir.stats_vfx += 1
			left -= 1
		}
		for stage.waters != nil && c.water_idx < len(stage.waters) && left > 0 {
			_ = _pg_spawn_water_spec(parent, stage.waters[c.water_idx])
			c.water_idx += 1
			c.total_spawned += 1
			left -= 1
		}

		if c.csg_idx >= len(stage.csg) && c.mesh_idx >= len(stage.meshes) &&
		   c.light_idx >= len(stage.lights) && c.probe_idx >= len(stage.probes) &&
		   c.inv_idx >= len(stage.invokers) && c.agent_idx >= len(stage.agents) &&
		   c.chain_idx >= len(stage.chains) && c.vfx_idx >= len(stage.vfx) &&
		   c.water_idx >= len(stage.waters) {
			if c.group_idx < 5 && !c.emitted_dist[c.group_idx] {
				c.emitted_dist[c.group_idx] = true
				engine.visual_script_broadcast_custom_delegate_runtime(c.root_parent, "On_District_Ready", f32(c.group_idx))
			}
			c.group_idx += 1
			c.csg_idx = 0
			c.mesh_idx = 0
			c.light_idx = 0
			c.probe_idx = 0
			c.inv_idx = 0
			c.agent_idx = 0
			c.chain_idx = 0
			c.vfx_idx = 0
			c.water_idx = 0
		}
	}

	if c.group_idx >= 21 {
		if dir != nil {
			dir.build_in_flight = false
			dir.has_built       = true
		}
		engine.world_sdf_mark_dirty()
		engine.reflection_probes_mark_all_dirty()
		engine.visual_script_broadcast_custom_delegate_runtime(c.root_parent, "On_ProvingGround_Built", f32(c.total_spawned))
		return true
	}
	return false
}

// Clears all generated children under `owner` and cancels any in-flight build generation for that owner.
proving_ground_clear :: proc(owner: engine.Transform_Handle) {
	w := engine.ctx_world()
	if w == nil || !engine.pool_valid(&w.transforms, engine.Handle(owner)) do return

	for i := len(_pg_pending_queues) - 1; i >= 0; i -= 1 {
		if _pg_pending_queues[i].root_parent == owner {
			_pg_free_build_job(_pg_pending_queues[i].job)
			ordered_remove(&_pg_pending_queues, i)
		}
	}

	if t := engine.pool_get(&w.transforms, engine.Handle(owner)); t != nil {
		// Only destroy children generated by Proving Ground so attaching Director to Root never wipes user nodes.
		to_kill := make([dynamic]engine.Transform_Handle, 0, 8, context.temp_allocator)
		for ch in t.children {
			ct := engine.pool_get(&w.transforms, ch.handle)
			if ct == nil do continue
			switch ct.name {
			case "District0_PBR_Reflection_Pavilion",
			     "District1_Light_Respect_Bunker",
			     "District2_Destruction_Slicing_Outpost",
			     "District3_Helldivers_Battlefield",
			     "District4_SDF_VFX_Sanctuary",
			     "ProvingGround_TourCamera":
				append(&to_kill, engine.Transform_Handle(ch.handle))
			}
		}
		for kh in to_kill {
			engine.transform_destroy(kh)
		}
	}

	// Prune patrol entries pointing to destroyed owners
	for i := len(_pg_patrols) - 1; i >= 0; i -= 1 {
		if !engine.pool_valid(&w.transforms, engine.Handle(_pg_patrols[i].owner)) {
			ordered_remove(&_pg_patrols, i)
		}
	}

	if _, dir := get_comp(owner, ProvingGroundDirector); dir != nil {
		dir.build_in_flight = false
		dir.has_built       = false
		dir.active_gen += 1
		dir.stats_meshes = 0
		dir.stats_csgs   = 0
		dir.stats_lights = 0
		dir.stats_probes = 0
		dir.stats_agents = 0
		dir.stats_vfx    = 0
	}
	if sc := engine.sm_scene_get_active(); sc != nil do sc.dirty = true
	engine.world_sdf_mark_dirty()
	engine.reflection_probes_mark_all_dirty()
}

_pg_req_from_director :: proc(dir: ^ProvingGroundDirector) -> _PG_Build_Request {
	return _PG_Build_Request{
		seed                 = dir.seed,
		map_half_extent      = clamp(dir.map_half_extent, 80.0, 300.0),
		enable_pbr           = dir.enable_pbr_pavilion,
		enable_bunker        = dir.enable_light_bunker,
		enable_destruction   = dir.enable_destruction_outpost,
		enable_battlefield   = dir.enable_open_battlefield,
		enable_vfx_sanctuary = dir.enable_vfx_sanctuary,
		enable_sky_sun       = dir.enable_sky_sun,
	}
}

// Asynchronous Jobs V2 `.Background` generation + frame-budgeted streaming commit.
proving_ground_build_async :: proc(dir: ^ProvingGroundDirector) {
	if dir == nil do return
	proving_ground_clear(dir.owner)
	proving_ground_ensure_assets()

	gen := intrinsics.atomic_add(& _pg_gen_counter, 1) + 1
	dir.active_gen      = gen
	dir.build_in_flight = true
	dir.has_built       = false

	alloc := runtime.default_allocator()
	job := new(_PG_Build_Job, alloc)
	job.req       = _pg_req_from_director(dir)
	job.target_tH = dir.owner
	job.gen       = gen

	engine.visual_script_broadcast_custom_delegate_runtime(dir.owner, "On_ProvingGround_Build_Started", f32(dir.seed))
	engine.job_dispatch(_pg_worker_entry, job, &_pg_fence, lane = .Background)
}

_pg_build_owner_sync :: proc(owner: engine.Transform_Handle, req: _PG_Build_Request) {
	proving_ground_clear(owner)
	proving_ground_ensure_assets()

	alloc := runtime.default_allocator()
	job := new(_PG_Build_Job, alloc)
	job.req       = req
	job.target_tH = owner

	_pg_build_worker_parallel(job, &_pg_fence, nil)
	cursor := _PG_Commit_Cursor{
		job         = job,
		root_parent = owner,
	}
	_ = _pg_advance_commit_cursor(&cursor, 0)
	_pg_free_build_job(job)
	if sc := engine.sm_scene_get_active(); sc != nil do sc.dirty = true
}

// Instant synchronous build (utilizing Jobs V2 parallel generation + immediate commit; ideal for instant preview & tests).
proving_ground_build_sync :: proc(dir: ^ProvingGroundDirector) {
	if dir == nil do return
	gen := intrinsics.atomic_add(&_pg_gen_counter, 1) + 1
	dir.active_gen = gen
	engine.visual_script_broadcast_custom_delegate_runtime(dir.owner, "On_ProvingGround_Build_Started", f32(dir.seed))
	_pg_build_owner_sync(dir.owner, _pg_req_from_director(dir))
}

_pg_ensure_tour_camera :: proc(parent: engine.Transform_Handle) -> engine.Transform_Handle {
	w := engine.ctx_world()
	if w == nil || !engine.pool_valid(&w.transforms, engine.Handle(parent)) do return {}
	if t := engine.pool_get(&w.transforms, engine.Handle(parent)); t != nil {
		for ch in t.children {
			ct := engine.pool_get(&w.transforms, ch.handle)
			if ct != nil && ct.name == "ProvingGround_TourCamera" {
				return engine.Transform_Handle(ch.handle)
			}
		}
	}
	cam_h := engine.transform_new("ProvingGround_TourCamera", parent)
	if cam_h != {} {
		engine.transform_set_world_position(cam_h, {0, 4.5, -12.0})
		if _, c_raw := engine.transform_add_comp(cam_h, .Camera); c_raw != nil {
			cam := cast(^engine.Camera)c_raw
			cam.enabled = true
			cam.fov     = 62.0
			cam.order   = 10
		}
	}
	return cam_h
}

_pg_catmull_rom :: proc(p0, p1, p2, p3: [3]f32, t: f32) -> [3]f32 {
	t2 := t * t
	t3 := t2 * t
	return 0.5 * (
		(2.0 * p1) +
		(-p0 + p2) * t +
		(2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * t2 +
		(-p0 + 3.0 * p1 - 3.0 * p2 + p3) * t3
	)
}

_pg_tick_tour :: proc(dir: ^ProvingGroundDirector, dt: f32) {
	if dir == nil || !dir.tour_active || dt <= 0 do return
	cam_h := _pg_ensure_tour_camera(dir.owner)
	if cam_h == {} do return

	_Tour_WP :: struct {
		pos:  [3]f32,
		look: [3]f32,
	}
	wps := [10]_Tour_WP{
		{{0.0, 5.0, -14.0},   {0.0, 2.0, -28.0}},   // 0: Central Landing overview -> PBR Pavilion
		{{-9.0, 3.2, -21.5},  {-9.0, 2.5, -29.0}},  // 1: 5x5 Metallic x Roughness Matrix + CSG columns
		{{8.0, 2.4, -22.5},   {8.0, 1.6, -29.5}},   // 2: Enclosed Chrome/Gold/Car-Paint Probe Alcove
		{{50.0, 2.0, -10.0},  {50.0, 1.8, -22.0}},  // 3: Sealed Dark Bunker + S-Bend Airlock
		{{61.0, 2.3, -8.5},   {61.0, 1.8, -21.0}},  // 4: 3 Color-Isolated Spot/Point Bays
		{{-56.0, 4.0, -4.0},  {-56.0, 1.2, -16.0}}, // 5: CSG64 Outpost, Steel Chains & Sliceable .fmesh Emissive Cores
		{{-15.5, 5.4, 13.0},  {-12.0, 2.2, 22.0}},  // 6: SDF VFX Sanctuary — Plasma Staircase & Thermal Chimney
		{{15.5, 5.4, 13.0},   {11.5, 2.2, 22.0}},   // 7: SDF VFX Sanctuary — Helix Monolith, Boids Aviary & Cohesive Liquid Aqueduct
		{{0.0, 16.0, 45.0},   {0.0, 3.0, 115.0}},   // 8: Helldivers Battlefield Patrols -> Extraction Beacon
		{{66.0, 6.5, 42.0},   {71.5, 2.0, 12.0}},   // 9: CSM Cascade Ruler Colonnade sweep back to Pavilion
	}

	speed := clamp(dir.tour_speed_mps, 2.0, 60.0)
	dir.tour_t += dt * (speed / 28.0)
	n := len(wps)
	total_f := f32(n)
	for dir.tour_t >= total_f do dir.tour_t -= total_f
	seg := int(math.floor(dir.tour_t)) % n
	frac := dir.tour_t - math.floor(dir.tour_t)

	i0 := (seg - 1 + n) % n
	i1 := seg
	i2 := (seg + 1) % n
	i3 := (seg + 2) % n

	pos  := _pg_catmull_rom(wps[i0].pos,  wps[i1].pos,  wps[i2].pos,  wps[i3].pos,  frac)
	look := _pg_catmull_rom(wps[i0].look, wps[i1].look, wps[i2].look, wps[i3].look, frac)
	engine.transform_set_world_position(cam_h, pos)
	engine.transform_set_world_rotation(cam_h, _pg_look_rotation(pos, look))

	if i32(seg) != dir.tour_last_wp {
		dir.tour_last_wp = i32(seg)
		engine.visual_script_broadcast_custom_delegate_runtime(dir.owner, "On_Tour_Waypoint", f32(seg))
	}
}

// Drains staged Jobs V2 entity commits within each director's frame budget.
// Safe to call in both Play Mode (`proving_ground_tick`) and Edit Mode (`editor_frame_pump_run`).
proving_ground_drain_pending_commits :: proc() -> int {
	spawned_now := 0
	for i := len(_pg_pending_queues) - 1; i >= 0; i -= 1 {
		q := &_pg_pending_queues[i]
		prev_cnt := q.total_spawned
		budget := i32(24)
		if _, d := get_comp(q.root_parent, ProvingGroundDirector); d != nil {
			budget = d.spawn_budget_per_frame > 0 ? d.spawn_budget_per_frame : 24
		}
		finished := _pg_advance_commit_cursor(q, budget)
		spawned_now += int(q.total_spawned - prev_cnt)
		if finished {
			_pg_free_build_job(q.job)
			ordered_remove(&_pg_pending_queues, i)
			if sc := engine.sm_scene_get_active(); sc != nil do sc.dirty = true
		}
	}
	if spawned_now > 0 {
		if sc := engine.sm_scene_get_active(); sc != nil do sc.dirty = true
	}
	return spawned_now
}

proving_ground_drain_pending_commits_void :: proc() {
	_ = proving_ground_drain_pending_commits()
}

_pg_owner_has_built_children :: proc(owner: engine.Transform_Handle) -> bool {
	w := engine.ctx_world()
	if w == nil || owner == {} || !engine.pool_valid(&w.transforms, engine.Handle(owner)) {
		return false
	}
	t := engine.pool_get(&w.transforms, engine.Handle(owner))
	if t == nil do return false
	for ch in t.children {
		ct := engine.pool_get(&w.transforms, ch.handle)
		if ct == nil do continue
		if strings.has_prefix(ct.name, "District0_") ||
		   strings.has_prefix(ct.name, "District1_") ||
		   strings.has_prefix(ct.name, "District2_") ||
		   strings.has_prefix(ct.name, "District3_") ||
		   strings.has_prefix(ct.name, "District4_") {
			return true
		}
	}
	return false
}

@(update={order=12})
proving_ground_tick :: proc(dt: f32) {
	w := engine.ctx_world()
	if w == nil do return

	// 1. Drain Jobs V2 staged entity commits within frame budget
	_ = proving_ground_drain_pending_commits()

	is_playing := engine.application_is_playing()

	// 2. Tick ProvingGroundDirector (`auto_build_on_play` + automated Overwatch Tour Rail)
	if dir_pool := proving_ground_directors(w); dir_pool != nil {
		it := engine.pool_iterator(dir_pool)
		for dir, _ in engine.pool_next(&it) {
			if !dir.enabled do continue
			if dir.auto_build_on_play && !dir.has_built && !dir.build_in_flight && is_playing {
				if _pg_owner_has_built_children(dir.owner) {
					dir.has_built = true
				} else {
					proving_ground_build_async(dir)
				}
			}
			_pg_tick_tour(dir, dt)
		}
	}

	// 3. Auto-build standalone district components if enabled in Play Mode
	if is_playing {
		auto_build_pool :: proc(p: ^engine.Pool($T, $N), build_fn: proc(^T)) {
			if p == nil do return
			it := engine.pool_iterator(p)
			for c, _ in engine.pool_next(&it) {
				if c.enabled && c.auto_build_on_play && !c.has_built {
					if _pg_owner_has_built_children(c.owner) { c.has_built = true } else { build_fn(c) }
				}
			}
		}
		auto_build_pool(p_b_r_calibration_pavilions(w), pg_btn_pbr_build)
		auto_build_pool(light_respect_bunkers(w), pg_btn_bunker_build)
		auto_build_pool(destruction_slicing_outposts(w), pg_btn_outpost_build)
		auto_build_pool(battlefield_stress_arenas(w), pg_btn_battle_build)
		auto_build_pool(s_d_f_v_f_x_sanctuaries(w), pg_btn_vfx_build)
	}

	// 4. Advance patrolling NavMeshAgent squads smoothly between waypoints
	if is_playing && len(_pg_patrols) > 0 {
		for i := len(_pg_patrols) - 1; i >= 0; i -= 1 {
			pe := &_pg_patrols[i]
			if !engine.pool_valid(&w.transforms, engine.Handle(pe.owner)) {
				ordered_remove(&_pg_patrols, i)
				continue
			}
			_, ag := engine.transform_get_comp(pe.owner, engine.NavMeshAgent)
			if ag == nil do continue
			if ag.arrived || !ag.has_destination {
				next_goal := pe.goal_b if pe.to_b else pe.goal_a
				pe.to_b = !pe.to_b
				_ = engine.nav_agent_set_destination(w, pe.owner, next_goal)
			}
		}
	}
}

@(phase={key=ExitingPlayMode})
proving_ground_on_exit_play :: proc() {
	_pg_shutting_down = true
	engine.job_wait(&_pg_fence, assist_bg = true)
	_ = engine.job_flush_commits()
	for &q in _pg_pending_queues {
		_pg_free_build_job(q.job)
	}
	clear(&_pg_pending_queues)
	delete(_pg_patrols)
	_pg_patrols = nil
	_pg_shutting_down = false
}

@(phase={key=Shutdown})
proving_ground_shutdown :: proc() {
	_pg_shutting_down = true
	engine.job_wait(&_pg_fence, assist_bg = true)
	_ = engine.job_flush_commits()
	for &q in _pg_pending_queues {
		_pg_free_build_job(q.job)
	}
	delete(_pg_pending_queues)
	_pg_pending_queues = nil
	delete(_pg_patrols)
	_pg_patrols = nil
	proving_ground_unload_procedural_assets()
	_pg_shutting_down = false
}
