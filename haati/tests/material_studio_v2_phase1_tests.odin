package tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "../engine"
import gfx "haati:engine/gfx"
import mat_studio "haati:editor/material_studio"
import asset_pipeline "haati:engine_editor/asset_pipeline"

// =============================================================================
// SHADER STUDIO V2 — CATALOG AUTO-DISCOVERY, REAL GLSLC, BIDIRECTIONAL LIFT,
// ZERO-JSON HTMGR001 SIDECAR & SAMPLER BUDGET E2E TESTS
// =============================================================================

// 1. Verifies 16-sampler engine/gfx contract + strict 10-user-sampler budget in Mat_Graph_V2.
@(test)
test_shader_studio_v2_sampler_budget_and_engine_slots :: proc(t: ^testing.T) {
	testing.expect_value(t, engine.SHADER_MAX_SAMPLERS, u32(16))
	testing.expect_value(t, engine.SHADER_USER_MAX_SAMPLERS, u32(10))
	testing.expect_value(t, gfx.MAX_FRAGMENT_SAMPLERS, 16)
	testing.expect_value(t, engine.SHADER_PROBE_SAMPLER_BINDING, u32(gfx.PROBE_SAMPLER_SLOT))
	testing.expect_value(t, engine.SHADER_SHADOW_SAMPLER_BINDING, u32(gfx.SHADOW_SAMPLER_SLOT))
	testing.expect_value(t, engine.SHADER_DDGI_IRRADIANCE_BINDING, u32(gfx.DDGI_IRRADIANCE_SLOT))
	testing.expect_value(t, engine.SHADER_DDGI_DEPTH_BINDING, u32(gfx.DDGI_DEPTH_SLOT))
	testing.expect_value(t, engine.SHADER_WORLD_SDF_NEAR_BINDING, u32(gfx.WORLD_SDF_NEAR_SLOT))
	testing.expect_value(t, engine.SHADER_WORLD_SDF_FAR_BINDING, u32(gfx.WORLD_SDF_FAR_SLOT))

	cat: mat_studio.GLSL_Node_Catalog
	mat_studio.glsl_catalog_refresh(&cat, "", context.allocator)
	defer mat_studio.glsl_catalog_destroy(&cat)

	g: mat_studio.Mat_Graph_V2
	mat_studio.mat_graph_v2_init(&g, "SamplerBudget", context.allocator)
	defer mat_studio.mat_graph_v2_destroy(&g)
	_ = mat_studio.mat_graph_v2_add_surface_input(&g)
	_ = mat_studio.mat_graph_v2_add_surface_output(&g)

	for i in u32(0) ..< 10 {
		_ = mat_studio.mat_graph_v2_add_sampler_node(&g, fmt.tprintf("u_map_%d", i), i)
	}
	slots, ok10, err10 := mat_studio.mat_v2_collect_sampler_slots(&g, context.temp_allocator)
	testing.expectf(t, ok10 && len(slots) == 10, "10 user samplers must succeed (err=%s)", err10)

	// Adding an 11th sampler must be strictly rejected!
	_ = mat_studio.mat_graph_v2_add_sampler_node(&g, "u_overflow", 10)
	_, ok11, err11 := mat_studio.mat_v2_collect_sampler_slots(&g, context.temp_allocator)
	testing.expect(t, !ok11 && strings.contains(err11, "10"), "11th user sampler must fail with 10-sampler error")
}

