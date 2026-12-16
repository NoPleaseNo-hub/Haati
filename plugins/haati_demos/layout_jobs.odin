package haati_demos

import "base:runtime"
import cad_csg "haati:packages/cad_csg"
import engine "haati:engine"
import core "haati:engine/core"
import gfx "haati:engine/gfx"

PG_District_Kind :: enum u8 {
	PBR_Pavilion        = 0,
	Light_Respect_Bunker = 1,
	Destruction_Outpost = 2,
	Open_Battlefield    = 3,
	SDF_VFX_Sanctuary   = 4,
}

_PG_Mesh_Spec :: struct {
	name:         string,
	district:     PG_District_Kind,
	mesh_guid:    engine.Asset_GUID,
	mat_guid:     engine.Asset_GUID,
	pos:          [3]f32,
	rot_euler_deg:[3]f32,
	scale:        [3]f32,
	cast_shadows: bool,
	has_box_col:  bool,
	col_size:     [3]f32,
	is_dynamic_rb:bool,
	is_sphere_col:bool,
	col_radius:   f32,
	script_proc:  string,
	script_param_a: f32,
	script_param_b: f32,
}

_PG_CSG_Brush_Spec :: struct {
	name:         string,
	op:           cad_csg.Brush_Op,
	primitive:    cad_csg.Brush_Primitive,
	center:       [3]f32,
	size:         [3]f32,
	yaw_deg:      f32,
	color:        [4]u8,
	destructible: bool,
	anchored:     bool,
	uv_scale:     f32,
}

_PG_CSG_Vol_Spec :: struct {
	name:                    string,
	district:                PG_District_Kind,
	pos:                     [3]f32,
	rot_euler_deg:           [3]f32,
	scale:                   [3]f32,
	chunk_size:              f32,
	custom_mat:              engine.Asset_GUID,
	cut_mat:                 engine.Asset_GUID,
	material_preset:         cad_csg.CSG_Material_Preset,
	destruction_backend:     cad_csg.CSG_Destruction_Backend,
	is_faker_mesh:           bool,
	faker_mesh_guid:         engine.Asset_GUID,
	faker_hide_outer_shell:  bool,
	is_dynamic_rb:           bool,
	cast_shadows:            bool,
	brushes:                 [dynamic]_PG_CSG_Brush_Spec,
}

_PG_Light_Spec :: struct {
	name:             string,
	district:         PG_District_Kind,
	type:             engine.Light_Type,
	pos:              [3]f32,
	look_target:      [3]f32,
	color:            [4]f32,
	intensity:        f32,
	range:            f32,
	spot_angle:       f32,
	inner_spot_angle: f32,
	ambient:          f32,
	cast_shadows:     bool,
	shadow_strength:  f32,
}

_PG_Probe_Spec :: struct {
	name:             string,
	district:         PG_District_Kind,
	pos:              [3]f32,
	intensity:        f32,
	influence_radius: f32,
	box_projection:   bool,
	box_extents:      [3]f32,
	priority:         i32,
	diffuse_gi_boost: f32,
}

_PG_Nav_Invoker_Spec :: struct {
	name:              string,
	pos:               [3]f32,
	generation_radius: f32,
	removal_radius:    f32,
}

_PG_Nav_Agent_Spec :: struct {
	name:          string,
	pos:           [3]f32,
	goal_a:        [3]f32,
	goal_b:        [3]f32,
	speed:         f32,
	radius:        f32,
	beacon_mat:    engine.Asset_GUID,
}

_PG_Chain_Spec :: struct {
	name:              string,
	district:          PG_District_Kind,
	anchor_pos:        [3]f32,
	length:            f32,
	segments:          i32,
	thickness:         f32,
	payload_name:      string,
	payload_pos:       [3]f32,
	payload_scale:     [3]f32,
	payload_mesh:      engine.Asset_GUID,
	payload_mat:       engine.Asset_GUID,
	is_sphere_payload: bool,
}

_PG_VFX_Spec :: struct {
	name:                     string,
	district:                 PG_District_Kind,
	pos:                      [3]f32,
	preset:                   engine.GPU_VFX_Preset,
	use_custom_tuning:        bool,
	spawn_rate:               f32,
	burst_on_start:           i32,
	spawn_radius:             f32,
	life_min:                 f32,
	life_max:                 f32,
	world_direction:          [3]f32,
	cone_spread_deg:          f32,
	speed_min:                f32,
	speed_max:                f32,
	size_start:               f32,
	size_end:                 f32,
	velocity_stretch:         f32,
	color_start:              [4]f32,
	color_end:                [4]f32,
	gravity:                  f32,
	drag:                     f32,
	curl_amp:                 f32,
	curl_freq:                f32,
	wind_multiplier:          f32,
	heat_emission:            f32,
	attractor_pos:            [3]f32,
	attractor_strength:       f32,
	sdf_mode:                 gfx.Vfx_Sdf_Mode,
	particle_radius:          f32,
	bounce_restitution:       f32,
	slide_friction:           f32,
	report_contacts:          bool,
	contact_event_proc:       string,
	sub_emit_preset:          engine.GPU_VFX_Preset,
	sub_emit_count:           i32,
	p2p_mode:                 gfx.Vfx_P2P_Mode,
	neighbor_radius:          f32,
	separation_strength:      f32,
	alignment_or_heat_absorb: f32,
	cohesion_or_buoyancy:     f32,
	max_neighbors:            i32,
	script_proc:              string,
	script_param_a:           f32,
	script_param_b:           f32,
}

_PG_Water_Spec :: struct {
	name:           string,
	district:       PG_District_Kind,
	pos:            [3]f32,
	size:           [2]f32,
	subdivisions:   [2]i32,
	wave_amplitude: f32,
	wave_frequency: f32,
	choppiness:     f32,
	flow_direction: [2]f32,
	flow_speed:     f32,
	foam_width:     f32,
	foam_strength:  f32,
}

_PG_District_Stage :: struct {
	meshes:  [dynamic]_PG_Mesh_Spec,
	csg:     [dynamic]_PG_CSG_Vol_Spec,
	lights:  [dynamic]_PG_Light_Spec,
	probes:  [dynamic]_PG_Probe_Spec,
	invokers:[dynamic]_PG_Nav_Invoker_Spec,
	agents:  [dynamic]_PG_Nav_Agent_Spec,
	chains:  [dynamic]_PG_Chain_Spec,
	vfx:     [dynamic]_PG_VFX_Spec,
	waters:  [dynamic]_PG_Water_Spec,
}

_PG_Build_Request :: struct {
	seed:                 u32,
	map_half_extent:      f32,
	enable_pbr:           bool,
	enable_bunker:        bool,
	enable_destruction:   bool,
	enable_battlefield:   bool,
	enable_vfx_sanctuary: bool,
	enable_sky_sun:       bool,
}

_PG_Sector_Ctx :: struct {
	req:     _PG_Build_Request,
	sectors: [16]_PG_District_Stage,
}

_PG_Build_Job :: struct {
	req:       _PG_Build_Request,
	target_tH: engine.Transform_Handle,
	gen:       u32,
	stages:    [5]_PG_District_Stage,
	sectors:   [16]_PG_District_Stage,
}

@(private = "package")
_pg_init_stage :: proc(s: ^_PG_District_Stage) {
	alloc := runtime.default_allocator()
	s.meshes   = make([dynamic]_PG_Mesh_Spec, 0, 32, alloc)
	s.csg      = make([dynamic]_PG_CSG_Vol_Spec, 0, 8, alloc)
	s.lights   = make([dynamic]_PG_Light_Spec, 0, 4, alloc)
	s.probes   = make([dynamic]_PG_Probe_Spec, 0, 2, alloc)
	s.invokers = make([dynamic]_PG_Nav_Invoker_Spec, 0, 4, alloc)
	s.agents   = make([dynamic]_PG_Nav_Agent_Spec, 0, 16, alloc)
	s.chains   = make([dynamic]_PG_Chain_Spec, 0, 4, alloc)
	s.vfx      = make([dynamic]_PG_VFX_Spec, 0, 8, alloc)
	s.waters   = make([dynamic]_PG_Water_Spec, 0, 4, alloc)
}

@(private = "package")
_pg_free_stage :: proc(s: ^_PG_District_Stage) {
	for &c in s.csg {
		delete(c.brushes)
	}
	delete(s.meshes)
	delete(s.csg)
	delete(s.lights)
	delete(s.probes)
	delete(s.invokers)
	delete(s.agents)
	delete(s.chains)
	delete(s.vfx)
	delete(s.waters)
	s^ = {}
}

@(private = "package")
_pg_free_build_job :: proc(job: ^_PG_Build_Job) {
	if job == nil do return
	for i in 0 ..< len(job.stages) {
		_pg_free_stage(&job.stages[i])
	}
	for i in 0 ..< len(job.sectors) {
		_pg_free_stage(&job.sectors[i])
	}
	free(job, runtime.default_allocator())
}

_pg_rng_next :: #force_inline proc(state: ^u32) -> u32 {
	x := state^
	if x == 0 do x = 0x9E3779B9
	x ~= x << 13
	x ~= x >> 17
	x ~= x << 5
	state^ = x
	return x
}

_pg_rng_01 :: #force_inline proc(state: ^u32) -> f32 {
	return f32(_pg_rng_next(state) & 0x00FFFFFF) / f32(0x01000000)
}

_pg_rng_range :: #force_inline proc(state: ^u32, lo, hi: f32) -> f32 {
	return lo + (hi - lo) * _pg_rng_01(state)
}

