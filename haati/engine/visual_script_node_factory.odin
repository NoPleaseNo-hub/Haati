package engine

// Visual Graph node factory (`vg_add_node`), input descriptors, and dynamic pin configurators (arrays, loops, enums, structs).

import "core:fmt"
import "core:strconv"
import "core:strings"
import hot "hot_api"
import "input"

// =============================================================================
// Node Factory: Spawns Cleanly Configured Niagara & Blueprint Nodes
// =============================================================================

@(private = "file")
_rig_control_target_index :: proc(name: string) -> int {
	switch name {
	case "Pelvis", "pelvis":                       return 0
	case "Spine", "spine":                         return 1
	case "Chest", "chest":                         return 2
	case "Head", "head":                           return 3
	case "Look_At", "LookAt", "look_at":           return 4
	case "Left_Foot", "LeftFoot", "left_foot":     return 5
	case "Right_Foot", "RightFoot", "right_foot":  return 6
	case "Left_Knee_Pole", "LeftKneePole":        return 7
	case "Right_Knee_Pole", "RightKneePole":      return 8
	case "Left_Hand", "LeftHand", "left_hand":     return 9
	case "Right_Hand", "RightHand", "right_hand":  return 10
	case "Left_Elbow_Pole", "LeftElbowPole":      return 11
	case "Right_Elbow_Pole", "RightElbowPole":    return 12
	case "Left_Toe", "LeftToe", "left_toe":        return 13
	case "Right_Toe", "RightToe", "right_toe":     return 14
	case "Residual", "residual":                   return 15
	}
	return 0
}

@(private = "file")
_resolve_dotted_struct_field_type :: proc(
	g:     ^Visual_Graph,
	vname: string,
) -> (pt: hot.Hot_Pin_Type, is_arr: bool, ck: VG_Container_Kind, ctype: string, found: bool) {
	dot := strings.index_byte(vname, '.')
	if g == nil || dot <= 0 || dot + 1 >= len(vname) do return .Float, false, .Single, "", false
	lhs := vname[:dot]
	fld_nm := vname[dot + 1:]
	// First check exact struct name match (`TestMarker.speed`)
	for &sd in g.structs {
		if sd.name == lhs {
			for &f in sd.fields {
				if f.name == fld_nm {
					ct := f.custom_type
					if ct == "" && (f.container_kind == .Fixed_Array || f.container_kind == .Bounded_Array) {
						ct = vg_struct_field_odin_type(g, f, context.temp_allocator)
					}
					return f.pin_type, f.container_kind != .Single, f.container_kind, ct, true
				}
			}
		}
	}
	// Fallback: param-receiver dotted access (`c.speed` where `c: ^TestMarker`) — match first struct field with that name
	for &sd in g.structs {
		for &f in sd.fields {
			if f.name == fld_nm {
				ct := f.custom_type
				if ct == "" && (f.container_kind == .Fixed_Array || f.container_kind == .Bounded_Array) {
					ct = vg_struct_field_odin_type(g, f, context.temp_allocator)
				}
				return f.pin_type, f.container_kind != .Single, f.container_kind, ct, true
			}
		}
	}
	return .Float, false, .Single, "", false
}

vg_configure_call_blueprint_proc :: proc(g: ^Visual_Graph, n: ^VG_Node, proc_name: string) {
	if g == nil || n == nil || n.kind != .Call_Blueprint_Proc do return
	pname := proc_name != "" ? strings.clone(proc_name, context.temp_allocator) : "On_Action"
	if n.title != ""           do delete(n.title)
	if n.hot_proc_target != "" do delete(n.hot_proc_target)
	for &ip in n.inputs  do _vg_destroy_pin_strings(&ip)
	for &op in n.outputs do _vg_destroy_pin_strings(&op)
	clear(&n.inputs)
	clear(&n.outputs)

	n.title           = strings.clone(fmt.tprintf("Call %s()", pname))
	n.hot_proc_target = strings.clone(pname)
	entry := vg_find_custom_proc_node(g, pname)
	n.is_pure = entry != nil && entry.is_pure
	if !n.is_pure {
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
	}
	if entry != nil && len(entry.outputs) > 2 {
		for pi in 2 ..< len(entry.outputs) {
			ep := entry.outputs[pi]
			if ep.pin_type == .Exec || ep.pin_type == .Delegate || ep.split_parent_name != "" do continue
			append(&n.inputs, _vg_clone_pin(&ep, context.allocator))
		}
	}
	if rn := vg_find_proc_return_node(g, pname); rn != nil {
		for &rp in rn.inputs {
			if rp.pin_type == .Exec || rp.pin_type == .Delegate || rp.split_parent_name != "" do continue
			append(&n.outputs, _vg_clone_pin(&rp, context.allocator))
		}
	}
}

