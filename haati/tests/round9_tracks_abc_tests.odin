package tests

import "base:intrinsics"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"
import "common"
import cc "haati:editor/code_canvas"
import cs "haati:editor/code_studio"
import intel "haati:editor/odin_intel"
import "haati:editor/widgets"
import "haati:engine"
import core "haati:engine/core"
import gfx "haati:engine/gfx"
import hot "haati:engine/hot_api"
import "haati:packages/cad_csg"

// =============================================================================
// ROUND 9 REGRESSION TESTS — TRACK A (IDE), TRACK B (WATER/VFX/TAGS), TRACK C (CSG/ASYNC)
// =============================================================================

@(test)
test_r9_a_bit_field_autocomplete_and_intent_boosts :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Typing inside `bibross :: bit_field { ` must NOT auto-open bogus struct-literal completions.
	src_bf_open := "package t\nReflectionProbe :: struct { x: f32 }\nbibross :: bit_field { "
	items_auto, _ := cs.query_autocomplete_suggestions(src_bf_open, len(src_bf_open), nil, false, false, context.temp_allocator)
	testing.expectf(t, len(items_auto) == 0, "typing inside `bit_field { ` must NOT auto-open struct-literal suggestions (got %d)", len(items_auto))

	// 2. Typing after `bibross :: bit_field ` should suggest integer backing types (`u8`, `u16`, `u32`, `u64`).
	src_bf_type := "package t\nbibross :: bit_field "
	items_bt, _ := cs.query_autocomplete_suggestions(src_bf_type, len(src_bf_type), nil, true, false, context.temp_allocator)
	saw_u8, saw_u32 := false, false
	for it in items_bt {
		if it.label == "u8"  do saw_u8 = true
		if it.label == "u32" do saw_u32 = true
	}
	testing.expect(t, saw_u8 && saw_u32, "expected integer backing types (u8, u32) after `Name :: bit_field `")

	// 3. Typing `MyFlags :: bit_` must suggest both `bit_field` and `bit_set`.
	src_decl := "package t\nMyFlags :: bit_"
	items_decl, _ := cs.query_autocomplete_suggestions(src_decl, len(src_decl), nil, true, false, context.temp_allocator)
	saw_bf, saw_bs := false, false
	for it in items_decl {
		if it.label == "bit_field" do saw_bf = true
		if it.label == "bit_set"   do saw_bs = true
	}
	testing.expect(t, saw_bf && saw_bs, "expected both `bit_field` and `bit_set` suggestions after `MyFlags :: bit_`")

	// 4. Built-in snippets must contain the new Round-9 `async_*`, `csg_impact`, `bit_field`, `bit_set` triggers.
	snips := cs.user_snippets_snapshot(context.temp_allocator)
	found_af, found_ad, found_ar, found_ci, found_bf_sn, found_bs_sn := false, false, false, false, false, false
	for sn in snips {
		switch sn.trigger {
		case "async_for":      found_af = true
		case "async_dispatch": found_ad = true
		case "async_read":     found_ar = true
		case "csg_impact":     found_ci = true
		case "bit_field":      found_bf_sn = true
		case "bit_set":        found_bs_sn = true
		}
	}
	testing.expect(t, found_af && found_ad && found_ar && found_ci && found_bf_sn && found_bs_sn,
		"expected built-in snippets for async_for, async_dispatch, async_read, csg_impact, bit_field, bit_set")
}