// 2. Verifies pure-Odin GLSL Material Function Catalog auto-discovery of built-in `mat_lib/*.glsl`
//    AND dynamic discovery of arbitrary user-authored GLSL functions with `/// @mat_node` metadata!
@(test)
test_shader_studio_v2_glsl_catalog_autodiscovery :: proc(t: ^testing.T) {
	cat: mat_studio.GLSL_Node_Catalog
	mat_studio.glsl_catalog_refresh(&cat, "", context.allocator)
	defer mat_studio.glsl_catalog_destroy(&cat)

	testing.expectf(t, len(cat.funcs) >= 24, "expected >= 24 built-in mat_lib GLSL nodes, found %d", len(cat.funcs))

	for required in ([?]string{
		"mat_add3", "mat_mul3", "mat_lerp3", "mat_remap",
		"mat_simplex_noise", "mat_fbm_noise", "mat_voronoi", "mat_triplanar",
		"mat_uv_transform", "mat_sample_color", "mat_fresnel", "mat_bump_offset", "mat_bump_normal",
	}) {
		tmpl, found := mat_studio.glsl_catalog_find(&cat, required)
		testing.expectf(t, found && tmpl != nil, "catalog must auto-discover built-in GLSL function '%s'", required)
	}

	// Scan a custom user GLSL library function on the fly!
	user_src := `
/// @mat_node category="CustomFX" desc="Pulsing hologram scanline" default(freq=18.0) range(freq=1..120)
vec3 user_holo_scan(vec2 uv, float time, float freq, vec3 tint) {
    float wave = 0.5 + 0.5 * sin(uv.y * freq + time * 6.0);
    return tint * wave;
}
`
	added := mat_studio.glsl_catalog_scan_source(&cat, user_src, "holo_fx.glsl", "assets/shaders/lib/holo_fx.glsl", true)
	testing.expect_value(t, added, 1)
	u_fn, u_ok := mat_studio.glsl_catalog_find(&cat, "user_holo_scan")
	testing.expect(t, u_ok && u_fn != nil, "user GLSL function must become a live node automatically")
	if u_ok && u_fn != nil {
		testing.expect_value(t, u_fn.category, "CustomFX")
		testing.expect_value(t, u_fn.ret_type, mat_studio.GLSL_Type.Vec3)
		testing.expect_value(t, len(u_fn.params), 4)
		testing.expect(t, u_fn.params[2].has_default && u_fn.params[2].default_val[0] == 18.0, "default(freq=18.0) must parse")
		testing.expect(t, u_fn.params[2].has_range && u_fn.params[2].range_min == 1.0 && u_fn.params[2].range_max == 120.0, "range(freq=1..120) must parse")
	}
}

