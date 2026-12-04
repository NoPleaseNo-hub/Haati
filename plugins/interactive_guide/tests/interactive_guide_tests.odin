package interactive_guide_tests

// =============================================================================
// Interactive Beginner Builder Guide & Zero-Code Character Workflow Tests
// =============================================================================
// 1. Glossary & rich-text link integrity (`{term:id|...}`, `Heap`, `CSG`, `SDF`/`FSD`)
// 2. 3-tier nested search isolation + cross-scope rescue + step filter
// 3. End-to-end DIY Character Controller using atomic Visual Script nodes +
//    `-Z` forward check + sibling collider self-trap immunity + live scene audit

import "core:math/linalg"
import "core:strings"
import "core:testing"
import "haati:engine"
import common "haati:tests/common"
import ig "haati:packages/interactive_guide"
import physics3d "haati:packages/physics3d"

@(test)
test_interactive_guide_glossary_and_rich_text_integrity :: proc(t: ^testing.T) {
	// Verify key beginner & engine acronyms/jargon exist and resolve cleanly
	for req_id in ([?]string{"heap", "stack", "csg", "sdf", "ecs", "entity", "component", "pawn", "arena", "input", "character_controller", "forward", "bodin", "ui_canvas", "savegame"}) {
		gt, ok := ig.guide_find_term_by_id(req_id)
		testing.expectf(t, ok && gt.plain_english != "", "glossary missing or empty for %q", req_id)
	}

	// Verify typo alias `fsd` finds `sdf` (Signed Distance Field)
	fsd_hits := ig.guide_search_glossary("fsd", -1, context.temp_allocator)
	testing.expect(t, len(fsd_hits) > 0, "searching 'fsd' should surface SDF term")
	if len(fsd_hits) > 0 {
		testing.expect_value(t, ig.GLOSSARY_TERMS[fsd_hits[0]].id, "sdf")
	}

	heap_hits := ig.guide_search_glossary("heap", -1, context.temp_allocator)
	testing.expect(t, len(heap_hits) > 0 && ig.GLOSSARY_TERMS[heap_hits[0]].id == "heap", "searching 'heap' should rank Heap first")

	// Audit EVERY {term:id|...} markup tag across all lessons so zero dangling hover links exist
	_assert_tags_valid :: proc(t: ^testing.T, label, text: string) {
		segs := ig.guide_tokenize_rich_text(text, context.temp_allocator)
		for seg in segs {
			if seg.term_id != "" {
				_, ok := ig.guide_find_term_by_id(seg.term_id)
				testing.expectf(t, ok, "broken term:%s link inside %s", seg.term_id, label)
			}
		}
	}

	for l, li in ig.GUIDE_LESSONS {
		_assert_tags_valid(t, l.title, l.overview)
		_assert_tags_valid(t, l.title, l.tip)
		for st, si in l.steps {
			_assert_tags_valid(t, l.title, st.title)
			_assert_tags_valid(t, l.title, st.detail)
			_assert_tags_valid(t, l.title, st.action_hint)
			_ = si
		}
		_ = li
	}
}