@(test)
test_r9_a_struct_layout_bytes_bits_using_pin_and_force_sort :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	src := `package layout_r9

Broken_BF :: bit_field {
	flag: bool | 1,
}

Valid_BF :: bit_field u8 {
	a: bool | 1,
	b: u8   | 3,
}

Base_Comp :: struct {
	id: u64,
}

Already_Optimal :: struct {
	using base: Base_Comp,
	big:        f64,
	mid:        f32,
	small:      bool,
}

Needs_Sort :: struct {
	using base: Base_Comp,
	flag_a:     bool,
	vec:        [3]f32,
	flag_b:     bool,
	big:        f64,
}
`
	reports := intel.compute_struct_layouts_from_source(src, nil, context.allocator)
	defer intel.destroy_struct_layout_reports(reports)

	found_broken := false
	found_valid_bf := false
	opt_idx := -1
	sort_idx := -1
	for r, idx in reports {
		switch r.name {
		case "Broken_BF":       found_broken = true
		case "Valid_BF":        found_valid_bf = true
		case "Already_Optimal": opt_idx = idx
		case "Needs_Sort":      sort_idx = idx
		}
	}
	testing.expect(t, !found_broken, "invalid `bit_field` without backing type must be skipped (never bogus 8 bytes · 1/64 bits)")
	testing.expect(t, found_valid_bf, "valid `bit_field u8` must still be analyzed")
	testing.expect(t, opt_idx >= 0 && sort_idx >= 0, "expected both Already_Optimal and Needs_Sort layout reports")

	if found_valid_bf {
		for r in reports {
			if r.name == "Valid_BF" {
				pill := intel.format_struct_layout_pill(r, context.temp_allocator)
				testing.expectf(t, strings.contains(pill, "byte") && strings.contains(pill, "bits"),
					"bit_field pill must spell out byte/bytes and bits (got %q)", pill)
			}
		}
	}

	// `using base: Base_Comp` must stay pinned at offset 0 when sorting!
	if sort_idx >= 0 {
		rep := &reports[sort_idx]
		pill := intel.format_struct_layout_pill(rep^, context.temp_allocator)
		testing.expectf(t, strings.contains(pill, "bytes"), "struct pill must spell out bytes (got %q)", pill)

		edit, ok_ed := intel.build_pack_struct_fields_edit(src, rep^, context.temp_allocator, force_sort = true)
		testing.expect(t, ok_ed, "Needs_Sort must produce a sort/pack edit")
		if ok_ed {
			using_pos := strings.index(edit, "using base")
			big_pos   := strings.index(edit, "big:")
			flag_pos  := strings.index(edit, "flag_a:")
			testing.expect(t, using_pos >= 0 && big_pos > using_pos && flag_pos > big_pos,
				"sorted struct must keep `using base` pinned first, then descending by align/size (`big` before `flag_a`)")
		}
	}

	// Even an already-optimal struct does not claim padding savings with `force_sort = false`
	if opt_idx >= 0 {
		rep_opt := &reports[opt_idx]
		_, ok_strict := intel.build_pack_struct_fields_edit(src, rep_opt^, context.temp_allocator, force_sort = false)
		testing.expect(t, !ok_strict, "Already_Optimal should not claim padding savings with force_sort=false")
	}
}

@(test)
test_r9_a_drum_focus_custom_range_and_canvas_drag_move :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Drum Focus custom range (`2.0` vs `12.0` vs `24.0` rows) and boost (`1.5x` vs `2.6x`) take full effect past half-mark!
	narrow := cs.compute_code_drum_row(4, 0.0, 20.0, true, 1.5, 2.0)
	wide   := cs.compute_code_drum_row(4, 0.0, 20.0, true, 1.5, 12.0)
	testing.expectf(t, wide.font_scale > narrow.font_scale + 0.15,
		"wider Drum Focus range (12 rows) must keep row 4 larger than narrow range (2 rows): wide=%.3f narrow=%.3f",
		wide.font_scale, narrow.font_scale)
	testing.expectf(t, narrow.font_scale < 0.90 && narrow.font_scale >= 0.80, "row 4 outside 2-row Drum Focus range must stay at compacted min drum scale (~0.86, got %.3f)", narrow.font_scale)

	mid_r  := cs.compute_code_drum_row(16, 0.0, 20.0, true, 2.5, 14.0)
	full_r := cs.compute_code_drum_row(16, 0.0, 20.0, true, 2.5, 26.0)
	testing.expectf(t, full_r.font_scale > mid_r.font_scale + 0.25,
		"Drum Focus range > 14 rows must widen wave past half-mark: full=%.3f mid=%.3f",
		full_r.font_scale, mid_r.font_scale)
	hi_b   := cs.compute_code_drum_row(0, 0.0, 20.0, true, 2.60, 12.0)
	testing.expectf(t, abs(hi_b.font_scale - 2.60) < 0.01, "Drum Focus boost 2.60x must not clamp at 1.50x (got %.3f)", hi_b.font_scale)
	q_hi   := widgets.focus_list_quantize_font_size(14.0, hi_b.font_scale)
	testing.expectf(t, q_hi >= 34.0, "quantized Drum Focus font size at 2.60x must scale past old 1.35x cap (got %.1fpx)", q_hi)

	// 2. Highlight-drag text move + Ctrl+Drag copy + atomic single-step undo
	c: cc.Canvas
	cc.canvas_init(&c, "alpha beta gamma", context.allocator)
	defer cc.canvas_destroy(&c)

	// Dropping inside own selection [6..10] ("beta") is a no-op
	testing.expect(t, !cc.canvas_move_or_copy_range(&c, 6, 10, 8, false, 1.0), "drop inside own selection must be ignored")

	// Move "beta" [6..10] to start (offset 0) -> "betaalpha  gamma"
	testing.expect(t, cc.canvas_move_or_copy_range(&c, 6, 10, 0, false, 2.0), "move forward/backward must succeed")
	moved := cc.pt_text(&c.pt)
	testing.expectf(t, moved == "betaalpha  gamma", "expected 'betaalpha  gamma', got %q", moved)

	// Single atomic undo restores original text completely
	testing.expect(t, cc.canvas_undo(&c), "atomic undo after drag-move must succeed")
	undone := cc.pt_text(&c.pt)
	testing.expectf(t, undone == "alpha beta gamma", "expected original text after 1 undo, got %q", undone)

	// Ctrl+Drag copy "alpha" [0..5] to end (offset 16) -> "alpha beta gammaalpha"
	testing.expect(t, cc.canvas_move_or_copy_range(&c, 0, 5, 16, true, 3.0), "Ctrl+Drag copy must succeed")
	copied := cc.pt_text(&c.pt)
	testing.expectf(t, copied == "alpha beta gammaalpha", "expected 'alpha beta gammaalpha', got %q", copied)
}

