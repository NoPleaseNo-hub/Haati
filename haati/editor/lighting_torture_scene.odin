package editor

// =============================================================================
// 1-Click GI & CSG Torture Scene Spawner
// =============================================================================
// Spawns a directional sun + 4 isolated validation chambers at x = 0, 14, 28, 42:
//   1. Chamber1_SealedDarkRoom          (x = 0):  0.25m thin-wall sealed CSG box under direct sun
//   2. Chamber2_MovingEmitterSmearRoom  (x = 14): Open-front dark room + movable magenta emissive cube
//   3. Chamber3_CornerCornellAlcove     (x = 28): CSG alcove w/ doorway cut, shadowed 90° corner & red bounce
//   4. Chamber4_GlossySpecularFloor     (x = 42): Low-roughness dark mirror floor + green emissive beacon
//   5. Chamber5_MultiChunkWalkthroughCave(x = 58): 24m 3-chunk CSG cave testing behind-camera shadow occlusion

import "../engine"
import gfx "../engine/gfx"
import cad_csg "haati:packages/cad_csg"
import "haati:editor/undo"

TORTURE_UNIT_CUBE_GUID           :: engine.Asset_GUID{0x77, 0x10, 0x01, 0x01, 0xaa, 0xbb, 0x4c, 0x11, 0x80, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01}
TORTURE_MAT_MAGENTA_EMISSIVE_GUID :: engine.Asset_GUID{0x77, 0x10, 0x02, 0x01, 0xaa, 0xbb, 0x4c, 0x11, 0x80, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02}
TORTURE_MAT_GREEN_EMISSIVE_GUID   :: engine.Asset_GUID{0x77, 0x10, 0x02, 0x02, 0xaa, 0xbb, 0x4c, 0x11, 0x80, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03}
TORTURE_MAT_GLOSSY_FLOOR_GUID     :: engine.Asset_GUID{0x77, 0x10, 0x02, 0x03, 0xaa, 0xbb, 0x4c, 0x11, 0x80, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04}
TORTURE_MAT_RED_WALL_GUID         :: engine.Asset_GUID{0x77, 0x10, 0x02, 0x04, 0xaa, 0xbb, 0x4c, 0x11, 0x80, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05}
TORTURE_MAT_WHITE_MATTE_GUID      :: engine.Asset_GUID{0x77, 0x10, 0x02, 0x05, 0xaa, 0xbb, 0x4c, 0x11, 0x80, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x06}

Torture_Scene_Handles :: struct {
	root:               engine.Transform_Handle,
	sun:                engine.Transform_Handle,
	chamber1_vol:       engine.Transform_Handle,
	chamber2_vol:       engine.Transform_Handle,
	chamber2_emitter:   engine.Transform_Handle,
	chamber3_vol:       engine.Transform_Handle,
	chamber3_red_panel: engine.Transform_Handle,
	chamber4_vol:       engine.Transform_Handle,
	chamber4_floor:     engine.Transform_Handle,
	chamber4_emitter:   engine.Transform_Handle,
	chamber5_cave_vol:  engine.Transform_Handle,
}

