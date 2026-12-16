package haati_demos_tests

import "core:os"
import "core:strings"
import "core:testing"

import engine "haati:engine"
import gfx "haati:engine/gfx"
import pg "haati:packages/haati_demos"
import common "haati:tests/common"

@(test)
test_r10_demo_custom_shaders_and_binary_materials_roundtrip :: proc(t: ^testing.T) {
	// Verify all 4 demo custom GLSL shaders + .meta files exist under plugins/haati_demos/assets/shaders/
	shaders := [4]string{"fresnel.glsl", "hologram.glsl", "iridescent.glsl", "sludge_gel.glsl"}
	for s in shaders {
		glsl_path := strings.concatenate({"plugins/haati_demos/assets/shaders/", s}, context.temp_allocator)
		meta_path := strings.concatenate({glsl_path, ".meta"}, context.temp_allocator)
		testing.expectf(t, os.exists(glsl_path), "missing demo shader %s", glsl_path)
		testing.expectf(t, os.exists(meta_path), "missing demo shader meta %s", meta_path)
	}

	// Verify all 4 binary HTMAT001 demo materials decode cleanly with matching custom_shader GUIDs & properties
	mats := [4]struct {
		file:   string,
		shader: engine.Asset_GUID,
		props:  int,
	}{
		{"FresnelRim.mat",      pg.PG_DEMO_SHADER_FRESNEL_GUID,    5},
		{"HologramShield.mat",  pg.PG_DEMO_SHADER_HOLOGRAM_GUID,   5},
		{"IridescentShell.mat", pg.PG_DEMO_SHADER_IRIDESCENT_GUID, 5},
		{"PortalGel.mat",       pg.PG_DEMO_SHADER_PORTAL_GEL_GUID, 5},
	}
	for m in mats {
		mat_path  := strings.concatenate({"plugins/haati_demos/assets/materials/", m.file}, context.temp_allocator)
		meta_path := strings.concatenate({mat_path, ".meta"}, context.temp_allocator)
		testing.expectf(t, os.exists(meta_path), "missing demo material meta %s", meta_path)

		blob, err := os.read_entire_file(mat_path, context.temp_allocator)
		testing.expectf(t, err == nil && len(blob) > 0, "failed reading %s", mat_path)
		if err != nil do continue

		dec, ok := engine.material_decode_binary(blob, context.temp_allocator)
		testing.expectf(t, ok, "material_decode_binary failed for %s", mat_path)
		if !ok do continue
		testing.expect_value(t, dec.custom_shader, m.shader)
		testing.expect_value(t, len(dec.properties), m.props)
	}
}

