package tests

// =============================================================================
// Round-6 Track B End-to-End Integration Tests:
//   1. Rich zero-alloc `Physics_Hit_Event` (point, normal, rel_velocity, impulse)
//   2. Sleep-safe `Physics_Overlap_Event` (enter, sleep inside trigger w/ 0 phantom exits, exit)
//   3. Fixed-to-Update multi-substep accumulation & >60 FPS stale-event flush
//   4. CSG `Collision_Only` & `Trigger_Volume` (0 render mesh, analytic/convex physics, real hits/overlaps)
//   5. Odin-idiomatic Entity A <-> Entity B comms:
//      `hot.try_state` (zero-alloc on walls), inline `Gameplay_Tag_Set`, `core.Event_Bus($T)`,
//      cross-entity delegate subscription + destroy auto-eviction, `hot.bind_on_hit` / `bind_on_overlap`,
//      `hot.physics_overlap_sphere_all`, and Blueprint `Event_On_Hit` / `Event_On_Overlap_Enter` / `Exit`
//      in both the live VM and Clean `.odin` V2 transpiler.
// =============================================================================

import "core:strings"
import "core:testing"
import "core:time"

import engine "haati:engine"
import core "haati:engine/core"
import hot "haati:engine/hot_api"
import "haati:engine/dbg"
import "haati:engine/phys"
import cs "haati:editor/code_studio"
import insp "haati:editor/inspector"
import vs "haati:editor/visual_script"
import cad_csg "haati:packages/cad_csg"
import p3d "haati:packages/physics3d"

@(private = "file")
_B2_Test_Health :: struct {
	hp:     f32,
	max_hp: f32,
	team:   u8,
}

@(private = "file")
_B2_Damage_Event :: struct {
	source: engine.Transform_Handle,
	target: engine.Transform_Handle,
	amount: f32,
}

@(private = "file")
_b2_cb_log: struct {
	hit_calls:        int,
	last_hit_other:   hot.Hot_Entity,
	last_hit_impulse: f32,
	last_hit_normal:  [3]f32,
	overlap_enters:   int,
	overlap_exits:    int,
	last_ov_other:    hot.Hot_Entity,
	delegate_calls:   int,
	delegate_self:    hot.Hot_Entity,
	delegate_sender:  hot.Hot_Entity,
	delegate_payload: f32,
}

@(private = "file")
_b2_on_hit_proc :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, frame: ^hot.Hot_Call_Frame) {
	_ = api; _ = self; _ = dt
	if frame == nil || frame.input_count < 4 do return
	_b2_cb_log.hit_calls += 1
	_b2_cb_log.last_hit_other = frame.inputs[0].val_ent
	_b2_cb_log.last_hit_normal = frame.inputs[2].val_vec3
	_b2_cb_log.last_hit_impulse = frame.inputs[3].val_f32
}

@(private = "file")
_b2_on_overlap_proc :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, frame: ^hot.Hot_Call_Frame) {
	_ = api; _ = self; _ = dt
	if frame == nil || frame.input_count < 2 do return
	_b2_cb_log.last_ov_other = frame.inputs[0].val_ent
	if frame.inputs[1].val_bool {
		_b2_cb_log.overlap_enters += 1
	} else {
		_b2_cb_log.overlap_exits += 1
	}
}

@(private = "file")
_b2_on_delegate_proc :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, frame: ^hot.Hot_Call_Frame) {
	_ = api; _ = dt
	_b2_cb_log.delegate_calls += 1
	_b2_cb_log.delegate_self = self
	if frame != nil {
		if frame.input_count >= 1 do _b2_cb_log.delegate_payload = frame.inputs[0].val_f32
		if frame.input_count >= 4 do _b2_cb_log.delegate_sender = frame.inputs[3].val_ent
	}
}

@(test)
test_r6_b1_rich_hit_event_and_sleep_safe_trigger_overlap :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)
	defer p3d.physics_shutdown()

	root := engine.Transform_Handle(tc.scene.root.handle)

	// Static floor at y = 0 (top face at y = 0.5)
	floor_h := engine.transform_new("Floor", root)
	engine.transform_set_world_position(floor_h, {0, 0, 0})
	_, fbc_raw := engine.transform_add_comp(floor_h, .BoxCollider)
	fbc := cast(^p3d.BoxCollider)fbc_raw
	fbc.size = {20, 1, 20}

	// Static trigger box spanning y = [0.5, 4.5]
	trig_h := engine.transform_new("TriggerZone", root)
	engine.transform_set_world_position(trig_h, {0, 2.5, 0})
	_, tbc_raw := engine.transform_add_comp(trig_h, .BoxCollider)
	tbc := cast(^p3d.BoxCollider)tbc_raw
	tbc.size = {6, 4, 6}
	tbc.is_trigger = true

	// Dynamic crate dropped from y = 2.0 inside the trigger, landing on floor at y = 1.0
	crate_h := engine.transform_new("Crate", root)
	engine.transform_set_world_position(crate_h, {0, 2.0, 0})
	_, crb_raw := engine.transform_add_comp(crate_h, .Rigidbody)
	crb := cast(^p3d.Rigidbody)crb_raw
	crb.use_gravity = true
	_, cbc_raw := engine.transform_add_comp(crate_h, .BoxCollider)
	cbc := cast(^p3d.BoxCollider)cbc_raw
	cbc.size = {1, 1, 1}

	saw_hit := false
	max_impulse := f32(0)
	hit_normal_y := f32(0)
	saw_enter := false
	phantom_exits := 0

	// Step for 3 seconds (180 ticks) so crate falls, hits floor, settles, AND falls asleep inside trigger!
	for step in 0 ..< 180 {
		p3d.physics_step(1.0 / 60.0)
		for hev in p3d.physics_hit_events() {
			if (hev.a == crate_h && hev.b == floor_h) || (hev.a == floor_h && hev.b == crate_h) {
				saw_hit = true
				if hev.impulse > max_impulse do max_impulse = hev.impulse
				hit_normal_y = abs(hev.normal.y)
			}
		}
		for oev in p3d.physics_overlap_events() {
			if oev.trigger == trig_h && oev.other == crate_h {
				if oev.entered {
					saw_enter = true
				} else {
					phantom_exits += 1
				}
			}
		}
		_ = step
	}

	testing.expect(t, saw_hit, "dropping crate onto floor must emit Physics_Hit_Event")
	testing.expectf(t, max_impulse > 0.1, "solid hit must report real solved impulse > 0.1 N*s (got %.4f)", max_impulse)
	testing.expectf(t, hit_normal_y > 0.85, "floor hit normal must be vertical (got |ny|=%.3f)", hit_normal_y)
	testing.expect(t, saw_enter, "crate inside trigger box must emit Physics_Overlap_Event(entered=true)")
	testing.expectf(t, phantom_exits == 0, "sleeping crate inside trigger MUST emit 0 phantom exits (got %d)", phantom_exits)
	testing.expect(t, p3d.physics_is_overlapping(trig_h, crate_h), "physics_is_overlapping must remain true while sleeping inside trigger")

	// Now teleport crate far outside trigger -> MUST emit entered=false exit event cleanly!
	engine.transform_set_world_position(crate_h, {50, 2.0, 0})
	saw_exit := false
	for _ in 0 ..< 4 {
		p3d.physics_step(1.0 / 60.0)
		for oev in p3d.physics_overlap_events() {
			if oev.trigger == trig_h && oev.other == crate_h && !oev.entered {
				saw_exit = true
			}
		}
	}
	testing.expect(t, saw_exit, "moving crate out of trigger must emit Physics_Overlap_Event(entered=false)")
	testing.expect(t, !p3d.physics_is_overlapping(trig_h, crate_h), "physics_is_overlapping must be false after leaving trigger")
}