vg_add_node :: proc(g: ^Visual_Graph, kind: VG_Node_Kind, pos: [2]f32, custom_name: string = "") -> int {
	g.next_uid += 1
	uid := g.next_uid
	n := VG_Node{
		uid            = uid,
		kind           = kind,
		pos            = pos,
		enabled        = true,
		input_priority = 10,
		debug_key_code = i32(input.Key.G),
	}

	switch kind {
	case .Event_Init:
		n.title = strings.clone("Event: On Init (BeginPlay)")
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})

	case .Event_Tick:
		n.title = strings.clone("Event: On Tick")
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),      pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("dt"),        pin_type = .Float})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Object dt"), pin_type = .Float})

	case .Event_Destroy:
		n.title = strings.clone("Event: On Destroy")
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})

	case .Custom_Proc_Entry:
		pname := custom_name != "" ? custom_name : fmt.tprintf("On_Custom_Event_%d", uid)
		n.title           = strings.clone(pname)
		n.hot_proc_target = strings.clone(pname)
		n.owner_proc      = strings.clone(pname)
		n.odin_body       = strings.clone("// Scoped Procedure Body (`using self` variables active!)\nhot.log_info(\"Custom procedure executed\")")
		// Output 0: `Delegate` handle for wiring directly into `Bind Input Action` / `Bind Delegate`!
		// Output 1: `Exec` body of the procedure!
		// Output 2+: Actual procedure parameters derived 1:1 from the Odin proc signature (zero phantom pins!).
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Delegate"), pin_type = .Delegate})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),     pin_type = .Exec})

	case .Call_Blueprint_Proc:
		vg_configure_call_blueprint_proc(g, &n, custom_name)

	case .Proc_Return:
		pname := custom_name
		n.title = pname != "" ? strings.clone(fmt.tprintf("Return (%s)", pname)) : strings.clone("Return")
		if pname != "" do n.owner_proc = strings.clone(pname)
		entry := pname != "" ? vg_find_custom_proc_node(g, pname) : nil
		n.is_pure = entry != nil && entry.is_pure
		if !n.is_pure {
			append(&n.inputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
		}
		if existing_ret := pname != "" ? vg_find_proc_return_node(g, pname) : nil; existing_ret != nil {
			for &rp in existing_ret.inputs {
				if rp.pin_type == .Exec || rp.split_parent_name != "" do continue
				append(&n.inputs, _vg_clone_pin(&rp, context.allocator))
			}
		} else {
			append(&n.inputs, VG_Pin_Def{name = strings.clone("result"), pin_type = .Float})
		}

	case .Bind_Input_Action:
		act := custom_name != "" ? custom_name : "Jump"
		n.action_name    = strings.clone(act)
		n.trigger_edge   = .Pressed
		n.input_priority = 10
		n.consume_input  = false
		n.title          = strings.clone(fmt.tprintf("Bind Input: %s", act))
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),        pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Target Proc"), pin_type = .Delegate})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),        pin_type = .Exec})

	case .Unbind_Input_Action:
		act := custom_name != "" ? custom_name : "Jump"
		n.action_name = strings.clone(act)
		n.title       = strings.clone(fmt.tprintf("Unbind Input: %s", act))
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})

	case .Bind_Input_Vector:
		n.is_look_vector = (custom_name == "Look")
		n.input_priority = 10
		n.title          = strings.clone(n.is_look_vector ? "Bind Input Vector: Look" : "Bind Input Vector: Move")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),        pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Target Proc"), pin_type = .Delegate})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),        pin_type = .Exec})

	case .Unbind_Input_Vector:
		n.is_look_vector = (custom_name == "Look")
		n.title          = strings.clone(n.is_look_vector ? "Unbind Input Vector: Look" : "Unbind Input Vector: Move")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})

	case .Bind_Debug_Key:
		n.debug_key_code = i32(input.Key.G)
		n.trigger_edge   = .Pressed
		n.title          = strings.clone("[DEV] Bind Debug Key (G)")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),        pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Target Proc"), pin_type = .Delegate})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),        pin_type = .Exec})

	case .Unbind_Debug_Key:
		n.debug_key_code = i32(input.Key.G)
		n.title          = strings.clone("[DEV] Unbind Debug Key (G)")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})

	case .Unbind_All_Inputs:
		n.title = strings.clone("Unbind All Inputs")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})

	case .Delegate_Bind:
		dname := custom_name != "" ? custom_name : (len(g.delegates) > 0 ? g.delegates[0] : "On_Triggered")
		n.delegate_name = strings.clone(dname)
		n.title         = strings.clone(fmt.tprintf("Bind Delegate: %s", dname))
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),        pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Target Proc"), pin_type = .Delegate})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),        pin_type = .Exec})

	case .Delegate_Unbind:
		dname := custom_name != "" ? custom_name : (len(g.delegates) > 0 ? g.delegates[0] : "On_Triggered")
		n.delegate_name = strings.clone(dname)
		n.title         = strings.clone(fmt.tprintf("Unbind Delegate: %s", dname))
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})

	case .Delegate_Broadcast:
		dname := custom_name != "" ? custom_name : (len(g.delegates) > 0 ? g.delegates[0] : "On_Triggered")
		n.delegate_name = strings.clone(dname)
		n.title         = strings.clone(fmt.tprintf("Broadcast: %s", dname))
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),    pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Payload"), pin_type = .Float, default_f32 = 1.0})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),    pin_type = .Exec})

	case .Get_Variable:
		vname := custom_name != "" ? custom_name : (len(g.variables) > 0 ? g.variables[0].name : "phase")
		vtype := hot.Hot_Pin_Type.Float
		varr  := false
		vck   := VG_Container_Kind.Single
		vct   := ""
		if vi := vg_find_var_index(g, vname); vi >= 0 {
			vtype = g.variables[vi].pin_type
			varr  = g.variables[vi].is_array
			vck   = vg_resolve_container_kind(g.variables[vi])
			vct   = g.variables[vi].custom_type_name
			if vct == "" && (vck == .Fixed_Array || vck == .Bounded_Array) {
				vct = vg_var_odin_type_ex(g, g.variables[vi], context.temp_allocator)
			}
		} else if dpt, darr, dck, dct, dok := _resolve_dotted_struct_field_type(g, vname); dok {
			vtype, varr, vck, vct = dpt, darr, dck, dct
		}
		n.var_name   = strings.clone(vname)
		n.var_as_ref = false
		n.title      = strings.clone(fmt.tprintf("Get %s", vname))
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Value (Copy)"), pin_type = vtype, is_array = varr || vck != .Single, container_kind = vck, custom_type_name = vct != "" ? strings.clone(vct) : "", pass_mode = .Copy_Value,   is_addressable = false})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Ref (^Ptr)"),   pin_type = vtype, is_array = varr || vck != .Single, container_kind = vck, custom_type_name = vct != "" ? strings.clone(vct) : "", pass_mode = .By_Reference, is_addressable = true})

	case .Set_Variable:
		vname := custom_name != "" ? custom_name : (len(g.variables) > 0 ? g.variables[0].name : "phase")
		vtype := hot.Hot_Pin_Type.Float
		varr  := false
		vck   := VG_Container_Kind.Single
		vct   := ""
		if vi := vg_find_var_index(g, vname); vi >= 0 {
			vtype = g.variables[vi].pin_type
			varr  = g.variables[vi].is_array
			vck   = vg_resolve_container_kind(g.variables[vi])
			vct   = g.variables[vi].custom_type_name
			if vct == "" && (vck == .Fixed_Array || vck == .Bounded_Array) {
				vct = vg_var_odin_type_ex(g, g.variables[vi], context.temp_allocator)
			}
		} else if dpt, darr, dck, dct, dok := _resolve_dotted_struct_field_type(g, vname); dok {
			vtype, varr, vck, vct = dpt, darr, dck, dct
		}
		n.var_name = strings.clone(vname)
		n.title    = strings.clone(fmt.tprintf("Set %s", vname))
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),  pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Value"), pin_type = vtype, is_array = varr || vck != .Single, container_kind = vck, custom_type_name = vct != "" ? strings.clone(vct) : "", pass_mode = .Copy_Value})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),  pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Out"),   pin_type = vtype, is_array = varr || vck != .Single, container_kind = vck, custom_type_name = vct != "" ? strings.clone(vct) : "", pass_mode = .Copy_Value})

	case .Get_Transform_Pos:
		n.title = strings.clone("Transform Position")
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Pos (Copy)"),     pin_type = .Vec3, pass_mode = .Copy_Value,   is_addressable = false})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Pos Ref (^Vec3)"), pin_type = .Vec3, pass_mode = .By_Reference, is_addressable = true})

	case .Set_Transform_Pos:
		n.title = strings.clone("Set Transform Position")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),     pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("New Pos"),  pin_type = .Vec3, pass_mode = .Copy_Value})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),     pin_type = .Exec})

	case .Math_Float:
		n.title   = strings.clone("Math (Float)")
		n.math_op = .Add
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("A"), pin_type = .Float, default_f32 = 1.0})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("B"), pin_type = .Float, default_f32 = 1.0})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Result"), pin_type = .Float})

	case .Vec3_Scale_Add:
		n.title = strings.clone("Vec3 + Axis * Scale")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Base"),  pin_type = .Vec3})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Axis"),  pin_type = .Vec3, default_vec3 = {0, 1, 0}})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Scale"), pin_type = .Float, default_f32 = 1.0})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Out"),   pin_type = .Vec3})

	case .Branch_If:
		n.title = strings.clone("Branch (If / Else)")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),      pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Condition"), pin_type = .Bool, default_bool = true})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("True"),      pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("False"),     pin_type = .Exec})

	case .Set_Time_Scale:
		n.title         = strings.clone("Set Time Scale")
		n.per_object_ts = true
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),  pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Scale"), pin_type = .Float, default_f32 = 0.25})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),  pin_type = .Exec})

	case .Call_Hot_Proc:
		pname := custom_name != "" ? custom_name : "hot_harmonic_hover"
		if meta, has_meta := hot_proc_find_sig_meta(pname); has_meta {
			n.title           = strings.clone(meta.display_title != "" ? meta.display_title : fmt.tprintf("Call %s", meta.proc_name))
			n.hot_proc_target = strings.clone(meta.proc_name)
			if !meta.is_pure {
				append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
				append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
			}
			for pm in meta.pins {
				p := VG_Pin_Def{
					name             = strings.clone(pm.name),
					pin_type         = pm.pin_type,
					pass_mode        = pm.by_ref ? .By_Reference : .Copy_Value,
					is_addressable   = pm.is_output && pm.by_ref,
					custom_type_name = pm.custom_type != "" ? strings.clone(pm.custom_type) : "",
					default_f32      = pm.default_f32,
					default_f64      = f64(pm.default_f32),
					default_int      = i32(pm.default_i64),
					default_i64      = pm.default_i64,
					default_u64      = u64(pm.default_i64),
					default_bool     = pm.default_bool,
				}
				if pm.is_output {
					append(&n.outputs, p)
				} else {
					append(&n.inputs, p)
				}
			}
		} else {
			n.title           = strings.clone(fmt.tprintf("Call %s", pname))
			n.hot_proc_target = strings.clone(pname)
			append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),      pin_type = .Exec})
			append(&n.inputs,  VG_Pin_Def{name = strings.clone("Amp"),       pin_type = .Float, pass_mode = .Copy_Value,   default_f32 = 0.30})
			append(&n.inputs,  VG_Pin_Def{name = strings.clone("Freq"),      pin_type = .Float, pass_mode = .Copy_Value,   default_f32 = 2.00})
			append(&n.inputs,  VG_Pin_Def{name = strings.clone("Phase Ref"), pin_type = .Float, pass_mode = .By_Reference, default_f32 = 0.00})
			append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),      pin_type = .Exec})
			append(&n.outputs, VG_Pin_Def{name = strings.clone("Out"),       pin_type = .Float})
		}

	case .Odin_Function_Node:
		fn_title := custom_name != "" ? custom_name : fmt.tprintf("Odin Wrangle #%d", uid)
		n.title           = strings.clone(fn_title)
		n.hot_proc_target = strings.clone(custom_name != "" ? custom_name : fmt.tprintf("_htnode_%d", uid))
		n.odin_body       = strings.clone(
			"// Mutate `pos^` by reference (`◆ ^Ref`) using `amp` & `phase^`!\n" +
			"phase^ += dt * freq * math.TAU\n" +
			"wave_y = math.sin(phase^) * amp\n" +
			"pos.y += wave_y * dt\n",
		)
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),  pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("amp"),   pin_type = .Float, pass_mode = .Copy_Value,   default_f32 = 0.35})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("freq"),  pin_type = .Float, pass_mode = .Copy_Value,   default_f32 = 2.00})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("phase"), pin_type = .Float, pass_mode = .By_Reference, default_f32 = 0.00})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("pos"),   pin_type = .Vec3,  pass_mode = .By_Reference})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),   pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("wave_y"), pin_type = .Float})

	case .Anim_Clip_Eval:
		clip := custom_name != "" ? custom_name : "Locomotion_Run"
		n.action_name = strings.clone(clip)
		n.title       = strings.clone(fmt.tprintf("Anim Clip: %s", clip))
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Speed"),     pin_type = .Float, default_f32 = 1.0})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Norm Time"), pin_type = .Float, default_f32 = 0.0})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Pose Weight"), pin_type = .Float})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Phase"),       pin_type = .Float})

	case .Anim_Blend_Layered:
		n.title = strings.clone("Layered Motion Blend")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Base Pose"),  pin_type = .Float, default_f32 = 1.0})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Layer Pose"), pin_type = .Float, default_f32 = 0.0})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Alpha"),      pin_type = .Float, default_f32 = 0.5})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Out Pose"),   pin_type = .Float})

	case .Anim_Spring_Damper:
		n.title = strings.clone("Motion Spring Damper")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Current"), pin_type = .Float, default_f32 = 0.0})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Target"),  pin_type = .Float, default_f32 = 1.0})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Speed"),   pin_type = .Float, default_f32 = 10.0})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Smoothed"), pin_type = .Float})

	case .Anim_IK_Target:
		bone := custom_name != "" ? custom_name : "Foot_L"
		n.action_name = strings.clone(bone)
		n.title       = strings.clone(fmt.tprintf("IK Target: %s", bone))
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),         pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Effector Pos"), pin_type = .Vec3})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("IK Weight"),    pin_type = .Float, default_f32 = 1.0})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),         pin_type = .Exec})

	case .VFX_Emitter_Spawn:
		em := custom_name != "" ? custom_name : "Sparks_Main"
		n.action_name = strings.clone(em)
		n.title       = strings.clone(fmt.tprintf("VFX Emitter: %s", em))
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),       pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Spawn Rate"), pin_type = .Float, default_f32 = 45.0})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Burst"),      pin_type = .Int,   default_int = 0})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),       pin_type = .Exec})

	case .VFX_GPU_Curl_Force:
		n.title = strings.clone("[GPU] Curl & Drag Force")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Velocity"),      pin_type = .Vec3,  default_vec3 = {0, 2, 0}})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Curl Strength"), pin_type = .Float, default_f32 = 1.5})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Drag"),          pin_type = .Float, default_f32 = 0.2})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Next Velocity"), pin_type = .Vec3})

	case .VFX_Color_Size_Life:
		n.title = strings.clone("[GPU] Size Over Life")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Norm Age"),   pin_type = .Float, default_f32 = 0.25})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Start Size"), pin_type = .Float, default_f32 = 0.35})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("End Size"),   pin_type = .Float, default_f32 = 0.02})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Size"),       pin_type = .Float})

	case .Audio_Random_Container:
		n.title = strings.clone("[Audio] Random Container")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Seed"),  pin_type = .Float, default_f32 = 0.5})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Count"), pin_type = .Int,   default_int = 4})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Index"), pin_type = .Int})

	case .Audio_Modulate_Pitch_Vol:
		n.title = strings.clone("[Audio] Modulate Pitch/Vol")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Base"),  pin_type = .Float, default_f32 = 1.0})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Range"), pin_type = .Float, default_f32 = 0.12})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Seed"),  pin_type = .Float, default_f32 = 0.5})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Out"),   pin_type = .Float})

	case .Audio_Bus_Send:
		bn := custom_name != "" ? custom_name : "Music"
		n.action_name = strings.clone(bn)
		n.title       = strings.clone(fmt.tprintf("Audio Bus Send: %s", bn))
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),      pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Volume"),    pin_type = .Float, default_f32 = 1.0})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Cutoff Hz"), pin_type = .Float, default_f32 = 22000.0})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),      pin_type = .Exec})

	case .Audio_Play_Spatial_3D:
		sn := custom_name != "" ? custom_name : "Cue_Impact"
		n.action_name = strings.clone(sn)
		n.title       = strings.clone(fmt.tprintf("Play Spatial 3D: %s", sn))
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),   pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Pos"),    pin_type = .Vec3})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Volume"), pin_type = .Float, default_f32 = 1.0})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Pitch"),  pin_type = .Float, default_f32 = 1.0})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),   pin_type = .Exec})

	case .AI_Find_Path_Move:
		n.title = strings.clone("[AI] Find Path & Move")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),       pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Target Pos"), pin_type = .Vec3})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Speed"),      pin_type = .Float, default_f32 = 4.5})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),       pin_type = .Exec})

	case .AI_Check_Arrival:
		n.title = strings.clone("[AI] Check Arrival")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Tolerance"), pin_type = .Float, default_f32 = 0.25})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Arrived"),   pin_type = .Bool})

	case .EQS_Run_Query:
		n.title = strings.clone("[AI] EQS Run Query")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),        pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Origin"),      pin_type = .Vec3})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Target Pos"),  pin_type = .Vec3})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Radius"),      pin_type = .Float, default_f32 = 16.0})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Step Size"),   pin_type = .Float, default_f32 = 2.0})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("On Complete"), pin_type = .Delegate})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),        pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Query ID"),    pin_type = .Int64})

	case .Sequence:
		n.title = strings.clone("Sequence")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),   pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Then 0"), pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Then 1"), pin_type = .Exec})

	case .For_Loop:
		n.title = strings.clone("For Loop")
		vg_configure_for_loop(g, &n, .Range_Inclusive, custom_name)

	case .Break_Loop:
		n.title = strings.clone("Break Loop")
		append(&n.inputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})

	case .Continue_Loop:
		n.title = strings.clone("Continue Loop")
		append(&n.inputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})

	case .Switch_Value:
		vg_configure_switch_node(g, &n, custom_name)

	case .BitSet_Op:
		vg_configure_bitset_op(g, &n, .Set_Flag, custom_name)

	case .Make_Struct:
		vg_sync_struct_node_pins(g, &n, custom_name)

	case .Break_Struct:
		vg_sync_struct_node_pins(g, &n, custom_name)

	case .Array_Op:
		vg_configure_array_op(g, &n, .Get_Copy, custom_name)

	case .Defer_Exec:
		n.title = strings.clone("Defer (Scoped Cleanup)")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),             pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),             pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Deferred Cleanup"), pin_type = .Exec})

	case .Or_Branch:
		n.title = strings.clone("Or Else (val, ok)")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),  pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Value"), pin_type = .Float, default_f32 = 0.0})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Ok"),    pin_type = .Bool,  default_bool = true})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Valid"),  pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Failed"), pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Value"),  pin_type = .Float})

	case .Auto_Cast:
		n.title = strings.clone("Cast")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("In"),  pin_type = .Float})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Out"), pin_type = .Int})

	case .Reroute_Knot:
		n.title = strings.clone("Reroute")
		pt := custom_name == "Exec" ? hot.Hot_Pin_Type.Exec : hot.Hot_Pin_Type.Float
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("In"),  pin_type = pt})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Out"), pin_type = pt})

	case .Delay_Timer:
		n.title = strings.clone("Delay Timer")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),     pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Duration"), pin_type = .Float, default_f32 = 1.0})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Reset"),    pin_type = .Bool,  default_bool = false})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Active"),    pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Completed"), pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Elapsed"),   pin_type = .Float})

	case .Cooldown_Gate:
		n.title = strings.clone("Cooldown Gate")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),     pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Duration"), pin_type = .Float, default_f32 = 1.0})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Reset"),    pin_type = .Bool,  default_bool = false})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Ready"),     pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Blocked"),   pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Remaining"), pin_type = .Float})

	case .Spawn_Prefab:
		n.title = strings.clone("Spawn Prefab")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),   pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Prefab"), pin_type = .Asset, default_str = strings.clone(custom_name)})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Pos"),    pin_type = .Vec3})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Rot"),    pin_type = .Quat,  default_vec4 = {0, 0, 0, 1}})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),    pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Spawned"), pin_type = .Entity})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Success"), pin_type = .Bool})

	case .Destroy_Entity:
		n.title = strings.clone("Destroy Entity")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),   pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Target"), pin_type = .Entity})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),   pin_type = .Exec})

	case .Physics_Raycast:
		n.title = strings.clone("[Physics] Raycast")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),     pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Origin"),   pin_type = .Vec3})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Dir"),      pin_type = .Vec3,  default_vec3 = {0, -1, 0}})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Max Dist"), pin_type = .Float, default_f32  = 100.0})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Mask"),     pin_type = .U32,   default_u64  = 0xFFFFFFFF})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),   pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Hit"),    pin_type = .Bool})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Point"),  pin_type = .Vec3})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Normal"), pin_type = .Vec3})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Dist"),   pin_type = .Float})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Entity"), pin_type = .Entity})

	case .Physics_Overlap_Sphere:
		n.title = strings.clone("[Physics] Overlap Sphere")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),   pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Center"), pin_type = .Vec3})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Radius"), pin_type = .Float, default_f32 = 3.0})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Mask"),   pin_type = .U32,   default_u64 = 0xFFFFFFFF})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),           pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Count"),          pin_type = .Int})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Closest Entity"), pin_type = .Entity})

	case .Physics_Add_Impulse:
		n.title = strings.clone("[Physics] Add Impulse")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),       pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Target"),     pin_type = .Entity})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Impulse"),    pin_type = .Vec3, default_vec3 = {0, 8, 0}})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Vel Change"), pin_type = .Bool, default_bool = false})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),       pin_type = .Exec})

	case .Event_On_Trigger:
		n.title = strings.clone("Event: On Trigger")
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),         pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Other Entity"), pin_type = .Entity})

	case .Event_On_Hit:
		n.title = strings.clone("Event: On Hit")
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),         pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Other Entity"), pin_type = .Entity})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Point"),        pin_type = .Vec3})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Normal"),       pin_type = .Vec3})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Impulse"),      pin_type = .Float})

	case .Event_On_Overlap_Enter:
		n.title = strings.clone("Event: On Overlap Enter")
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),         pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Other Entity"), pin_type = .Entity})

	case .Event_On_Overlap_Exit:
		n.title = strings.clone("Event: On Overlap Exit")
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),         pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Other Entity"), pin_type = .Entity})

	case .Event_On_Gameplay_Event:
		tag_s := custom_name != "" ? custom_name : "Gameplay.Custom"
		n.action_name = strings.clone(tag_s)
		n.title = strings.clone(fmt.tprintf("Event: On Gameplay (%s)", tag_s))
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),   pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Sender"), pin_type = .Entity})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Tag"),    pin_type = .Gameplay_Tag})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Vec"),    pin_type = .Vec4})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Flags"),  pin_type = .U32})

	case .Emit_Gameplay_Event:
		tag_s := custom_name != "" ? custom_name : "Gameplay.Custom"
		n.action_name = strings.clone(tag_s)
		n.title = strings.clone("Emit Gameplay Event")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),   pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Tag"),    pin_type = .String, default_str = strings.clone(tag_s)})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Target"), pin_type = .Entity})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Vec"),    pin_type = .Vec4})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Flags"),  pin_type = .U32})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),    pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Tag Out"), pin_type = .Gameplay_Tag})

	case .Event_Rig_Eval:
		nm := custom_name != "" ? custom_name : "Body_Harmonics_Eval"
		n.action_name = strings.clone(nm)
		n.title = strings.clone(fmt.tprintf("Event: Rig Eval (%s)", nm))
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),   pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Entity"), pin_type = .Entity})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Dt"),     pin_type = .Float})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Time"),   pin_type = .Float})

	case .Rig_Get_Control:
		tgt := custom_name != "" ? custom_name : "Pelvis"
		tidx := _rig_control_target_index(tgt)
		n.action_name = strings.clone(tgt)
		n.is_pure = true
		n.title = strings.clone(fmt.tprintf("[Rig] Get Control (%s)", tgt))
		append(&n.inputs, VG_Pin_Def{
			name          = strings.clone("Target"),
			pin_type      = .Enum_U8,
			enum_variants = strings.clone(RIG_CONTROL_TARGET_ENUM_VARIANTS),
			default_int   = i32(tidx),
			default_u64   = u64(tidx),
		})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Pos"),    pin_type = .Vec3})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Rot"),    pin_type = .Quat})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Scalar"), pin_type = .Float})

	case .Rig_Set_Control:
		raw_tgt := custom_name != "" ? custom_name : "Pelvis"
		mode := 0
		tgt := raw_tgt
		if strings.has_prefix(raw_tgt, "add:") {
			mode = 1
			tgt = raw_tgt[4:]
		} else if strings.has_prefix(raw_tgt, "scalar:") {
			mode = 2
			tgt = raw_tgt[7:]
		}
		if tgt == "" do tgt = "Pelvis"
		tidx := _rig_control_target_index(tgt)
		n.action_name = strings.clone(tgt)
		n.math_op = VG_Math_Op(mode)
		n.title = strings.clone(mode == 1 ? "[Rig] Add Control Offset" : (mode == 2 ? "[Rig] Set Control Scalar" : "[Rig] Set Control"))
		append(&n.inputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
		append(&n.inputs, VG_Pin_Def{
			name          = strings.clone("Target"),
			pin_type      = .Enum_U8,
			enum_variants = strings.clone(RIG_CONTROL_TARGET_ENUM_VARIANTS),
			default_int   = i32(tidx),
			default_u64   = u64(tidx),
		})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Pos"),    pin_type = .Vec3})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Rot"),    pin_type = .Quat,  default_vec4 = {0, 0, 0, 1}})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone(mode == 2 ? "Value" : "Weight"), pin_type = .Float, default_f32  = mode == 2 ? 0.0 : 1.0})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),   pin_type = .Exec})

	case .Rig_Get_Blend_Param:
		pnm := custom_name != "" ? custom_name : "move_speed"
		n.action_name = strings.clone(pnm)
		n.is_pure = true
		n.title = strings.clone("[Rig] Get Blend Param")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Param"),    pin_type = .String, default_str = strings.clone(pnm)})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Fallback"), pin_type = .Float,  default_f32 = 0.0})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Value"),    pin_type = .Float})

	case .CSG_Brush_Stamp:
		n.title = strings.clone("[CSG] Stamp Blast / Cut")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),      pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("World Pos"), pin_type = .Vec3})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Radius"),    pin_type = .Float, default_f32 = 1.6})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Impulse"),   pin_type = .Float, default_f32 = 12.0})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),           pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Affected Count"), pin_type = .Int})

	case .CSG_Bend_Beam:
		n.title = strings.clone("[Destruct] Bend Beam / Pole")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),          pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("World Pos"),     pin_type = .Vec3})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Hit Dir"),       pin_type = .Vec3,  default_vec3 = {0, 0, 1}})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Beam Axis"),     pin_type = .Vec3,  default_vec3 = {0, 1, 0}})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Radius"),        pin_type = .Float, default_f32 = 1.2})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Angle Rad"),     pin_type = .Float, default_f32 = 0.45})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Auto Fracture"), pin_type = .Float, default_f32 = 1.05})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),          pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Affected"),      pin_type = .Int})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Fractured"),     pin_type = .Bool})

	case .CSG_Dent_Stamp:
		n.title = strings.clone("[Destruct] Dent Stamp")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),      pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("World Pos"), pin_type = .Vec3})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Normal"),    pin_type = .Vec3,  default_vec3 = {0, 1, 0}})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Radius"),    pin_type = .Float, default_f32 = 1.2})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Depth"),     pin_type = .Float, default_f32 = 0.35})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),      pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Affected"),  pin_type = .Int})

	case .CSG_Slice_Plane:
		n.title = strings.clone("[Destruct] Slice Plane")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),         pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("World Pos"),    pin_type = .Vec3})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Plane Normal"), pin_type = .Vec3,  default_vec3 = {0, 1, 0}})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Split Gap"),    pin_type = .Float, default_f32 = 0.0})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),         pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Sliced"),       pin_type = .Int})

	case .CSG_Paint_Damage_Mat:
		n.title = strings.clone("[Destruct] Paint Damage Material")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),             pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Target"),           pin_type = .Entity})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Material"),         pin_type = .String, default_str = strings.clone("")})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Strain Threshold"), pin_type = .Float,  default_f32 = 0.35})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),             pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Applied"),          pin_type = .Bool})

	case .Get_Transform_Axes:
		n.title = strings.clone("[Transform] Get Axes (Forward / Right / Up / Euler)")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Target"),    pin_type = .Entity})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Forward"),   pin_type = .Vec3})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Right"),     pin_type = .Vec3})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Up"),        pin_type = .Vec3})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Euler Deg"), pin_type = .Vec3})

	case .Set_Transform_Euler:
		n.title = strings.clone("[Transform] Set Rotation (Euler Deg)")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),   pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Target"), pin_type = .Entity})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Pitch"),  pin_type = .Float})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Yaw"),    pin_type = .Float})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Roll"),   pin_type = .Float})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),   pin_type = .Exec})

	case .Get_Component:
		cname := custom_name != "" ? custom_name : "Light"
		n.title = strings.clone(fmt.tprintf("Get Component: %s", cname))
		n.target_var_or_type = strings.clone(cname)
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),   pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Target"), pin_type = .Entity})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),      pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Component"), pin_type = .Raw_Ptr, custom_type_name = strings.clone(cname)})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Found"),     pin_type = .Bool})

	case .Print_String:
		n.title = strings.clone("Print String")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),            pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Text"),            pin_type = .String, default_str = strings.clone(custom_name != "" ? custom_name : "Hello")})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Print to Screen"), pin_type = .Bool,   default_bool = true})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Print to Log"),    pin_type = .Bool,   default_bool = true})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Duration"),        pin_type = .Float,  default_f32 = 3.0})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Color"),           pin_type = .Vec3,   custom_type_name = strings.clone("[3]u8"), default_vec3 = vg_rgb_u8_to_vec3({51, 219, 255})})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),            pin_type = .Exec})

	case .Print_String_3D:
		n.title = strings.clone("Print String 3D")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),            pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Text"),            pin_type = .String, default_str = strings.clone(custom_name != "" ? custom_name : "Hello")})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("World Pos"),       pin_type = .Vec3,   default_vec3 = {0, 2, 0}})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Print to Screen"), pin_type = .Bool,   default_bool = true})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Print to Log"),    pin_type = .Bool,   default_bool = true})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Duration"),        pin_type = .Float,  default_f32 = 3.0})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Color"),           pin_type = .Vec3,   custom_type_name = strings.clone("[3]u8"), default_vec3 = vg_rgb_u8_to_vec3({255, 235, 89})})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Font Scale"),      pin_type = .Float,  default_f32 = 1.0})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),            pin_type = .Exec})

	case .Make_Vec2:
		n.title = strings.clone("Make Vec2")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("X"),    pin_type = .Float})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Y"),    pin_type = .Float})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Vec2"), pin_type = .Vec2})

	case .Make_Vec3:
		n.title = strings.clone("Make Vec3")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("X"),    pin_type = .Float})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Y"),    pin_type = .Float})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Z"),    pin_type = .Float})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Vec3"), pin_type = .Vec3})

	case .Make_Vec4:
		n.title = strings.clone("Make Vec4")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("X"),    pin_type = .Float})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Y"),    pin_type = .Float})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Z"),    pin_type = .Float})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("W"),    pin_type = .Float, default_f32 = 1.0})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Vec4"), pin_type = .Vec4})

	case .Make_Color:
		n.title = strings.clone("Make Color (RGBA)")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Color"), pin_type = .Vec4, default_vec4 = {0.20, 0.86, 1.0, 1.0}})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Color"), pin_type = .Vec4})

	case .Make_Literal:
		lit_kind := strings.to_lower(strings.trim_space(custom_name), context.temp_allocator)
		pt := hot.Hot_Pin_Type.Float
		def_title := "Literal Float (f32)"
		def_f32 := f32(1.0)
		def_bool := false
		def_str := ""
		switch lit_kind {
		case "f64":
			pt = .F64
			def_title = "Literal Float (f64)"
			def_f32 = 1.0
		case "i32", "int":
			pt = .Int
			def_title = "Literal Int (i32)"
			def_f32 = 0
		case "i64":
			pt = .Int64
			def_title = "Literal Int (i64)"
			def_f32 = 0
		case "bool":
			pt = .Bool
			def_title = "Literal Bool"
			def_f32 = 0
			def_bool = true
		case "string", "cstring":
			pt = .String
			def_title = "Literal String"
			def_f32 = 0
			def_str = "Hello"
		case "u8", "byte":
			pt = .U8
			def_title = "Literal Byte (u8)"
			def_f32 = 0
		case "u16":
			pt = .U16
			def_title = "Literal UInt (u16)"
			def_f32 = 0
		case "u32":
			pt = .U32
			def_title = "Literal UInt (u32)"
			def_f32 = 0
		case "u64":
			pt = .U64
			def_title = "Literal UInt (u64)"
			def_f32 = 0
		}
		n.title = strings.clone(def_title)
		n.target_var_or_type = strings.clone(lit_kind != "" ? lit_kind : "f32")
		in_pin := VG_Pin_Def{
			name         = strings.clone("Value"),
			pin_type     = pt,
			default_f32  = def_f32,
			default_f64  = f64(def_f32),
			default_bool = def_bool,
			default_str  = def_str != "" ? strings.clone(def_str) : "",
		}
		out_pin := VG_Pin_Def{
			name     = strings.clone("Value"),
			pin_type = pt,
		}
		append(&n.inputs, in_pin)
		append(&n.outputs, out_pin)

	case .Math_Expr:
		expr_init := strings.trim_space(custom_name) != "" ? strings.trim_space(custom_name) : "a + b"
		n.title     = strings.clone("Math Expression")
		n.math_expr = strings.clone(expr_init)
		vg_sync_math_expr_pins(nil, &n)

	case .Call_Proc:
		pname := strings.trim_space(custom_name) != "" ? strings.trim_space(custom_name) : "proc"
		n.title           = strings.clone(pname)
		n.hot_proc_target = strings.clone(pname)
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})

	case .Make_Array:
		et := strings.trim_space(custom_name) != "" ? strings.trim_space(custom_name) : "f32"
		vg_configure_make_array(g, &n, et, 2)

	case .Bind_Input_Batch:
		n.title = strings.clone("Bind Input Array (Batch)")
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),   pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Inputs"), pin_type = .Struct_Val, container_kind = .Slice, is_array = true, custom_type_name = strings.clone("hot.Hot_Input_Desc")})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),   pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Bound"),  pin_type = .Int})
	}

	append(&g.nodes, n)
	return uid
}