@(test)
test_r10_proving_ground_layout_zero_overlap_and_standalone_sun :: proc(t: ^testing.T) {
	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)

	engine.mesh_cache_init()
	defer engine.mesh_cache_shutdown()
	engine.texture_cache_init()
	defer engine.texture_cache_shutdown()
	engine.material_cache_init()
	defer engine.material_cache_shutdown()
	engine.job_system_init()

	root := engine.Transform_Handle(tc.scene.root.handle)

	// 1. Full 5-district build with map_half_extent = 90.0 (tests ExtractPad clamping + zero-overlap invariants!)
	dir_h := engine.transform_new("R10_PG_Director", root)
	defer {
		pg.proving_ground_clear(dir_h)
		pg.proving_ground_unload_procedural_assets()
	}
	_, dir_raw := engine.transform_add_comp(dir_h, .ProvingGroundDirector)
	dir := cast(^pg.ProvingGroundDirector)dir_raw
	dir.map_half_extent = 90.0
	pg.proving_ground_build_sync(dir)

	w := engine.ctx_world()
	patrol_count := 0
	found_extract := false
	found_liquid_vfx := false
	found_fresnel_demo := false
	st5_water_squares := 0
	d1_probe_count := 0

	it := engine.pool_iterator(&w.transforms)
	for tr, h in engine.pool_next(&it) {
		wp := engine.transform_world_position(engine.Transform_Handle(h))
		switch tr.name {
		case "D3_Patrol_Unit":
			patrol_count += 1
			// Must NEVER spawn inside District 4 VFX Sanctuary (`z in [11, 33]`)
			testing.expectf(t, wp.z >= 42.0, "D3_Patrol_Unit spawned too far south (z=%.2f, intrudes on District 4)", wp.z)
		case "D3_Extract_Pylon":
			found_extract = true
			// Must stay inside map_half_extent = 90 (`90 - 18 = 72`)
			testing.expectf(t, wp.z <= 72.5, "D3_Extract_Pylon floated past map_half_extent=90 (z=%.2f)", wp.z)
		case "D3_Pillar_Spire", "D3_Basalt_Cover", "D3_Armor_Crate":
			// Scattered battlefield props must NEVER intrude inside District 4 (`abs(x) < 22, z in [10, 34]`)
			in_d4 := abs(wp.x) < 22.0 && wp.z > 10.0 && wp.z < 34.0
			testing.expectf(t, !in_d4, "Battlefield prop %s intruded inside District 4 at (%.1f, %.1f)", tr.name, wp.x, wp.z)
		case "D4_St4_Aviary_Column":
			// Station 4 Aviary columns must clear Station 3 Monolith (x <= 3.5) and Station 5 Aqueduct (x >= 13.6)
			testing.expectf(t, wp.x > 4.5 && wp.x < 12.6, "D4_St4_Aviary_Column X=%.2f overlaps neighbor station", wp.x)
		case "D4_St5_Water_Basin", "D4_St5_Water_MidChute", "D4_St5_Water_TopTank":
			st5_water_squares += 1
		case "D4_VFX_Fluid_Cascade":
			found_liquid_vfx = true
			if _, em := engine.transform_get_comp(engine.Transform_Handle(h), engine.GPU_VFX_Emitter); em != nil {
				testing.expect_value(t, em.preset, engine.GPU_VFX_Preset.Liquid_Gel)
				testing.expect_value(t, em.render_mode, gfx.Vfx_Render_Mode.Liquid)
			}
		case "D0_Shader_FresnelRim":
			found_fresnel_demo = true
		case "D1_Probe_Bay1_Cyan", "D1_Probe_Bay2_Amber", "D1_Probe_Bay3_Crimson":
			d1_probe_count += 1
		}
	}

	testing.expect_value(t, patrol_count, 16)
	testing.expect(t, found_extract, "D3_Extract_Pylon must exist")
	testing.expect(t, found_liquid_vfx, "D4_VFX_Fluid_Cascade must exist with .Liquid_Gel")
	testing.expect(t, found_fresnel_demo, "D0_Shader_FresnelRim showcase sphere must exist in District 0")
	testing.expect_value(t, st5_water_squares, 0)
	testing.expect_value(t, d1_probe_count, 3)

	// 2. Standalone District 4 build MUST NOT spawn an empty District0 wrapper and MUST include ProvingGround_Sun
	pg.proving_ground_clear(dir_h)
	vfx_h := engine.transform_new("R10_Standalone_VFX", root)
	defer pg.proving_ground_clear(vfx_h)
	_, vfx_raw := engine.transform_add_comp(vfx_h, .SDFVFXSanctuary)
	vfx_sanc := cast(^pg.SDFVFXSanctuary)vfx_raw
	vfx_sanc.include_sun = true
	pg.pg_btn_vfx_build(vfx_sanc)

	has_d0_wrapper := false
	has_d4_sun     := false
	if vt := engine.pool_get(&w.transforms, engine.Handle(vfx_h)); vt != nil {
		for ch in vt.children {
			ct := engine.pool_get(&w.transforms, ch.handle)
			if ct == nil do continue
			if ct.name == "District0_PBR_Reflection_Pavilion" do has_d0_wrapper = true
			if ct.name == "District4_SDF_VFX_Sanctuary" {
				for gch in ct.children {
					gt := engine.pool_get(&w.transforms, gch.handle)
					if gt != nil && gt.name == "ProvingGround_Sun" do has_d4_sun = true
				}
			}
		}
	}
	testing.expect(t, !has_d0_wrapper, "standalone District 4 build must not create empty District0 wrapper")
	testing.expect(t, has_d4_sun, "standalone District 4 build must host ProvingGround_Sun under District4")
}