@(test)
test_r6_b1_csg_collision_only_and_trigger_volumes :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)
	defer p3d.physics_shutdown()

	root := engine.Transform_Handle(tc.scene.root.handle)

	// 1. CSG Collision_Only invisible floor at y = 0
	blocker_h := engine.transform_new("CSGBlocker", root)
	engine.transform_set_world_position(blocker_h, {0, 0, 0})
	_, bvol_raw := engine.transform_add_comp(blocker_h, .CSGVolume)
	bvol := cast(^cad_csg.CSGVolume)bvol_raw
	bvol.volume_role = .Collision_Only
	_ = cad_csg.csg_volume_add_brush(bvol, "BlockerSlab", .Add, .Box, {0, 0, 0}, {10, 1, 10}, 0, {64, 235, 108, 255}, false, true)
	cad_csg.csg_volume_rebuild(bvol)

	// Verify 0 render triangles & 0 render commands emitted for Collision_Only volume!
	total_tris := 0
	for _, ch in bvol.chunks {
		total_tris += len(ch.indices)
	}
	testing.expectf(t, total_tris == 0, "Collision_Only CSGVolume must skip render triangulation (got %d indices)", total_tris)

	// 2. CSG Trigger_Volume spanning y = [0.5, 4.5]
	csg_trig_h := engine.transform_new("CSGTrigger", root)
	engine.transform_set_world_position(csg_trig_h, {0, 2.5, 0})
	_, tvol_raw := engine.transform_add_comp(csg_trig_h, .CSGVolume)
	tvol := cast(^cad_csg.CSGVolume)tvol_raw
	tvol.volume_role = .Trigger_Volume
	_ = cad_csg.csg_volume_add_brush(tvol, "TriggerBox", .Add, .Box, {0, 0, 0}, {6, 4, 6}, 0, {255, 184, 42, 255}, false, true)
	cad_csg.csg_volume_rebuild(tvol)

	render_cmds := make([dynamic]engine.Render_Command, 0, 16, context.temp_allocator)
	cad_csg.csg_collect_render_commands(engine.Render_View{layer_mask = max(u32)}, &render_cmds)
	testing.expectf(t, len(render_cmds) == 0, "Collision_Only and Trigger_Volume CSGVolumes must emit 0 render commands (got %d)", len(render_cmds))

	// 3. Drop dynamic ball through CSG Trigger_Volume onto CSG Collision_Only blocker!
	ball_h := engine.transform_new("Ball", root)
	engine.transform_set_world_position(ball_h, {0, 2.2, 0})
	_, brb_raw := engine.transform_add_comp(ball_h, .Rigidbody)
	(cast(^p3d.Rigidbody)brb_raw).use_gravity = true
	_, bsc_raw := engine.transform_add_comp(ball_h, .SphereCollider)
	(cast(^p3d.SphereCollider)bsc_raw).radius = 0.5

	// First step initializes SDF world, then sync CSG colliders into SDF world
	p3d.physics_step(1.0 / 60.0)
	cad_csg.csg_volume_sync_colliders_only(bvol)
	cad_csg.csg_volume_sync_colliders_only(tvol)

	// Verify single-box invisible volumes compiled to exact analytic `.Box` SDF bodies!
	sw := p3d.physics_world_sdf()
	for _, ch in bvol.chunks {
		testing.expect(t, p3d.is_body_valid(ch.static_body), "Collision_Only CSG chunk must create valid physics body")
		sid := p3d.body_id_to_sdf(ch.static_body)
		testing.expect(t, sw.bodies[sid].shape.kind == .Box && !sw.bodies[sid].is_trigger, "single-box Collision_Only CSG must use analytic Box non-trigger SDF")
	}
	for _, ch in tvol.chunks {
		testing.expect(t, p3d.is_body_valid(ch.static_body), "Trigger_Volume CSG chunk must create valid physics body")
		sid := p3d.body_id_to_sdf(ch.static_body)
		testing.expect(t, sw.bodies[sid].shape.kind == .Box && sw.bodies[sid].is_trigger, "single-box Trigger_Volume CSG must use analytic Box trigger SDF")
	}

	saw_csg_overlap := false
	saw_csg_hit := false
	for _ in 0 ..< 90 {
		p3d.physics_step(1.0 / 60.0)
		for oev in p3d.physics_overlap_events() {
			if oev.trigger == csg_trig_h && oev.other == ball_h && oev.entered {
				saw_csg_overlap = true
			}
		}
		for hev in p3d.physics_hit_events() {
			if (hev.a == ball_h && hev.b == blocker_h) || (hev.a == blocker_h && hev.b == ball_h) {
				saw_csg_hit = true
			}
		}
	}
	ball_y := engine.transform_world(ball_h).position.y
	testing.expect(t, saw_csg_overlap, "ball passing through CSG Trigger_Volume must fire overlap enter event")
	testing.expect(t, saw_csg_hit, "ball landing on CSG Collision_Only volume must fire solid hit event")
	testing.expectf(t, ball_y > 0.7 && ball_y < 1.5, "CSG Collision_Only blocker must physically support ball around y=1.0 (got y=%.3f)", ball_y)
}