@(test)
test_r9_b_material_surface_tag_tlv_and_entity_resolution :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)
	defer free_all(context.temp_allocator)

	// 1. Material.surface_tag binary TLV encode/decode/clone/equal round-trip with 0 leaks
	mat := engine.Material{
		shader      = .Lit,
		blend_mode  = .Opaque,
		color       = {1, 1, 1, 1},
		roughness   = 0.65,
		surface_tag = "Surface.Wood.Dry",
	}
	defer engine.cleanup_Material(&mat)

	enc, ok_enc := engine.material_encode_binary(mat, context.temp_allocator)
	testing.expect(t, ok_enc && len(enc) > 0, "material_encode_binary must succeed with surface_tag")

	dec, ok_dec := engine.material_decode_binary(enc)
	testing.expect(t, ok_dec, "material_decode_binary must decode surface_tag")
	defer engine.cleanup_Material(&dec)
	testing.expectf(t, dec.surface_tag == "Surface.Wood.Dry", "decoded surface_tag mismatch: %q", dec.surface_tag)

	cloned := engine.material_clone(dec)
	defer engine.cleanup_Material(&cloned)
	testing.expectf(t, cloned.surface_tag == "Surface.Wood.Dry", "cloned surface_tag mismatch: %q", cloned.surface_tag)

	// 2. Entity surface tag resolution prioritizes CSGVolume.surface_tag -> Entity Surface.* tag
	cad_csg.csg_render_collector_init()
	root := engine.Transform_Handle(tc.scene.root.handle)
	e_csg := engine.transform_new("WoodCrate", root)
	_, vol_raw := engine.transform_add_comp(e_csg, .CSGVolume)
	vol := cast(^cad_csg.CSGVolume)vol_raw
	vol.surface_tag = "Surface.Wood.Crate"

	resolved := engine.entity_resolve_surface_tag(e_csg)
	testing.expect(t, engine.gameplay_tag_matches(resolved, engine.gameplay_tag_make("Surface.Wood")),
		"CSGVolume.surface_tag 'Surface.Wood.Crate' must match parent prefix 'Surface.Wood'")

	// Entity fallback tag ("Surface.Metal") when no CSG/Material tag is present
	e_tag := engine.transform_new("MetalPipe", root)
	_ = engine.transform_add_tag(e_tag, engine.gameplay_tag_make("Surface.Metal.Steel"))
	resolved_t := engine.entity_resolve_surface_tag(e_tag)
	testing.expect(t, engine.gameplay_tag_matches(resolved_t, engine.gameplay_tag_make("Surface.Metal")),
		"Entity Transform 'Surface.*' tag must resolve via entity_resolve_surface_tag")
}

