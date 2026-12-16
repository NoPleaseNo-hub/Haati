package tests

import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"

import vs "haati:editor/visual_script"
import "haati:engine"
import catalog "haati:engine/catalog"
import motion "haati:packages/motion"
import common "haati:tests/common"

@(test)
test_phase5_bodin_anim_motion_transpile_lift_and_odin_check :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	prev_alloc := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer {
		context.allocator = prev_alloc
		testing.expectf(t, len(track.allocation_map) == 0, "Phase 5 Body Harmonics bodin test leaked %d allocations", len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "Phase 5 Body Harmonics bodin test had %d bad frees", len(track.bad_free_array))
		mem.tracking_allocator_destroy(&track)
	}

	// 1. Verify built-in `Body_Harmonics_Locomotion` was auto-registered at `@(init)` by hot_cartridge_gen.
	fn := motion.motion_find_rig_eval_proc("Body_Harmonics_Locomotion")
	testing.expect(t, fn != nil, "Body_Harmonics_Locomotion must be auto-registered via hot_cartridge_gen")

	procs := motion.motion_list_rig_eval_procs(context.temp_allocator)
	found_builtin := false
	for p in procs {
		if p == "Body_Harmonics_Locomotion" {
			found_builtin = true
			break
		}
	}
	testing.expect(t, found_builtin, "motion_list_rig_eval_procs must include Body_Harmonics_Locomotion")

	if fn != nil {
		ctx := motion.Motion_Rig_Eval_Ctx{
			ctx_magic = motion.MOTION_RIG_CTX_MAGIC,
		}
		param := motion.Motion_Blend_Param{name_len = u8(len("move_speed")), value = 1.0}
		copy(param.name_buf[:], "move_speed")
		params := [1]motion.Motion_Blend_Param{param}
		ctx.blend_params = params[:]

		cf := motion.control_frame_default()
		pose: motion.Pose_SOA
		// Evaluate fresh frames so additive harmonics preserve base pose without unbounded accumulation.
		max_toe_rad: f32 = 0
		saw_forward_lift := false
		for step in 0 ..< 60 {
			cf = motion.control_frame_default()
			cf.pelvis_pos.y = 0.92
			fn({}, 1.0 / 60.0, f32(step) / 60.0, &cf, &pose, rawptr(&ctx))
			max_toe_rad = max(max_toe_rad, max(abs(cf.left_toe_pitch), abs(cf.right_toe_pitch)))
			// When left foot lifts (`y > 0.04`), stride velocity along +Z must swing it forward (`z` rising).
			if cf.left_foot_pos.y > 0.04 && cf.left_foot_pos.z > -0.25 {
				saw_forward_lift = true
			}
		}
		testing.expect(t, !math.is_nan(cf.pelvis_pos.y) && !math.is_nan(cf.left_foot_pos.z), "Body_Harmonics_Locomotion must produce finite coordinates")
		testing.expect(t, abs(cf.left_foot_pos.z) > 0.005 || abs(cf.right_foot_pos.z) > 0.005, "Body_Harmonics_Locomotion must drive opposing stride swing")
		testing.expect(t, cf.spine_rot != engine.QUAT_IDENTITY, "Body_Harmonics_Locomotion must lean spine cleanly")
		testing.expectf(t, max_toe_rad > 0.05 && max_toe_rad < 0.6, "toe pitch must be in radians (~0.35 rad), got %f", max_toe_rad)
		testing.expect(t, saw_forward_lift, "lifted swing foot must advance forward along +Z")
	}

	// 2. Build an `.Anim_Motion` Body Harmonics Visual Graph and transpile -> check -> lift -> re-transpile.
	g: engine.Visual_Graph
	g.name = strings.clone("test_body_harmonics")
	g.domain = .Anim_Motion
	defer engine.vg_destroy_graph(&g)

	append(&g.variables, engine.VG_Var_Decl{
		name        = strings.clone("phase"),
		pin_type    = .Float,
		default_f32 = 0.0,
	})

	ev_uid := engine.vg_add_node(&g, .Event_Rig_Eval, {0, 0}, "Test_Harmonics")
	param_uid := engine.vg_add_node(&g, .Rig_Get_Blend_Param, {200, 120}, "move_speed")
	if pn := engine.vg_find_node(&g, param_uid); pn != nil && len(pn.inputs) > 1 {
		pn.inputs[1].default_f32 = 0.25
	}
	get_uid := engine.vg_add_node(&g, .Rig_Get_Control, {200, 0}, "Pelvis")
	set_uid := engine.vg_add_node(&g, .Rig_Set_Control, {460, 0}, "Pelvis")
	setv_uid := engine.vg_add_node(&g, .Set_Variable, {720, 0}, "phase")
	if sn := engine.vg_find_node(&g, setv_uid); sn != nil && len(sn.inputs) > 1 {
		sn.inputs[1].default_f32 = 1.5
	}

	append(&g.wires, engine.VG_Wire{from_uid = ev_uid, from_pin = 0, to_uid = set_uid, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = set_uid, from_pin = 0, to_uid = setv_uid, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = get_uid, from_pin = 0, to_uid = set_uid, to_pin = 2})
	append(&g.wires, engine.VG_Wire{from_uid = param_uid, from_pin = 0, to_uid = set_uid, to_pin = 4})

	src := vs.transpile_graph_to_clean_v2_odin(&g, "", context.allocator, "hot_scripts")
	defer delete(src)

	testing.expect(t, strings.contains(src, "@(event = \"rig_eval:Test_Harmonics\")"), "transpiled Odin must carry @(event = \"rig_eval:Test_Harmonics\")")
	testing.expect(t, strings.contains(src, "\"haati:packages/motion\""), "transpiled Odin must import haati:packages/motion")
	testing.expect(t, strings.contains(src, "motion.rig_set_control"), "transpiled Odin must emit motion.rig_set_control")
	testing.expect(t, strings.contains(src, "motion.rig_get_control_pos"), "transpiled Odin must emit motion.rig_get_control_pos")
	testing.expect(t, strings.contains(src, "motion.rig_eval_get_param"), "transpiled Odin must emit motion.rig_eval_get_param")
	testing.expect(t, strings.contains(src, "motion.rig_eval_state_ptr"), "transpiled Odin must bind inline state via motion.rig_eval_state_ptr")

	ok_chk, _, log_chk := common.run_odin_check_source("phase5_rig_harmonics", src)
	testing.expectf(t, ok_chk, "transpiled .Anim_Motion source must pass odin check -vet-unused:\n%s\n---\n%s", log_chk, src)

	// Lift back from Odin source -> Visual_Graph and check node fidelity.
	lifted: engine.Visual_Graph
	defer engine.vg_destroy_graph(&lifted)
	diags, lift_ok := engine.vg_lift_odin_source_to_graph(&lifted, src, "lifted_harmonics")
	testing.expectf(t, lift_ok && len(diags) == 0, "vg_lift_odin_source_to_graph failed: ok=%v, diags=%d", lift_ok, len(diags))
	testing.expect_value(t, lifted.domain, engine.VG_Graph_Domain.Anim_Motion)

	ev_cnt, set_cnt, get_cnt, bp_cnt, setv_cnt, raw_cnt, br_cnt := 0, 0, 0, 0, 0, 0, 0
	for &n in lifted.nodes {
		#partial switch n.kind {
		case .Event_Rig_Eval:      ev_cnt += 1
		case .Rig_Set_Control:     set_cnt += 1
		case .Rig_Get_Control:     get_cnt += 1
		case .Rig_Get_Blend_Param: bp_cnt += 1
		case .Set_Variable:        setv_cnt += 1
		case .Odin_Function_Node:  raw_cnt += 1
		case .Branch_If:           br_cnt += 1
		}
	}
	testing.expect_value(t, ev_cnt, 1)
	testing.expect_value(t, set_cnt, 1)
	testing.expect_value(t, get_cnt, 1)
	testing.expect_value(t, bp_cnt, 1)
	testing.expect_value(t, setv_cnt, 1)
	testing.expect_value(t, raw_cnt, 0)
	testing.expect_value(t, br_cnt, 0)

	// Re-transpile lifted graph and confirm zero -vet-unused errors.
	src2 := vs.transpile_graph_to_clean_v2_odin(&lifted, "", context.allocator, "hot_scripts")
	defer delete(src2)
	ok_chk2, _, log_chk2 := common.run_odin_check_source("phase5_rig_harmonics_roundtrip", src2)
	testing.expectf(t, ok_chk2, "re-transpiled lifted .Anim_Motion source must pass odin check -vet-unused:\n%s\n---\n%s", log_chk2, src2)
}