// Encodes a compact inline `hot.Hot_Input_Desc` row for `Make_Array` pin `default_str` persistence:
// `"<action>|<target_proc>|<edge>|<priority>|<state_mask>|<passthrough>[|<mask_expr>]"`
vg_format_input_desc_row :: proc(
	action:      string,
	target_proc: string,
	edge:        hot.Hot_Trigger_Edge = .Pressed,
	priority:    u8   = 1,
	state_mask:  u32  = 0,
	passthrough: bool = false,
	allocator := context.temp_allocator,
	mask_expr:   string = "",
) -> string {
	edge_s := "Pressed"
	switch edge {
	case .Pressed:  edge_s = "Pressed"
	case .Released: edge_s = "Released"
	case .Both:     edge_s = "Both"
	case .Held:     edge_s = "Held"
	}
	me := strings.trim_space(mask_expr)
	if me != "" {
		return fmt.aprintf("%s|%s|%s|%d|%d|%v|%s", action, target_proc, edge_s, priority, state_mask, passthrough, me, allocator = allocator)
	}
	return fmt.aprintf("%s|%s|%s|%d|%d|%v", action, target_proc, edge_s, priority, state_mask, passthrough, allocator = allocator)
}

// Decodes a compact inline `hot.Hot_Input_Desc` row from `Make_Array` pin `default_str`.
vg_parse_input_desc_row :: proc(row: string) -> (
	action:      string,
	target_proc: string,
	edge:        hot.Hot_Trigger_Edge,
	priority:    u8,
	state_mask:  u32,
	passthrough: bool,
) {
	priority = 1
	edge     = .Pressed
	if row == "" do return
	parts := strings.split_n(row, "|", 7, context.temp_allocator)
	if len(parts) >= 1 do action      = strings.trim_space(parts[0])
	if len(parts) >= 2 do target_proc = strings.trim_space(parts[1])
	if len(parts) >= 3 {
		switch strings.trim_space(parts[2]) {
		case "Released", "1": edge = .Released
		case "Both",     "2": edge = .Both
		case "Held",     "3": edge = .Held
		case:                 edge = .Pressed
		}
	}
	if len(parts) >= 4 {
		if pv, ok_p := strconv.parse_int(strings.trim_space(parts[3])); ok_p {
			priority = u8(clamp(pv, 0, HOT_INPUT_MAX_PRIORITY))
		}
	}
	if len(parts) >= 5 {
		if mv, ok_m := strconv.parse_u64(strings.trim_space(parts[4])); ok_m {
			state_mask = u32(mv)
		}
	}
	if len(parts) >= 6 {
		passthrough = strings.trim_space(parts[5]) == "true"
	}
	return
}

