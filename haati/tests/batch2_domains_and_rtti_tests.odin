package tests

// =============================================================================
// Batch 2 Regression Suite:
//   - 7 New L0 Gameplay Domain Facades (`scene`, `save`, `cam`, `ui`, `anim`, `ai`, `dbg`)
//   - Physics Zero-Overhead Axis Restraints (`phys.set_axis_locks` / `get_axis_locks`)
//   - Zero-Hardcoding Universal RTTI Component & Field Access (`hot.has_component`,
//     `hot.get_comp_*`, `hot.set_comp_*`, `component_list_registered_names`, `component_list_field_names`)
//   - Live Tier-1 Blueprint `.Call_Proc` Evaluation for Generic Component Access & Domains
//   - Sync Input Polling & Runtime Key Remap (`hot.rebind_action_key`)
// =============================================================================

import "core:math/linalg"
import "core:strings"
import "core:testing"

import engine "haati:engine"
import anim_api "haati:engine/anim"
import cam_api "haati:engine/cam"
import hot "haati:engine/hot_api"
import phys_api "haati:engine/phys"
import save_api "haati:engine/save"
import scene_api "haati:engine/scene"
import ui_api "haati:engine/ui"
import haati_ui "haati:packages/haati_ui"
import physics3d "haati:packages/physics3d"
import seq "haati:packages/sequencer"
import text_pkg "haati:packages/text"

@(test)
test_batch2_save_slot_binary_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	defer engine.script_save_shutdown()

	api := engine.hot_cartridge_api()
	testing.expect(t, api != nil, "hot_cartridge_api must be initialized")
	context = hot.make_script_context(api)

	slot := "_haati_batch2_test_slot"
	_ = save_api.delete_slot(slot)
	defer _ = save_api.delete_slot(slot)

	testing.expect(t, save_api.begin_slot(slot), "begin_slot must succeed for a fresh slot")
	save_api.set_int("score", 42069)
	save_api.set_f32("health", 87.5)
	save_api.set_bool("boss_dead", true)
	save_api.set_vec3("checkpoint", {12.5, 3.0, -7.25})
	save_api.set_string("player_name", "TestPlayer")
	testing.expect(t, save_api.has_key("score"), "has_key must see staged keys")
	testing.expect(t, save_api.commit_slot(slot), "commit_slot must write atomic HSVG0001 file")
	testing.expect(t, save_api.has_slot(slot), "has_slot must detect committed slot on disk")

	// Destroy in-memory save and reload cleanly from disk
	engine.script_save_shutdown()
	testing.expect(t, !save_api.has_key("score"), "after shutdown RAM save must be cleared")
	testing.expect(t, save_api.begin_slot(slot), "begin_slot must load committed binary slot")
	testing.expect_value(t, save_api.get_int("score", -1), i64(42069))
	testing.expect(t, abs(save_api.get_f32("health", 0) - 87.5) < 1e-4, "f32 roundtrip must match")
	testing.expect_value(t, save_api.get_bool("boss_dead", false), true)
	cp := save_api.get_vec3("checkpoint", {})
	testing.expect(t, linalg.distance(cp, [3]f32{12.5, 3.0, -7.25}) < 1e-4, "vec3 roundtrip must match")
	name_buf: [64]u8
	testing.expect_value(t, save_api.get_string("player_name", name_buf[:], ""), "TestPlayer")
	testing.expect_value(t, save_api.get_int("missing_key", 99), i64(99))
}