@(test)
test_r9_b_delayed_events_coalesced_vfx_impacts_and_water_ripples :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)
	defer engine.gameplay_event_shutdown()
	defer free_all(context.temp_allocator)

	root := engine.Transform_Handle(tc.scene.root.handle)
	target := engine.transform_new("FlammableCrate", root)
	engine.transform_set_world_position(target, {2, 1, 0})

	// 1. Delayed gameplay event holds until delay elapses
	engine.gameplay_event_reset()
	_ = engine.gameplay_event_emit_delayed("VFX.Fire.Spark", {}, target, {2, 1, 0, 5.0}, 0, 0.15)
	engine.gameplay_event_pump(0.05)
	testing.expect(t, len(engine.gameplay_event_read_all()) == 0, "delayed event must NOT fire at t=0.05s (< 0.15s)")
	engine.gameplay_event_pump(0.05)
	testing.expect(t, len(engine.gameplay_event_read_all()) == 0, "delayed event must NOT fire at t=0.10s (< 0.15s)")
	engine.gameplay_event_pump(0.06)
	evs := engine.gameplay_event_read_all()
	testing.expectf(t, len(evs) == 1, "delayed event must fire at t=0.16s (got %d)", len(evs))
	if len(evs) == 1 {
		testing.expect(t, engine.gameplay_tag_matches(evs[0].tag, engine.gameplay_tag_make("VFX.Fire")),
			"delayed event tag must match VFX.Fire")
	}

	// 2. Coalesced GPU VFX contact dispatcher collapses 12 nearby sparks into 1 tagged delayed event
	emitter_h := engine.transform_new("FireEmitter", root)
	_, em_raw := engine.transform_add_comp(emitter_h, .GPU_VFX_Emitter)
	em := cast(^engine.GPU_VFX_Emitter)em_raw
	engine.gpu_vfx_apply_preset(em, .Realistic_Flame)
	em.impact_tag = strings.clone("VFX.Fire.Ember")
	em.impact_delay_sec = 0.08
	em.impact_energy_scale = 2.0
	slot := engine.gpu_vfx_ensure_emitter_slot(emitter_h)
	testing.expect(t, slot >= 0, "emitter must receive a valid 0-based slot index")

	contacts: [12]gfx.Gpu_Vfx_Contact
	for i in 0 ..< len(contacts) {
		contacts[i] = gfx.Gpu_Vfx_Contact{
			pos_speed   = {1.80 + f32(i) * 0.01, 1.0, 0.0, 3.0},
			normal      = {0, 1, 0},
			emitter_idx = u32(slot),
		}
	}
	engine.gameplay_event_reset()
	engine.gpu_vfx_dispatch_contacts_slice(contacts[:], 0.016)
	// Still delayed (0.08s)
	engine.gameplay_event_pump(0.03)
	testing.expect(t, len(engine.gameplay_event_read_all()) == 0, "delayed VFX impact must wait 0.08s")
	engine.gameplay_event_pump(0.06)
	c_evs := engine.gameplay_event_read_all()
	testing.expectf(t, len(c_evs) == 1, "12 sparks inside one 0.35m cell must coalesce into 1 Gameplay_Event (got %d)", len(c_evs))
	if len(c_evs) == 1 {
		testing.expect(t, engine.gameplay_tag_matches(c_evs[0].tag, engine.gameplay_tag_make("VFX.Fire.Ember")),
			"coalesced VFX impact must carry emitter's open-ended impact_tag")
		// Accumulated energy = 12 * speed(3.0) * scale(2.0) = 72.0
		testing.expectf(t, c_evs[0].vec.w > 70.0 && c_evs[0].vec.w < 74.0,
			"coalesced energy should accumulate across all 12 contacts (got %.2f)", c_evs[0].vec.w)
	}

	// 3. `gpu_vfx_spawn_on_entity_surface` spawns a World-SDF-hugging child emitter on target
	spread_h := engine.gpu_vfx_spawn_on_entity_surface(target, {2.1, 1.0, 0.0}, .Realistic_Flame, 1.5)
	testing.expect(t, spread_h != {}, "gpu_vfx_spawn_on_entity_surface must return a valid emitter entity")
	_, spread_em := engine.transform_get_comp(spread_h, engine.GPU_VFX_Emitter)
	testing.expect(t, spread_em != nil && spread_em.sdf_mode == .Slide && spread_em.render_mode == .Flame,
		"surface-spawned flame emitter must use .Slide SDF mode and .Flame render mode")

	// 4. WaterSurface ripple injection updates ring buffer cleanly
	water_h := engine.transform_new("BasinWater", root)
	engine.transform_set_world_position(water_h, {0, 0, 0})
	_, w_raw := engine.transform_add_comp(water_h, .WaterSurface)
	ws := cast(^engine.WaterSurface)w_raw
	ws.size = {10, 10}
	testing.expect(t, engine.water_surface_add_ripple(water_h, {1.5, 0.0, -2.0}, 0.12),
		"water_surface_add_ripple must accept in-bounds world position")
	testing.expect(t, ws._ripples[0].w > 0.10, "ripple slot 0 strength must be populated")
}