@(test)
test_r6_b2_entity_comms_try_state_tags_bus_delegates_and_bp_events :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)
	defer p3d.physics_shutdown()
	defer engine.visual_script_reset_runtime_state()

	_b2_cb_log = {}
	root := engine.Transform_Handle(tc.scene.root.handle)

	wall_h   := engine.transform_new("Wall", root)
	enemy_h  := engine.transform_new("BossOrc", root)
	button_h := engine.transform_new("SwitchButton", root)
	door_h   := engine.transform_new("VaultDoor", root)

	// Register direct C-ABI hot procs for testing callbacks
	engine.hot_proc_register_static("_test_b2_on_hit", _b2_on_hit_proc)
	engine.hot_proc_register_static("_test_b2_on_overlap", _b2_on_overlap_proc)
	engine.hot_proc_register_static("_test_b2_on_delegate", _b2_on_delegate_proc)

	// Ensure hot_api table is initialized
	api := engine.hot_cartridge_api()
	wall_e   := engine.transform_to_hot_entity(wall_h)
	enemy_e  := engine.transform_to_hot_entity(enemy_h)
	button_e := engine.transform_to_hot_entity(button_h)
	door_e   := engine.transform_to_hot_entity(door_h)

	// 1. `hot.try_state` MUST return (nil, false) on untyped walls without allocating state,
	//    and return (ptr, true) on entities that actually own `_B2_Test_Health`!
	wall_hp, wall_has := hot.try_state(api, wall_e, _B2_Test_Health)
	testing.expect(t, !wall_has && wall_hp == nil, "try_state on wall without Health must return (nil, false)")
	// Double-check wall STILL has no state after probe!
	wall_hp2, wall_has2 := hot.try_state(api, wall_e, _B2_Test_Health)
	testing.expect(t, !wall_has2 && wall_hp2 == nil, "try_state must NEVER allocate blank state on probed entity")

	enemy_hp_init, _ := hot.state_v2(api, enemy_e, _B2_Test_Health)
	testing.expect(t, enemy_hp_init != nil, "state_v2 must allocate Health on enemy")
	if enemy_hp_init != nil {
		enemy_hp_init.hp = 100.0
		enemy_hp_init.max_hp = 100.0
		enemy_hp_init.team = 2
	}
	probed, ok_p := hot.try_state(api, enemy_e, _B2_Test_Health)
	testing.expect(t, ok_p && probed != nil && probed.hp == 100.0 && probed.team == 2, "try_state must resolve enemy Health in place")
	if probed != nil do probed.hp -= 25.0
	testing.expect(t, enemy_hp_init != nil && enemy_hp_init.hp == 75.0, "mutating probed try_state pointer must update entity state directly")

	// 2. Zero-alloc inline Gameplay_Tag_Set + hierarchical tag matching + find_by_tag
	_ = hot.add_tag(api, enemy_e, "Faction.Enemy.Boss")
	testing.expect(t, hot.has_tag(api, enemy_e, "Faction.Enemy.Boss"), "exact tag match must succeed")
	testing.expect(t, hot.has_tag(api, enemy_e, "Faction.Enemy"), "hierarchical parent tag match must succeed")
	testing.expect(t, !hot.has_tag(api, wall_e, "Faction.Enemy"), "untagged wall must not match Faction.Enemy")
	found_buf: [8]hot.Hot_Entity
	found_n := hot.find_by_tag(api, "Faction.Enemy", found_buf[:])
	testing.expect(t, found_n == 1 && found_buf[0] == enemy_e, "find_by_tag must find enemy via parent tag with zero heap allocs")
	testing.expect(t, hot.remove_tag(api, enemy_e, "Faction.Enemy.Boss"), "remove_tag must succeed")
	testing.expect(t, !hot.has_tag(api, enemy_e, "Faction.Enemy"), "removed tag must no longer match")

	// 3. Hierarchy & Name queries
	name_buf: [64]u8
	testing.expect(t, hot.get_name(api, enemy_e, name_buf[:]) == "BossOrc", "get_name must copy entity name")
	testing.expect(t, hot.get_parent(api, enemy_e) == engine.transform_to_hot_entity(root), "get_parent must return scene root")

	// 4. Double-buffered `core.Event_Bus($T)`
	bus: core.Event_Bus(_B2_Damage_Event)
	core.event_bus_init(&bus, 8)
	defer core.event_bus_destroy(&bus)
	core.event_bus_push(&bus, _B2_Damage_Event{source = button_h, target = enemy_h, amount = 42.0})
	testing.expect(t, len(core.event_bus_read(&bus)) == 0, "pushed event must stay in back buffer until swap")
	core.event_bus_swap(&bus)
	evs := core.event_bus_read(&bus)
	testing.expect(t, len(evs) == 1 && evs[0].target == enemy_h && evs[0].amount == 42.0, "swapped event bus must expose pushed events")
	core.event_bus_swap(&bus)
	testing.expect(t, len(core.event_bus_read(&bus)) == 0, "subsequent swap must clear consumed events")

	// 5. Cross-entity Delegate Subscription (`door` subscribes to `button`!) + sender propagation + destroy auto-eviction
	hot.subscribe_delegate(api, button_e, "OnPressed", door_e, "_test_b2_on_delegate")
	hot.broadcast_delegate(api, button_e, "OnPressed", 7.5)
	testing.expect(t, _b2_cb_log.delegate_calls == 1, "cross-entity delegate broadcast must fire listener once")
	testing.expect(t, _b2_cb_log.delegate_self == door_e, "cross-entity delegate must invoke with self == listener (door)")
	testing.expect(t, _b2_cb_log.delegate_sender == button_e, "cross-entity delegate must pass sender == emitter (button)")
	testing.expect(t, _b2_cb_log.delegate_payload == 7.5, "cross-entity delegate must pass payload")
	engine.transform_destroy(door_h)
	hot.broadcast_delegate(api, button_e, "OnPressed", 9.0)
	testing.expect(t, _b2_cb_log.delegate_calls == 1, "destroying listener entity must auto-evict its cross-entity subscription")

	// 6. Direct `phys.bind_on_hit` / `phys.bind_on_overlap` + `phys.overlap_sphere_all`
	engine.transform_set_world_position(wall_h, {0, 0, 0})
	_, wbc_raw := engine.transform_add_comp(wall_h, .BoxCollider)
	(cast(^p3d.BoxCollider)wbc_raw).size = {10, 1, 10}

	engine.transform_set_world_position(button_h, {0, 2.0, 0})
	_, btrig_raw := engine.transform_add_comp(button_h, .BoxCollider)
	btrig := cast(^p3d.BoxCollider)btrig_raw
	btrig.size = {4, 3, 4}
	btrig.is_trigger = true

	engine.transform_set_world_position(enemy_h, {0, 2.0, 0})
	_, erb_raw := engine.transform_add_comp(enemy_h, .Rigidbody)
	(cast(^p3d.Rigidbody)erb_raw).use_gravity = true
	_, ebc_raw := engine.transform_add_comp(enemy_h, .BoxCollider)
	(cast(^p3d.BoxCollider)ebc_raw).size = {1, 1, 1}

	phys.bind_on_hit(api, enemy_e, "_test_b2_on_hit")
	phys.bind_on_overlap(api, button_e, "_test_b2_on_overlap")

	for _ in 0 ..< 60 {
		p3d.physics_step(1.0 / 60.0)
		engine.visual_script_runners_tick(1.0 / 60.0)
	}
	testing.expect(t, _b2_cb_log.hit_calls > 0 && _b2_cb_log.last_hit_other == wall_e && _b2_cb_log.last_hit_impulse > 0.0,
		"phys.bind_on_hit must fire on real physics collision with other & impulse")
	testing.expect(t, _b2_cb_log.overlap_enters > 0 && _b2_cb_log.last_ov_other == enemy_e,
		"phys.bind_on_overlap must fire on real trigger enter with other")

	ov_hits: [8]hot.Hot_Entity
	ov_n := phys.overlap_sphere_all(api, {}, {0, 1.0, 0}, 3.0, 0, ov_hits[:])
	testing.expectf(t, ov_n >= 2, "phys.overlap_sphere_all must query live SDF_World and find multiple bodies (got %d)", ov_n)

	// 7. Blueprint `Event_On_Hit`, `Event_On_Overlap_Enter`, `Event_On_Overlap_Exit` V2 `.odin` Transpiler + `vg_apply_instance_overrides` `.Entity`
	g: engine.Visual_Graph
	g.name = strings.clone("HitTestBP")
	defer engine.vg_destroy_graph(&g)

	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("last_other"), pin_type = .Entity})
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("last_imp"),   pin_type = .Float})
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("hit_pos"),    pin_type = .Vec3})

	hit_uid := engine.vg_add_node(&g, .Event_On_Hit, {0, 0})
	set_other_uid := engine.vg_add_node(&g, .Set_Variable, {240, 0}, "last_other")
	set_imp_uid   := engine.vg_add_node(&g, .Set_Variable, {480, 0}, "last_imp")
	set_pos_uid   := engine.vg_add_node(&g, .Set_Variable, {720, 0}, "hit_pos")
	append(&g.wires,
		engine.VG_Wire{from_uid = hit_uid,       from_pin = 0, to_uid = set_other_uid, to_pin = 0},
		engine.VG_Wire{from_uid = hit_uid,       from_pin = 1, to_uid = set_other_uid, to_pin = 1},
		engine.VG_Wire{from_uid = set_other_uid, from_pin = 0, to_uid = set_imp_uid,   to_pin = 0},
		engine.VG_Wire{from_uid = hit_uid,       from_pin = 4, to_uid = set_imp_uid,   to_pin = 1},
		engine.VG_Wire{from_uid = set_imp_uid,   from_pin = 0, to_uid = set_pos_uid,   to_pin = 0},
		engine.VG_Wire{from_uid = hit_uid,       from_pin = 2, to_uid = set_pos_uid,   to_pin = 1},
	)

	ov_uid := engine.vg_add_node(&g, .Event_On_Overlap_Enter, {0, 220})
	set_ov_uid := engine.vg_add_node(&g, .Set_Variable, {240, 220}, "last_other")
	append(&g.wires,
		engine.VG_Wire{from_uid = ov_uid, from_pin = 0, to_uid = set_ov_uid, to_pin = 0},
		engine.VG_Wire{from_uid = ov_uid, from_pin = 1, to_uid = set_ov_uid, to_pin = 1},
	)

	v2_src := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator)
	testing.expect(t, strings.contains(v2_src, "on_hit :: proc(st: ^State, other: hot.Hot_Entity, point: [3]f32, normal: [3]f32, impulse: f32)"),
		"V2 transpiler must emit typed on_hit signature with other/point/normal/impulse")
	testing.expect(t, strings.contains(v2_src, "st.last_other = other") && strings.contains(v2_src, "st.last_imp = impulse") && strings.contains(v2_src, "st.hit_pos = point"),
		"V2 transpiler must wire Event_On_Hit output pins cleanly instead of emitting 0")
	testing.expect(t, strings.contains(v2_src, "on_overlap_enter :: proc(st: ^State, other: hot.Hot_Entity)"),
		"V2 transpiler must emit typed on_overlap_enter signature")

	// Live VM evaluation of `Event_On_Hit` + `vg_apply_instance_overrides` `.Entity` by name!
	bb: engine.VG_Runtime_Blackboard
	engine.vg_sync_blackboard(&g, &bb)
	defer engine.vg_destroy_blackboard(&bb)
	engine.vg_apply_instance_overrides(&g, &bb, "last_other=BossOrc")
	testing.expect(t, bb.slots[0].val_ent == enemy_e, "vg_apply_instance_overrides must resolve .Entity override by entity name")

	bb.trigger_other_entity = wall_h
	bb.hit_point   = {1, 2, 3}
	bb.hit_normal  = {0, 1, 0}
	bb.hit_impulse = 18.5
	engine.vg_eval_event_live(&g, &bb, enemy_h, 1.0 / 60.0, .Event_On_Hit)
	testing.expect(t, bb.slots[0].val_ent == wall_e, "VM Event_On_Hit must populate Other Entity output")
	testing.expect(t, bb.slots[1].val_f32 == 18.5, "VM Event_On_Hit must populate Impulse output")
	testing.expect(t, bb.slots[2].val_vec3 == [3]f32{1, 2, 3}, "VM Event_On_Hit must populate Point output")
}