@(test)
test_batch2_scene_cam_ui_anim_and_axis_locks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)
	defer physics3d.physics_shutdown()

	root := engine.Transform_Handle(tc.scene.root.handle)
	api := engine.hot_cartridge_api()

	// 1. Scene helpers: find_by_name, set_parent, set_world_pos, set_active
	parent_h := engine.transform_new("Batch2_Parent", root)
	child_h  := engine.transform_new("Batch2_Child", root)
	parent_e := engine.transform_to_hot_entity(parent_h)
	child_e  := engine.transform_to_hot_entity(child_h)

	{
		sc := context; sc.user_ptr = api; context = sc
		found := scene_api.find_by_name("Batch2_Child")
		testing.expect_value(t, found, child_e)

		scene_api.set_world_pos(parent_e, {10, 0, 0})
		scene_api.set_world_pos(child_e, {15, 2, 0})
		testing.expect(t, scene_api.set_parent(child_e, parent_e), "scene.set_parent must succeed")
	}
	testing.expect(t, linalg.distance(engine.transform_world_position(child_h), [3]f32{15, 2, 0}) < 1e-3,
		"scene.set_parent must preserve world position")

	{
		sc := context; sc.user_ptr = api; context = sc
		scene_api.set_active(child_e, false)
	}
	testing.expect(t, !engine.transform_active_in_hierarchy(child_h), "scene.set_active(false) must deactivate entity")
	{
		sc := context; sc.user_ptr = api; context = sc
		scene_api.set_active(child_e, true)
	}

	// 2. Camera helpers: active, set_active, fov, shake decay, screen_to_world_ray & world_to_screen
	cam_h := engine.transform_new("Batch2_Cam", root)
	cam_e := engine.transform_to_hot_entity(cam_h)
	engine.transform_set_world_position(cam_h, {0, 2, 5})
	_, cam_raw := engine.transform_add_comp(cam_h, .Camera)
	cam_c := cast(^engine.Camera)cam_raw
	cam_c.fov = 60.0
	cam_c.enabled = true

	{
		sc := context; sc.user_ptr = api; context = sc
		testing.expect(t, cam_api.set_active(cam_e), "cam.set_active must succeed on Camera entity")
		testing.expect_value(t, cam_api.active(), cam_e)
		cam_api.set_fov(cam_e, 78.5)
		testing.expect(t, abs(cam_api.get_fov(cam_e) - 78.5) < 1e-3, "cam.get_fov must match cam.set_fov")
		cam_api.add_shake(0.8, 0.5)
	}

	engine.begin_frame_time(0.05)
	shk := engine.camera_current_shake_offset()
	testing.expect(t, linalg.length(shk) > 1e-4, "cam.add_shake must produce non-zero shake offset")
	engine.begin_frame_time(1.0)
	testing.expect(t, linalg.length(engine.camera_current_shake_offset()) == 0, "camera shake must decay to zero")

	{
		vp := engine.canvas_game_viewport()
		if vp.x <= 0 || vp.y <= 0 do vp = {1280, 720}
		sc := context; sc.user_ptr = api; context = sc
		ro, rd, rok := cam_api.screen_to_world_ray(vp * 0.5)
		testing.expectf(t, rok && linalg.length(rd) > 0.99 && rd.z < -0.99 && linalg.distance(ro, [3]f32{0, 2, 5}) <= max(cam_c.near_clip, 0.3) + 0.05,
			"cam.screen_to_world_ray must produce normalized forward ray from camera near plane (ro=%v rd=%v)", ro, rd)
		scr, vis := cam_api.world_to_screen({0, 2, 0})
		testing.expect(t, vis && scr.x > 0 && scr.y > 0, "cam.world_to_screen must project point in front of camera")
	}

	// 3. UI helpers: set_text, set_color, set_fill
	ui_h := engine.transform_new("Batch2_HUD_Bar", root)
	ui_e := engine.transform_to_hot_entity(ui_h)
	_, img_raw := engine.transform_add_comp(ui_h, .Image)
	img := cast(^haati_ui.Image)img_raw
	{
		sc := context; sc.user_ptr = api; context = sc
		ui_api.set_fill(ui_e, 0.42)
		ui_api.set_color(ui_e, {0.2, 0.9, 0.3, 1.0})
	}
	testing.expect_value(t, img.image_type, haati_ui.Image_Type.Filled)
	testing.expect(t, abs(img.fill_amount - 0.42) < 1e-4, "ui.set_fill must set Image.fill_amount")
	testing.expect(t, abs(img.color.y - 0.9) < 1e-4, "ui.set_color must tint any registered Graphic")

	txt_h := engine.transform_new("Batch2_HUD_Label", root)
	txt_e := engine.transform_to_hot_entity(txt_h)
	_, txt_raw := engine.transform_add_comp(txt_h, .Text)
	txt := cast(^text_pkg.Text)txt_raw
	{
		sc := context; sc.user_ptr = api; context = sc
		ui_api.set_text(txt_e, "HP: 42 / 100")
	}
	testing.expect_value(t, txt.text, "HP: 42 / 100")

	// 4. Sequencer helpers via `anim.play_sequence` / `anim.stop_sequence`
	seq_h := engine.transform_new("Batch2_Director", root)
	seq_e := engine.transform_to_hot_entity(seq_h)
	_, dir_raw := engine.transform_add_comp(seq_h, .PlayableDirector)
	dir := cast(^seq.PlayableDirector)dir_raw
	dir.manual_start = true
	{
		sc := context; sc.user_ptr = api; context = sc
		testing.expect(t, anim_api.play_sequence(seq_e), "anim.play_sequence must start PlayableDirector")
	}
	testing.expect(t, dir.playing, "PlayableDirector.playing must be true")
	{
		sc := context; sc.user_ptr = api; context = sc
		anim_api.stop_sequence(seq_e)
	}
	testing.expect(t, !dir.playing, "anim.stop_sequence must stop PlayableDirector")

	// 5. Physics zero-overhead Axis Locks (`phys.set_axis_locks` / `get_axis_locks`)
	rb_h := engine.transform_new("Batch2_Capsule", root)
	rb_e := engine.transform_to_hot_entity(rb_h)
	_, rb_raw := engine.transform_add_comp(rb_h, .Rigidbody)
	rb := cast(^physics3d.Rigidbody)rb_raw
	_, cc_raw := engine.transform_add_comp(rb_h, .CapsuleCollider)
	cc := cast(^physics3d.CapsuleCollider)cc_raw
	cc.radius = 0.35
	cc.height = 1.8

	{
		sc := context; sc.user_ptr = api; context = sc
		phys_api.set_axis_locks(rb_e, phys_api.LOCKS_UPRIGHT_CAPSULE)
		testing.expect_value(t, phys_api.get_axis_locks(rb_e), phys_api.LOCKS_UPRIGHT_CAPSULE)
	}
	testing.expect(t, rb.freeze_rotation == {true, false, true} && rb.freeze_position == {false, false, false},
		"LOCKS_UPRIGHT_CAPSULE must freeze Pitch (X) and Roll (Z) while keeping Yaw (Y) and XYZ translation free")

	{
		sc := context; sc.user_ptr = api; context = sc
		phys_api.set_axis_locks(rb_e, {}) // Rolling physics ball mode: all 6 DOFs unlocked
		testing.expect_value(t, phys_api.get_axis_locks(rb_e), phys_api.Axis_Locks{})
	}
	testing.expect(t, rb.freeze_rotation == {false, false, false} && rb.freeze_position == {false, false, false},
		"empty Axis_Locks must unlock all 6 DOFs for rolling physics balls")
}