// Returns the optional symbolic `state_mask` Odin expression preserved in field `[6]` of a `Hot_Input_Desc` row (e.g. `hot.bit_of(Move_Mode.Air)`).
vg_parse_input_desc_row_mask_expr :: proc(row: string) -> string {
	if row == "" do return ""
	parts := strings.split_n(row, "|", 7, context.temp_allocator)
	if len(parts) >= 7 {
		return strings.trim_space(parts[6])
	}
	return ""
}

@(private = "package")
_vg_make_array_elem_pin_type :: proc(elem_type: string) -> (pt: hot.Hot_Pin_Type, cust: string) {
	switch strings.trim_space(elem_type) {
	case "f32", "float":      return .Float,  ""
	case "f64":               return .F64,    ""
	case "i32":               return .Int,    ""
	case "int":               return .Int64,  "int"
	case "i64":               return .Int64,  ""
	case "u8", "byte":        return .U8,     ""
	case "u32":               return .U32,    ""
	case "u64":               return .U64,    ""
	case "bool":              return .Bool,   ""
	case "string":            return .String, "string"
	case "cstring":           return .String, ""
	case "[2]f32":            return .Vec2,   ""
	case "[3]f32":            return .Vec3,   ""
	case "[4]f32":            return .Vec4,   ""
	case "hot.Hot_Entity":    return .Entity, ""
	case:                     return .Struct_Val, strings.trim_space(elem_type)
	}
}

