package haati_demos_editor

import engine "haati:engine"
import hooks "haati:editor/plugin_hooks"
import pg "haati:packages/haati_demos"

@(private = "file") _PG_KEYS_DIRECTOR := [1]engine.TypeKey{.ProvingGroundDirector}
@(private = "file") _PG_KEYS_PBR      := [1]engine.TypeKey{.PBRCalibrationPavilion}
@(private = "file") _PG_KEYS_BUNKER   := [1]engine.TypeKey{.LightRespectBunker}
@(private = "file") _PG_KEYS_OUTPOST  := [1]engine.TypeKey{.DestructionSlicingOutpost}
@(private = "file") _PG_KEYS_BATTLE   := [1]engine.TypeKey{.BattlefieldStressArena}
@(private = "file") _PG_KEYS_VFX      := [1]engine.TypeKey{.SDFVFXSanctuary}

@(phase={key=engine.Phase.EditorInit, order=2, mode=Editor})
proving_ground_editor_init :: proc() {
	engine.editor_frame_pump_register(pg.proving_ground_drain_pending_commits_void)
	hooks.catalog_pg_build = _hook_catalog_pg_build
	hooks.register_catalog_testing_preset({
		name = "Proving Ground (Full 360m Level)", node_name = "ProvingGround_360m",
		primary_key = .ProvingGroundDirector, keys = _PG_KEYS_DIRECTOR[:], pg_build_kind = .Director,
		desc = "Spawns ProvingGroundDirector and builds the 5-district 360m showcase level asynchronously.",
	})
	hooks.register_catalog_testing_preset({
		name = "District: PBR & Reflection Pavilion", node_name = "PBR_Reflection_Pavilion",
		primary_key = .PBRCalibrationPavilion, keys = _PG_KEYS_PBR[:], pg_build_kind = .PBR,
		desc = "5x5 Metallic/Roughness sphere grid, CSG parity walls, custom shaders & probe alcove (auto-built).",
	})
	hooks.register_catalog_testing_preset({
		name = "District: Light Respect & Shadow Bunker", node_name = "Light_Respect_Bunker",
		primary_key = .LightRespectBunker, keys = _PG_KEYS_BUNKER[:], pg_build_kind = .Bunker,
		desc = "Sealed thin-wall bunker, light-leak barrier test & Spot/Point bays (auto-built).",
	})
	hooks.register_catalog_testing_preset({
		name = "District: Destruction & Slicing Outpost", node_name = "Destruction_Outpost",
		primary_key = .DestructionSlicingOutpost, keys = _PG_KEYS_OUTPOST[:], pg_build_kind = .Outpost,
		desc = "CSG64 compound, steel chains & sliceable .fmesh metals (auto-built).",
	})
	hooks.register_catalog_testing_preset({
		name = "District: Open Battlefield Stress Zone", node_name = "Battlefield_Stress_Arena",
		primary_key = .BattlefieldStressArena, keys = _PG_KEYS_BATTLE[:], pg_build_kind = .Battle,
		desc = "16-sector open battlefield, NavInvoker streaming & NavMeshAgent patrols (auto-built).",
	})
	hooks.register_catalog_testing_preset({
		name = "District: SDF GPU VFX Sanctuary", node_name = "SDF_GPU_VFX_Sanctuary",
		primary_key = .SDFVFXSanctuary, keys = _PG_KEYS_VFX[:], pg_build_kind = .VFX,
		desc = "5 interactive GPU VFX stations: Plasma Staircase, Thermal Chimney, Helix Ribbons, Boids Aviary & Cohesive SSFR Liquid Aqueduct.",
	})
}

@(private = "file")
_hook_catalog_pg_build :: proc(kind: hooks.Catalog_PG_Build_Kind, key: engine.TypeKey, ptr: rawptr) {
	if ptr == nil || kind == .None do return
	switch kind {
	case .Director:
		if key == .ProvingGroundDirector do pg.proving_ground_build_async(cast(^pg.ProvingGroundDirector)ptr)
	case .PBR:
		if key == .PBRCalibrationPavilion do pg.pg_btn_pbr_build(cast(^pg.PBRCalibrationPavilion)ptr)
	case .Bunker:
		if key == .LightRespectBunker do pg.pg_btn_bunker_build(cast(^pg.LightRespectBunker)ptr)
	case .Outpost:
		if key == .DestructionSlicingOutpost do pg.pg_btn_outpost_build(cast(^pg.DestructionSlicingOutpost)ptr)
	case .Battle:
		if key == .BattlefieldStressArena do pg.pg_btn_battle_build(cast(^pg.BattlefieldStressArena)ptr)
	case .VFX:
		if key == .SDFVFXSanctuary do pg.pg_btn_vfx_build(cast(^pg.SDFVFXSanctuary)ptr)
	case .None:
	}
}

@(private = "file")
_spawn_director_node :: proc(name: string) -> (engine.Transform_Handle, ^pg.ProvingGroundDirector) {
	sc := engine.sm_scene_get_active()
	if sc == nil do return {}, nil
	root_h := engine.Transform_Handle(sc.root.handle)
	h := engine.transform_new(name, root_h)
	if h == {} do return {}, nil
	engine.transform_ensure_unique_name(h)
	_, draw := engine.transform_add_comp(h, .ProvingGroundDirector)
	sc.dirty = true
	engine.inspector_request_select(h)
	return h, cast(^pg.ProvingGroundDirector)draw
}

@(menu_item={path="Tools/Testing/Spawn Proving Ground Director", order=65})
menu_spawn_proving_ground_director :: proc() {
	_, _ = _spawn_director_node("ProvingGroundDirector")
}

@(menu_item={path="Tools/Testing/Spawn & Build Full Proving Ground (Jobs V2)", order=66})
menu_spawn_and_build_proving_ground :: proc() {
	_, dir := _spawn_director_node("ProvingGround_360m")
	if dir != nil {
		pg.proving_ground_build_async(dir)
	}
}

@(menu_item={path="Tools/Testing/Spawn PBR & Reflection Pavilion Only", order=67})
menu_spawn_pbr_pavilion_only :: proc() {
	sc := engine.sm_scene_get_active()
	if sc == nil do return
	root_h := engine.Transform_Handle(sc.root.handle)
	h := engine.transform_new("PBR_Reflection_Pavilion", root_h)
	if h == {} do return
	engine.transform_ensure_unique_name(h)
	_, c_raw := engine.transform_add_comp(h, .PBRCalibrationPavilion)
	if c := cast(^pg.PBRCalibrationPavilion)c_raw; c != nil {
		pg.pg_btn_pbr_build(c)
	}
	sc.dirty = true
	engine.inspector_request_select(h)
}

@(menu_item={path="Tools/Testing/Spawn SDF GPU VFX Sanctuary Only", order=68})
menu_spawn_sdf_vfx_sanctuary_only :: proc() {
	sc := engine.sm_scene_get_active()
	if sc == nil do return
	root_h := engine.Transform_Handle(sc.root.handle)
	h := engine.transform_new("SDF_GPU_VFX_Sanctuary", root_h)
	if h == {} do return
	engine.transform_ensure_unique_name(h)
	_, c_raw := engine.transform_add_comp(h, .SDFVFXSanctuary)
	if c := cast(^pg.SDFVFXSanctuary)c_raw; c != nil {
		pg.pg_btn_vfx_build(c)
	}
	sc.dirty = true
	engine.inspector_request_select(h)
}