// Registers the procedural unit cube mesh and the 5 PBR materials used by the torture chambers.
torture_scene_ensure_assets :: proc() {
	w := [4]u8{255, 255, 255, 255}
	h :: f32(0.5)
	verts := [24]gfx.Vertex{
		// +Z front
		{{-h, -h,  h}, { 0,  0,  1}, {0, 1}, w}, {{ h, -h,  h}, { 0,  0,  1}, {1, 1}, w}, {{ h,  h,  h}, { 0,  0,  1}, {1, 0}, w}, {{-h,  h,  h}, { 0,  0,  1}, {0, 0}, w},
		// -Z back
		{{ h, -h, -h}, { 0,  0, -1}, {0, 1}, w}, {{-h, -h, -h}, { 0,  0, -1}, {1, 1}, w}, {{-h,  h, -h}, { 0,  0, -1}, {1, 0}, w}, {{ h,  h, -h}, { 0,  0, -1}, {0, 0}, w},
		// +X right
		{{ h, -h,  h}, { 1,  0,  0}, {0, 1}, w}, {{ h, -h, -h}, { 1,  0,  0}, {1, 1}, w}, {{ h,  h, -h}, { 1,  0,  0}, {1, 0}, w}, {{ h,  h,  h}, { 1,  0,  0}, {0, 0}, w},
		// -X left
		{{-h, -h, -h}, {-1,  0,  0}, {0, 1}, w}, {{-h, -h,  h}, {-1,  0,  0}, {1, 1}, w}, {{-h,  h,  h}, {-1,  0,  0}, {1, 0}, w}, {{-h,  h, -h}, {-1,  0,  0}, {0, 0}, w},
		// +Y top
		{{-h,  h,  h}, { 0,  1,  0}, {0, 1}, w}, {{ h,  h,  h}, { 0,  1,  0}, {1, 1}, w}, {{ h,  h, -h}, { 0,  1,  0}, {1, 0}, w}, {{-h,  h, -h}, { 0,  1,  0}, {0, 0}, w},
		// -Y bottom
		{{-h, -h, -h}, { 0, -1,  0}, {0, 1}, w}, {{ h, -h, -h}, { 0, -1,  0}, {1, 1}, w}, {{ h, -h,  h}, { 0, -1,  0}, {1, 0}, w}, {{-h, -h,  h}, { 0, -1,  0}, {0, 0}, w},
	}
	indices := [36]u32{
		0, 1, 2,   0, 2, 3,
		4, 5, 6,   4, 6, 7,
		8, 9, 10,  8, 10, 11,
		12, 13, 14, 12, 14, 15,
		16, 17, 18, 16, 18, 19,
		20, 21, 22, 20, 22, 23,
	}
	engine.mesh_upsert_procedural(TORTURE_UNIT_CUBE_GUID, verts[:], indices[:], nil, true)

	register_mat :: proc(guid: engine.Asset_GUID, color: [4]f32, roughness, metallic: f32, em_col: [3]f32, em_int: f32) {
		m: engine.Material
		engine.reset_Material(&m)
		defer engine.cleanup_Material(&m)
		m.shader = .Lit
		m.color = color
		m.roughness = roughness
		m.metallic = metallic
		m.emission_color = em_col
		m.emission_intensity = em_int
		engine.material_preview(guid, m)
	}

	register_mat(TORTURE_MAT_MAGENTA_EMISSIVE_GUID, {0.10, 0.02, 0.09, 1.0}, 0.45, 0.0, {1.0, 0.12, 0.85}, 2.2)
	register_mat(TORTURE_MAT_GREEN_EMISSIVE_GUID,   {0.02, 0.10, 0.04, 1.0}, 0.45, 0.0, {0.12, 1.0, 0.30}, 2.4)
	register_mat(TORTURE_MAT_GLOSSY_FLOOR_GUID,     {0.05, 0.06, 0.08, 1.0}, 0.05, 0.35, {0, 0, 0}, 0.0)
	register_mat(TORTURE_MAT_RED_WALL_GUID,         {0.92, 0.08, 0.08, 1.0}, 0.85, 0.0, {0, 0, 0}, 0.0)
	register_mat(TORTURE_MAT_WHITE_MATTE_GUID,      {0.78, 0.78, 0.78, 1.0}, 0.88, 0.0, {0, 0, 0}, 0.0)
}

@(private = "file")
_torture_spawn_node :: proc(
	name:        string,
	parent:      engine.Transform_Handle,
	world_pos:   [3]f32,
	scale:       [3]f32,
	record_undo: bool,
) -> engine.Transform_Handle {
	h: engine.Transform_Handle
	if record_undo {
		h = undo.record_create_child(name, parent)
	} else {
		h = engine.transform_new(name)
		if h != {} && parent != {} {
			engine.transform_set_parent(h, parent, keep_world = false)
		}
	}
	if h == {} do return {}
	w := engine.ctx_world()
	if w != nil {
		if tr := engine.pool_get(&w.transforms, engine.Handle(h)); tr != nil {
			tr.scale = scale
		}
	}
	engine.transform_set_world_position(h, world_pos)
	return h
}

@(private = "file")
_torture_add_comp :: proc(h: engine.Transform_Handle, kind: engine.TypeKey, record_undo: bool) -> rawptr {
	owned, ptr := engine.transform_add_comp(h, kind)
	if record_undo && ptr != nil {
		w := engine.ctx_world()
		if t := engine.pool_get(&w.transforms, engine.Handle(h)); t != nil && len(t.components) > 0 {
			undo.record_add_component(h, owned.handle, len(t.components) - 1)
		}
	}
	return ptr
}