// Configures (or retypes) a reusable `Make_Array` node (`[]T{...}`) with `count` element pins.
vg_configure_make_array :: proc(g: ^Visual_Graph, n: ^VG_Node, elem_type: string, count: int = 2) {
	if n == nil do return
	et := strings.trim_space(elem_type)
	if et == "" do et = "f32"
	pt, cust := _vg_make_array_elem_pin_type(et)

	if n.target_var_or_type != "" do delete(n.target_var_or_type)
	n.target_var_or_type = strings.clone(et)
	if n.title != "" do delete(n.title)
	n.title = strings.clone(fmt.tprintf("Make Array (%s)", et))
	n.is_pure = true

	_vg_clear_node_pins(n)
	cnt := clamp(count, 0, 64)
	for i in 0 ..< cnt {
		def_s := ""
		if et == "hot.Hot_Input_Desc" || et == "Hot_Input_Desc" {
			def_s = vg_format_input_desc_row(i == 0 ? "Jump" : "Fire", "", .Pressed, 1, 0, false, context.allocator)
		}
		append(&n.inputs, VG_Pin_Def{
			name             = strings.clone(fmt.tprintf("[%d]", i)),
			pin_type         = pt,
			custom_type_name = cust != "" ? strings.clone(cust) : "",
			default_str      = def_s,
		})
	}
	append(&n.outputs, VG_Pin_Def{
		name             = strings.clone("Array"),
		pin_type         = pt,
		container_kind   = .Slice,
		is_array         = true,
		custom_type_name = cust != "" ? strings.clone(cust) : "",
	})
	if g != nil {
		for wi := len(g.wires) - 1; wi >= 0; wi -= 1 {
			w := g.wires[wi]
			if w.to_uid != n.uid && w.from_uid != n.uid do continue
			sn := vg_find_node(g, w.from_uid)
			dn := vg_find_node(g, w.to_uid)
			if sn == nil || dn == nil ||
			   w.from_pin < 0 || w.from_pin >= len(sn.outputs) ||
			   w.to_pin < 0 || w.to_pin >= len(dn.inputs) {
				ordered_remove(&g.wires, wi)
			} else if ok_c, _ := vg_can_connect_pins(sn.outputs[w.from_pin], dn.inputs[w.to_pin]); !ok_c {
				ordered_remove(&g.wires, wi)
			}
		}
	}
}