@(test)
test_track_c_anim_motion_ux_vm_bom_and_vec4_quat :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	prev_alloc := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer {
		context.allocator = prev_alloc
		testing.expectf(t, len(track.allocation_map) == 0, "Track C regression test leaked %d allocations", len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "Track C regression test had %d bad frees", len(track.bad_free_array))
		mem.tracking_allocator_destroy(&track)
	}

	// 1. Vec4 <-> Quat pins must connect cleanly (e.g. rig_euler_deg_to_quat -> Rig_Set_Control.Rot).
	ok_vq, _ := engine.vg_can_connect_pins(
		engine.VG_Pin_Def{pin_type = .Vec4},
		engine.VG_Pin_Def{pin_type = .Quat},
	)
	ok_qv, _ := engine.vg_can_connect_pins(
		engine.VG_Pin_Def{pin_type = .Quat},
		engine.VG_Pin_Def{pin_type = .Vec4},
	)
	testing.expect(t, ok_vq && ok_qv, "Vec4 <-> Quat pins must connect directly for motion quaternions")

	// 2. Anim_Motion graph with non-zero State default + Additive & Scalar Rig_Set_Control + VM native flag.
	g: engine.Visual_Graph
	g.name = strings.clone("test_track_c_harm")
	g.domain = .Anim_Motion
	defer engine.vg_destroy_graph(&g)

	append(&g.variables, engine.VG_Var_Decl{
		name        = strings.clone("stride_amp"),
		pin_type    = .Float,
		default_f32 = 0.65,
	})
	ev_u  := engine.vg_add_node(&g, .Event_Rig_Eval, {0, 0}, "TrackC_Walk")
	add_u := engine.vg_add_node(&g, .Rig_Set_Control, {260, 0}, "add:Pelvis")
	scl_u := engine.vg_add_node(&g, .Rig_Set_Control, {520, 0}, "scalar:Left_Toe")
	sv_u  := engine.vg_add_node(&g, .Set_Variable, {760, 0}, "stride_amp")
	append(&g.wires, engine.VG_Wire{from_uid = ev_u, from_pin = 0, to_uid = add_u, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = add_u, from_pin = 0, to_uid = scl_u, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = scl_u, from_pin = 0, to_uid = sv_u, to_pin = 0})

	// Tier-1 VM must flag Anim_Motion graphs as needs_native_build (never fake-green RAM no-op).
	prog, _ := engine.vg_vm_compile(&g)
	defer engine.vg_vm_destroy(prog)
	testing.expect(t, engine.vg_vm_program_needs_native_build(prog), "Anim_Motion graph must require native build in Tier-1 VM")

	src := vs.transpile_graph_to_clean_v2_odin(&g, "", context.allocator, "hot_scripts")
	defer delete(src)
	testing.expect(t, strings.contains(src, "motion.rig_add_control_offset"), "additive Rig_Set_Control must emit rig_add_control_offset")
	testing.expect(t, strings.contains(src, "motion.rig_set_control_scalar"), "scalar Rig_Set_Control must emit rig_set_control_scalar")
	testing.expect(t, strings.contains(src, "#assert(size_of(State) <= motion.MOTION_RIG_STATE_BYTES)"), "must emit 256B State size assert")
	testing.expect(t, strings.contains(src, "if !st._inited"), "must initialize non-zero Anim_Motion State defaults on first tick")

	ok_chk, _, log_chk := common.run_odin_check_source("track_c_harmonics", src)
	testing.expectf(t, ok_chk, "Track C Anim_Motion source must pass odin check -vet-unused:\n%s\n---\n%s", log_chk, src)

	lifted: engine.Visual_Graph
	defer engine.vg_destroy_graph(&lifted)
	diags, lift_ok := engine.vg_lift_odin_source_to_graph(&lifted, src, "lifted_c")
	testing.expectf(t, lift_ok && len(diags) == 0, "Track C roundtrip lift failed: ok=%v diags=%d", lift_ok, len(diags))
	testing.expect_value(t, len(lifted.variables), 1)

	// 3. kv_tlv UTF-8 BOM stripping and `#`/`;`/`{` flat quoting.
	bom_flat := "\xef\xbb\xbfname = demo\ndescription = \"#sharp\"\n"
	kv_map, ok_kv := catalog.kv_parse_flat(bom_flat, context.temp_allocator)
	testing.expect(t, ok_kv && kv_map["name"] == "demo" && kv_map["description"] == "#sharp", "kv_parse_flat must strip UTF-8 BOM")

	bom_meta := "\xef\xbb\xbfguid = \"12345678-1234-1234-1234-123456789abc\"\nimporter = \"motion\"\n"
	g_s, imp_s, has_i, ok_hdr := catalog.kv_scan_meta_header(transmute([]u8)bom_meta)
	testing.expect(t, ok_hdr && has_i && imp_s == "motion" && len(g_s) == 36, "kv_scan_meta_header must strip UTF-8 BOM")
	tlv_b, ok_tlv := catalog.kv_to_tlv(transmute([]u8)bom_meta, context.temp_allocator)
	testing.expect(t, ok_tlv && len(tlv_b) > 0, "kv_to_tlv must strip UTF-8 BOM")

	fmt_m := catalog.kv_format_plugin_manifest("p", "1234", "#leading comment", nil, false, false, context.temp_allocator)
	reparsed, ok_rp := catalog.kv_parse_flat(fmt_m, context.temp_allocator)
	testing.expect(t, ok_rp && reparsed["description"] == "#leading comment", "kv_format_plugin_manifest must quote leading #/;/{" )
}