// 3. End-to-end real GPU shader compiler verification: builds a multi-sampler, procedural,
//    parallax, Mikkelsen bump, Fresnel, MaterialUBO + verbatim Custom GLSL graph and compiles
//    it through REAL `glslc` + `spirv-cross --msl` + `--reflect`, verifying dual MRT + UBOs!
@(test)
test_shader_studio_v2_compiles_with_real_glslc_and_reflects_mrt :: proc(t: ^testing.T) {
	cat: mat_studio.GLSL_Node_Catalog
	mat_studio.glsl_catalog_refresh(&cat, "", context.allocator)
	defer mat_studio.glsl_catalog_destroy(&cat)

	g: mat_studio.Mat_Graph_V2
	mat_studio.mat_graph_v2_init(&g, "StudioV2FullPBR", context.allocator)
	defer mat_studio.mat_graph_v2_destroy(&g)

	in_id  := mat_studio.mat_graph_v2_add_surface_input(&g, {40, 120})
	out_id := mat_studio.mat_graph_v2_add_surface_output(&g, {980, 120})
	tex0   := mat_studio.mat_graph_v2_add_sampler_node(&g, "tex", 0, {}, "assets/tex/stone_albedo.png", true, {40, 20})
	tex1   := mat_studio.mat_graph_v2_add_sampler_node(&g, "u_orm", 1, {}, "assets/tex/stone_orm.png", false, {40, 80})
	u_glow := mat_studio.mat_graph_v2_add_uniform_node(&g, "glow_power", .Float, {4.5, 0, 0, 0}, {40, 340}, true, 0, 16)
	u_tint := mat_studio.mat_graph_v2_add_uniform_node(&g, "accent_tint", .Vec3, {0.2, 0.85, 1.0, 1.0}, {40, 420})

	t_uv, _   := mat_studio.glsl_catalog_find(&cat, "mat_uv_transform")
	t_crk, _  := mat_studio.glsl_catalog_find(&cat, "mat_voronoi_cracks")
	t_par, _  := mat_studio.glsl_catalog_find(&cat, "mat_bump_offset")
	t_col, _  := mat_studio.glsl_catalog_find(&cat, "mat_sample_color")
	t_dat, _  := mat_studio.glsl_catalog_find(&cat, "mat_sample_data")
	t_nrm, _  := mat_studio.glsl_catalog_find(&cat, "mat_bump_normal")
	t_fres, _ := mat_studio.glsl_catalog_find(&cat, "mat_fresnel")
	t_scl, _  := mat_studio.glsl_catalog_find(&cat, "mat_scale3")

	n_uv   := mat_studio.mat_graph_v2_add_func_node(&g, t_uv, {220, 60}, "uv_scaled")
	n_crk  := mat_studio.mat_graph_v2_add_func_node(&g, t_crk, {380, 180}, "cracks_rgba")
	n_par  := mat_studio.mat_graph_v2_add_func_node(&g, t_par, {520, 60}, "uv_par")
	n_alb  := mat_studio.mat_graph_v2_add_func_node(&g, t_col, {680, 40}, "alb_samp")
	n_orm  := mat_studio.mat_graph_v2_add_func_node(&g, t_dat, {680, 150}, "orm_samp")
	n_bnrm := mat_studio.mat_graph_v2_add_func_node(&g, t_nrm, {680, 260}, "bump_n")
	n_fres := mat_studio.mat_graph_v2_add_func_node(&g, t_fres, {680, 360}, "rim_f")
	n_emis := mat_studio.mat_graph_v2_add_func_node(&g, t_scl, {820, 360}, "rim_emissive")
	n_cust := mat_studio.mat_graph_v2_add_custom_block(&g, "RoughBoost", "float rough_boost = clamp(orm_samp.g * 0.9 + 0.05, 0.04, 1.0);", "rough_boost", .Float, {820, 180})

	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, in_id, mat_studio.SURF_IN_PIN_UV, n_uv, 0))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, n_uv, 0, n_crk, 0))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, n_uv, 0, n_par, 0))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, in_id, mat_studio.SURF_IN_PIN_WORLD_POS, n_par, 1))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, in_id, mat_studio.SURF_IN_PIN_WORLD_NORMAL, n_par, 2))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, in_id, mat_studio.SURF_IN_PIN_VIEW_DIR, n_par, 3))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, n_crk, 0, n_par, 4, "r"))

	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, tex0, 0, n_alb, 0))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, n_par, 0, n_alb, 1))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, tex1, 0, n_orm, 0))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, n_par, 0, n_orm, 1))

	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, in_id, mat_studio.SURF_IN_PIN_WORLD_NORMAL, n_bnrm, 0))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, in_id, mat_studio.SURF_IN_PIN_WORLD_POS, n_bnrm, 1))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, n_par, 0, n_bnrm, 2))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, n_crk, 0, n_bnrm, 3, "r"))

	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, in_id, mat_studio.SURF_IN_PIN_WORLD_NORMAL, n_fres, 0))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, in_id, mat_studio.SURF_IN_PIN_VIEW_DIR, n_fres, 1))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, u_tint, 0, n_emis, 0))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, u_glow, 0, n_emis, 1))
	_ = n_fres

	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, n_alb, 0, out_id, mat_studio.SURF_OUT_PIN_ALBEDO, "rgb"))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, n_alb, 0, out_id, mat_studio.SURF_OUT_PIN_ALPHA, "a"))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, n_orm, 0, out_id, mat_studio.SURF_OUT_PIN_METALLIC, "b"))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, n_cust, 0, out_id, mat_studio.SURF_OUT_PIN_ROUGHNESS))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, n_orm, 0, out_id, mat_studio.SURF_OUT_PIN_AO, "r"))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, n_bnrm, 0, out_id, mat_studio.SURF_OUT_PIN_NORMAL_TS))
	testing.expect(t, mat_studio.mat_graph_v2_connect(&g, n_emis, 0, out_id, mat_studio.SURF_OUT_PIN_EMISSIVE))

	glsl, ok, err := mat_studio.mat_v2_emit_glsl(&g, &cat, context.temp_allocator)
	testing.expectf(t, ok, "mat_v2_emit_glsl failed: %s", err)
	testing.expect(t, strings.contains(glsl, `#include "mat_lib/haati_surface.glsl"`))
	testing.expect(t, strings.contains(glsl, "void surface_eval(Surface_Input in_surf, inout Surface_Output out_surf)"))
	testing.expect(t, strings.contains(glsl, "float rough_boost = clamp(orm_samp.g * 0.9 + 0.05, 0.04, 1.0);"), "Custom GLSL block must emit verbatim")

	_, _, have_tools := asset_pipeline.shader_resolve_toolchain_paths(context.temp_allocator)
	if !have_tools do return

	cres := mat_studio.mat_v2_compile_glsl_sync(glsl, "studio_v2_full_pbr", context.temp_allocator)
	testing.expectf(t, cres.ok, "real glslc + spirv-cross compile failed:\n%s\nGLSL:\n%s", cres.log_text, glsl)
	testing.expect(t, cres.spv_bytes > 100 && cres.msl_bytes > 100, "SPIR-V and MSL binaries must be non-empty")
	testing.expect(t, strings.contains(cres.reflect_json, "out_color") && strings.contains(cres.reflect_json, "out_albedo"),
		"reflected shader must preserve dual MRT (out_color + out_albedo)")
	testing.expect(t, strings.contains(cres.reflect_json, "MaterialUBO") && strings.contains(cres.reflect_json, "glow_power"),
		"reflected shader must expose MaterialUBO with glow_power")
}