// =============================================================================
// DISTRICT 0: PBR & REFLECTION PAVILION (Unreal Ball Gallery + 1:1 CSG Parity)
// =============================================================================
_pg_generate_pbr_pavilion :: proc(s: ^_PG_District_Stage, req: _PG_Build_Request) {
	alloc := runtime.default_allocator()
	ox :: f32(0.0)
	oz :: f32(-28.0)

	// Base Pavilion Deck (CSG matte concrete apron + recessed obsidian inlay)
	deck := _PG_CSG_Vol_Spec{
		name            = "D0_Pavilion_Deck",
		district        = .PBR_Pavilion,
		pos             = {ox, 0, oz},
		scale           = {1, 1, 1},
		chunk_size      = 16.0,
		custom_mat      = PG_MAT_DARK_BASALT_GUID,
		material_preset = .Reinforced_Concrete,
		cast_shadows    = true,
		brushes         = make([dynamic]_PG_CSG_Brush_Spec, 0, 4, alloc),
	}
	append(&deck.brushes, _PG_CSG_Brush_Spec{
		name = "Apron", op = .Add, primitive = .Box,
		center = {0, -0.25, 0}, size = {36.0, 0.5, 24.0},
		color = {255, 255, 255, 255}, destructible = false, anchored = true,
	})
	append(&s.csg, deck)

	// 1. Enclosed Hero Probe Alcove (right side of Pavilion: x = +8) — rich colored stripes give Chrome & Gold real features to reflect!
	ax := ox + 8.0
	az := oz - 1.5
	alcove := _PG_CSG_Vol_Spec{
		name            = "D0_Hero_Probe_Alcove",
		district        = .PBR_Pavilion,
		pos             = {ax, 0, az},
		scale           = {1, 1, 1},
		chunk_size      = 16.0,
		custom_mat      = PG_MAT_MATTE_CONCRETE_GUID,
		material_preset = .Reinforced_Concrete,
		cast_shadows    = true,
		brushes         = make([dynamic]_PG_CSG_Brush_Spec, 0, 6, alloc),
	}
	append(&alcove.brushes,
		_PG_CSG_Brush_Spec{name = "BackWall",  op = .Add, primitive = .Box, center = {0, 2.5, -5.0},   size = {14.0, 5.0, 0.4}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "WestWall",  op = .Add, primitive = .Box, center = {-6.8, 2.5, 0},   size = {0.4, 5.0, 10.4}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "EastWall",  op = .Add, primitive = .Box, center = { 6.8, 2.5, 0},   size = {0.4, 5.0, 10.4}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "Roof",      op = .Add, primitive = .Box, center = {0, 5.2, -1.5},   size = {14.0, 0.4, 7.4}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
	)
	append(&s.csg, alcove)

	// Colorful architectural accent ribs inside alcove so Chrome reflections visibly warp around the room
	stripe_mats := [4]engine.Asset_GUID{PG_MAT_STRIPE_TEAL_GUID, PG_MAT_STRIPE_AMBER_GUID, PG_MAT_CAR_PAINT_RED_GUID, PG_MAT_EMISSIVE_CYAN_GUID}
	for si in 0 ..< 4 {
		px := ax - 4.5 + f32(si) * 3.0
		append(&s.meshes, _PG_Mesh_Spec{
			name         = "D0_Alcove_AccentColumn",
			district     = .PBR_Pavilion,
			mesh_guid    = PROVING_PILLAR_GUID,
			mat_guid     = stripe_mats[si],
			pos          = {px, 2.5, az - 4.35},
			scale        = {0.45, 4.6, 0.45},
			cast_shadows = true,
			has_box_col  = true,
			col_size     = {1.0, 1.0, 1.0},
		})
	}

	// Indoor Box-Projected Hero ReflectionProbe covering the alcove floor-to-roof (`y in [0.0, 5.2]`)
	append(&s.probes, _PG_Probe_Spec{
		name             = "D0_Probe_Hero_Alcove",
		district         = .PBR_Pavilion,
		pos              = {ax, 2.6, az - 0.5},
		intensity        = 1.25,
		influence_radius = 12.0,
		box_projection   = true,
		box_extents      = {6.8, 2.6, 5.2},
		priority         = 10,
		diffuse_gi_boost = 1.0,
	})
	append(&s.lights, _PG_Light_Spec{
		name             = "D0_Alcove_Fill_Point",
		district         = .PBR_Pavilion,
		type             = .Point,
		pos              = {ax, 4.3, az - 0.8},
		look_target      = {ax, 0.0, az - 0.8},
		color            = {1.0, 0.96, 0.90, 1.0},
		intensity        = 3.4,
		range            = 16.0,
		cast_shadows     = false,
	})

	// Hero Side-by-Side Comparison Row: UV Sphere (Mesh) right next to a CSG Monolith sharing the EXACT same Material GUID!
	hero_pairs := [6]engine.Asset_GUID{
		PG_MAT_CHROME_GUID,
		PG_MAT_GOLD_GUID,
		PG_MAT_COPPER_GUID,
		PG_MAT_BRUSHED_STEEL_GUID,
		PG_MAT_CAR_PAINT_RED_GUID,
		PG_MAT_GLOSSY_OBSIDIAN_GUID,
	}
	for mg, hi in hero_pairs {
		hx := ax - 5.0 + f32(hi) * 2.0
		// Pedestal
		append(&s.meshes, _PG_Mesh_Spec{
			name = "D0_Hero_Pedestal", district = .PBR_Pavilion,
			mesh_guid = PROVING_CUBE_GUID, mat_guid = PG_MAT_DARK_BASALT_GUID,
			pos = {hx, 0.45, az + 1.2}, scale = {0.9, 0.9, 0.9},
			cast_shadows = true, has_box_col = true, col_size = {1.0, 1.0, 1.0},
		})
		// Sphere (MeshRenderer)
		append(&s.meshes, _PG_Mesh_Spec{
			name = "D0_Hero_Sphere", district = .PBR_Pavilion,
			mesh_guid = PROVING_SPHERE_GUID, mat_guid = mg,
			pos = {hx, 1.45, az + 1.2}, scale = {1.0, 1.0, 1.0},
			cast_shadows = true, is_sphere_col = true, col_radius = 0.5,
		})
		// Identical Flat + Angled CSG Parity Monolith directly behind the sphere!
		csg_mono := _PG_CSG_Vol_Spec{
			name            = "D0_Hero_CSG_ParityWall",
			district        = .PBR_Pavilion,
			pos             = {hx, 0, az - 1.4},
			scale           = {1, 1, 1},
			chunk_size      = 8.0,
			custom_mat      = mg,
			material_preset = .Steel_Plate,
			cast_shadows    = true,
			brushes         = make([dynamic]_PG_CSG_Brush_Spec, 0, 2, alloc),
		}
		append(&csg_mono.brushes,
			_PG_CSG_Brush_Spec{name = "Slab", op = .Add, primitive = .Box, center = {0, 1.25, 0}, size = {1.3, 2.5, 0.45}, yaw_deg = 0, color = {255, 255, 255, 255}, destructible = true, anchored = true},
			_PG_CSG_Brush_Spec{name = "PrismWing", op = .Add, primitive = .Cylinder, center = {0, 0.95, 0.35}, size = {0.75, 1.9, 0.75}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		)
		append(&s.csg, csg_mono)
	}

	// 2. Open-Air 5x5 Metallic x Roughness Sphere Matrix (left side of Pavilion: x = -9) + CSG Backboard
	mx0 := ox - 12.5
	mz0 := oz - 1.0
	for m_i in 0 ..< 5 {
		px := mx0 + f32(m_i) * 1.95
		// CSG Metallic Backboard Wall behind each metallic column (`metallic = 0.0 -> 1.0, rough = 0.05`)
		back_csg := _PG_CSG_Vol_Spec{
			name            = "D0_Matrix_CSG_Col",
			district        = .PBR_Pavilion,
			pos             = {px, 0, mz0 - 2.2},
			scale           = {1, 1, 1},
			chunk_size      = 12.0,
			custom_mat      = pg_matrix_mat_guid(m_i, 0),
			material_preset = .Steel_Plate,
			cast_shadows    = true,
			brushes         = make([dynamic]_PG_CSG_Brush_Spec, 0, 1, alloc),
		}
		append(&back_csg.brushes, _PG_CSG_Brush_Spec{
			name = "ColSlab", op = .Add, primitive = .Box,
			center = {0, 3.6, 0}, size = {1.4, 7.2, 0.45},
			color = {255, 255, 255, 255}, destructible = true, anchored = true,
		})
		append(&s.csg, back_csg)

		for r_i in 0 ..< 5 {
			py := 0.9 + f32(4 - r_i) * 1.35
			append(&s.meshes, _PG_Mesh_Spec{
				name         = "D0_Matrix_Sphere",
				district     = .PBR_Pavilion,
				mesh_guid    = PROVING_SPHERE_GUID,
				mat_guid     = pg_matrix_mat_guid(m_i, r_i),
				pos          = {px, py, mz0 + 0.8},
				scale        = {1.05, 1.05, 1.05},
				cast_shadows = true,
				is_sphere_col= true,
				col_radius   = 0.5,
			})
		}
	}

	// Outdoor open-sky probe centered cleanly over the 5x5 matrix (tight radius so it doesn't bleed into the Hero Alcove)
	append(&s.probes, _PG_Probe_Spec{
		name             = "D0_Probe_Outdoor_Matrix",
		district         = .PBR_Pavilion,
		pos              = {mx0 + 3.9, 3.4, mz0 + 2.2},
		intensity        = 1.0,
		influence_radius = 9.0,
		box_projection   = false,
		box_extents      = {6.5, 4.0, 6.5},
		priority         = 5,
		diffuse_gi_boost = 1.0,
	})

	// 3. Custom Demo Shader Showcase Row along the front pavilion apron (`FresnelRim`, `HologramShield`, `IridescentShell`, `PortalGel`)
	shader_showcase := [4]struct {
		name: string,
		mat:  engine.Asset_GUID,
	}{
		{"D0_Shader_FresnelRim",      PG_DEMO_MAT_FRESNEL_GUID},
		{"D0_Shader_HologramShield",  PG_DEMO_MAT_HOLOGRAM_GUID},
		{"D0_Shader_IridescentShell", PG_DEMO_MAT_IRIDESCENT_GUID},
		{"D0_Shader_PortalGel",       PG_DEMO_MAT_PORTAL_GEL_GUID},
	}
	for sh, si in shader_showcase {
		sx := ox - 4.5 + f32(si) * 3.0
		sz := oz + 8.5
		append(&s.meshes,
			_PG_Mesh_Spec{
				name = "D0_Shader_Pedestal", district = .PBR_Pavilion,
				mesh_guid = PROVING_CUBE_GUID, mat_guid = PG_MAT_DARK_BASALT_GUID,
				pos = {sx, 0.45, sz}, scale = {1.0, 0.9, 1.0},
				cast_shadows = true, has_box_col = true, col_size = {1.0, 1.0, 1.0},
			},
			_PG_Mesh_Spec{
				name = sh.name, district = .PBR_Pavilion,
				mesh_guid = PROVING_SPHERE_GUID, mat_guid = sh.mat,
				pos = {sx, 1.50, sz}, scale = {1.15, 1.15, 1.15},
				cast_shadows = true, is_sphere_col = true, col_radius = 0.5,
			},
		)
	}
	_ = req
}

// =============================================================================
// DISTRICT 1: LIGHT RESPECT & SHADOW BUNKER
// =============================================================================
_pg_generate_light_bunker :: proc(s: ^_PG_District_Stage, req: _PG_Build_Request) {
	alloc := runtime.default_allocator()
	ox :: f32(56.0)
	oz :: f32(-18.0)

	// 1. Sealed Thin-Wall 0.25m Zero-Leak Dark Bunker + S-Bend Entrance + 3 Light-Respect Bays + Slit Corridor
	bunker := _PG_CSG_Vol_Spec{
		name            = "D1_LightRespect_Bunker",
		district        = .Light_Respect_Bunker,
		pos             = {ox, 0, oz},
		scale           = {1, 1, 1},
		chunk_size      = 12.0,
		custom_mat      = PG_MAT_MATTE_CONCRETE_GUID,
		material_preset = .Reinforced_Concrete,
		cast_shadows    = true,
		brushes         = make([dynamic]_PG_CSG_Brush_Spec, 0, 18, alloc),
	}
	// Main base slab (24m x 22m)
	append(&bunker.brushes,
		_PG_CSG_Brush_Spec{name = "Floor", op = .Add, primitive = .Box, center = {0, -0.25, 0}, size = {24.0, 0.5, 22.0}, color = {255, 255, 255, 255}, anchored = true},
		// Sealed Blackout Room (west half, x = -11 .. -1, z = -10 .. +2)
		_PG_CSG_Brush_Spec{name = "BlackRoof",   op = .Add, primitive = .Box, center = {-6.0, 3.9, -4.0}, size = {10.5, 0.30, 12.0}, color = {255, 255, 255, 255}, anchored = true},
		_PG_CSG_Brush_Spec{name = "BlackWest",   op = .Add, primitive = .Box, center = {-11.0, 1.9, -4.0}, size = {0.25, 3.8, 12.0}, color = {255, 255, 255, 255}, anchored = true},
		_PG_CSG_Brush_Spec{name = "BlackNorth",  op = .Add, primitive = .Box, center = {-6.0, 1.9, -9.9}, size = {10.2, 3.8, 0.25}, color = {255, 255, 255, 255}, anchored = true},
		_PG_CSG_Brush_Spec{name = "BlackSouth",  op = .Add, primitive = .Box, center = {-4.5, 1.9,  1.9}, size = {7.2,  3.8, 0.25}, color = {255, 255, 255, 255}, anchored = true},
		// S-bend light trap baffle blocking direct sun from entering the Blackout Room entrance (x = -11..-8.1, z = +2..+6)
		_PG_CSG_Brush_Spec{name = "TrapBaffle1", op = .Add, primitive = .Box, center = {-9.2, 1.9,  4.2}, size = {4.2,  3.8, 0.30}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "TrapBaffle2", op = .Add, primitive = .Box, center = {-7.2, 1.9,  3.0}, size = {0.30, 3.8, 2.5},  color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "TrapRoof",    op = .Add, primitive = .Box, center = {-9.0, 3.9,  3.2}, size = {4.8,  0.30, 3.0},  color = {255, 255, 255, 255}, anchored = true},
		// Center Spine Wall separating Blackout Room from the 3 Color-Isolated Light Bays (x = -0.9)
		_PG_CSG_Brush_Spec{name = "SpineWall",   op = .Add, primitive = .Box, center = {-0.9, 1.9, -2.0}, size = {0.30, 3.8, 16.0}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		// East Perimeter + 3 Isolated Light Bays (x = -0.9 .. +11, z = -10 .. +6)
		_PG_CSG_Brush_Spec{name = "BaysEast",    op = .Add, primitive = .Box, center = {10.8, 1.9, -2.0}, size = {0.30, 3.8, 16.0}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "BaysNorth",   op = .Add, primitive = .Box, center = { 5.0, 1.9, -9.9}, size = {12.0, 3.8, 0.30}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "BaysDiv1",    op = .Add, primitive = .Box, center = { 5.0, 1.9, -4.6}, size = {11.8, 3.8, 0.30}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "BaysDiv2",    op = .Add, primitive = .Box, center = { 5.0, 1.9,  0.7}, size = {11.8, 3.8, 0.30}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "BaysRoof",    op = .Add, primitive = .Box, center = { 5.0, 3.9, -2.0}, size = {12.2, 0.30, 16.0}, color = {255, 255, 255, 255}, anchored = true},
		// Sunlit Slit Pergola Beams (South Porch z = +6.5..+10.5) casting sharp parallel shafts onto floor
		_PG_CSG_Brush_Spec{name = "SlitBeam1",   op = .Add, primitive = .Box, center = { 0.0, 3.8,  7.0}, size = {18.0, 0.35, 0.85}, color = {255, 255, 255, 255}, anchored = true},
		_PG_CSG_Brush_Spec{name = "SlitBeam2",   op = .Add, primitive = .Box, center = { 0.0, 3.8,  8.3}, size = {18.0, 0.35, 0.85}, color = {255, 255, 255, 255}, anchored = true},
		_PG_CSG_Brush_Spec{name = "SlitBeam3",   op = .Add, primitive = .Box, center = { 0.0, 3.8,  9.6}, size = {18.0, 0.35, 0.85}, color = {255, 255, 255, 255}, anchored = true},
	)
	append(&s.csg, bunker)

	// 3 Shadow-Casting Lights inside the 3 isolated bays (proving CSG walls strictly block Point & Spot spill!)
	append(&s.lights,
		_PG_Light_Spec{
			name = "D1_Bay1_Spot_Cyan", district = .Light_Respect_Bunker,
			type = .Spot, pos = {ox + 5.0, 3.25, oz - 7.2}, look_target = {ox + 5.0, 0.0, oz - 7.2},
			color = {0.25, 0.85, 1.0, 1.0}, intensity = 5.5, range = 11.0, spot_angle = 52.0, inner_spot_angle = 30.0,
			cast_shadows = true, shadow_strength = 1.0,
		},
		_PG_Light_Spec{
			name = "D1_Bay2_Point_Amber", district = .Light_Respect_Bunker,
			type = .Point, pos = {ox + 5.0, 2.55, oz - 2.0}, look_target = {ox + 5.0, 0.0, oz - 2.0},
			color = {1.0, 0.62, 0.18, 1.0}, intensity = 4.2, range = 9.0,
			cast_shadows = true, shadow_strength = 1.0,
		},
		_PG_Light_Spec{
			name = "D1_Bay3_Point_Crimson", district = .Light_Respect_Bunker,
			type = .Point, pos = {ox + 5.0, 2.55, oz + 3.4}, look_target = {ox + 5.0, 0.0, oz + 3.4},
			color = {1.0, 0.22, 0.18, 1.0}, intensity = 4.2, range = 9.0,
			cast_shadows = true, shadow_strength = 1.0,
		},
	)

	// 3 dedicated per-bay box-projected interior probes so each isolated colored bay reflects its own light cleanly
	append(&s.probes,
		_PG_Probe_Spec{
			name = "D1_Probe_Bay1_Cyan", district = .Light_Respect_Bunker,
			pos = {ox + 5.0, 1.9, oz - 7.2}, intensity = 0.95, influence_radius = 8.0,
			box_projection = true, box_extents = {5.8, 1.9, 2.5}, priority = 6, diffuse_gi_boost = 1.0,
		},
		_PG_Probe_Spec{
			name = "D1_Probe_Bay2_Amber", district = .Light_Respect_Bunker,
			pos = {ox + 5.0, 1.9, oz - 2.0}, intensity = 0.95, influence_radius = 8.0,
			box_projection = true, box_extents = {5.8, 1.9, 2.5}, priority = 6, diffuse_gi_boost = 1.0,
		},
		_PG_Probe_Spec{
			name = "D1_Probe_Bay3_Crimson", district = .Light_Respect_Bunker,
			pos = {ox + 5.0, 1.9, oz + 3.4}, intensity = 0.95, influence_radius = 8.0,
			box_projection = true, box_extents = {5.8, 1.9, 2.5}, priority = 6, diffuse_gi_boost = 1.0,
		},
	)

	// Outdoor CSM Cascade Split Ruler Colonnade (`4m, 8m, 10m, 16m, 24m, 32m, 48m, 72m, 100m, 118m`)
	ruler_dists := [10]f32{4.0, 8.0, 10.0, 16.0, 24.0, 32.0, 48.0, 72.0, 96.0, 116.0}
	for d, ri in ruler_dists {
		mat := PG_MAT_EMISSIVE_CYAN_GUID if (ri == 2 || ri == 5) else PG_MAT_OLIVE_ARMOR_GUID
		append(&s.meshes, _PG_Mesh_Spec{
			name = "D1_CSM_Ruler_Pillar", district = .Light_Respect_Bunker,
			mesh_guid = PROVING_PILLAR_GUID, mat_guid = mat,
			pos = {ox + 15.5, 2.0, oz - 10.0 + d}, scale = {0.7, 4.0, 0.7},
			cast_shadows = true, has_box_col = true, col_size = {1.0, 1.0, 1.0},
		})
	}
	_ = req
}

// =============================================================================
// DISTRICT 2: DESTRUCTION, `.FMESH` SLICING & EMISSIVE STRESS OUTPOST
// =============================================================================
_pg_generate_destruction_outpost :: proc(s: ^_PG_District_Stage, req: _PG_Build_Request) {
	alloc := runtime.default_allocator()
	ox :: f32(-56.0)
	oz :: f32(-18.0)

	// 1. Fortified CSG64 Compound with Destructible Concrete/Steel Walls + Open Firing Embrasures
	compound := _PG_CSG_Vol_Spec{
		name                = "D2_Fortified_CSG64_Compound",
		district            = .Destruction_Outpost,
		pos                 = {ox, 0, oz},
		scale               = {1, 1, 1},
		chunk_size          = 10.0,
		custom_mat          = PG_MAT_OLIVE_ARMOR_GUID,
		cut_mat             = PG_MAT_DARK_BASALT_GUID,
		material_preset     = .Reinforced_Concrete,
		destruction_backend = .Lazy_Voxel_SDF,
		cast_shadows        = true,
		brushes             = make([dynamic]_PG_CSG_Brush_Spec, 0, 8, alloc),
	}
	append(&compound.brushes,
		_PG_CSG_Brush_Spec{name = "OutpostFloor", op = .Add, primitive = .Box, center = {0, -0.25, 0},    size = {26.0, 0.5, 22.0}, color = {255, 255, 255, 255}, destructible = false, anchored = true},
		_PG_CSG_Brush_Spec{name = "WestBastion",  op = .Add, primitive = .Box, center = {-10.0, 1.8, 0},  size = {1.2, 3.6, 16.0},  color = {255, 255, 255, 255}, destructible = true,  anchored = true},
		_PG_CSG_Brush_Spec{name = "NorthBastion", op = .Add, primitive = .Box, center = {0, 1.8, -8.5},   size = {20.0, 3.6, 1.0},  color = {255, 255, 255, 255}, destructible = true,  anchored = true},
		_PG_CSG_Brush_Spec{name = "WindowWinCut", op = .Subtract, primitive = .Box, center = {-4.0, 1.8, -8.5}, size = {3.2, 1.6, 1.6}, color = {255, 255, 255, 255}},
		_PG_CSG_Brush_Spec{name = "WindowWinCut2",op = .Subtract, primitive = .Box, center = { 4.0, 1.8, -8.5}, size = {3.2, 1.6, 1.6}, color = {255, 255, 255, 255}},
		_PG_CSG_Brush_Spec{name = "SteelRib1",    op = .Add, primitive = .Box, center = {0, 1.8, -8.5},   size = {0.45, 3.6, 1.25}, color = {255, 255, 255, 255}, destructible = true,  anchored = true},
	)
	append(&s.csg, compound)

	// 2. `.fmesh` Sliceable Range (Metallic Chrome, Car Paint, Gold, and Emissive Power Cores — exercises slice cube-pop & emissive soup fixes!)
	fmesh_mats := [6]engine.Asset_GUID{
		PG_MAT_CHROME_GUID,
		PG_MAT_CAR_PAINT_RED_GUID,
		PG_MAT_GOLD_GUID,
		PG_MAT_EMISSIVE_CYAN_GUID,
		PG_MAT_EMISSIVE_MAGENTA_GUID,
		PG_MAT_EMISSIVE_AMBER_GUID,
	}
	for mg, fi in fmesh_mats {
		fx := ox - 7.5 + f32(fi) * 3.0
		fz := oz + 3.5
		fv := _PG_CSG_Vol_Spec{
			name                   = "D2_Sliceable_FMesh_Core",
			district               = .Destruction_Outpost,
			pos                    = {fx, 0.65, fz},
			scale                  = {1, 1, 1},
			chunk_size             = 8.0,
			custom_mat             = mg,
			cut_mat                = PG_MAT_BRUSHED_STEEL_GUID,
			material_preset        = .Steel_Plate,
			destruction_backend    = .Lazy_Voxel_SDF,
			is_faker_mesh          = true,
			faker_mesh_guid        = PROVING_BEVEL_CRATE_GUID,
			faker_hide_outer_shell = true,
			is_dynamic_rb          = true,
			cast_shadows           = true,
			brushes                = make([dynamic]_PG_CSG_Brush_Spec, 0, 1, alloc),
		}
		append(&fv.brushes, _PG_CSG_Brush_Spec{
			name = "FMeshCoreBox", op = .Add, primitive = .Box,
			center = {0, 0, 0}, size = {1.3, 1.3, 1.3},
			color = {255, 255, 255, 255}, destructible = true, anchored = false,
		})
		append(&s.csg, fv)
	}

	// 3. Dynamic Physics Crate Pyramid for Impact & Settling Torture
	for row in 0 ..< 3 {
		cnt := 3 - row
		for ci in 0 ..< cnt {
			px := ox + 5.5 + (f32(ci) - f32(cnt - 1) * 0.5) * 1.15
			py := 0.55 + f32(row) * 1.05
			append(&s.meshes, _PG_Mesh_Spec{
				name          = "D2_Dynamic_Crate",
				district      = .Destruction_Outpost,
				mesh_guid     = PROVING_BEVEL_CRATE_GUID,
				mat_guid      = (row + ci) % 2 == 0 ? PG_MAT_OLIVE_ARMOR_GUID : PG_MAT_STRIPE_AMBER_GUID,
				pos           = {px, py, oz + 7.5},
				scale         = {1.0, 1.0, 1.0},
				cast_shadows  = true,
				has_box_col   = true,
				col_size      = {1.0, 1.0, 1.0},
				is_dynamic_rb = true,
			})
		}
	}

	// 4. Steel Chain Simulation Gantry & Live `PhysicsRope3D` (.Chain_Links) Hanging Payloads
	gantry_z := oz + 7.8
	gantry := _PG_CSG_Vol_Spec{
		name            = "D2_Chain_Gantry",
		district        = .Destruction_Outpost,
		pos             = {ox - 4.5, 0, gantry_z},
		scale           = {1, 1, 1},
		chunk_size      = 10.0,
		custom_mat      = PG_MAT_BRUSHED_STEEL_GUID,
		material_preset = .Steel_Plate,
		cast_shadows    = true,
		brushes         = make([dynamic]_PG_CSG_Brush_Spec, 0, 3, alloc),
	}
	append(&gantry.brushes,
		_PG_CSG_Brush_Spec{name = "GantryLeftPillar",  op = .Add, primitive = .Box, center = {-3.2, 2.75, 0}, size = {0.45, 5.5, 0.45}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "GantryRightPillar", op = .Add, primitive = .Box, center = { 3.2, 2.75, 0}, size = {0.45, 5.5, 0.45}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "GantryTopBeam",     op = .Add, primitive = .Box, center = { 0.0, 5.35, 0}, size = {7.0,  0.40, 0.50}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
	)
	append(&s.csg, gantry)

	append(&s.chains,
		_PG_Chain_Spec{
			name              = "D2_Heavy_Chain_Crate",
			district          = .Destruction_Outpost,
			anchor_pos        = {ox - 6.0, 5.08, gantry_z},
			length            = 2.65,
			segments          = 16,
			thickness         = 0.045,
			payload_name      = "D2_Chain_Suspended_Crate",
			payload_pos       = {ox - 6.0, 2.50, gantry_z},
			payload_scale     = {0.85, 0.85, 0.85},
			payload_mesh      = PROVING_BEVEL_CRATE_GUID,
			payload_mat       = PG_MAT_STRIPE_AMBER_GUID,
			is_sphere_payload = false,
		},
		_PG_Chain_Spec{
			name              = "D2_Swinging_Chain_Weight",
			district          = .Destruction_Outpost,
			anchor_pos        = {ox - 3.0, 5.08, gantry_z},
			length            = 2.50,
			segments          = 16,
			thickness         = 0.045,
			payload_name      = "D2_Chain_Wrecking_Ball",
			payload_pos       = {ox - 1.9, 2.95, gantry_z},
			payload_scale     = {0.85, 0.85, 0.85},
			payload_mesh      = PROVING_SPHERE_GUID,
			payload_mat       = PG_MAT_BRUSHED_STEEL_GUID,
			is_sphere_payload = true,
		},
	)
	_ = req
}

// Returns true if world point (x, z) + clearance `pad` intrudes on Districts 0/1/2/4,
// the District 1 CSM Cascade Ruler Colonnade, or the District 3 Extraction Pad halo.
@(private = "file")
_pg_in_battlefield_exclusion :: proc(x, z, pad, extract_z: f32) -> bool {
	if abs(x) < (92.0 + pad) && z > (-65.0 - pad) && z < (44.0 + pad) {
		return true
	}
	if x > (64.0 - pad) && x < (80.0 + pad) && z > (-32.0 - pad) && z < (105.0 + pad) {
		return true
	}
	dx := x
	dz := z - extract_z
	r := 16.0 + pad
	if dx*dx + dz*dz < r*r {
		return true
	}
	return false
}

// =============================================================================
// DISTRICT 3: HELLDIVERS-SCALE 360m x 360m OPEN BATTLEFIELD (JOBS V2 SECTORS)
// =============================================================================
_pg_battlefield_sector_worker :: proc(start_idx, end_idx: int, user_data: rawptr) {
	ctx := cast(^_PG_Sector_Ctx)user_data
	if ctx == nil do return
	for idx in start_idx ..< end_idx {
	if idx < 0 || idx >= 16 do continue

	gx := idx % 4
	gz := idx / 4
	ext := max(ctx.req.map_half_extent, 60.0)
	extract_z := min(f32(115.0), ext - 18.0)
	step := (ext * 2.0) / 4.0
	cx := -ext + (f32(gx) + 0.5) * step
	cz := -ext + (f32(gz) + 0.5) * step

	// Skip sectors centered inside the core showcase hub (Districts 0, 1, 2, DropPad & widened District 4)
	if abs(cx) < 92.0 && cz > -65.0 && cz < 44.0 {
		continue
	}

	s := &ctx.sectors[idx]
	rng := ctx.req.seed ~ (u32(idx + 1) * 0x85EBCA6B)
	alloc := runtime.default_allocator()

	// 1. Sector Ground / Raised Mesa Slab + Trench Cover Wall (filtered per-brush against all exclusion zones)
	mesa := _PG_CSG_Vol_Spec{
		name            = "D3_Sector_Mesa",
		district        = .Open_Battlefield,
		pos             = {cx, 0, cz},
		scale           = {1, 1, 1},
		chunk_size      = 32.0,
		custom_mat      = PG_MAT_DARK_BASALT_GUID,
		material_preset = .Concrete,
		cast_shadows    = true,
		brushes         = make([dynamic]_PG_CSG_Brush_Spec, 0, 3, alloc),
	}
	trench_yaw := _pg_rng_range(&rng, -35.0, 35.0)
	mesa_h := _pg_rng_range(&rng, 1.2, 3.8)
	mr_cx := _pg_rng_range(&rng, -18.0, 18.0)
	mr_cz := _pg_rng_range(&rng, -18.0, 18.0)
	mr_sx := _pg_rng_range(&rng, 12.0, 22.0)
	mr_sz := _pg_rng_range(&rng, 8.0, 16.0)
	if !_pg_in_battlefield_exclusion(cx + mr_cx, cz + mr_cz, max(mr_sx, mr_sz) * 0.65, extract_z) {
		append(&mesa.brushes, _PG_CSG_Brush_Spec{
			name = "MesaRidge", op = .Add, primitive = .Box,
			center = {mr_cx, mesa_h * 0.5, mr_cz},
			size   = {mr_sx, mesa_h, mr_sz},
			yaw_deg = trench_yaw, color = {255, 255, 255, 255}, destructible = true, anchored = true,
		})
	}
	tb_cx := _pg_rng_range(&rng, -24.0, 24.0)
	tb_cz := _pg_rng_range(&rng, -24.0, 24.0)
	if !_pg_in_battlefield_exclusion(cx + tb_cx, cz + tb_cz, 6.5, extract_z) {
		append(&mesa.brushes, _PG_CSG_Brush_Spec{
			name = "TrenchBarricade", op = .Add, primitive = .Box,
			center = {tb_cx, 0.75, tb_cz},
			size   = {10.0, 1.5, 1.1},
			yaw_deg = trench_yaw + 90.0, color = {255, 255, 255, 255}, destructible = true, anchored = true,
		})
	}
	if len(mesa.brushes) > 0 {
		append(&s.csg, mesa)
	} else {
		delete(mesa.brushes)
	}

	// 2. Scatter Basalt Rocks / Steel Pylons / Beveled Armor Crates outside all exclusion zones
	for pi in 0 ..< 8 {
		rx := cx + _pg_rng_range(&rng, -step * 0.42, step * 0.42)
		rz := cz + _pg_rng_range(&rng, -step * 0.42, step * 0.42)
		kind := _pg_rng_next(&rng) % 3
		if _pg_in_battlefield_exclusion(rx, rz, 3.0, extract_z) {
			continue
		}
		if kind == 0 {
			h := _pg_rng_range(&rng, 2.2, 8.5)
			w := _pg_rng_range(&rng, 1.2, 3.0)
			append(&s.meshes, _PG_Mesh_Spec{
				name = "D3_Pillar_Spire", district = .Open_Battlefield,
				mesh_guid = PROVING_PILLAR_GUID, mat_guid = PG_MAT_OLIVE_ARMOR_GUID,
				pos = {rx, h * 0.5, rz}, rot_euler_deg = {0, _pg_rng_range(&rng, 0, 360), 0},
				scale = {w, h, w}, cast_shadows = true, has_box_col = true, col_size = {1.0, 1.0, 1.0},
			})
		} else if kind == 1 {
			sy := _pg_rng_range(&rng, 1.0, 2.4)
			sx := _pg_rng_range(&rng, 1.6, 4.2)
			sz := _pg_rng_range(&rng, 1.4, 3.4)
			append(&s.meshes, _PG_Mesh_Spec{
				name = "D3_Basalt_Cover", district = .Open_Battlefield,
				mesh_guid = PROVING_CUBE_GUID, mat_guid = PG_MAT_DARK_BASALT_GUID,
				pos = {rx, sy * 0.5, rz}, rot_euler_deg = {0, _pg_rng_range(&rng, 0, 180), 0},
				scale = {sx, sy, sz}, cast_shadows = true, has_box_col = true, col_size = {1.0, 1.0, 1.0},
			})
		} else {
			append(&s.meshes, _PG_Mesh_Spec{
				name = "D3_Armor_Crate", district = .Open_Battlefield,
				mesh_guid = PROVING_BEVEL_CRATE_GUID, mat_guid = pi % 2 == 0 ? PG_MAT_BRUSHED_STEEL_GUID : PG_MAT_STRIPE_AMBER_GUID,
				pos = {rx, 0.6, rz}, rot_euler_deg = {0, _pg_rng_range(&rng, 0, 90), 0},
				scale = {1.2, 1.2, 1.2}, cast_shadows = true, has_box_col = true, col_size = {1.0, 1.0, 1.0},
			})
		}
	}
	}
}

_pg_generate_open_battlefield_anchors :: proc(s: ^_PG_District_Stage, req: _PG_Build_Request) {
	alloc := runtime.default_allocator()
	ext := max(req.map_half_extent, 60.0)
	full_span := ext * 2.0
	extract_z := min(f32(115.0), ext - 18.0)

	// 1. Massive Continental Battlefield Ground Slab + Central Drop-Pod Pad (`{0,0,0}`) + North Extraction Beacon
	floor_csg := _PG_CSG_Vol_Spec{
		name            = "D3_Helldivers_Ground_Slab",
		district        = .Open_Battlefield,
		pos             = {0, 0, 0},
		scale           = {1, 1, 1},
		chunk_size      = 128.0,
		custom_mat      = PG_MAT_BLACK_RUBBER_GUID,
		material_preset = .Concrete,
		cast_shadows    = false,
		brushes         = make([dynamic]_PG_CSG_Brush_Spec, 0, 3, alloc),
	}
	append(&floor_csg.brushes,
		// Keep top face at Y=-0.05 so District 0/1/2/4 decks at Y=0.00 never coplanar z-fight.
		_PG_CSG_Brush_Spec{name = "PlanetSurface", op = .Add, primitive = .Box, center = {0, -0.55, 0}, size = {full_span, 1.0, full_span}, color = {255, 255, 255, 255}, destructible = false, anchored = true},
		_PG_CSG_Brush_Spec{name = "DropPad",       op = .Add, primitive = .Cylinder, center = {0, 0.15, 0}, size = {12.0, 0.30, 12.0}, color = {255, 255, 255, 255}, destructible = false, anchored = true},
		_PG_CSG_Brush_Spec{name = "ExtractPad",    op = .Add, primitive = .Cylinder, center = {0, 0.25, extract_z}, size = {18.0, 0.50, 18.0}, color = {255, 255, 255, 255}, destructible = false, anchored = true},
	)
	append(&s.csg, floor_csg)

	// Extraction Beacon Emissive Tower
	append(&s.meshes,
		_PG_Mesh_Spec{
			name = "D3_Extract_Pylon", district = .Open_Battlefield,
			mesh_guid = PROVING_PILLAR_GUID, mat_guid = PG_MAT_OLIVE_ARMOR_GUID,
			pos = {0, 4.5, extract_z}, scale = {1.4, 9.0, 1.4},
			cast_shadows = true, has_box_col = true, col_size = {1.0, 1.0, 1.0},
		},
		_PG_Mesh_Spec{
			name = "D3_Extract_Beacon", district = .Open_Battlefield,
			mesh_guid = PROVING_SPHERE_GUID, mat_guid = PG_MAT_EMISSIVE_CYAN_GUID,
			pos = {0, 9.6, extract_z}, scale = {1.3, 1.3, 1.3},
			cast_shadows = false,
		},
	)

	// Extraction Beacon Point Light (far from Light Respect Bunker so local light budgets stay crisp)
	append(&s.lights, _PG_Light_Spec{
		name = "D3_Extract_Point", district = .Open_Battlefield,
		type = .Point, pos = {0, 10.5, extract_z}, look_target = {0, 0, extract_z},
		color = {0.25, 0.90, 1.0, 1.0}, intensity = 5.0, range = 28.0,
		cast_shadows = false,
	})

	// 5 NavInvoker streaming anchors covering ALL 5 districts + full combat lane
	append(&s.invokers,
		_PG_Nav_Invoker_Spec{name = "D3_NavInvoker_CoreHub",  pos = {0, 0.5, -6.0},        generation_radius = 54.0, removal_radius = 80.0},
		_PG_Nav_Invoker_Spec{name = "D3_NavInvoker_Bunker",   pos = {56.0, 0.5, -18.0},    generation_radius = 36.0, removal_radius = 56.0},
		_PG_Nav_Invoker_Spec{name = "D3_NavInvoker_Outpost",  pos = {-56.0, 0.5, -18.0},   generation_radius = 36.0, removal_radius = 56.0},
		_PG_Nav_Invoker_Spec{name = "D3_NavInvoker_MidField", pos = {0, 0.5, 58.0},        generation_radius = 64.0, removal_radius = 96.0},
		_PG_Nav_Invoker_Spec{name = "D3_NavInvoker_Extract",  pos = {0, 0.5, extract_z},   generation_radius = 56.0, removal_radius = 84.0},
	)

	// 16 Patrol Units strictly north of District 4 (`z >= 44`) and south of the Extraction Beacon
	rng := req.seed ~ 0x517CC1B7
	for ai in 0 ..< 16 {
		lane_x := -42.0 + f32(ai % 4) * 28.0 + _pg_rng_range(&rng, -4.0, 4.0)
		start_z := min(46.0 + f32(ai / 4) * 18.0, extract_z - 10.0)
		goal_z  := clamp(start_z + (ai % 2 == 0 ? f32(22.0) : f32(-12.0)), 44.0, extract_z - 6.0)
		append(&s.agents, _PG_Nav_Agent_Spec{
			name       = "D3_Patrol_Unit",
			pos        = {lane_x, 0.9, start_z},
			goal_a     = {lane_x, 0.9, goal_z},
			goal_b     = {lane_x, 0.9, start_z},
			speed      = _pg_rng_range(&rng, 3.8, 5.6),
			radius     = 0.45,
			beacon_mat = (ai % 3 == 0) ? PG_MAT_EMISSIVE_AMBER_GUID : ((ai % 3 == 1) ? PG_MAT_EMISSIVE_CYAN_GUID : PG_MAT_EMISSIVE_MAGENTA_GUID),
		})
	}
}

_pg_job_stage_0 :: proc(user_data: rawptr) {
	j := cast(^_PG_Build_Job)user_data
	if j != nil && j.req.enable_pbr {
		_pg_generate_pbr_pavilion(&j.stages[0], j.req)
	}
}

_pg_job_stage_1 :: proc(user_data: rawptr) {
	j := cast(^_PG_Build_Job)user_data
	if j != nil && j.req.enable_bunker {
		_pg_generate_light_bunker(&j.stages[1], j.req)
	}
}

_pg_job_stage_2 :: proc(user_data: rawptr) {
	j := cast(^_PG_Build_Job)user_data
	if j != nil && j.req.enable_destruction {
		_pg_generate_destruction_outpost(&j.stages[2], j.req)
	}
}

_pg_job_stage_3_anchors :: proc(user_data: rawptr) {
	j := cast(^_PG_Build_Job)user_data
	if j != nil && j.req.enable_battlefield {
		_pg_generate_open_battlefield_anchors(&j.stages[3], j.req)
	}
}

_pg_job_stage_4_vfx :: proc(user_data: rawptr) {
	j := cast(^_PG_Build_Job)user_data
	if j != nil && j.req.enable_vfx_sanctuary {
		_pg_generate_sdf_vfx_sanctuary(&j.stages[4], j.req)
	}
}

// =============================================================================
// DISTRICT 4: SDF GPU VFX SANCTUARY (5 Interactive Physics & Shader Stations)
// =============================================================================
_pg_generate_sdf_vfx_sanctuary :: proc(s: ^_PG_District_Stage, req: _PG_Build_Request) {
	alloc := runtime.default_allocator()
	ox :: f32(0.0)
	oz :: f32(22.0)

	// Widened 42m x 22m Sanctuary dark basalt deck so all 5 stations sit with >= 2m zero-overlap clearance
	plaza := _PG_CSG_Vol_Spec{
		name            = "D4_VFX_Sanctuary_Plaza",
		district        = .SDF_VFX_Sanctuary,
		pos             = {ox, 0, oz},
		scale           = {1, 1, 1},
		chunk_size      = 16.0,
		custom_mat      = PG_MAT_DARK_BASALT_GUID,
		material_preset = .Reinforced_Concrete,
		cast_shadows    = true,
		brushes         = make([dynamic]_PG_CSG_Brush_Spec, 0, 5, alloc),
	}
	append(&plaza.brushes,
		_PG_CSG_Brush_Spec{name = "Deck",        op = .Add, primitive = .Box, center = {0, -0.20, 0},     size = {42.0, 0.40, 22.0}, color = {255, 255, 255, 255}, anchored = true},
		_PG_CSG_Brush_Spec{name = "CurbNorth",   op = .Add, primitive = .Box, center = {0,  0.22, 10.8},  size = {42.0, 0.45, 0.40}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "CurbWest",    op = .Add, primitive = .Box, center = {-20.8, 0.22, 0},  size = {0.40, 0.45, 22.0}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "CurbEast",    op = .Add, primitive = .Box, center = { 20.8, 0.22, 0},  size = {0.40, 0.45, 22.0}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
	)
	append(&s.csg, plaza)

	// -------------------------------------------------------------------------
	// Station 1 (x = -16.0): Plasma Cascade — 5-Step Obsidian Staircase + Chrome Pinballs
	// -------------------------------------------------------------------------
	st1_x := ox - 16.0
	st1_z := oz + 1.5
	stair_csg := _PG_CSG_Vol_Spec{
		name            = "D4_St1_Plasma_Staircase",
		district        = .SDF_VFX_Sanctuary,
		pos             = {st1_x, 0, st1_z},
		scale           = {1, 1, 1},
		chunk_size      = 12.0,
		custom_mat      = PG_MAT_GLOSSY_OBSIDIAN_GUID,
		material_preset = .Reinforced_Concrete,
		cast_shadows    = true,
		brushes         = make([dynamic]_PG_CSG_Brush_Spec, 0, 9, alloc),
	}
	for si in 0 ..< 5 {
		step_h := f32(3.1 - f32(si) * 0.56)
		step_z := f32(3.6 - f32(si) * 1.45)
		append(&stair_csg.brushes, _PG_CSG_Brush_Spec{
			name = "StepTier", op = .Add, primitive = .Box,
			center = {0, step_h * 0.5, step_z}, size = {5.4, step_h, 1.48},
			color = {255, 255, 255, 255}, destructible = true, anchored = true,
		})
	}
	append(&stair_csg.brushes,
		_PG_CSG_Brush_Spec{name = "SideRailW", op = .Add, primitive = .Box, center = {-2.8, 1.85, 0.7},  size = {0.32, 3.7, 7.6},  color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "SideRailE", op = .Add, primitive = .Box, center = { 2.8, 1.85, 0.7},  size = {0.32, 3.7, 7.6},  color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "CatchLip",  op = .Add, primitive = .Box, center = { 0.0, 1.05, -3.5}, size = {5.8,  2.10, 0.40}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
	)
	append(&s.csg, stair_csg)

	bump_offsets := [6][3]f32{
		{-1.45, 2.75, 2.15},
		{ 1.35, 2.75, 2.15},
		{ 0.00, 2.18, 0.70},
		{-1.15, 1.62, -0.75},
		{ 1.25, 1.62, -0.75},
		{ 0.00, 1.08, -2.20},
	}
	for bo in bump_offsets {
		append(&s.meshes, _PG_Mesh_Spec{
			name = "D4_St1_Chrome_Bumper", district = .SDF_VFX_Sanctuary,
			mesh_guid = PROVING_PILLAR_GUID, mat_guid = PG_MAT_CHROME_GUID,
			pos = {st1_x + bo.x, bo.y, st1_z + bo.z}, scale = {0.42, 0.95, 0.42},
			cast_shadows = true, has_box_col = true, col_size = {1.0, 1.0, 1.0},
		})
	}
	append(&s.vfx, _PG_VFX_Spec{
		name                     = "D4_VFX_Plasma_Cascade",
		district                 = .SDF_VFX_Sanctuary,
		pos                      = {st1_x, 3.95, st1_z + 3.45},
		preset                   = .SDF_Sparks,
		use_custom_tuning        = true,
		spawn_rate               = 320,
		burst_on_start           = 72,
		spawn_radius             = 0.16,
		life_min                 = 0.9,
		life_max                 = 1.6,
		world_direction          = {0.0, -0.45, -1.0},
		cone_spread_deg          = 22,
		speed_min                = 2.6,
		speed_max                = 5.2,
		size_start               = 0.095,
		size_end                 = 0.020,
		velocity_stretch         = 0.24,
		color_start              = {2.15, 0.88, 0.20, 1.0},
		color_end                = {0.85, 0.14, 0.03, 0.0},
		gravity                  = 9.81,
		drag                     = 0.24,
		curl_amp                 = 1.1,
		curl_freq                = 1.25,
		wind_multiplier          = 0.05,
		heat_emission            = 1.5,
		sdf_mode                 = .Bounce,
		particle_radius          = 0.06,
		bounce_restitution       = 0.52,
		slide_friction           = 0.18,
		report_contacts          = true,
		contact_event_proc       = "vfx_on_sdf_cascade_impact",
		sub_emit_preset          = .SDF_Sparks,
		sub_emit_count           = 2,
		p2p_mode                 = .None,
		script_proc              = "vfx_sdf_plasma_cascade_tick",
		script_param_a           = 2.1,
		script_param_b           = 0.85,
	})
	append(&s.lights, _PG_Light_Spec{
		name = "D4_St1_Plasma_Point", district = .SDF_VFX_Sanctuary,
		type = .Point, pos = {st1_x, 4.4, st1_z + 1.0}, look_target = {st1_x, 1.0, st1_z},
		color = {1.0, 0.65, 0.25, 1.0}, intensity = 3.8, range = 12.0,
	})

	// -------------------------------------------------------------------------
	// Station 2 (x = -8.5, z = oz - 3.5): Thermal Chimney — Spatial-Hash Heat-Smoke Coupling
	// -------------------------------------------------------------------------
	st2_x := ox - 8.5
	st2_z := oz - 3.5
	chimney_csg := _PG_CSG_Vol_Spec{
		name            = "D4_St2_Thermal_Chimney",
		district        = .SDF_VFX_Sanctuary,
		pos             = {st2_x, 0, st2_z},
		scale           = {1, 1, 1},
		chunk_size      = 12.0,
		custom_mat      = PG_MAT_MATTE_CONCRETE_GUID,
		material_preset = .Reinforced_Concrete,
		cast_shadows    = true,
		brushes         = make([dynamic]_PG_CSG_Brush_Spec, 0, 7, alloc),
	}
	append(&chimney_csg.brushes,
		_PG_CSG_Brush_Spec{name = "HearthBox",   op = .Add,      primitive = .Box, center = {0, 1.65, 0},     size = {3.2, 3.3, 3.2}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "HearthCav",   op = .Subtract, primitive = .Box, center = {0, 1.40, -0.35}, size = {2.4, 2.3, 2.9}, color = {255, 255, 255, 255}},
		_PG_CSG_Brush_Spec{name = "HoodCollar",  op = .Add,      primitive = .Box, center = {0, 4.40, 0.35},  size = {1.9, 2.4, 1.9}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "FlueShaft",   op = .Subtract, primitive = .Box, center = {0, 4.10, 0.35},  size = {1.2, 3.2, 1.2}, color = {255, 255, 255, 255}},
		// Keep front deflect shelf strictly ahead of FlueShaft (`z in [-1.35, -0.35]` vs flue `[-0.25, +0.95]`) so updraft stays clear
		_PG_CSG_Brush_Spec{name = "DeflectShelf",op = .Add,      primitive = .Box, center = {0, 2.85, -0.85}, size = {2.4, 0.30, 1.0}, yaw_deg = 0, color = {255, 255, 255, 255}, destructible = true, anchored = true},
	)
	append(&s.csg, chimney_csg)

	append(&s.vfx,
		_PG_VFX_Spec{
			name                     = "D4_VFX_Thermal_Flames",
			district                 = .SDF_VFX_Sanctuary,
			pos                      = {st2_x, 0.65, st2_z - 0.18},
			preset                   = .Realistic_Flame,
			use_custom_tuning        = true,
			spawn_rate               = 92,
			burst_on_start           = 24,
			spawn_radius             = 0.48,
			life_min                 = 0.70,
			life_max                 = 1.45,
			world_direction          = {0, 1, 0.08},
			cone_spread_deg          = 16,
			speed_min                = 1.3,
			speed_max                = 2.8,
			size_start               = 0.72,
			size_end                 = 1.55,
			color_start              = {1.0, 0.94, 0.82, 0.95},
			color_end                = {0.82, 0.42, 0.22, 0.0},
			gravity                  = -2.4,
			drag                     = 0.70,
			curl_amp                 = 1.75,
			curl_freq                = 1.15,
			wind_multiplier          = 0.50,
			heat_emission            = 3.0,
			sdf_mode                 = .Slide,
			particle_radius          = 0.22,
			bounce_restitution       = 0.08,
			slide_friction           = 0.10,
			p2p_mode                 = .Heat_Smoke,
			neighbor_radius          = 0.95,
			separation_strength      = 1.2,
			alignment_or_heat_absorb = 2.4,
			cohesion_or_buoyancy     = 2.6,
			max_neighbors            = 10,
		},
		_PG_VFX_Spec{
			name                     = "D4_VFX_Thermal_Embers",
			district                 = .SDF_VFX_Sanctuary,
			pos                      = {st2_x, 0.55, st2_z - 0.15},
			preset                   = .SDF_Sparks,
			use_custom_tuning        = true,
			spawn_rate               = 140,
			burst_on_start           = 32,
			spawn_radius             = 0.52,
			life_min                 = 1.4,
			life_max                 = 2.6,
			world_direction          = {0, 1, 0.12},
			cone_spread_deg          = 24,
			speed_min                = 2.0,
			speed_max                = 4.2,
			size_start               = 0.055,
			size_end                 = 0.014,
			velocity_stretch         = 0.14,
			color_start              = {2.55, 0.72, 0.14, 1.0},
			color_end                = {0.95, 0.12, 0.02, 0.0},
			gravity                  = -0.55,
			drag                     = 0.35,
			curl_amp                 = 2.6,
			curl_freq                = 1.15,
			wind_multiplier          = 0.35,
			heat_emission            = 3.6,
			sdf_mode                 = .Bounce,
			particle_radius          = 0.05,
			bounce_restitution       = 0.50,
			slide_friction           = 0.15,
			p2p_mode                 = .Heat_Smoke,
			neighbor_radius          = 1.15,
			separation_strength      = 0.4,
			alignment_or_heat_absorb = 1.0,
			cohesion_or_buoyancy     = 2.2,
			max_neighbors            = 10,
			script_proc              = "vfx_sdf_thermal_hearth_tick",
			script_param_a           = 140.0,
			script_param_b           = 95.0,
		},
		_PG_VFX_Spec{
			name                     = "D4_VFX_Thermal_Smoke",
			district                 = .SDF_VFX_Sanctuary,
			pos                      = {st2_x, 2.35, st2_z + 0.25},
			preset                   = .Volumetric_Smoke,
			use_custom_tuning        = true,
			spawn_rate               = 64,
			burst_on_start           = 14,
			spawn_radius             = 0.42,
			life_min                 = 2.8,
			life_max                 = 4.6,
			world_direction          = {0, 1, 0.06},
			cone_spread_deg          = 18,
			speed_min                = 1.0,
			speed_max                = 2.0,
			size_start               = 0.78,
			size_end                 = 2.45,
			color_start              = {0.34, 0.32, 0.34, 0.68},
			color_end                = {0.18, 0.19, 0.22, 0.0},
			gravity                  = -0.55,
			drag                     = 0.65,
			curl_amp                 = 2.0,
			curl_freq                = 0.60,
			wind_multiplier          = 0.85,
			heat_emission            = 0.0,
			sdf_mode                 = .Slide,
			particle_radius          = 0.28,
			bounce_restitution       = 0.12,
			slide_friction           = 0.06,
			p2p_mode                 = .Heat_Smoke,
			neighbor_radius          = 1.20,
			separation_strength      = 1.5,
			alignment_or_heat_absorb = 2.8,
			cohesion_or_buoyancy     = 2.8,
			max_neighbors            = 10,
		},
	)
	append(&s.lights, _PG_Light_Spec{
		name = "D4_St2_Hearth_Glow", district = .SDF_VFX_Sanctuary,
		type = .Point, pos = {st2_x, 1.15, st2_z - 0.35}, look_target = {st2_x, 0.0, st2_z - 1.2},
		color = {1.0, 0.42, 0.12, 1.0}, intensity = 4.6, range = 9.0,
	})

	// -------------------------------------------------------------------------
	// Station 3 (Centerpiece, x = 0.0, z = oz + 3.0): Helix Plasma Obelisk & Arches
	// -------------------------------------------------------------------------
	st3_x := ox
	st3_z := oz + 3.0
	obelisk_csg := _PG_CSG_Vol_Spec{
		name            = "D4_St3_Helix_Monolith",
		district        = .SDF_VFX_Sanctuary,
		pos             = {st3_x, 0, st3_z},
		scale           = {1, 1, 1},
		chunk_size      = 12.0,
		custom_mat      = PG_MAT_GLOSSY_OBSIDIAN_GUID,
		material_preset = .Steel_Plate,
		cast_shadows    = true,
		brushes         = make([dynamic]_PG_CSG_Brush_Spec, 0, 8, alloc),
	}
	append(&obelisk_csg.brushes,
		_PG_CSG_Brush_Spec{name = "CoreObelisk", op = .Add,      primitive = .Cylinder, center = {0, 3.0, 0},   size = {1.15, 6.0, 1.15}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "ArchRing",    op = .Add,      primitive = .Box,      center = {0, 3.2, 0},   size = {7.2, 0.65, 7.2},  color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "ArchHoleX",   op = .Subtract, primitive = .Box,      center = {0, 3.2, 0},   size = {8.0, 0.80, 4.6},  color = {255, 255, 255, 255}},
		_PG_CSG_Brush_Spec{name = "ArchHoleZ",   op = .Subtract, primitive = .Box,      center = {0, 3.2, 0},   size = {4.6, 0.80, 8.0},  color = {255, 255, 255, 255}},
		_PG_CSG_Brush_Spec{name = "ButtressNW",  op = .Add,      primitive = .Box,      center = {-3.1, 1.7, -3.1}, size = {0.75, 3.4, 0.75}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "ButtressNE",  op = .Add,      primitive = .Box,      center = { 3.1, 1.7, -3.1}, size = {0.75, 3.4, 0.75}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "ButtressSE",  op = .Add,      primitive = .Box,      center = { 3.1, 1.7,  3.1}, size = {0.75, 3.4, 0.75}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "ButtressSW",  op = .Add,      primitive = .Box,      center = {-3.1, 1.7,  3.1}, size = {0.75, 3.4, 0.75}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
	)
	append(&s.csg, obelisk_csg)

	append(&s.vfx, _PG_VFX_Spec{
		name               = "D4_VFX_Helix_Ribbons",
		district           = .SDF_VFX_Sanctuary,
		pos                = {st3_x, 0.85, st3_z},
		preset             = .Energy_Ribbon,
		use_custom_tuning  = true,
		spawn_rate         = 14,
		burst_on_start     = 24,
		spawn_radius       = 1.45,
		life_min           = 3.4,
		life_max           = 4.8,
		world_direction    = {0, 1, 0},
		cone_spread_deg    = 130,
		speed_min          = 6.5,
		speed_max          = 11.0,
		size_start         = 0.24,
		size_end           = 0.04,
		color_start        = {0.30, 2.40, 3.80, 1.0},
		color_end          = {1.40, 0.20, 2.80, 0.0},
		gravity            = 0.0,
		drag               = 0.04,
		curl_amp           = 8.5,
		curl_freq          = 0.75,
		wind_multiplier    = 0.05,
		heat_emission      = 1.4,
		attractor_pos      = {st3_x, 2.8, st3_z},
		attractor_strength = 10.5,
		sdf_mode           = .Bounce,
		particle_radius    = 0.14,
		bounce_restitution = 0.88,
		slide_friction     = 0.04,
		p2p_mode           = .None,
		script_proc        = "vfx_sdf_ribbon_helix_tick",
		script_param_a     = 2.65,
		script_param_b     = 1.9,
	})
	append(&s.lights, _PG_Light_Spec{
		name = "D4_St3_Helix_Cyan_Point", district = .SDF_VFX_Sanctuary,
		type = .Point, pos = {st3_x, 5.2, st3_z}, look_target = {st3_x, 0.0, st3_z},
		color = {0.30, 0.85, 1.0, 1.0}, intensity = 5.2, range = 16.0,
	})

	// -------------------------------------------------------------------------
	// Station 4 (x = +8.8, z = oz - 3.2): Bio-Luminescent GPU Boids Colonnade
	// -------------------------------------------------------------------------
	st4_x := ox + 8.8
	st4_z := oz - 3.2
	aviary_cols := [8][2]f32{
		{ 3.0,  0.0}, { 2.1,  2.1}, { 0.0,  3.0}, {-2.1,  2.1},
		{-3.0,  0.0}, {-2.1, -2.1}, { 0.0, -3.0}, { 2.1, -2.1},
	}
	for ac, ci in aviary_cols {
		append(&s.meshes, _PG_Mesh_Spec{
			name = "D4_St4_Aviary_Column", district = .SDF_VFX_Sanctuary,
			mesh_guid = PROVING_PILLAR_GUID, mat_guid = (ci % 2 == 0) ? PG_MAT_CHROME_GUID : PG_MAT_STRIPE_TEAL_GUID,
			pos = {st4_x + ac.x, 2.2, st4_z + ac.y}, scale = {0.42, 4.4, 0.42},
			cast_shadows = true, has_box_col = true, col_size = {1.0, 1.0, 1.0},
		})
	}
	// Moving emissive lure orb synchronized 1:1 with the GPU Boids attractor
	append(&s.meshes, _PG_Mesh_Spec{
		name           = "D4_St4_Boids_Lure_Orb",
		district       = .SDF_VFX_Sanctuary,
		mesh_guid      = PROVING_SPHERE_GUID,
		mat_guid       = PG_MAT_EMISSIVE_CYAN_GUID,
		pos            = {st4_x, 2.15, st4_z},
		scale          = {0.45, 0.45, 0.45},
		cast_shadows   = false,
		script_proc    = "vfx_sdf_boids_lure_tick",
		script_param_a = 1.0,
		script_param_b = 1.0,
	})
	append(&s.vfx, _PG_VFX_Spec{
		name                     = "D4_VFX_Boids_Swarm",
		district                 = .SDF_VFX_Sanctuary,
		pos                      = {st4_x, 2.15, st4_z},
		preset                   = .Boids_Swarm,
		use_custom_tuning        = true,
		spawn_rate               = 90,
		burst_on_start           = 1024,
		spawn_radius             = 1.8,
		life_min                 = 10.0,
		life_max                 = 16.0,
		world_direction          = {0, 1, 0},
		cone_spread_deg          = 180,
		speed_min                = 4.2,
		speed_max                = 6.8,
		size_start               = 0.13,
		size_end                 = 0.08,
		velocity_stretch         = 0.22,
		color_start              = {0.40, 2.25, 2.95, 1.0},
		color_end                = {0.20, 0.85, 2.50, 0.25},
		gravity                  = 0.0,
		drag                     = 0.16,
		curl_amp                 = 1.1,
		curl_freq                = 0.55,
		attractor_pos            = {st4_x, 2.15, st4_z},
		attractor_strength       = 7.5,
		sdf_mode                 = .Bounce,
		particle_radius          = 0.14,
		bounce_restitution       = 0.84,
		slide_friction           = 0.04,
		p2p_mode                 = .Boids,
		neighbor_radius          = 0.75,
		separation_strength      = 7.0,
		alignment_or_heat_absorb = 3.5,
		cohesion_or_buoyancy     = 2.3,
		max_neighbors            = 12,
		script_proc              = "vfx_sdf_boids_flock_tick",
		script_param_a           = 7.5,
		script_param_b           = 1.0,
	})

	// -------------------------------------------------------------------------
	// Station 5 (x = +16.2, z = oz + 1.5): Hydro-SDF Aqueduct & Portal-Style Cohesive SSFR Liquid Gel
	// -------------------------------------------------------------------------
	st5_x := ox + 16.2
	st5_z := oz + 1.5
	hydro_csg := _PG_CSG_Vol_Spec{
		name            = "D4_St5_Hydro_Aqueduct",
		district        = .SDF_VFX_Sanctuary,
		pos             = {st5_x, 0, st5_z},
		scale           = {1, 1, 1},
		chunk_size      = 12.0,
		custom_mat      = PG_MAT_GLOSSY_OBSIDIAN_GUID,
		material_preset = .Reinforced_Concrete,
		cast_shadows    = true,
		brushes         = make([dynamic]_PG_CSG_Brush_Spec, 0, 9, alloc),
	}
	append(&hydro_csg.brushes,
		_PG_CSG_Brush_Spec{name = "TopTank",       op = .Add, primitive = .Box, center = {0, 3.05, 3.10},  size = {3.8, 0.45, 2.2}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "MidChute",      op = .Add, primitive = .Box, center = {0, 2.05, 1.15},  size = {4.2, 0.40, 2.4}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "LowApron",      op = .Add, primitive = .Box, center = {0, 1.05, -0.85}, size = {4.8, 0.40, 2.4}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "SplitterWedge", op = .Add, primitive = .Box, center = {0, 2.65, 1.15},  size = {0.85, 1.05, 0.85}, yaw_deg = 45.0, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "ChuteWallW",    op = .Add, primitive = .Box, center = {-2.25, 1.9, 0.8}, size = {0.35, 3.8, 6.2}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "ChuteWallE",    op = .Add, primitive = .Box, center = { 2.25, 1.9, 0.8}, size = {0.35, 3.8, 6.2}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "BasinFront",    op = .Add, primitive = .Box, center = {0, 0.45, -3.55}, size = {5.2, 0.90, 0.40}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
		_PG_CSG_Brush_Spec{name = "BasinBack",     op = .Add, primitive = .Box, center = {0, 1.75, 4.10},  size = {4.8, 3.50, 0.40}, color = {255, 255, 255, 255}, destructible = true, anchored = true},
	)
	append(&s.csg, hydro_csg)

	// Cohesive Portal-2-style SSFR Liquid Gel stream (`VFX_RENDER_LIQUID`): flows as ONE unified glossy fluid sheet
	// down the stepped chutes, splits smoothly around the 45-degree CSG wedge, and pools inside the basin.
	append(&s.vfx, _PG_VFX_Spec{
		name                     = "D4_VFX_Fluid_Cascade",
		district                 = .SDF_VFX_Sanctuary,
		pos                      = {st5_x, 3.55, st5_z + 2.35},
		preset                   = .Liquid_Gel,
		use_custom_tuning        = true,
		spawn_rate               = 480,
		burst_on_start           = 96,
		spawn_radius             = 0.24,
		life_min                 = 2.0,
		life_max                 = 3.2,
		world_direction          = {0.0, -0.18, -1.0},
		cone_spread_deg          = 12,
		speed_min                = 2.6,
		speed_max                = 4.2,
		size_start               = 0.30,
		size_end                 = 0.38,
		velocity_stretch         = 0.0,
		color_start              = {0.12, 0.62, 0.96, 0.98},
		color_end                = {0.18, 0.78, 0.98, 0.92},
		gravity                  = 9.81,
		drag                     = 0.14,
		curl_amp                 = 0.20,
		curl_freq                = 0.60,
		sdf_mode                 = .Slide,
		particle_radius          = 0.14,
		bounce_restitution       = 0.12,
		slide_friction           = 0.02,
		p2p_mode                 = .Fluid,
		neighbor_radius          = 0.56,
		separation_strength      = 6.5,
		alignment_or_heat_absorb = 2.6,
		cohesion_or_buoyancy     = 6.2,
		max_neighbors            = 12,
		script_proc              = "vfx_sdf_fluid_fountain_tick",
		script_param_a           = 440.0,
		script_param_b           = 0.42,
	})
	append(&s.lights, _PG_Light_Spec{
		name = "D4_St5_Hydro_Point", district = .SDF_VFX_Sanctuary,
		type = .Point, pos = {st5_x, 3.4, st5_z - 0.5}, look_target = {st5_x, 0.5, st5_z - 1.5},
		color = {0.35, 0.85, 1.0, 1.0}, intensity = 3.8, range = 12.0,
	})

	// Shared Sanctuary Box-Projected Reflection Probe covering the widened 42m x 22m plaza (`y in [0.0, 7.6]`)
	append(&s.probes, _PG_Probe_Spec{
		name             = "D4_Probe_VFX_Sanctuary",
		district         = .SDF_VFX_Sanctuary,
		pos              = {ox, 3.8, oz},
		intensity        = 1.15,
		influence_radius = 25.0,
		box_projection   = true,
		box_extents      = {21.0, 3.8, 11.5},
		priority         = 8,
		diffuse_gi_boost = 1.0,
	})
	_ = req
}

// Runs all enabled district generators & the 16-sector parallel battlefield builder across Jobs V2 `.Background` threads.
_pg_build_worker_parallel :: proc(job: ^_PG_Build_Job, fence: ^core.Job_Fence, on_done_main: core.Job_Proc) {
	alloc := runtime.default_allocator()
	for i in 0 ..< len(job.stages)  do _pg_init_stage(&job.stages[i])
	for i in 0 ..< len(job.sectors) do _pg_init_stage(&job.sectors[i])

	// Sub-fence so all district workers + 16 parallel battlefield sectors complete BEFORE firing main-thread commit
	sub_fence: core.Job_Fence
	engine.job_dispatch(_pg_job_stage_0, job, &sub_fence, lane = .Background)
	engine.job_dispatch(_pg_job_stage_1, job, &sub_fence, lane = .Background)
	engine.job_dispatch(_pg_job_stage_2, job, &sub_fence, lane = .Background)
	engine.job_dispatch(_pg_job_stage_3_anchors, job, &sub_fence, lane = .Background)
	engine.job_dispatch(_pg_job_stage_4_vfx, job, &sub_fence, lane = .Background)

	if job.req.enable_battlefield {
		sctx := new(_PG_Sector_Ctx, alloc)
		sctx.req = job.req
		for si in 0 ..< 16 do _pg_init_stage(&sctx.sectors[si])
		engine.job_parallel_for(16, 2, _pg_battlefield_sector_worker, sctx, lane = .Background)
		for si in 0 ..< 16 {
			append(&job.sectors[si].meshes, ..sctx.sectors[si].meshes[:])
			append(&job.sectors[si].csg,    ..sctx.sectors[si].csg[:])
			delete(sctx.sectors[si].meshes)
			delete(sctx.sectors[si].csg)
			delete(sctx.sectors[si].lights)
			delete(sctx.sectors[si].probes)
			delete(sctx.sectors[si].invokers)
			delete(sctx.sectors[si].agents)
			delete(sctx.sectors[si].chains)
			delete(sctx.sectors[si].vfx)
			delete(sctx.sectors[si].waters)
		}
		free(sctx, alloc)
	}

	engine.job_wait(&sub_fence, assist_bg = true)

	// Place hero outdoor sun inside the FIRST enabled district at index 0 so standalone district builds
	// never spawn an empty District0 wrapper and directional sunlight leads the light list cleanly.
	if job.req.enable_sky_sun {
		sun_stage := 0
		if job.req.enable_pbr {
			sun_stage = 0
		} else if job.req.enable_bunker {
			sun_stage = 1
		} else if job.req.enable_destruction {
			sun_stage = 2
		} else if job.req.enable_battlefield {
			sun_stage = 3
		} else if job.req.enable_vfx_sanctuary {
			sun_stage = 4
		}
		inject_at(&job.stages[sun_stage].lights, 0, _PG_Light_Spec{
			name             = "ProvingGround_Sun",
			district         = PG_District_Kind(sun_stage),
			type             = .Directional,
			pos              = {0, 40, 0},
			look_target      = {-18.0, 0.0, 14.0},
			color            = {1.0, 0.96, 0.89, 1.0},
			intensity        = 2.6,
			ambient          = 0.06,
			cast_shadows     = true,
			shadow_strength  = 1.0,
		})
	}

	if on_done_main != nil {
		engine.job_commit_main(on_done_main, job)
	}
	_ = fence
}