@(test)
test_batch2_zero_hardcoding_rtti_component_access_and_bp_vm :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)
	defer physics3d.physics_shutdown()

	root := engine.Transform_Handle(tc.scene.root.handle)
	api := engine.hot_cartridge_api()

	// 1. Dynamic RTTI component & field discovery (drives Blueprint Studio Combo pickers with ZERO hardcoding!)
	comp_names := engine.component_list_registered_names(context.temp_allocator)
	has_tr, has_rb, has_lt := false, false, false
	for cn in comp_names {
		if cn == "Transform" do has_tr = true
		if cn == "Rigidbody" do has_rb = true
		if cn == "Light"     do has_lt = true
	}
	testing.expect(t, has_tr && has_rb && has_lt, "component_list_registered_names must list Transform, Rigidbody, Light dynamically")

	rb_fields := engine.component_list_field_names("Rigidbody", context.temp_allocator)
	has_grav_scale, has_use_grav := false, false
	for fn in rb_fields {
		if fn == "gravity_scale" do has_grav_scale = true
		if fn == "use_gravity"   do has_use_grav = true
	}
	testing.expect(t, has_grav_scale && has_use_grav, "component_list_field_names('Rigidbody') must reflect gravity_scale & use_gravity")

	// 2. Direct C-ABI `hot.has_component` / `hot.get_comp_*` / `hot.set_comp_*` on Rigidbody, Light, Transform
	ent_h := engine.transform_new("Batch2_DynamicEntity", root)
	ent_e := engine.transform_to_hot_entity(ent_h)
	_, rb_raw := engine.transform_add_comp(ent_h, .Rigidbody)
	rb := cast(^physics3d.Rigidbody)rb_raw
	rb.gravity_scale = 1.0
	rb.use_gravity = true
	_, lt_raw := engine.transform_add_comp(ent_h, .Light)
	lt := cast(^engine.Light)lt_raw
	lt.intensity = 2.0
	lt.color = {1, 1, 1, 1}

	{
		sc := context; sc.user_ptr = api; context = sc
		testing.expect(t, hot.has_component(ent_e, "Rigidbody"), "has_component('Rigidbody') must be true")
		testing.expect(t, hot.has_component(ent_e, "Light"), "has_component('Light') must be true")
		testing.expect(t, !hot.has_component(ent_e, "Camera"), "has_component('Camera') must be false")

		testing.expect(t, hot.set_comp_f32(ent_e, "Rigidbody", "gravity_scale", 2.75), "set_comp_f32 on Rigidbody.gravity_scale must succeed")
		gs, gs_ok := hot.get_comp_f32(ent_e, "Rigidbody", "gravity_scale")
		testing.expect(t, gs_ok && abs(gs - 2.75) < 1e-4 && abs(rb.gravity_scale - 2.75) < 1e-4,
			"get_comp_f32 must match live Rigidbody.gravity_scale")

		testing.expect(t, hot.set_comp_bool(ent_e, "Rigidbody", "use_gravity", false), "set_comp_bool must succeed")
		ug, ug_ok := hot.get_comp_bool(ent_e, "Rigidbody", "use_gravity")
		testing.expect(t, ug_ok && !ug && !rb.use_gravity, "get_comp_bool must match live Rigidbody.use_gravity")

		testing.expect(t, hot.set_comp_vec4(ent_e, "Light", "color", {0.25, 0.5, 1.0, 1.0}), "set_comp_vec4 on Light.color must succeed")
		lc, lc_ok := hot.get_comp_vec4(ent_e, "Light", "color")
		testing.expect(t, lc_ok && linalg.distance(lc, [4]f32{0.25, 0.5, 1.0, 1.0}) < 1e-4, "get_comp_vec4 must match Light.color")

		testing.expect(t, hot.set_comp_vec3(ent_e, "Transform", "position", {3, 4, 5}), "set_comp_vec3 on Transform.position must succeed")
		tp, tp_ok := hot.get_comp_vec3(ent_e, "Transform", "position")
		testing.expect(t, tp_ok && linalg.distance(tp, [3]f32{3, 4, 5}) < 1e-4, "get_comp_vec3 must match Transform.position")
	}

	// 3. Live Blueprint Tier-1 VM `.Call_Proc` execution for `hot.set_comp_f32`!
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	ev := engine.VG_Node{uid = 1, kind = .Event_Tick, enabled = true}
	append(&ev.outputs, engine.VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
	append(&g.nodes, ev)

	call_n := engine.VG_Node{
		uid               = 2,
		kind              = .Call_Proc,
		enabled           = true,
		call_import_path  = strings.clone("haati:engine/hot_api"),
		call_import_alias = strings.clone("hot"),
		hot_proc_target   = strings.clone("set_comp_f32"),
	}
	append(&call_n.inputs, engine.VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
	append(&call_n.inputs, engine.VG_Pin_Def{name = strings.clone("target"), pin_type = .Entity})
	append(&call_n.inputs, engine.VG_Pin_Def{name = strings.clone("comp_name"), pin_type = .String, default_str = strings.clone("Light")})
	append(&call_n.inputs, engine.VG_Pin_Def{name = strings.clone("field_name"), pin_type = .String, default_str = strings.clone("intensity")})
	append(&call_n.inputs, engine.VG_Pin_Def{name = strings.clone("val"), pin_type = .Float, default_f32 = 9.5})
	append(&call_n.outputs, engine.VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
	append(&call_n.outputs, engine.VG_Pin_Def{name = strings.clone("ok"), pin_type = .Bool})
	append(&g.nodes, call_n)
	append(&g.wires, engine.VG_Wire{from_uid = 1, from_pin = 0, to_uid = 2, to_pin = 0})

	bb: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb)
	engine.vg_eval_graph_live(&g, &bb, ent_h, 1.0 / 60.0)
	testing.expect(t, abs(lt.intensity - 9.5) < 1e-4, "Blueprint Tier-1 .Call_Proc hot.set_comp_f32 must mutate Light.intensity live")

	// 4. Sync input runtime key remap smoke test
	{
		defer engine.input_action_reset_defaults(persist = false)
		sc := context; sc.user_ptr = api; context = sc
		testing.expect(t, hot.rebind_action_key("Jump", 8), "hot.rebind_action_key must succeed for known action 'Jump'")
		testing.expect(t, !hot.rebind_action_key("NonExistent_Action_XYZ", 8), "hot.rebind_action_key must return false for unknown action")
	}
}