// 4. Verifies bidirectional `.shader.glsl` <-> `Mat_Graph_V2` round-trip lifting, verbatim
//    Custom_GLSL_Block preservation, Zero-JSON `HTMGR001` binary sidecar layout persistence +
//    CRC32 corruption rejection, and `glslc` error diagnostic parsing!
@(test)
test_shader_studio_v2_roundtrip_lift_and_htmg001_sidecar :: proc(t: ^testing.T) {
	cat: mat_studio.GLSL_Node_Catalog
	mat_studio.glsl_catalog_refresh(&cat, "", context.allocator)
	defer mat_studio.glsl_catalog_destroy(&cat)

	g1: mat_studio.Mat_Graph_V2
	mat_studio.mat_graph_v2_make_default(&g1, &cat, "RoundTripMat", context.allocator)
	defer mat_studio.mat_graph_v2_destroy(&g1)
	_ = mat_studio.mat_graph_v2_add_comment_box(&g1, "Albedo Chain", {20, 10}, {420, 260})
	// Customize a node's exact position to verify `.mgraph` (`HTMGR001`) preserves it!
	for &n in g1.nodes {
		if n.kind == .Surface_Output do n.pos = {912.5, 244.0}
	}
	g1.pan  = {-32.0, 18.0}
	g1.zoom = 1.25
	g1.preview_mesh = 1
	g1.preview_debug_mode = 2

	glsl_1, ok1, err1 := mat_studio.mat_v2_emit_glsl(&g1, &cat, context.temp_allocator)
	testing.expectf(t, ok1, "emit 1 failed: %s", err1)

	// Lift emitted `.shader.glsl` back into a fresh `Mat_Graph_V2`
	g2, ok2, eln, emsg := mat_studio.mat_v2_lift_glsl_to_graph(glsl_1, &cat, "RoundTripMat", context.allocator)
	testing.expectf(t, ok2, "lift failed at ln %d: %s", eln, emsg)
	defer mat_studio.mat_graph_v2_destroy(&g2)
	testing.expect(t, len(g2.nodes) >= 5, "lifted graph must recover Surface_Input, Sampler, Uniform, Func_Calls, and Surface_Output")

	// Save & re-apply Zero-JSON `HTMGR001` binary sidecar!
	sidecar, sok := mat_studio.mgraph_encode_binary(&g1, context.temp_allocator)
	testing.expect(t, sok && mat_studio.mgraph_bytes_is_binary(sidecar), "mgraph_encode_binary must emit HTMGR001")
	applied, aok := mat_studio.mgraph_apply_layout_binary(&g2, sidecar)
	testing.expect(t, aok && applied >= 4, "HTMGR001 sidecar must restore node positions & comments")
	out2 := mat_studio.mat_graph_v2_find_by_kind(&g2, .Surface_Output)
	testing.expect(t, out2 != nil && out2.pos == {912.5, 244.0}, "Surface_Output position must round-trip via HTMGR001")
	testing.expect_value(t, g2.preview_mesh, u8(1))
	testing.expect_value(t, g2.preview_debug_mode, i32(2))

	// Corrupt sidecar CRC32 -> must reject cleanly
	bad_sidecar := make([]u8, len(sidecar), context.temp_allocator)
	copy(bad_sidecar, sidecar)
	bad_sidecar[len(bad_sidecar) - 1] ~= 0x55
	_, bad_ok := mat_studio.mgraph_apply_layout_binary(&g2, bad_sidecar)
	testing.expect(t, !bad_ok, "corrupted HTMGR001 CRC32 must be rejected")

	// Broken GLSL syntax must fail lifting with line number (triggering Syntax-Error Hold!)
	_, broken_ok, broken_ln, _ := mat_studio.mat_v2_lift_glsl_to_graph("void surface_eval(Surface_Input a, inout Surface_Output b) {\n vec3 x = mat_add3(a.world_pos, ", &cat, "Broken", context.temp_allocator)
	testing.expect(t, !broken_ok && broken_ln > 0, "unclosed GLSL block must fail lift cleanly")

	// Verify `parse_glslc_diagnostics` produces accurate squiggle line/severity
	sample_log := "builds/sandbox_materials/test.shader.glsl:37: error: 'bogus_sym' : undeclared identifier\nbuilds/sandbox_materials/test.shader.glsl:41: warning: truncation\n"
	diags := mat_studio.parse_glslc_diagnostics(sample_log, context.temp_allocator)
	testing.expect_value(t, len(diags), 2)
	testing.expect_value(t, diags[0].line, 37)
	testing.expect_value(t, diags[1].line, 41)
}