// =============================================================================
// Expert Review Regression Tests:
//   - CSG_Volume_Kind, CSG_Volume_Flags/Runtime_Flags bit_sets, 1-byte CSG_Packed_Meta
//   - Generic Inspector Type_Info_Bit_Set reflection detection
//   - volume_role != .Solid_Rendered immunity across bend/slice/dent/blast
//   - Targeted destruct_stamp_entity / destruct_slice_entity & CSG_Destruction_Event bus
//   - Tag-routed Hot_Gameplay_Event bus + live RAM hot-swap callback dispatch
// =============================================================================

@(private = "file")
_ge_test_log: struct {
	native_calls: int,
	live_calls:   int,
	last_self:    hot.Hot_Entity,
	last_sender:  hot.Hot_Entity,
	last_tag:     u32,
	last_vec:     [4]f32,
	last_flags:   u32,
	last_live_x:  f32,
}

@(private = "file")
_ge_test_on_event_proc :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, frame: ^hot.Hot_Call_Frame) {
	_ = api; _ = dt
	_ge_test_log.native_calls += 1
	_ge_test_log.last_self = self
	if frame != nil && frame.input_count >= 5 {
		_ge_test_log.last_sender = frame.inputs[0].val_ent
		_ge_test_log.last_tag    = frame.inputs[2].val_u32
		_ge_test_log.last_vec    = frame.inputs[3].val_vec4
		_ge_test_log.last_flags  = frame.inputs[4].val_u32
	}
}

@(private = "file")
_ge_test_live_cb :: proc(
	tH:          engine.Transform_Handle,
	node_uid:    int,
	proc_name:   string,
	dt:          f32,
	payload_f32: f32,
	payload_v2:  [2]f32,
	pressed:     bool,
) -> bool {
	_ = tH; _ = node_uid; _ = dt; _ = payload_v2; _ = pressed
	if proc_name != "_test_ge_live_swapped_cb" do return false
	_ge_test_log.live_calls += 1
	_ge_test_log.last_live_x = payload_f32
	return true
}