@(test)
test_interactive_guide_nested_search_and_cross_scope :: proc(t: ^testing.T) {
	// Tier 1: Outer search bar routes high-level intents to the right search area
	char_scopes := ig.guide_search_scopes("character", context.temp_allocator)
	testing.expect(t, len(char_scopes) > 0 && char_scopes[0] == .Character_DIY, "outer search 'character' should prioritize .Character_DIY")

	app_scopes := ig.guide_search_scopes("program button", context.temp_allocator)
	found_app := false
	for sid in app_scopes {
		if sid == .Any_Program do found_app = true
	}
	testing.expect(t, found_app, "outer search 'program button' should include .Any_Program")

	// Tier 2: Inner scoped search stays isolated to the active scope
	jump_lessons := ig.guide_search_lessons_in_scope(.Character_DIY, "jump", "", context.temp_allocator)
	testing.expect(t, len(jump_lessons) > 0, "inner search 'jump' inside .Character_DIY must match jump lessons")
	for li in jump_lessons {
		testing.expect(t, ig.GUIDE_LESSONS[li].scope == .Character_DIY, "inner scoped search must not leak other scopes")
	}

	// Subtag narrowing within a scope
	look_lessons := ig.guide_search_lessons_in_scope(.Character_DIY, "", "Look", context.temp_allocator)
	testing.expect(t, len(look_lessons) == 1 && ig.GUIDE_LESSONS[look_lessons[0]].subtag == "Look", "subtag 'Look' should isolate mouse-look lesson")

	// Cross-scope rescue helper detects matches in other scopes when current scope has 0 hits
	wrong_scope_hits := ig.guide_search_lessons_in_scope(.Any_Program, "csg", "", context.temp_allocator)
	testing.expect_value(t, len(wrong_scope_hits), 0)
	best_s, best_cnt, total_other := ig.guide_count_cross_scope_matches(.Any_Program, "csg")
	testing.expect(t, best_cnt > 0 && total_other > 0 && (best_s == .Glossary || best_s == .Worlds_CSG_SDF), "cross-scope helper should locate CSG matches")

	// Tier 3: Step-level filter inside an open lesson
	step_matched := 0
	for st in ig.GUIDE_LESSONS[look_lessons[0]].steps {
		if ig.guide_step_matches_filter(st, "Pitch") do step_matched += 1
	}
	testing.expect(t, step_matched >= 1, "Tier 3 filter 'Pitch' should match mouse look step")

	// Architecture-aligned lessons: Separate Pawns, Spawnable Scenes + Arena, Safe vs Unsafe component lookup
	body_pawn_hits := ig.guide_search_lessons_in_scope(.Character_DIY, "BodyPawn", "", context.temp_allocator)
	cam_pawn_hits  := ig.guide_search_lessons_in_scope(.Character_DIY, "CameraPawn", "", context.temp_allocator)
	testing.expect(t, len(body_pawn_hits) > 0 && len(cam_pawn_hits) > 0, ".Character_DIY must cover separate BodyPawn & CameraPawn lessons")

	arena_hits := ig.guide_search_lessons_in_scope(.Start_Zero, "arena", "", context.temp_allocator)
	proj_hits  := ig.guide_search_lessons_in_scope(.Start_Zero, "projectile", "", context.temp_allocator)
	testing.expect(t, len(arena_hits) > 0 && len(proj_hits) > 0, ".Start_Zero must cover spawnable Scenes (projectiles/guns/chunks) + core:mem Arena")

	pool_hits   := ig.guide_search_lessons_in_scope(.Scripting, "pool_get", "", context.temp_allocator)
	unsafe_hits := ig.guide_search_lessons_in_scope(.Scripting, "unsafe", "", context.temp_allocator)
	testing.expect(t, len(pool_hits) > 0 && len(unsafe_hits) > 0, ".Scripting must cover Safe (if check) vs Unsafe attached component lookup")
}

