package proving_ground_editor

import engine "haati:engine"
import pg "haati:packages/proving_ground"

@(phase={key=engine.Phase.EditorInit, order=2, mode=Editor})
proving_ground_editor_init :: proc() {
	engine.editor_frame_pump_register(pg.proving_ground_drain_pending_commits_void)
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