@(test)
test_csg_volume_kind_bitsets_packed_meta_and_role_immunity :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)
	defer p3d.physics_shutdown()
	defer cad_csg.csg_destruction_events_shutdown()

	// 1. Packed 1-byte bit_field round-trip + Inspector bit_set reflection
	testing.expect(t, size_of(cad_csg.CSG_Packed_Meta) == 1, "CSG_Packed_Meta must be exactly 1 byte")
	testing.expect(t, insp.is_bit_set_type(cad_csg.CSG_Volume_Flags), "Inspector must recognize CSG_Volume_Flags as bit_set")
	testing.expect(t, insp.is_bit_set_type(cad_csg.CSG_Runtime_Flags), "Inspector must recognize CSG_Runtime_Flags as bit_set")
	testing.expect(t, !insp.is_bit_set_type(int), "Inspector must not classify int as bit_set")

	vol_probe: cad_csg.CSGVolume
	cad_csg.reset_CSGVolume(&vol_probe)
	vol_probe.volume_role = .Solid_Rendered
	vol_probe.kind        = .Faker_Mesh
	vol_probe.flags       = {.Dynamic_Rigidbody, .Soft_Deform, .Cast_Planar_Shadows}
	packed := cad_csg.csg_volume_pack_meta(&vol_probe)
	testing.expect(t, packed.role == .Solid_Rendered && packed.kind == .Faker_Mesh && packed.dynamic_rb && packed.destructible && packed.soft_deform && packed.cast_shadows,
		"csg_volume_pack_meta must faithfully pack role, kind, and 4 hot flags into 1 byte")

	vol_dst: cad_csg.CSGVolume
	cad_csg.reset_CSGVolume(&vol_dst)
	cad_csg.csg_volume_apply_packed_meta(&vol_dst, packed)
	testing.expect(t, vol_dst.volume_role == .Solid_Rendered && vol_dst.kind == .Faker_Mesh &&
		.Dynamic_Rigidbody in vol_dst.flags && .Soft_Deform in vol_dst.flags &&
		.Cast_Planar_Shadows in vol_dst.flags,
		"csg_volume_apply_packed_meta must restore all packed metadata fields")

	// 2. Solid_Rendered preserves .Spawn_Debris in on_validate; non-rendered roles clamp kind -> .Brush_Volume and strip dynamic/debris flags
	vol_dst.flags += {.Spawn_Debris}
	cad_csg.on_validate_CSGVolume(&vol_dst)
	testing.expect(t, .Spawn_Debris in vol_dst.flags, "on_validate_CSGVolume must preserve .Spawn_Debris on Solid_Rendered volumes")

	vol_dst.volume_role = .Trigger_Volume
	vol_dst.kind        = .Ghoul_Bone
	vol_dst.flags      += {.Dynamic_Rigidbody, .Spawn_Debris}
	cad_csg.on_validate_CSGVolume(&vol_dst)
	testing.expect(t, vol_dst.kind == .Brush_Volume, "on_validate_CSGVolume must clamp non-Solid_Rendered role to .Brush_Volume")
	testing.expect(t, .Dynamic_Rigidbody not_in vol_dst.flags && .Spawn_Debris not_in vol_dst.flags, "on_validate_CSGVolume must clear .Dynamic_Rigidbody and .Spawn_Debris on non-Solid_Rendered roles")

	// 3. Trigger_Volume and Collision_Only CSGVolumes MUST be immune to blast, bend, dent, and slice!
	root := engine.Transform_Handle(tc.scene.root.handle)
	trig_h := engine.transform_new("ImmuneTriggerCSG", root)
	engine.transform_set_world_position(trig_h, {0, 0, 0})
	_, tvol_raw := engine.transform_add_comp(trig_h, .CSGVolume)
	tvol := cast(^cad_csg.CSGVolume)tvol_raw
	tvol.volume_role = .Trigger_Volume
	_ = cad_csg.csg_volume_add_brush(tvol, "TrigBox", .Add, .Box, {0, 0, 0}, {4, 4, 4}, 0, {255, 184, 42, 255}, destructible = true, anchored = false)
	cad_csg.csg_volume_rebuild(tvol)

	col_h := engine.transform_new("ImmuneBlockerCSG", root)
	engine.transform_set_world_position(col_h, {0, 0, 0})
	_, cvol_raw := engine.transform_add_comp(col_h, .CSGVolume)
	cvol := cast(^cad_csg.CSGVolume)cvol_raw
	cvol.volume_role = .Collision_Only
	_ = cad_csg.csg_volume_add_brush(cvol, "ColBox", .Add, .Box, {0, 0, 0}, {4, 4, 4}, 0, {64, 235, 108, 255}, destructible = true, anchored = false)
	cad_csg.csg_volume_rebuild(cvol)

	cad_csg.csg_destruction_events_clear()
	testing.expect(t, cad_csg.destruct_stamp({0, 0, 0}, 2.0, 60.0) == 0, "destruct_stamp must ignore Trigger_Volume & Collision_Only")
	testing.expect(t, cad_csg.destruct_stamp_entity(trig_h, {0, 0, 0}, 2.0, 60.0) == 0, "destruct_stamp_entity must ignore Trigger_Volume")
	bent_n, _ := cad_csg.destruct_bend({0, 0, 0}, {0, 1, 0}, {0, 0, 1}, 2.0, 0.5)
	testing.expect(t, bent_n == 0, "destruct_bend must ignore Trigger_Volume & Collision_Only")
	testing.expect(t, cad_csg.destruct_dent({0, 0, 0}, {0, 0, 1}, 2.0, 0.35) == 0, "destruct_dent must ignore Trigger_Volume & Collision_Only")
	testing.expect(t, cad_csg.destruct_slice({0, 0, 0}, {1, 0, 0}) == 0, "destruct_slice must ignore Trigger_Volume & Collision_Only")
	testing.expect(t, cad_csg.destruct_slice_entity(col_h, {0, 0, 0}, {1, 0, 0}) == 0, "destruct_slice_entity must ignore Collision_Only")
	testing.expect(t, len(cad_csg.csg_destruction_events_pending()) == 0, "immune volumes must emit zero destruction events")
}