@(test)
test_zero_code_diy_character_controller_end_to_end :: proc(t: ^testing.T) {
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer common.teardown(tc)

	// 1. Static solid floor
	floor := engine.transform_new("Floor")
	engine.transform_set_world_position(floor, {0, -0.5, 0})
	_, fcol_ptr := engine.transform_add_comp(floor, .BoxCollider)
	fcol := cast(^physics3d.BoxCollider)fcol_ptr
	fcol.enabled = true
	fcol.size = {20, 1, 20}

	// 2. Bare Player with CharacterController3D + Child PlayerCamera + accidental sibling solid CapsuleCollider
	//    to verify self-collider suppression AND Live Scene Audit detection!
	player := engine.transform_new("Player")
	engine.transform_set_world_position(player, {0, 1.0, 0})
	_, cc_ptr := engine.transform_add_comp(player, .CharacterController3D)
	cc := cast(^physics3d.CharacterController3D)cc_ptr
	cc.enabled = true

	_, dup_col_ptr := engine.transform_add_comp(player, .CapsuleCollider)
	dup_col := cast(^physics3d.CapsuleCollider)dup_col_ptr
	dup_col.enabled = true
	dup_col.radius = 0.35
	dup_col.height = 1.8

	cam_h := engine.transform_new("PlayerCamera", player)
	engine.transform_set_local_position(cam_h, {0, 0.7, 0})
	_, cam_ptr := engine.transform_add_comp(cam_h, .Camera)
	(cast(^engine.Camera)cam_ptr).enabled = true

	// 3. Verify Forward convention is -Z across Engine_Hot_API
	api := engine.hot_cartridge_api()
	fwd0 := api.get_forward(engine.transform_to_hot_entity(player))
	testing.expect(t, linalg.distance(fwd0, [3]f32{0, 0, -1}) < 1e-4, "get_forward must align with Camera -Z convention")

	// 4. Verify Live Scene Audit sees ground, camera, character, and flags the extra solid collider
	rep := ig.guide_audit_active_scene(context.temp_allocator)
	testing.expect(t, rep.camera_count == 1 && rep.ground_count == 1 && rep.char_count == 1, "audit counts mismatch")
	testing.expect(t, rep.warn_count >= 1, "audit should warn about extra solid collider on CharacterController3D")

	// 5. Drop Player onto the floor via physics steps & build a zero-code DIY Visual Graph
	for _ in 0 ..< 15 {
		physics3d.physics_step(1.0 / 60.0)
	}
	testing.expect(t, !physics3d.is_body_valid(dup_col.static_body), "non-trigger sibling collider on CharacterController3D must not spawn blocking static body")

	g: engine.Visual_Graph
	g.name = strings.clone("diy_cc_e2e")
	defer engine.vg_destroy_graph(&g)

	// Sub-flow A (Event_Init): Set_Transform_Euler(0, 90, 0) -> Character_Move(axes.Forward * 4.0)
	n_init := engine.vg_add_node(&g, .Event_Init, {0, 0})
	n_eul  := engine.vg_add_node(&g, .Set_Transform_Euler, {180, 0})
	if eul_n := engine.vg_find_node(&g, n_eul); eul_n != nil {
		eul_n.inputs[3].default_f32 = 90.0 // yaw = +90 deg -> forward (-Z) rotates to (-1, 0, 0)
	}
	n_axes  := engine.vg_add_node(&g, .Get_Transform_Axes, {180, 120})
	n_scale := engine.vg_add_node(&g, .Vec3_Scale_Add, {340, 120})
	if sn := engine.vg_find_node(&g, n_scale); sn != nil {
		sn.inputs[0].default_vec3 = {0, 0, 0}
		sn.inputs[2].default_f32  = 4.0
	}
	n_move := engine.vg_add_node(&g, .Character_Move, {520, 0})
	append(&g.wires,
		engine.VG_Wire{from_uid = n_init,  from_pin = 0, to_uid = n_eul,   to_pin = 0},
		engine.VG_Wire{from_uid = n_eul,   from_pin = 0, to_uid = n_move,  to_pin = 0},
		engine.VG_Wire{from_uid = n_axes,  from_pin = 0, to_uid = n_scale, to_pin = 1},
		engine.VG_Wire{from_uid = n_scale, from_pin = 0, to_uid = n_move,  to_pin = 2},
	)

	// Sub-flow B (Custom_Proc On_TestJump): Character_Get_State -> Branch_If -> Character_Jump(7.5)
	n_proc   := engine.vg_add_node(&g, .Custom_Proc_Entry, {0, 260}, "On_TestJump")
	n_state  := engine.vg_add_node(&g, .Character_Get_State, {0, 380})
	n_branch := engine.vg_add_node(&g, .Branch_If, {200, 260})
	n_jump   := engine.vg_add_node(&g, .Character_Jump, {380, 260})
	if jn := engine.vg_find_node(&g, n_jump); jn != nil {
		jn.inputs[2].default_f32 = 7.5
	}
	append(&g.wires,
		engine.VG_Wire{from_uid = n_proc,   from_pin = 1, to_uid = n_branch, to_pin = 0},
		engine.VG_Wire{from_uid = n_state,  from_pin = 0, to_uid = n_branch, to_pin = 1},
		engine.VG_Wire{from_uid = n_branch, from_pin = 0, to_uid = n_jump,   to_pin = 0},
	)

	defer engine.visual_script_destroy_entity_state(player)
	_ = engine.visual_script_get_entity_var_ptr(player, 0)
	bb := engine.visual_script_get_entity_bb(player)
	engine.vg_sync_blackboard(&g, bb)

	// Run Init flow: rotates +90 deg Yaw and sets move velocity along rotated Forward (-X)
	p_before := engine.transform_world_position(player)
	engine.vg_eval_event_live(&g, bb, player, 1.0 / 60.0, .Event_Init)

	pe := engine.transform_to_hot_entity(player)
	fwd_rot := api.get_forward(pe)
	eul_rot := api.get_local_euler(pe)
	testing.expectf(t, linalg.distance(fwd_rot, [3]f32{-1, 0, 0}) < 1e-3, "yaw +90 deg should rotate -Z forward to {-1,0,0}, got %v", fwd_rot)
	testing.expectf(t, abs(eul_rot.y - 90.0) < 0.1, "get_local_euler Yaw should be ~90 deg, got %.2f", eul_rot.y)

	for _ in 0 ..< 10 {
		physics3d.physics_step(1.0 / 60.0)
	}
	p_moved := engine.transform_world_position(player)
	testing.expectf(t, p_before.x - p_moved.x > 0.35, "Character_Move along rotated Forward should move Player toward -X, delta=%.3f", p_before.x - p_moved.x)
	vel_s, gn_s: [3]f32
	grounded_s := api.character_get_state(pe, &vel_s, &gn_s)
	testing.expect(t, grounded_s && cc.is_grounded, "Player should remain grounded after horizontal floor walk")

	// Run Jump procedure while grounded -> should succeed!
	engine.vg_eval_from_entry_uid(&g, bb, player, 1.0 / 60.0, n_proc)
	jumped_slot, j_ok := engine.visual_script_get_live_pin_value(player, n_jump, 1)
	testing.expect(t, j_ok && jumped_slot.val_bool, "Character_Jump should succeed when grounded")

	for _ in 0 ..< 6 {
		physics3d.physics_step(1.0 / 60.0)
	}
	p_air := engine.transform_world_position(player)
	testing.expectf(t, p_air.y - p_moved.y > 0.25, "Character_Jump should lift Player vertically, delta=%.3f", p_air.y - p_moved.y)
	testing.expect(t, !cc.is_grounded, "Player should now be airborne")

	// Second jump mid-air must NOT trigger!
	testing.expect(t, !api.character_jump(pe, 7.5), "mid-air character_jump must return false")
}