vg_make_array_add_element :: proc(g: ^Visual_Graph, n: ^VG_Node) {
	_ = g
	if n == nil || n.kind != .Make_Array || len(n.inputs) >= 64 do return
	et := n.target_var_or_type != "" ? n.target_var_or_type : "f32"
	pt, cust := _vg_make_array_elem_pin_type(et)
	idx := len(n.inputs)
	def_s := ""
	if et == "hot.Hot_Input_Desc" || et == "Hot_Input_Desc" {
		def_s = vg_format_input_desc_row("Jump", "", .Pressed, 1, 0, false, context.allocator)
	}
	append(&n.inputs, VG_Pin_Def{
		name             = strings.clone(fmt.tprintf("[%d]", idx)),
		pin_type         = pt,
		custom_type_name = cust != "" ? strings.clone(cust) : "",
		default_str      = def_s,
	})
}

vg_make_array_remove_element :: proc(g: ^Visual_Graph, n: ^VG_Node, idx: int) {
	if n == nil || n.kind != .Make_Array || idx < 0 || idx >= len(n.inputs) do return
	_vg_destroy_pin_strings(&n.inputs[idx])
	ordered_remove(&n.inputs, idx)
	for &ip, ii in n.inputs {
		if ip.name != "" do delete(ip.name)
		ip.name = strings.clone(fmt.tprintf("[%d]", ii))
	}
	if g != nil {
		for wi := len(g.wires) - 1; wi >= 0; wi -= 1 {
			if g.wires[wi].to_uid == n.uid {
				if g.wires[wi].to_pin == idx {
					ordered_remove(&g.wires, wi)
				} else if g.wires[wi].to_pin > idx {
					g.wires[wi].to_pin -= 1
				}
			}
		}
	}
}

_vg_clear_node_pins :: proc(n: ^VG_Node) {
	for &p in n.inputs  do _vg_destroy_pin_strings(&p)
	for &p in n.outputs do _vg_destroy_pin_strings(&p)
	clear(&n.inputs)
	clear(&n.outputs)
}

_vg_find_first_array_var :: proc(g: ^Visual_Graph) -> string {
	if g == nil do return ""
	for v in g.variables {
		if v.is_array do return v.name
	}
	return ""
}

_vg_resolve_array_elem_type :: proc(g: ^Visual_Graph, var_name: string) -> (pt: hot.Hot_Pin_Type, custom_t: string) {
	if vi := vg_find_var_index(g, var_name); vi >= 0 {
		return g.variables[vi].pin_type, g.variables[vi].custom_type_name
	}
	return .Float, ""
}