@(test)
test_csg_targeted_destruction_and_event_bus :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)
	defer p3d.physics_shutdown()
	defer cad_csg.csg_destruction_events_shutdown()

	root := engine.Transform_Handle(tc.scene.root.handle)

	// Two adjacent Solid_Rendered CSG walls overlapping the same blast radius
	wall_a := engine.transform_new("WallA", root)
	engine.transform_set_world_position(wall_a, {0, 0, 0})
	_, va_raw := engine.transform_add_comp(wall_a, .CSGVolume)
	va := cast(^cad_csg.CSGVolume)va_raw
	_ = cad_csg.csg_volume_add_brush(va, "WallABox", .Add, .Box, {0, 0, 0}, {4, 4, 4}, 0, {180, 180, 180, 255}, destructible = true, anchored = false)
	cad_csg.csg_volume_rebuild(va)

	wall_b := engine.transform_new("WallB", root)
	engine.transform_set_world_position(wall_b, {0.5, 0, 0})
	_, vb_raw := engine.transform_add_comp(wall_b, .CSGVolume)
	vb := cast(^cad_csg.CSGVolume)vb_raw
	_ = cad_csg.csg_volume_add_brush(vb, "WallBBox", .Add, .Box, {0, 0, 0}, {4, 4, 4}, 0, {180, 180, 180, 255}, destructible = true, anchored = false)
	cad_csg.csg_volume_rebuild(vb)

	vb_brushes_before := len(vb.brushes)

	cad_csg.csg_destruction_events_clear()
	// 1. O(1) targeted stamp on wall_a must NOT touch wall_b and must emit .Blast_Crater
	hit_a := cad_csg.destruct_stamp_entity(wall_a, {0, 0, 0}, 1.0, 60.0)
	testing.expectf(t, hit_a == 1, "destruct_stamp_entity must affect exactly wall_a (got %d)", hit_a)
	testing.expect(t, len(vb.brushes) == vb_brushes_before && len(vb.recorded_blasts) == 0, "targeted stamp on wall_a must NOT mutate wall_b")

	// 2. O(1) targeted slice on wall_b must emit .Plane_Slice for wall_b only
	sliced_b := cad_csg.destruct_slice_entity(wall_b, {0.5, 0, 0}, {1, 0, 0})
	testing.expectf(t, sliced_b == 1, "destruct_slice_entity must slice wall_b (got %d)", sliced_b)

	// 3. Double-buffered event bus verification: pending -> swap -> read -> swap -> empty
	testing.expect(t, len(cad_csg.csg_destruction_events_read()) == 0, "events stay in pending back-buffer until swap")
	pending := cad_csg.csg_destruction_events_pending()
	testing.expectf(t, len(pending) >= 2, "expected at least 2 destruction events pending (got %d)", len(pending))

	cad_csg.csg_destruction_events_swap()
	evs := cad_csg.csg_destruction_events_read()
	saw_blast_a := false
	saw_slice_b := false
	for ev in evs {
		if ev.entity == wall_a && ev.kind == .Blast_Crater do saw_blast_a = true
		if ev.entity == wall_b && ev.kind == .Plane_Slice && ev.fractured do saw_slice_b = true
	}
	testing.expect(t, saw_blast_a, "CSG_Destruction_Event bus must report Blast_Crater on wall_a")
	testing.expect(t, saw_slice_b, "CSG_Destruction_Event bus must report Plane_Slice on wall_b")

	cad_csg.csg_destruction_events_swap()
	testing.expect(t, len(cad_csg.csg_destruction_events_read()) == 0, "subsequent swap must drain read buffer")
}

@(test)
test_hot_gameplay_event_tag_bus_and_live_swap :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)
	defer engine.visual_script_reset_runtime_state()
	defer engine.gameplay_event_shutdown()

	prev_live_cb := engine.visual_script_live_callback_hook
	defer { engine.visual_script_live_callback_hook = prev_live_cb }

	testing.expect(t, size_of(hot.Hot_Gameplay_Event) == 40, "Hot_Gameplay_Event must stay a compact 40-byte POD")

	_ge_test_log = {}
	root := engine.Transform_Handle(tc.scene.root.handle)
	attacker_h := engine.transform_new("Attacker", root)
	victim_h   := engine.transform_new("Victim", root)
	bystander_h := engine.transform_new("Bystander", root)

	engine.hot_proc_register_static("_test_ge_on_event", _ge_test_on_event_proc)
	api := engine.hot_cartridge_api()
	attacker_e  := engine.transform_to_hot_entity(attacker_h)
	victim_e    := engine.transform_to_hot_entity(victim_h)
	bystander_e := engine.transform_to_hot_entity(bystander_h)

	// 1. Hierarchical tag subscription + targeted delivery (bystander must NOT receive victim-targeted event)
	hot.bind_on_event(api, victim_e, "Combat.Damage", "_test_ge_on_event")
	hot.bind_on_event(api, bystander_e, "Combat", "_test_ge_on_event")

	fire_tag := hot.emit_event(api, "Combat.Damage.Fire", attacker_e, victim_e, {35.0, 1.0, 2.0, 3.0}, 0x05)
	testing.expect(t, fire_tag != 0, "hot.emit_event must return non-zero interned tag ID")

	engine.gameplay_event_pump(1.0 / 60.0)
	testing.expectf(t, _ge_test_log.native_calls == 1, "targeted Combat.Damage.Fire must deliver ONLY to victim (got %d)", _ge_test_log.native_calls)
	testing.expect(t, _ge_test_log.last_self == victim_e && _ge_test_log.last_sender == attacker_e, "event must preserve listener & sender")
	testing.expect(t, _ge_test_log.last_tag == u32(fire_tag) && _ge_test_log.last_vec == [4]f32{35.0, 1.0, 2.0, 3.0} && _ge_test_log.last_flags == 0x05,
		"event must pass tag, vec4, and flags intact")

	// 2. Linear zero-alloc poll_events with hierarchical prefix filter
	polled: [8]hot.Hot_Gameplay_Event
	n_combat := hot.poll_events(api, "Combat", {}, polled[:])
	n_quest  := hot.poll_events(api, "Quest", {}, polled[:])
	testing.expect(t, n_combat == 1 && polled[0].tag == fire_tag, "poll_events('Combat') must match child tag Combat.Damage.Fire")
	testing.expect(t, n_quest == 0, "poll_events('Quest') must return 0 for Combat event")

	// 3. Broadcast event (`target == {}`) reaches BOTH victim and bystander
	_ge_test_log.native_calls = 0
	_ = hot.emit_event(api, "Combat.Damage.AoE", attacker_e, {}, {10.0, 0, 0, 0}, 1)
	engine.gameplay_event_pump(1.0 / 60.0)
	testing.expectf(t, _ge_test_log.native_calls == 2, "broadcast Combat.Damage.AoE must deliver to both listeners (got %d)", _ge_test_log.native_calls)

	// 4. Live RAM hot-swap via symbol-name callback hook (zero rebuild / zero rebind!)
	engine.visual_script_live_callback_hook = _ge_test_live_cb
	hot.bind_on_event(api, victim_e, "Quest", "_test_ge_live_swapped_cb")
	_ = hot.emit_event(api, "Quest.ObjectiveComplete", attacker_e, victim_e, {99.5, 0, 0, 0}, 1)
	engine.gameplay_event_pump(1.0 / 60.0)
	testing.expect(t, _ge_test_log.live_calls == 1 && _ge_test_log.last_live_x == 99.5,
		"name-bound gameplay event must dispatch cleanly through live RAM Blueprint callback hook")

	// 5. Malformed tag / zero entity guard + explicit unbind + entity destroy auto-eviction
	_ge_test_log.native_calls = 0
	hot.bind_on_event(api, {}, "Combat", "_test_ge_on_event")
	hot.bind_on_event(api, bystander_e, "   ", "_test_ge_on_event")
	hot.unbind_on_event(api, bystander_e, "Combat")
	engine.transform_destroy(victim_h)
	_ = hot.emit_event(api, "Combat.Damage.AoE", attacker_e, {}, {5.0, 0, 0, 0}, 0)
	engine.gameplay_event_pump(1.0 / 60.0)
	testing.expectf(t, _ge_test_log.native_calls == 0, "unbound, destroyed, zero-entity, & malformed-tag listeners must receive 0 events (got %d)", _ge_test_log.native_calls)
}

// =============================================================================
// Round-8 Regression Tests:
//   - WolfGuard cycle-safe type hashing on recursive union types
//   - Tier-0 global `@(hot_event)`, Tier-2 declarative Blueprint Event_On_Gameplay_Event / Emit_Gameplay_Event,
//     Blueprint `.Call_Proc` live pure/exec dispatch, & `.Game` Debug Draw + `physics_sample_sdf`
//   - IDE deep-nesting hover guard (zero stack overflow) + `@(hot_event)` / `bind_on_event` autocomplete
// =============================================================================