@(test)
test_r9_c_csg_mesh_stamp_quality_impact_and_async_voxel64 :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)
	defer cad_csg.csg_shutdown()
	defer engine.gameplay_event_shutdown()
	defer free_all(context.temp_allocator)

	root := engine.Transform_Handle(tc.scene.root.handle)

	// 1. Pure geometric `destruct_mesh_stamp` across shapes + continuous u8 quality (16, 128, 250) + Plane_Slice
	wall_h := engine.transform_new("ConcreteWall", root)
	_, wall_raw := engine.transform_add_comp(wall_h, .CSGVolume)
	wall := cast(^cad_csg.CSGVolume)wall_raw
	wall.material_preset = .Concrete
	wall.destruction_backend = .Lazy_Voxel_SDF
	_ = cad_csg.csg_volume_add_brush(wall, "Body", .Add, .Box, {0, 0, 0}, {4, 4, 2}, 0, {190, 190, 190, 255}, destructible = true, anchored = true)
	cad_csg.csg_volume_rebuild(wall)

	engine.gameplay_event_reset()
	cad_csg.csg_destruction_events_clear()

	// Blocky low-quality Box stamp (q=16) + crisp high-quality Cylinder stamp (q=250)
	c1 := cad_csg.destruct_mesh_stamp(wall_h, .Box, {-0.8, 0, 0}, {0, 0, 0, 1}, {0.9, 0.9, 0.9}, 16)
	c2 := cad_csg.destruct_mesh_stamp(wall_h, .Cylinder, {0.8, 0, 0}, {0, 0, 0, 1}, {0.7, 1.0, 0.7}, 250)
	testing.expect(t, c1 >= 1 && c2 >= 1, "destruct_mesh_stamp must carve Box (q=16) and Cylinder (q=250) on Lazy_Voxel_SDF")

	// Verify CSG_Destruction_Event bridged onto Hot_Gameplay_Event ("CSG.Crater")
	engine.gameplay_event_pump(0.016)
	ge_evs := engine.gameplay_event_read_all()
	saw_csg_crater := false
	for ev in ge_evs {
		if engine.gameplay_tag_matches(ev.tag, engine.gameplay_tag_make("CSG.Crater")) {
			saw_csg_crater = true
		}
	}
	testing.expect(t, saw_csg_crater, "CSG destruction events must bridge onto Hot_Gameplay_Event ('CSG.Crater')")

	// 2. Physics-aware `destruct_mesh_stamp_impact`:
	//    a) Flat Soft_Metal_Panel below yield -> auto-routes to `destruct_dent` (CSG.Dent)
	panel_h := engine.transform_new("MetalPanel", root)
	engine.transform_set_world_position(panel_h, {10, 0, 0})
	_, panel_raw := engine.transform_add_comp(panel_h, .CSGVolume)
	panel := cast(^cad_csg.CSGVolume)panel_raw
	panel.material_preset = .Soft_Metal_Panel
	_ = cad_csg.csg_volume_add_brush(panel, "Plate", .Add, .Box, {0, 0, 0}, {3, 3, 2}, 0, {160, 175, 190, 255}, destructible = true, anchored = true)
	cad_csg.csg_volume_rebuild(panel)

	engine.gameplay_event_reset()
	aff_panel := cad_csg.destruct_mesh_stamp_impact(panel_h, {10, 0, 1.0}, {0, 0, 1}, 8.0, 0.8, 180)
	testing.expect(t, aff_panel >= 1, "impact on Soft_Metal_Panel must dent via soft_dent_depth")
	engine.gameplay_event_pump(0.016)
	saw_dent := false
	for ev in engine.gameplay_event_read_all() {
		if engine.gameplay_tag_matches(ev.tag, engine.gameplay_tag_make("CSG.Dent")) do saw_dent = true
	}
	testing.expect(t, saw_dent, "sub-yield impact on flat Soft_Metal_Panel must emit CSG.Dent")

	//    b) Elongated Steel_Plate beam (aspect 5.0 >= 2.2) transverse hit -> auto-routes to `destruct_bend` (CSG.Bend)
	beam_h := engine.transform_new("SteelBeam", root)
	engine.transform_set_world_position(beam_h, {20, 0, 0})
	_, beam_raw := engine.transform_add_comp(beam_h, .CSGVolume)
	beam := cast(^cad_csg.CSGVolume)beam_raw
	beam.material_preset = .Steel_Plate
	_ = cad_csg.csg_volume_add_brush(beam, "Girder", .Add, .Box, {0, 0, 0}, {0.5, 5.0, 0.5}, 0, {130, 140, 150, 255}, destructible = true, anchored = true)
	cad_csg.csg_volume_rebuild(beam)

	engine.gameplay_event_reset()
	aff_beam := cad_csg.destruct_mesh_stamp_impact(beam_h, {20, 0.5, 0.25}, {0, 0, 1}, 12.0, 0.9, 180)
	testing.expect(t, aff_beam >= 1, "transverse impact on elongated Steel_Plate beam must bend")
	engine.gameplay_event_pump(0.016)
	saw_bend := false
	for ev in engine.gameplay_event_read_all() {
		if engine.gameplay_tag_matches(ev.tag, engine.gameplay_tag_make("CSG.Bend")) do saw_bend = true
	}
	testing.expect(t, saw_bend, "transverse impact on elongated Steel_Plate beam must auto-route to CSG.Bend")

	// 3. IronLane `.Background` worker offload for 64^3 voxel SDF carving + deterministic flush
	core.job_system_init(2)
	defer core.job_system_shutdown()
	c3 := cad_csg.destruct_mesh_stamp(wall_h, .Sphere, {0, 0.4, 0}, {0, 0, 0, 1}, {0.8, 0.8, 0.8}, 200)
	testing.expect(t, c3 >= 1, "async IronLane 64^3 voxel stamp must touch chunk")
	cad_csg.csg_flush_async_blasts()
	has_cut_grid := false
	for _, ch in wall.chunks {
		if ch != nil && ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts {
			has_cut_grid = true
		}
	}
	testing.expect(t, has_cut_grid, "after csg_flush_async_blasts(), 64^3 voxel_grid64 must be committed with cuts")
}