vg_configure_for_loop :: proc(g: ^Visual_Graph, n: ^VG_Node, mode: VG_For_Mode, target_var: string = "") {
	if n == nil do return
	n.for_mode = mode
	vname := target_var
	if vname == "" && n.target_var_or_type != "" {
		vname = n.target_var_or_type
	} else if vname == "" && (mode == .For_In_Value || mode == .For_In_Ref) {
		vname = _vg_find_first_array_var(g)
	}
	if n.target_var_or_type != vname {
		delete(n.target_var_or_type)
		n.target_var_or_type = vname != "" ? strings.clone(vname) : ""
	}
	_vg_clear_node_pins(n)
	append(&n.inputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
	append(&n.outputs, VG_Pin_Def{name = strings.clone("Loop Body"), pin_type = .Exec})
	append(&n.outputs, VG_Pin_Def{name = strings.clone("Index"),     pin_type = .Int})
	append(&n.outputs, VG_Pin_Def{name = strings.clone("Completed"), pin_type = .Exec})
	delete(n.title)
	switch mode {
	case .Range_Inclusive:
		n.title = strings.clone("For Loop")
		append(&n.inputs, VG_Pin_Def{name = strings.clone("First Index"), pin_type = .Int, default_int = 0})
		append(&n.inputs, VG_Pin_Def{name = strings.clone("Last Index"),  pin_type = .Int, default_int = 4})
	case .Range_Half_Open:
		n.title = strings.clone("For Loop (..<)")
		append(&n.inputs, VG_Pin_Def{name = strings.clone("First Index"), pin_type = .Int, default_int = 0})
		append(&n.inputs, VG_Pin_Def{name = strings.clone("End (<)"),     pin_type = .Int, default_int = 4})
	case .For_In_Value, .For_In_Ref:
		elem_pt, elem_ct := _vg_resolve_array_elem_type(g, vname)
		is_ref := (mode == .For_In_Ref)
		n.title = strings.clone(fmt.tprintf(is_ref ? "For &Elem in %s" : "For Elem in %s", vname != "" ? vname : "arr"))
		append(&n.outputs, VG_Pin_Def{
			name             = strings.clone(is_ref ? "Element (^Ref)" : "Element"),
			pin_type         = elem_pt,
			custom_type_name = elem_ct != "" ? strings.clone(elem_ct) : "",
			pass_mode        = is_ref ? .By_Reference : .Copy_Value,
			is_addressable   = is_ref,
		})
	case .Condition:
		n.title = strings.clone("For (While Condition)")
		append(&n.inputs, VG_Pin_Def{name = strings.clone("Condition"), pin_type = .Bool, default_bool = true})
	}
}

vg_configure_array_op :: proc(g: ^Visual_Graph, n: ^VG_Node, mode: VG_Array_Op_Mode, target_var: string = "") {
	if n == nil do return
	n.sub_op = int(mode)
	vname := target_var
	if vname == "" && n.target_var_or_type != "" {
		vname = n.target_var_or_type
	} else if vname == "" {
		vname = _vg_find_first_array_var(g)
	}
	if n.target_var_or_type != vname {
		delete(n.target_var_or_type)
		n.target_var_or_type = vname != "" ? strings.clone(vname) : ""
	}
	elem_pt, elem_ct := _vg_resolve_array_elem_type(g, vname)
	_vg_clear_node_pins(n)
	delete(n.title)

	ct := elem_ct != "" ? strings.clone(elem_ct) : ""
	ct2 := elem_ct != "" ? strings.clone(elem_ct) : ""
	switch mode {
	case .Get_Copy:
		delete(ct2)
		n.title = strings.clone(fmt.tprintf("Array Get: %s", vname != "" ? vname : "arr"))
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Index"), pin_type = .Int, default_int = 0})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Value"), pin_type = elem_pt, custom_type_name = ct, pass_mode = .Copy_Value})
	case .Get_Ref:
		delete(ct2)
		n.title = strings.clone(fmt.tprintf("Array Get Ref (^T): %s", vname != "" ? vname : "arr"))
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Index"),      pin_type = .Int, default_int = 0})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Elem (^Ptr)"), pin_type = elem_pt, custom_type_name = ct, pass_mode = .By_Reference, is_addressable = true})
	case .Len:
		delete(ct); delete(ct2)
		n.title = strings.clone(fmt.tprintf("Array Len: %s", vname != "" ? vname : "arr"))
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Count"), pin_type = .Int})
	case .Set_Elem:
		delete(ct2)
		n.title = strings.clone(fmt.tprintf("Array Set: %s", vname != "" ? vname : "arr"))
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),  pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Index"), pin_type = .Int, default_int = 0})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Value"), pin_type = elem_pt, custom_type_name = ct})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),  pin_type = .Exec})
	case .Append:
		delete(ct2)
		n.title = strings.clone(fmt.tprintf("Array Append: %s", vname != "" ? vname : "arr"))
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),  pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Value"), pin_type = elem_pt, custom_type_name = ct})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),  pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Ok"),    pin_type = .Bool})
	case .Pop:
		delete(ct2)
		n.title = strings.clone(fmt.tprintf("Array Pop: %s", vname != "" ? vname : "arr"))
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),  pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),  pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Value"), pin_type = elem_pt, custom_type_name = ct})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Valid"), pin_type = .Bool})
	case .Clear:
		delete(ct); delete(ct2)
		n.title = strings.clone(fmt.tprintf("Array Clear: %s", vname != "" ? vname : "arr"))
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
	case .Swap_Remove:
		delete(ct); delete(ct2)
		n.title = strings.clone(fmt.tprintf("Array Swap Remove: %s", vname != "" ? vname : "arr"))
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),  pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Index"), pin_type = .Int, default_int = 0})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),  pin_type = .Exec})
	case .Sub_Slice:
		delete(ct2)
		n.title = strings.clone(fmt.tprintf("Array Sub-Slice: %s", vname != "" ? vname : "arr"))
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Start"), pin_type = .Int, default_int = 0})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("End"),   pin_type = .Int, default_int = 1})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Slice"), pin_type = elem_pt, custom_type_name = ct, is_array = true, container_kind = .Slice})
	}
}

vg_configure_bitset_op :: proc(g: ^Visual_Graph, n: ^VG_Node, mode: VG_BitSet_Op_Mode, enum_name: string = "") {
	if n == nil do return
	n.sub_op = int(mode)
	en := enum_name
	if en == "" && n.target_var_or_type != "" {
		en = n.target_var_or_type
	} else if en == "" && g != nil && len(g.enums) > 0 {
		en = g.enums[0].name
	}
	if n.target_var_or_type != en {
		delete(n.target_var_or_type)
		n.target_var_or_type = en != "" ? strings.clone(en) : ""
	}
	_vg_clear_node_pins(n)
	delete(n.title)
	op_names := [VG_BitSet_Op_Mode]string{.Set_Flag = "BitSet +", .Clear_Flag = "BitSet -", .Toggle_Flag = "BitSet ~", .Has_Flag = "BitSet Has?", .Is_Empty = "BitSet Empty?"}
	n.title = strings.clone(fmt.tprintf("%s %s", op_names[mode], en))
	bs_ct := en != "" ? strings.clone(en) : ""
	en_ct := en != "" ? strings.clone(en) : ""
	out_ct := en != "" ? strings.clone(en) : ""
	if mode == .Has_Flag || mode == .Is_Empty {
		append(&n.inputs, VG_Pin_Def{name = strings.clone("Set"), pin_type = .BitSet_U8, custom_type_name = bs_ct})
		if mode == .Has_Flag {
			append(&n.inputs, VG_Pin_Def{name = strings.clone("Flag"), pin_type = .Enum_U8, custom_type_name = en_ct})
		} else {
			delete(en_ct)
		}
		delete(out_ct)
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Result"), pin_type = .Bool})
	} else {
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"),    pin_type = .Exec})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Set"),     pin_type = .BitSet_U8, custom_type_name = bs_ct})
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Flag"),    pin_type = .Enum_U8,   custom_type_name = en_ct})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"),    pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Out Set"), pin_type = .BitSet_U8, custom_type_name = out_ct})
	}
}

// Spawns a pure `.Make_Literal` node configured for ANY local or external `Proc_Catalog`
// enum type, complete with live dropdown variants and auto-import metadata.
vg_add_enum_literal_node :: proc(
	g:             ^Visual_Graph,
	pos:           [2]f32,
	type_name:     string,
	enum_variants: string,
	import_path:   string = "",
	import_alias:  string = "",
) -> int {
	if g == nil do return 0
	g.next_uid += 1
	uid := g.next_uid
	disp_type := type_name
	if import_alias != "" && type_name != "" && !strings.contains_rune(type_name, '.') {
		disp_type = fmt.tprintf("%s.%s", import_alias, type_name)
	}
	n := VG_Node{
		uid                = uid,
		kind               = .Make_Literal,
		pos                = pos,
		enabled            = true,
		is_pure            = true,
		title              = strings.clone(fmt.tprintf("Make %s", disp_type != "" ? disp_type : "Enum")),
		target_var_or_type = disp_type != "" ? strings.clone(disp_type) : "",
		call_import_path   = import_path != "" ? strings.clone(import_path) : "",
		call_import_alias  = import_alias != "" ? strings.clone(import_alias) : "",
		input_priority     = 10,
		debug_key_code     = i32(10),
	}
	append(&n.inputs, VG_Pin_Def{
		name             = strings.clone("Value"),
		pin_type         = .Enum_U8,
		custom_type_name = disp_type != "" ? strings.clone(disp_type) : "",
		enum_variants    = enum_variants != "" ? strings.clone(enum_variants) : "",
	})
	append(&n.outputs, VG_Pin_Def{
		name             = strings.clone("Value"),
		pin_type         = .Enum_U8,
		custom_type_name = disp_type != "" ? strings.clone(disp_type) : "",
		enum_variants    = enum_variants != "" ? strings.clone(enum_variants) : "",
	})
	append(&g.nodes, n)
	return uid
}