@(private = "file")
_R8_Recursive_Node :: union {
	int,
	string,
	[]_R8_Recursive_Node,
	map[string]_R8_Recursive_Node,
}

@(private = "file")
_R8_Layout_A :: struct { x: f32, y: i32, z: f32, w: i32 }

@(private = "file")
_R8_Layout_B :: struct { x: f32, y: i32, z: i32, w: f32 }

@(test)
test_r8_wolfguard_recursive_type_hash_terminates_fast :: proc(t: ^testing.T) {
	t0 := time.tick_now()
	h1 := engine.wg_hash_type_layout(type_info_of(_R8_Recursive_Node))
	elapsed_ms := time.duration_milliseconds(time.tick_since(t0))
	h2 := engine.wg_hash_type_layout(type_info_of(_R8_Recursive_Node))
	testing.expect(t, h1 != 0 && h1 == h2, "wg_hash_type_layout on recursive union must be non-zero and deterministic")
	testing.expectf(t, elapsed_ms < 50.0, "wg_hash_type_layout on recursive union must finish in <50ms (took %.2fms)", elapsed_ms)

	ha := engine.wg_hash_type_layout(type_info_of(_R8_Layout_A))
	hb := engine.wg_hash_type_layout(type_info_of(_R8_Layout_B))
	testing.expect(t, ha != hb, "wg_hash_type_layout must distinguish repeated non-cyclic fields {f32,i32,f32,i32} vs {f32,i32,i32,f32}")
}

@(private = "file")
_r8_global_log: struct {
	calls:       int,
	last_sender: hot.Hot_Entity,
	last_target: hot.Hot_Entity,
	last_vec:    [4]f32,
	last_flags:  u32,
	dd_lines:    int,
	dd_spheres:  int,
}

@(private = "file")
_r8_global_event_proc :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, frame: ^hot.Hot_Call_Frame) {
	_ = api; _ = self; _ = dt
	if frame == nil || frame.input_count < 5 do return
	_r8_global_log.calls += 1
	_r8_global_log.last_sender = frame.inputs[0].val_ent
	_r8_global_log.last_target = frame.inputs[1].val_ent
	_r8_global_log.last_vec    = frame.inputs[3].val_vec4
	_r8_global_log.last_flags  = frame.inputs[4].val_u32
}