@(test)
test_r9_c_hot_async_suite_for_dispatch_and_raw_file_io :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)
	defer engine.hot_async_shutdown()
	defer engine.gameplay_event_shutdown()
	defer free_all(context.temp_allocator)

	core.job_system_init(2)
	defer core.job_system_shutdown()

	api := engine.hot_cartridge_api()
	testing.expect(t, api != nil && api.async_for != nil && api.async_dispatch != nil && api.async_read_file != nil && api.async_write_file != nil,
		"Engine_Hot_API must expose all V21 hot.async_* callbacks")

	// 1. `hot.async_for` fork/join across 512 POD elements
	vals: [512]i32
	hot.async_for(api, i32(len(vals)), 32, raw_data(vals[:]), proc "c" (start_idx, end_idx: i32, ud: rawptr) {
		arr := cast([^]i32)ud
		for i in start_idx ..< end_idx {
			arr[i] = i * 3 + 7
		}
	})
	all_ok := true
	for v, i in vals {
		if v != i32(i) * 3 + 7 { all_ok = false; break }
	}
	testing.expect(t, all_ok, "hot.async_for must process every element in [0, 512) accurately")

	// 2. `hot.async_dispatch` -> background execution + main-thread completion Gameplay_Event
	root := engine.Transform_Handle(tc.scene.root.handle)
	owner := engine.transform_new("AsyncOwner", root)
	owner_hot := engine.transform_to_hot_entity(owner)
	engine.gameplay_event_reset()

	work_flag: i32 = 0
	hot.async_dispatch(api, owner_hot, &work_flag, proc "c" (ud: rawptr) {
		p := cast(^i32)ud
		intrinsics.atomic_store_explicit(p, 42, .Release)
	}, "Async.Calc.Done")

	engine.hot_async_flush()
	testing.expect(t, intrinsics.atomic_load_explicit(&work_flag, .Acquire) == 42,
		"hot.async_dispatch worker must execute and write result")
	engine.gameplay_event_pump(0.016)
	evs := engine.gameplay_event_read_all()
	saw_done := false
	for ev in evs {
		if engine.gameplay_tag_matches(ev.tag, engine.gameplay_tag_make("Async.Calc.Done")) && ev.target == owner_hot && ev.flags == 1 {
			saw_done = true
		}
	}
	testing.expect(t, saw_done, "hot.async_dispatch must deliver completion Hot_Gameplay_Event on main-thread pump")

	// 3. Generic raw-byte `hot.async_write_file` / `hot.async_read_file` / `hot.async_poll_read` / `hot.async_free_read`
	tmp_dir, _ := filepath.join({engine.engine_root(context.temp_allocator), "builds", "_test_r9_async_io"}, context.temp_allocator)
	_ = os.make_directory_all(tmp_dir)
	defer common.remove_tree(tmp_dir)
	tmp_file, _ := filepath.join({tmp_dir, "raw_blob.bin"}, context.temp_allocator)

	payload := [8]u8{0xDE, 0xAD, 0xBE, 0xEF, 0x10, 0x20, 0x30, 0x40}
	testing.expect(t, hot.async_write_file(api, tmp_file, payload[:]), "hot.async_write_file must succeed")
	_ = engine.async_io_flush(2 * time.Second)

	rh := hot.async_read_file(api, tmp_file)
	testing.expect(t, rh != 0, "hot.async_read_file must return non-zero handle")
	read_bytes: []u8
	read_ok := false
	for _ in 0 ..< 200 {
		b, done, ok := hot.async_poll_read(api, rh)
		if done {
			read_bytes = b
			read_ok = ok
			break
		}
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, read_ok && len(read_bytes) == len(payload), "hot.async_poll_read must return exact raw bytes")
	if read_ok && len(read_bytes) == len(payload) {
		match := true
		for i in 0 ..< len(payload) {
			if read_bytes[i] != payload[i] { match = false; break }
		}
		testing.expect(t, match, "raw byte contents must round-trip identically")
	}
	hot.async_free_read(api, rh)

	// 4. Verify `hot_async_exiting_play_mode` auto-sweeps an unfreed read handle with ZERO leaks
	leaked_h := hot.async_read_file(api, tmp_file)
	testing.expect(t, leaked_h != 0, "second async_read_file handle must succeed")
	engine.hot_async_exiting_play_mode()
	_, done_after, ok_after := hot.async_poll_read(api, leaked_h)
	testing.expect(t, done_after && !ok_after, "swept read handle must report done=true, ok=false after ExitingPlayMode")
}