vg_configure_switch_node :: proc(g: ^Visual_Graph, n: ^VG_Node, enum_name: string = "") {
	if n == nil do return
	en := enum_name
	if en == "" && n.target_var_or_type != "" {
		en = n.target_var_or_type
	}
	ed := vg_find_enum_decl(g, en)
	if n.target_var_or_type != en {
		delete(n.target_var_or_type)
		n.target_var_or_type = en != "" ? strings.clone(en) : ""
	}
	_vg_clear_node_pins(n)
	delete(n.title)
	append(&n.inputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
	if ed != nil {
		n.title = strings.clone(fmt.tprintf("Switch %s", ed.name))
		append(&n.inputs, VG_Pin_Def{name = strings.clone("Value"), pin_type = .Enum_U8, custom_type_name = strings.clone(ed.name)})
		for v in ed.variants {
			append(&n.outputs, VG_Pin_Def{name = strings.clone(v), pin_type = .Exec})
		}
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Default"), pin_type = .Exec})
		n.sub_op = len(ed.variants)
	} else if ent, cat_ok := proc_catalog_find_type_info(en, n.call_import_alias, context.temp_allocator); cat_ok && ent.kind == .Enum && len(ent.params) > 0 {
		disp_type := ent.import_alias != "" ? fmt.tprintf("%s.%s", ent.import_alias, ent.name) : ent.name
		if n.target_var_or_type != disp_type {
			delete(n.target_var_or_type)
			n.target_var_or_type = strings.clone(disp_type)
		}
		if ent.import_path != "" {
			if n.call_import_path != "" do delete(n.call_import_path)
			n.call_import_path = strings.clone(ent.import_path)
		}
		if ent.import_alias != "" {
			if n.call_import_alias != "" do delete(n.call_import_alias)
			n.call_import_alias = strings.clone(ent.import_alias)
		}
		vb := strings.builder_make(0, 128, context.temp_allocator)
		max_cases := min(len(ent.params), 32)
		for vp, vi in ent.params {
			if vi > 0 do strings.write_byte(&vb, ',')
			strings.write_string(&vb, vp.name)
		}
		n.title = strings.clone(fmt.tprintf("Switch %s", disp_type))
		append(&n.inputs, VG_Pin_Def{
			name             = strings.clone("Value"),
			pin_type         = .Enum_U8,
			custom_type_name = strings.clone(disp_type),
			enum_variants    = strings.clone(strings.to_string(vb)),
		})
		for vi in 0 ..< max_cases {
			append(&n.outputs, VG_Pin_Def{name = strings.clone(ent.params[vi].name), pin_type = .Exec})
		}
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Default"), pin_type = .Exec})
		n.sub_op = max_cases
	} else {
		cnt := clamp(n.sub_op > 0 ? n.sub_op : 2, 1, 16)
		n.sub_op = cnt
		n.title = strings.clone("Switch (Int)")
		append(&n.inputs, VG_Pin_Def{name = strings.clone("Selection"), pin_type = .Int, default_int = 0})
		for c in 0 ..< cnt {
			append(&n.outputs, VG_Pin_Def{name = strings.clone(fmt.tprintf("Case %d", c)), pin_type = .Exec})
		}
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Default"), pin_type = .Exec})
	}
}

vg_sync_struct_node_pins :: proc(g: ^Visual_Graph, n: ^VG_Node, struct_name: string = "") {
	if n == nil do return
	sn := struct_name
	if sn == "" && n.target_var_or_type != "" {
		sn = n.target_var_or_type
	} else if sn == "" && g != nil && len(g.structs) > 0 {
		sn = g.structs[0].name
	}
	if n.target_var_or_type != sn {
		delete(n.target_var_or_type)
		n.target_var_or_type = sn != "" ? strings.clone(sn) : ""
	}
	_vg_clear_node_pins(n)
	delete(n.title)
	fl: []VG_Struct_Field_Layout
	if vg_find_struct_decl(g, sn) != nil || vg_find_bit_field_decl(g, sn) != nil {
		fl, _, _ = vg_struct_layout(g, sn, context.temp_allocator)
	}
	if len(fl) > 0 {
		if n.kind == .Make_Struct {
			n.title = strings.clone(fmt.tprintf("Make %s", sn != "" ? sn : "Struct"))
			for f in fl {
				append(&n.inputs, VG_Pin_Def{
					name             = strings.clone(f.name),
					pin_type         = f.pin_type,
					container_kind   = f.container_kind,
					is_array         = f.container_kind != .Single,
					custom_type_name = f.custom_type != "" ? strings.clone(f.custom_type) : "",
				})
			}
			append(&n.outputs, VG_Pin_Def{name = strings.clone(sn != "" ? sn : "Struct"), pin_type = .Struct_Val, custom_type_name = sn != "" ? strings.clone(sn) : ""})
		} else {
			n.title = strings.clone(fmt.tprintf("Break %s", sn != "" ? sn : "Struct"))
			append(&n.inputs, VG_Pin_Def{name = strings.clone(sn != "" ? sn : "Struct"), pin_type = .Struct_Val, custom_type_name = sn != "" ? strings.clone(sn) : ""})
			for f in fl {
				append(&n.outputs, VG_Pin_Def{
					name             = strings.clone(f.name),
					pin_type         = f.pin_type,
					container_kind   = f.container_kind,
					is_array         = f.container_kind != .Single,
					custom_type_name = f.custom_type != "" ? strings.clone(f.custom_type) : "",
				})
			}
		}
		return
	}

	// Dynamic fallback: resolve ANY Engine / Plugin / Stdlib / Project struct directly from Proc_Catalog
	if ent, cat_ok := proc_catalog_find_type_info(sn, n.call_import_alias, context.temp_allocator); cat_ok && ent.kind == .Struct {
		disp_type := ent.import_alias != "" ? fmt.tprintf("%s.%s", ent.import_alias, ent.name) : ent.name
		if n.target_var_or_type != disp_type {
			delete(n.target_var_or_type)
			n.target_var_or_type = strings.clone(disp_type)
		}
		if ent.import_path != "" {
			if n.call_import_path != "" do delete(n.call_import_path)
			n.call_import_path = strings.clone(ent.import_path)
		}
		if ent.import_alias != "" {
			if n.call_import_alias != "" do delete(n.call_import_alias)
			n.call_import_alias = strings.clone(ent.import_alias)
		}
		if n.kind == .Make_Struct {
			n.title = strings.clone(fmt.tprintf("Make %s", disp_type))
			for cf in ent.params {
				append(&n.inputs, VG_Pin_Def{
					name             = strings.clone(cf.name),
					pin_type         = cf.pin_type,
					pass_mode        = cf.pass_mode,
					container_kind   = cf.container,
					is_array         = cf.container != .Single,
					custom_type_name = cf.custom_type != "" ? strings.clone(cf.custom_type) : "",
					enum_variants    = cf.enum_variants != "" ? strings.clone(cf.enum_variants) : "",
					default_bool     = cf.default_bool,
					default_int      = cf.default_int,
					default_i64      = i64(cf.default_int),
					default_u64      = cf.default_u64,
					default_f32      = cf.default_f32,
					default_f64      = f64(cf.default_f32),
					default_vec3     = cf.default_vec3,
					default_vec4     = cf.default_vec4,
					default_str      = cf.default_str != "" ? strings.clone(cf.default_str) : "",
				})
			}
			append(&n.outputs, VG_Pin_Def{name = strings.clone(disp_type), pin_type = .Struct_Val, custom_type_name = strings.clone(disp_type)})
		} else {
			n.title = strings.clone(fmt.tprintf("Break %s", disp_type))
			append(&n.inputs, VG_Pin_Def{name = strings.clone(disp_type), pin_type = .Struct_Val, custom_type_name = strings.clone(disp_type)})
			for cf in ent.params {
				append(&n.outputs, VG_Pin_Def{
					name             = strings.clone(cf.name),
					pin_type         = cf.pin_type,
					pass_mode        = cf.pass_mode,
					container_kind   = cf.container,
					is_array         = cf.container != .Single,
					custom_type_name = cf.custom_type != "" ? strings.clone(cf.custom_type) : "",
					enum_variants    = cf.enum_variants != "" ? strings.clone(cf.enum_variants) : "",
				})
			}
		}
		return
	}

	// Empty fallback when struct type is not yet declared/indexed
	if n.kind == .Make_Struct {
		n.title = strings.clone(fmt.tprintf("Make %s", sn != "" ? sn : "Struct"))
		append(&n.outputs, VG_Pin_Def{name = strings.clone(sn != "" ? sn : "Struct"), pin_type = .Struct_Val, custom_type_name = sn != "" ? strings.clone(sn) : ""})
	} else {
		n.title = strings.clone(fmt.tprintf("Break %s", sn != "" ? sn : "Struct"))
		append(&n.inputs, VG_Pin_Def{name = strings.clone(sn != "" ? sn : "Struct"), pin_type = .Struct_Val, custom_type_name = sn != "" ? strings.clone(sn) : ""})
	}
}