@(test)
test_r8_custom_events_tier0_tier2_bp_call_proc_and_debug_draw :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)
	defer p3d.physics_shutdown()
	defer engine.visual_script_reset_runtime_state()
	defer engine.gameplay_event_shutdown()

	_r8_global_log = {}
	root := engine.Transform_Handle(tc.scene.root.handle)
	caster_h := engine.transform_new("Caster", root)
	target_h := engine.transform_new("Target", root)
	engine.transform_set_world_position(caster_h, {0, 1, 0})
	engine.transform_set_world_position(target_h, {5, 1, 0})

	// Place a static blocker box between (0,1,0) and (5,1,0) at (2.5,1,0)
	wall_h := engine.transform_new("LOSWall", root)
	engine.transform_set_world_position(wall_h, {2.5, 1, 0})
	_, wbc_raw := engine.transform_add_comp(wall_h, .BoxCollider)
	(cast(^p3d.BoxCollider)wbc_raw).size = {1, 4, 4}
	p3d.physics_step(1.0 / 60.0)

	api := engine.hot_cartridge_api()
	caster_e := engine.transform_to_hot_entity(caster_h)
	target_e := engine.transform_to_hot_entity(target_h)

	// 1. Tier-0 persistent global handler (`@(hot_event = "Quest.Goal")`)
	engine.hot_proc_register_static("_test_r8_global_ev", _r8_global_event_proc)
	engine.gameplay_event_register_global_handler("Quest.Goal", "_test_r8_global_ev")
	_ = hot.emit_event(api, "Quest.Goal.Reached", caster_e, target_e, {7.0, 8.0, 9.0, 1.0}, 0x2A)
	engine.gameplay_event_pump(1.0 / 60.0)
	testing.expectf(t, _r8_global_log.calls == 1, "global @(hot_event) handler must fire once on hierarchical match (got %d)", _r8_global_log.calls)
	testing.expect(t, _r8_global_log.last_sender == caster_e && _r8_global_log.last_target == target_e && _r8_global_log.last_flags == 0x2A,
		"global @(hot_event) must deliver full sender, target, and flags")

	// 2. Tier-2 declarative Blueprint Event_On_Gameplay_Event + Emit_Gameplay_Event + V2 transpiler
	g: engine.Visual_Graph
	g.name = strings.clone("EventR8BP")
	defer engine.vg_destroy_graph(&g)
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("got_sender"), pin_type = .Entity})
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("got_vec"),    pin_type = .Vec3})
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("got_flags"),  pin_type = .Int})
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("los_clear"),  pin_type = .Bool})

	ev_uid := engine.vg_add_node(&g, .Event_On_Gameplay_Event, {0, 0}, "Combat.Hit")
	set_s  := engine.vg_add_node(&g, .Set_Variable, {240, 0}, "got_sender")
	set_v  := engine.vg_add_node(&g, .Set_Variable, {480, 0}, "got_vec")
	set_f  := engine.vg_add_node(&g, .Set_Variable, {720, 0}, "got_flags")
	emit_u := engine.vg_add_node(&g, .Emit_Gameplay_Event, {960, 0}, "Quest.Goal.Chained")
	append(&g.wires,
		engine.VG_Wire{from_uid = ev_uid, from_pin = 0, to_uid = set_s,  to_pin = 0},
		engine.VG_Wire{from_uid = ev_uid, from_pin = 1, to_uid = set_s,  to_pin = 1},
		engine.VG_Wire{from_uid = set_s,  from_pin = 0, to_uid = set_v,  to_pin = 0},
		engine.VG_Wire{from_uid = ev_uid, from_pin = 3, to_uid = set_v,  to_pin = 1},
		engine.VG_Wire{from_uid = set_v,  from_pin = 0, to_uid = set_f,  to_pin = 0},
		engine.VG_Wire{from_uid = ev_uid, from_pin = 4, to_uid = set_f,  to_pin = 1},
		engine.VG_Wire{from_uid = set_f,  from_pin = 0, to_uid = emit_u, to_pin = 0},
	)

	// Wire a pure `.Call_Proc` for `phys.line_of_sight` under `Event_Init`!
	init_uid := engine.vg_add_node(&g, .Event_Init, {0, 260})
	los_call := engine.vg_add_node(&g, .Call_Proc, {240, 320}, "phys.line_of_sight")
	if ln := engine.vg_find_node(&g, los_call); ln != nil {
		delete(ln.call_import_path)
		delete(ln.call_import_alias)
		delete(ln.hot_proc_target)
		ln.call_import_path  = strings.clone("haati:engine/phys")
		ln.call_import_alias = strings.clone("phys")
		ln.hot_proc_target   = strings.clone("line_of_sight")
		ln.is_pure           = true
		for p in ln.inputs do delete(p.name)
		for p in ln.outputs do delete(p.name)
		clear(&ln.inputs)
		clear(&ln.outputs)
		append(&ln.inputs,
			engine.VG_Pin_Def{name = strings.clone("ignore_self"), pin_type = .Entity},
			engine.VG_Pin_Def{name = strings.clone("from"),        pin_type = .Vec3, default_vec3 = {0, 1, 0}},
			engine.VG_Pin_Def{name = strings.clone("to"),          pin_type = .Vec3, default_vec3 = {5, 1, 0}},
		)
		append(&ln.outputs,
			engine.VG_Pin_Def{name = strings.clone("clear"), pin_type = .Bool},
		)
	}
	set_los := engine.vg_add_node(&g, .Set_Variable, {520, 260}, "los_clear")
	append(&g.wires,
		engine.VG_Wire{from_uid = init_uid, from_pin = 0, to_uid = set_los, to_pin = 0},
		engine.VG_Wire{from_uid = los_call, from_pin = 0, to_uid = set_los, to_pin = 1},
	)

	v2_src := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator)
	testing.expect(t, strings.contains(v2_src, "@(hot_event") || strings.contains(v2_src, "Combat.Hit"),
		"V2 transpiler must emit Combat.Hit gameplay event handler")
	testing.expect(t, strings.contains(v2_src, "hot.emit_event(\"Quest.Goal.Chained\", self, hot.Hot_Entity{}"),
		"V2 transpiler must emit hot.Hot_Entity{} broadcast for unwired Emit_Gameplay_Event target (never self!)")
	testing.expect(t, strings.contains(v2_src, `import "haati:engine/phys"`),
		"V2 transpiler must auto-import haati:engine/phys for phys.line_of_sight")

	bb: engine.VG_Runtime_Blackboard
	engine.vg_sync_blackboard(&g, &bb)
	defer engine.vg_destroy_blackboard(&bb)
	bb.slots[3].val_bool = true // Pre-set true so we confirm blocked LOS sets it to false!

	engine.vg_eval_event_live(&g, &bb, caster_h, 1.0 / 60.0, .Event_Init)
	testing.expect(t, !bb.slots[3].val_bool, "Blueprint pure .Call_Proc(phys.line_of_sight) must detect LOSWall obstruction")

	ev := hot.Hot_Gameplay_Event{
		tag    = engine.gameplay_tag_make("Combat.Hit.Crit"),
		sender = caster_e,
		target = target_e,
		vec    = {3, 4, 5, 0},
		flags  = 77,
	}
	fired := engine.vg_eval_gameplay_event_nodes_live(&g, &bb, target_h, 1.0 / 60.0, ev)
	testing.expect(t, fired, "vg_eval_gameplay_event_nodes_live must match hierarchical Combat.Hit.Crit")
	testing.expect(t, bb.slots[0].val_ent == caster_e && bb.slots[1].val_vec3 == [3]f32{3, 4, 5} && bb.slots[2].val_int == 77,
		"Event_On_Gameplay_Event must populate Sender, Vec, and Flags pins accurately")

	// Pump the chained event emitted by the Blueprint Emit_Gameplay_Event node -> reaches Tier-0 global handler!
	engine.gameplay_event_pump(1.0 / 60.0)
	testing.expectf(t, _r8_global_log.calls == 2, "chained Emit_Gameplay_Event from Blueprint must reach global handler (calls=%d)", _r8_global_log.calls)

	// 3. `phys.sample_sdf` + `dbg.draw_*` bridge
	sdf_d, _ := phys.sample_sdf(api, {2.5, 1.0, 0.0})
	testing.expectf(t, sdf_d < 0.0, "phys.sample_sdf inside LOSWall must be negative (got %.3f)", sdf_d)

	engine.visual_script_install_debug_draw_bridge(engine.Visual_Script_Debug_Draw_Bridge{
		draw_line   = proc(a, b: [3]f32, col: [4]f32, dur: f32) { _ = a; _ = b; _ = col; _ = dur; _r8_global_log.dd_lines += 1 },
		draw_sphere = proc(c: [3]f32, r: f32, col: [4]f32, dur: f32) { _ = c; _ = r; _ = col; _ = dur; _r8_global_log.dd_spheres += 1 },
	})
	defer engine.visual_script_install_debug_draw_bridge({})
	dbg.draw_line(api, {0, 0, 0}, {1, 1, 1}, {0, 1, 0, 1}, 0.5)
	dbg.draw_sphere(api, {0, 1, 0}, 0.5, {1, 0, 0, 1}, 0.25)
	testing.expect(t, _r8_global_log.dd_lines == 1 && _r8_global_log.dd_spheres == 1,
		"dbg.draw_line and dbg.draw_sphere must route cleanly through Visual_Script_Debug_Draw_Bridge")
}

@(test)
test_r8_ide_deep_expr_no_stack_overflow_and_hot_event_autocomplete :: proc(t: ^testing.T) {
	// 1. Deeply nested call expression must NOT stack-overflow `_infer_arg_expr_type`!
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "package test_p\nfoo :: proc(x: int) -> int { return x }\nbar :: proc() {\n\t_ = foo(")
	for _ in 0 ..< 48 do strings.write_string(&sb, "foo(")
	inner_off := strings.builder_len(sb)
	strings.write_string(&sb, "123")
	for _ in 0 ..< 49 do strings.write_byte(&sb, ')')
	strings.write_string(&sb, "\n}\n")
	deep_src := strings.to_string(sb)
	_, _ = cs.resolve_hover_card_at_offset(deep_src, inner_off, nil, context.temp_allocator)

	// 2. `@(hot_event` attribute autocomplete must suggest `hot_event`
	attr_src := "package test_p\n@(hot_e"
	attr_items, _ := cs.query_autocomplete_suggestions(attr_src, len(attr_src), nil, true, false, context.temp_allocator)
	found_hot_ev := false
	for it in attr_items {
		if strings.contains(it.label, "hot_event") {
			found_hot_ev = true
			break
		}
	}
	testing.expect(t, found_hot_ev, "Autocomplete inside @(hot_e must suggest @(hot_event)")

	// 3. `hot.bind_on_event(self, "Tag", "` callback autocomplete must offer `+ Create callback proc` stub
	cb_src := "package test_p\nimport hot \"haati:engine/hot_api\"\ninit :: proc(self: hot.Hot_Entity) {\n\thot.bind_on_event(self, \"Combat.Damage\", \"on_dmg"
	cb_items, _ := cs.query_autocomplete_suggestions(cb_src, len(cb_src), nil, true, false, context.temp_allocator)
	found_cb_stub := false
	for it in cb_items {
		if strings.contains(it.label, "Create callback") || strings.contains(it.detail, "Create") || strings.contains(it.insert_text, "on_dmg") {
			found_cb_stub = true
			break
		}
	}
	testing.expect(t, found_cb_stub, "Autocomplete on hot.bind_on_event callback string must offer callback proc stub")
}