@(test)
test_r9_post_audit_regressions :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Empty file with zero structs must return nil and leak 0 bytes on destroy
	no_structs_src := "package empty_mod\nfoo :: proc() {}\n"
	empty_reps := intel.compute_struct_layouts_from_source(no_structs_src, nil, context.allocator)
	testing.expect(t, len(empty_reps) == 0 && raw_data(empty_reps) == nil, "zero-struct file must return nil slice without leaking 8-slot backing array")
	intel.destroy_struct_layout_reports(empty_reps)

	// 2. Single-line struct sorts accurately, opening `{ // comment` is preserved, detached comments refuse rewrite, and unknown fields refuse force_sort
	single_src := "package t\nOneLine :: struct { a: bool, b: u64, c: bool }\n"
	sl_reps := intel.compute_struct_layouts_from_source(single_src, nil, context.allocator)
	defer intel.destroy_struct_layout_reports(sl_reps)
	testing.expect(t, len(sl_reps) == 1, "expected 1 report for OneLine")
	if len(sl_reps) == 1 {
		sl_ed, sl_ok := intel.build_pack_struct_fields_edit(single_src, sl_reps[0], context.temp_allocator, force_sort = true)
		testing.expect(t, sl_ok, "single-line multi-field struct must sort cleanly")
		if sl_ok {
			bp := strings.index(sl_ed, "b: u64")
			ap := strings.index(sl_ed, "a: bool")
			testing.expect(t, bp >= 0 && ap > bp, "OneLine sort must place b: u64 before a: bool")
		}
	}

	hdr_src := "package t\nHdr :: struct { // keep-me\n\ta: bool,\n\tb: u64,\n}\n"
	hdr_reps := intel.compute_struct_layouts_from_source(hdr_src, nil, context.allocator)
	defer intel.destroy_struct_layout_reports(hdr_reps)
	if len(hdr_reps) == 1 {
		he, hok := intel.build_pack_struct_fields_edit(hdr_src, hdr_reps[0], context.temp_allocator, force_sort = true)
		testing.expect(t, hok && strings.contains(he, "// keep-me"), "opening `{ // keep-me` comment must be preserved")
	}

	det_src := "package t\nDet :: struct {\n\ta: bool,\n\n\t// section header\n\n\tb: u64,\n}\n"
	det_reps := intel.compute_struct_layouts_from_source(det_src, nil, context.allocator)
	defer intel.destroy_struct_layout_reports(det_reps)
	if len(det_reps) == 1 {
		_, dok := intel.build_pack_struct_fields_edit(det_src, det_reps[0], context.temp_allocator, force_sort = true)
		testing.expect(t, !dok, "struct with detached standalone comment between fields must safely refuse rewrite instead of deleting comment")
	}

	unk_src := "package t\nUnk :: struct {\n\ta: bool,\n\text: Unknown_External_Type,\n\tb: u64,\n}\n"
	unk_reps := intel.compute_struct_layouts_from_source(unk_src, nil, context.allocator)
	defer intel.destroy_struct_layout_reports(unk_reps)
	if len(unk_reps) == 1 {
		_, uok := intel.build_pack_struct_fields_edit(unk_src, unk_reps[0], context.temp_allocator, force_sort = true)
		testing.expect(t, !uok, "struct with unknown external field must refuse even force_sort=true")
	}

	// 3. `bit_field` top-decl autocomplete must expose the rich template (NOT bare keyword) and reject control-flow `{ ` false positives
	bf_decl := "package t\nFlags :: bit_fi"
	bf_items, _ := cs.query_autocomplete_suggestions(bf_decl, len(bf_decl), nil, true, false, context.temp_allocator)
	bf_has_tmpl := false
	for it in bf_items {
		if it.label == "bit_field" && strings.contains(it.insert_text, "${1:u8}") {
			bf_has_tmpl = true
		}
	}
	testing.expect(t, bf_has_tmpl, "`bit_field` completion must carry rich `${1:u8}` tabstop template, never shadowed by bare keyword")

	false_pos_cases := [?]string{
		"package t\nBob :: struct { hp: i32 }\nf :: proc(ok: bool) { if ok { ",
		"package t\nBob :: struct { hp: i32 }\nf :: proc(items: []int) { for x in items { ",
		"package t\nFoo :: struct #packed { ",
		"package t\nBob :: struct { hp: i32 }\nmake_bob :: proc() -> Bob { ",
	}
	for fp in false_pos_cases {
		fp_items, _ := cs.query_autocomplete_suggestions(fp, len(fp), nil, false, false, context.temp_allocator)
		testing.expectf(t, len(fp_items) == 0, "must NOT trigger struct-literal popup in %q (got %d items)", fp, len(fp_items))
	}

	// 4. `vg_struct_layout` resolves `VG_Bit_Field_Decl` members for Blueprint Break/Make nodes
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	bf_decl_g := engine.VG_Bit_Field_Decl{
		name         = strings.clone("Mask8"),
		backing_type = strings.clone("u8"),
	}
	append(&bf_decl_g.fields, engine.VG_Bit_Field_Member{name = strings.clone("active"), type_name = strings.clone("bool"), bit_width = 1})
	append(&bf_decl_g.fields, engine.VG_Bit_Field_Member{name = strings.clone("mode"), type_name = strings.clone("u8"), bit_width = 3})
	append(&g.bit_fields, bf_decl_g)
	bf_lay, bf_sz, _ := engine.vg_struct_layout(&g, "Mask8", context.temp_allocator)
	testing.expect(t, len(bf_lay) == 2 && bf_sz == 1 && bf_lay[0].pin_type == .Bool && bf_lay[1].pin_type == .U8,
		"vg_struct_layout must resolve bit_field members with exact pin types")

	// 5. `water_surface_add_ripple` rejects NaN & zero-scale singular entity matrices safely
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)
	root := engine.Transform_Handle(tc.scene.root.handle)
	wh := engine.transform_new("GuardWater", root)
	_, wraw := engine.transform_add_comp(wh, .WaterSurface)
	ws := cast(^engine.WaterSurface)wraw
	ws.size = {10, 10}
	testing.expect(t, !engine.water_surface_add_ripple(wh, {math.nan_f32(), 0, 0}, 0.1), "NaN world pos must be rejected")
	testing.expect(t, !engine.water_surface_add_ripple(wh, {0, 0, 0}, math.nan_f32()), "NaN strength must be rejected")
	if wt := engine.pool_get(&tc.world.transforms, engine.Handle(wh)); wt != nil {
		wt.scale = {0, 1, 1}
	}
	testing.expect(t, !engine.water_surface_add_ripple(wh, {0, 0, 0}, 0.1), "zero-scale singular transform must be rejected")
}