@(private = "file")
_torture_attach_box_mesh :: proc(
	name:        string,
	parent:      engine.Transform_Handle,
	world_pos:   [3]f32,
	scale:       [3]f32,
	mat_guid:    engine.Asset_GUID,
	record_undo: bool,
) -> engine.Transform_Handle {
	h := _torture_spawn_node(name, parent, world_pos, scale, record_undo)
	if h == {} do return {}
	if mf := cast(^engine.MeshFilter)_torture_add_comp(h, .MeshFilter, record_undo); mf != nil {
		mf.mesh = engine.PPtr{guid = TORTURE_UNIT_CUBE_GUID, local_id = 0}
	}
	if mr := cast(^engine.MeshRenderer)_torture_add_comp(h, .MeshRenderer, record_undo); mr != nil {
		mr.enabled = true
		mr.cast_shadows = true
		append(&mr.materials, mat_guid)
	}
	return h
}

// Spawns the 4-chamber GI & CSG Torture Suite into the active scene.
spawn_gi_csg_torture_scene :: proc(record_undo: bool = false) -> (out: Torture_Scene_Handles) {
	scene := engine.sm_scene_get_active()
	if scene == nil do return {}

	torture_scene_ensure_assets()

	parent := _hierarchy_active_or_root() if record_undo else engine.Transform_Handle(scene.root.handle)
	if parent == {} do parent = engine.Transform_Handle(scene.root.handle)

	g: undo.Group_Scope
	if record_undo {
		g = undo.group_begin("Spawn GI & CSG Torture Scene")
	}
	defer if record_undo {
		undo.group_end(&g)
	}

	out.root = _torture_spawn_node("GI_CSG_Torture_Suite", parent, {0, 0, 0}, {1, 1, 1}, record_undo)
	if out.root == {} do return {}

	// Shared angled directional sun light casting shadows onto all 4 chambers.
	out.sun = _torture_spawn_node("Torture_Sun", out.root, {0, 12, 0}, {1, 1, 1}, record_undo)
	if out.sun != {} {
		engine.transform_set_world_rotation(out.sun, engine.quat_from_euler_xyz(-55.0, 35.0, 0.0))
		if lt := cast(^engine.Light)_torture_add_comp(out.sun, .Light, record_undo); lt != nil {
			lt.type = .Directional
			lt.color = {1.0, 0.97, 0.90, 1.0}
			lt.intensity = 3.2
			lt.ambient = 0.0
			lt.cast_shadows = true
			lt.shadow_strength = 1.0
		}
	}

	neutral := [4]u8{195, 195, 195, 255}
	red_wall := [4]u8{235, 32, 32, 255}

	// -------------------------------------------------------------------------
	// Chamber 1 (x = 0): Sealed 0.25m thin-wall dark CSG room under bright sun
	// -------------------------------------------------------------------------
	out.chamber1_vol = _torture_spawn_node("Chamber1_SealedDarkRoom", out.root, {0, 0, 0}, {1, 1, 1}, record_undo)
	if vol := cast(^cad_csg.CSGVolume)_torture_add_comp(out.chamber1_vol, .CSGVolume, record_undo); vol != nil {
		_ = cad_csg.csg_volume_add_brush(vol, "C1_Floor", .Add, .Box, {0, -0.25, 0}, {6.0, 0.5, 6.0}, 0, neutral, false, true)
		_ = cad_csg.csg_volume_add_brush(vol, "C1_Roof",  .Add, .Box, {0,  3.75, 0}, {6.0, 0.5, 6.0}, 0, neutral, false, true)
		_ = cad_csg.csg_volume_add_brush(vol, "C1_North", .Add, .Box, {0,  1.75, -2.875}, {6.0, 3.5, 0.25}, 0, neutral, false, true)
		_ = cad_csg.csg_volume_add_brush(vol, "C1_South", .Add, .Box, {0,  1.75,  2.875}, {6.0, 3.5, 0.25}, 0, neutral, false, true)
		_ = cad_csg.csg_volume_add_brush(vol, "C1_East",  .Add, .Box, { 2.875, 1.75, 0}, {0.25, 3.5, 6.0}, 0, neutral, false, true)
		_ = cad_csg.csg_volume_add_brush(vol, "C1_West",  .Add, .Box, {-2.875, 1.75, 0}, {0.25, 3.5, 6.0}, 0, neutral, false, true)
		cad_csg.csg_volume_rebuild(vol)
	}

	// -------------------------------------------------------------------------
	// Chamber 2 (x = 14): Open-front dark room + movable magenta emissive block
	// -------------------------------------------------------------------------
	out.chamber2_vol = _torture_spawn_node("Chamber2_MovingEmitterSmearRoom", out.root, {14.0, 0, 0}, {1, 1, 1}, record_undo)
	if vol := cast(^cad_csg.CSGVolume)_torture_add_comp(out.chamber2_vol, .CSGVolume, record_undo); vol != nil {
		_ = cad_csg.csg_volume_add_brush(vol, "C2_Floor", .Add, .Box, {0, -0.25, 0}, {6.0, 0.5, 5.0}, 0, neutral, false, true)
		_ = cad_csg.csg_volume_add_brush(vol, "C2_Roof",  .Add, .Box, {0,  3.75, 0}, {6.0, 0.5, 5.0}, 0, neutral, false, true)
		_ = cad_csg.csg_volume_add_brush(vol, "C2_Back",  .Add, .Box, {0,  1.75, -2.325}, {6.0, 3.5, 0.35}, 0, neutral, false, true)
		_ = cad_csg.csg_volume_add_brush(vol, "C2_West",  .Add, .Box, {-2.825, 1.75, 0}, {0.35, 3.5, 5.0}, 0, neutral, false, true)
		_ = cad_csg.csg_volume_add_brush(vol, "C2_East",  .Add, .Box, { 2.825, 1.75, 0}, {0.35, 3.5, 5.0}, 0, neutral, false, true)
		cad_csg.csg_volume_rebuild(vol)
	}
	out.chamber2_emitter = _torture_attach_box_mesh(
		"Chamber2_MovingEmitter", out.root, {14.0 - 1.85, 0.75, -1.25}, {0.7, 0.7, 0.7},
		TORTURE_MAT_MAGENTA_EMISSIVE_GUID, record_undo,
	)
	if out.chamber2_emitter != {} {
		if _, mr := engine.transform_get_comp(out.chamber2_emitter, engine.MeshRenderer); mr != nil {
			mr.mobility = .Movable
		}
	}

	// -------------------------------------------------------------------------
	// Chamber 3 (x = 28): 90° Shadowed Corner + Red Cornell Bounce + CSG Cutout
	// -------------------------------------------------------------------------
	out.chamber3_vol = _torture_spawn_node("Chamber3_CornerCornellAlcove", out.root, {28.0, 0, 0}, {1, 1, 1}, record_undo)
	if vol := cast(^cad_csg.CSGVolume)_torture_add_comp(out.chamber3_vol, .CSGVolume, record_undo); vol != nil {
		_ = cad_csg.csg_volume_add_brush(vol, "C3_Floor",     .Add, .Box, {0, -0.25, 0}, {6.0, 0.5, 6.0}, 0, neutral, false, true)
		_ = cad_csg.csg_volume_add_brush(vol, "C3_BackWall",  .Add, .Box, {0,  1.75, -2.5}, {6.0, 3.5, 0.35}, 0, neutral, false, true)
		_ = cad_csg.csg_volume_add_brush(vol, "C3_RedWest",   .Add, .Box, {-2.825, 1.75, 0}, {0.35, 3.5, 6.0}, 0, red_wall, false, true)
		_ = cad_csg.csg_volume_add_brush(vol, "C3_EastWall",  .Add, .Box, { 2.825, 1.75, -1.0}, {0.35, 3.5, 4.0}, 0, neutral, true, true)
		_ = cad_csg.csg_volume_add_brush(vol, "C3_DoorCut",   .Subtract, .Box, { 2.825, 1.1, -0.6}, {0.8, 2.1, 1.2}, 0, neutral, true, false)
		_ = cad_csg.csg_volume_add_brush(vol, "C3_RoofHalf",  .Add, .Box, {0,  3.675, -1.4}, {6.0, 0.35, 3.2}, 0, neutral, false, true)
		cad_csg.csg_volume_rebuild(vol)
	}
	out.chamber3_red_panel = _torture_attach_box_mesh(
		"Chamber3_RedBouncePanel", out.root, {28.0 - 2.55, 1.5, 0.55}, {0.14, 2.8, 2.6},
		TORTURE_MAT_RED_WALL_GUID, record_undo,
	)

	// -------------------------------------------------------------------------
	// Chamber 4 (x = 42): Glossy Low-Roughness Floor + Bright Emissive Beacon
	// -------------------------------------------------------------------------
	out.chamber4_vol = _torture_spawn_node("Chamber4_GlossySpecularFloor", out.root, {42.0, 0, 0}, {1, 1, 1}, record_undo)
	if vol := cast(^cad_csg.CSGVolume)_torture_add_comp(out.chamber4_vol, .CSGVolume, record_undo); vol != nil {
		_ = cad_csg.csg_volume_add_brush(vol, "C4_Back", .Add, .Box, {0, 1.75, -2.5}, {6.0, 3.5, 0.35}, 0, neutral, false, true)
		_ = cad_csg.csg_volume_add_brush(vol, "C4_West", .Add, .Box, {-2.825, 1.75, -0.5}, {0.35, 3.5, 4.5}, 0, neutral, false, true)
		_ = cad_csg.csg_volume_add_brush(vol, "C4_East", .Add, .Box, { 2.825, 1.75, -0.5}, {0.35, 3.5, 4.5}, 0, neutral, false, true)
		_ = cad_csg.csg_volume_add_brush(vol, "C4_Roof", .Add, .Box, {0, 3.75, -0.5}, {6.0, 0.35, 4.5}, 0, neutral, false, true)
		cad_csg.csg_volume_rebuild(vol)
	}
	out.chamber4_floor = _torture_attach_box_mesh(
		"Chamber4_GlossyFloor", out.root, {42.0, -0.15, 0}, {6.0, 0.3, 6.0},
		TORTURE_MAT_GLOSSY_FLOOR_GUID, record_undo,
	)
	out.chamber4_emitter = _torture_attach_box_mesh(
		"Chamber4_EmissiveBeacon", out.root, {42.0, 1.15, -1.35}, {1.1, 1.1, 0.45},
		TORTURE_MAT_GREEN_EMISSIVE_GUID, record_undo,
	)

	// -------------------------------------------------------------------------
	// Chamber 5 (x = 58): 24m Multi-Chunk Walk-Through CSG Cave (Behind-Camera Shadow Occlusion)
	// Spans 3+ 8m chunks along Z in [-20..+4]. Walking deep inside puts entrance chunks behind camera.
	// -------------------------------------------------------------------------
	out.chamber5_cave_vol = _torture_spawn_node("Chamber5_MultiChunkWalkthroughCave", out.root, {58.0, 0, 0}, {1, 1, 1}, record_undo)
	if vol := cast(^cad_csg.CSGVolume)_torture_add_comp(out.chamber5_cave_vol, .CSGVolume, record_undo); vol != nil {
		_ = cad_csg.csg_volume_add_brush(vol, "C5_Floor",   .Add, .Box, {0, -0.20, -8.0},  {6.0, 0.40, 24.0}, 0, neutral, false, true)
		_ = cad_csg.csg_volume_add_brush(vol, "C5_Roof",    .Add, .Box, {0,  3.80, -8.0},  {6.0, 0.40, 24.0}, 0, neutral, false, true)
		_ = cad_csg.csg_volume_add_brush(vol, "C5_West",    .Add, .Box, {-2.80, 1.80, -8.0}, {0.40, 3.60, 24.0}, 0, neutral, false, true)
		_ = cad_csg.csg_volume_add_brush(vol, "C5_East",    .Add, .Box, { 2.80, 1.80, -8.0}, {0.40, 3.60, 24.0}, 0, neutral, false, true)
		_ = cad_csg.csg_volume_add_brush(vol, "C5_Back",    .Add, .Box, {0,  1.80, -19.80}, {6.0, 3.60, 0.40}, 0, neutral, false, true)
		_ = cad_csg.csg_volume_add_brush(vol, "C5_BackBox", .Add, .Box, {0,  0.55, -18.50}, {1.8, 1.10, 1.00}, 0, neutral, false, true)
		cad_csg.csg_volume_rebuild(vol)
	}

	if record_undo {
		undo.group_commit(&g)
		sel_scene_only(out.root)
		engine.inspector_request_select(out.root)
	}
	return out
}

@(menu_item={path="Tools/Lighting/Spawn GI & CSG Torture Scene", order=60})
menu_spawn_gi_csg_torture_scene :: proc() {
	_ = spawn_gi_csg_torture_scene(true)
}
