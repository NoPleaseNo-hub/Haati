package visual_script

// Visual Script Studio: pin colors, semantic docs, hover tooltips & scoped micro-IDE bridges.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:odin/ast"
import "core:os"
import "core:strconv"
import "core:strings"
import cs "haati:editor/code_studio"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import "haati:engine"
import hot "haati:engine/hot_api"
import im "haati:external/odin-imgui"

@(private)
_pin_color :: proc(p: engine.VG_Pin_Def) -> im.Vec4 {
	return thm.studio_pin_color(p.pin_type, p.pass_mode == .By_Reference || p.is_addressable)
}

@(private)
vg_node_kind_icon :: proc(k: engine.VG_Node_Kind) -> cstring {
	switch k {
	case .Event_Init, .Event_Tick, .Event_Destroy, .Event_On_Trigger,
	     .Event_On_Hit, .Event_On_Overlap_Enter, .Event_On_Overlap_Exit, .Event_On_Gameplay_Event, .Event_Rig_Eval:
		return icons.ICON_MD_BOLT
	case .Custom_Proc_Entry, .Delegate_Bind, .Delegate_Unbind, .Delegate_Broadcast, .Emit_Gameplay_Event:
		return icons.ICON_MD_MEDIATION
	case .Proc_Return:
		return icons.ICON_MD_LINE_START_ARROW
	case .Call_Hot_Proc, .Call_Proc, .Call_Blueprint_Proc, .Math_Float, .Math_Expr, .Vec3_Scale_Add, .BitSet_Op:
		return icons.ICON_MD_FUNCTIONS
	case .Odin_Function_Node:
		return icons.ICON_MD_CODE
	case .Get_Variable, .Set_Variable, .Make_Struct, .Break_Struct, .Get_Transform_Pos, .Set_Transform_Pos,
	     .Get_Transform_Axes, .Set_Transform_Euler,
	     .Make_Vec2, .Make_Vec3, .Make_Vec4, .Make_Literal:
		return icons.ICON_MD_DATA_OBJECT
	case .Make_Color:
		return icons.ICON_MD_PALETTE
	case .Array_Op, .Make_Array:
		return icons.ICON_MD_STACKS
	case .Branch_If, .Switch_Value, .Or_Branch:
		return icons.ICON_MD_CALL_SPLIT
	case .Sequence, .For_Loop, .Break_Loop, .Continue_Loop, .Defer_Exec, .Delay_Timer, .Cooldown_Gate, .Auto_Cast, .Reroute_Knot:
		return icons.ICON_MD_SCHEMA
	case .Bind_Input_Action, .Bind_Input_Vector, .Bind_Debug_Key, .Bind_Input_Batch:
		return icons.ICON_MD_GAMEPAD
	case .Unbind_Input_Action, .Unbind_Input_Vector, .Unbind_Debug_Key, .Unbind_All_Inputs:
		return icons.ICON_MD_LINK_OFF
	case .Anim_Clip_Eval, .Anim_Blend_Layered, .Anim_Spring_Damper, .Anim_IK_Target,
	     .Rig_Get_Control, .Rig_Set_Control, .Rig_Get_Blend_Param:
		return icons.ICON_MD_DIRECTIONS_RUN
	case .VFX_Emitter_Spawn, .VFX_GPU_Curl_Force, .VFX_Color_Size_Life:
		return icons.ICON_MD_AUTO_AWESOME
	case .Audio_Random_Container, .Audio_Modulate_Pitch_Vol, .Audio_Bus_Send, .Audio_Play_Spatial_3D:
		return icons.ICON_MD_SPEAKER
	case .AI_Find_Path_Move, .AI_Check_Arrival, .EQS_Run_Query:
		return icons.ICON_MD_ROUTE
	case .Physics_Raycast, .Physics_Overlap_Sphere, .Physics_Add_Impulse:
		return icons.ICON_MD_RADAR
	case .Spawn_Prefab, .Destroy_Entity, .Set_Time_Scale, .Get_Component:
		return icons.ICON_MD_ROCKET_LAUNCH
	case .Print_String, .Print_String_3D:
		return icons.ICON_MD_TERMINAL
	case .CSG_Brush_Stamp, .CSG_Bend_Beam, .CSG_Dent_Stamp, .CSG_Slice_Plane, .CSG_Paint_Damage_Mat:
		return icons.ICON_MD_JOIN_FULL
	}
	return icons.ICON_MD_SCHEMA
}

@(private)
_node_category_and_color :: proc(k: engine.VG_Node_Kind, hint: string = "") -> (cat: cstring, col: im.Vec4) {
	ns := vg_node_namespace(k, hint)
	badge, accent := vg_namespace_style(ns)
	if k == .Custom_Proc_Entry || k == .Delegate_Bind || k == .Delegate_Unbind || k == .Delegate_Broadcast {
		return fmt.ctprintf("%s %s", icons.ICON_MD_DIAMOND, badge), accent
	}
	if k == .Call_Proc && hint != "" {
		return fmt.ctprintf("%s", hint), accent
	}
	return fmt.ctprintf("%s", badge), accent
}

// Resolves stationary hover documentation for any graph node or palette kind, reusing IDE `//`
// doc-comments written above `@(hot_proc)` declarations and leading `//` lines in Scoped Odin nodes!
@(private)
_kind_builtin_doc :: proc(k: engine.VG_Node_Kind) -> string {
	switch k {
	case .Event_Init:
		return "Fires once when the entity spawns or enters Play Mode.\nIdeal place to wire Bind Input Action / Delegate Bind!\nRuntime Cost: 0.00 ms per frame after initialization."
	case .Event_Tick:
		return "Opt-In Per-Frame Update.\nOmitting this node makes the entire Blueprint 100% Event-Driven (0.00 ns idle CPU cost)!"
	case .Event_Destroy:
		return "Fires when the entity or VisualScriptRunner is destroyed.\nNote: Bound inputs & delegates also auto-clean on teardown."
	case .Custom_Proc_Entry:
		return "Defines a reusable Data-Oriented Odin Procedure (`Hot_Delegate`).\nConnect its cyan Delegate pin into Bind Input Action or Delegate Bind!"
	case .Call_Blueprint_Proc:
		return "Synchronously invokes a Custom Procedure or returning Procedure Tunnel defined in this graph (double-click to open its visual tunnel!)."
	case .Proc_Return:
		return "[Procedure Tunnel Exit] Returns typed output values from the current Blueprint Procedure (supports Pure exec-less functions & Exec-flow procedures, plus multiple Odin return values!)."
	case .Bind_Input_Action:
		return "Registers a prioritized listener on `input_manager` for the selected Action and Trigger Edge.\nHigher Priority listeners execute first and can optionally Consume the input."
	case .Unbind_Input_Action:
		return "Dynamically releases this entity's binding for the selected Input Action at runtime (e.g. swapping abilities or entering vehicles)."
	case .Bind_Input_Vector:
		return "Binds a 2D movement or look/aim axis (`[2]f32`) from `input_manager` to a Blueprint Procedure with listener priority."
	case .Unbind_Input_Vector:
		return "Releases this entity's Move or Look `[2]f32` vector binding."
	case .Bind_Debug_Key:
		return "[DEV] Binds a raw keyboard scancode directly to a Blueprint Procedure for rapid prototyping."
	case .Unbind_Debug_Key:
		return "[DEV] Releases a raw keyboard scancode debug binding."
	case .Unbind_All_Inputs:
		return "Releases all input actions, vectors, and debug keys currently bound by `self`."
	case .Delegate_Bind:
		return "Appends a Blueprint Procedure (`Hot_Delegate`) to a named Odin Delegate signal."
	case .Delegate_Unbind:
		return "Clears listeners bound to the selected Odin Delegate signal."
	case .Delegate_Broadcast:
		return "Broadcasts a payload to every Procedure currently bound to this Odin Delegate."
	case .Get_Variable:
		return "Reads a `using self` Blueprint Variable — exposes both a safe Value Copy (`T`) and an addressable Mutable Reference (`^T`)."
	case .Set_Variable:
		return "Writes a new value into a `using self` Blueprint Variable."
	case .Get_Transform_Pos:
		return "Reads the entity's world/local Transform position (`Copy` + addressable `^Vec3` reference)."
	case .Set_Transform_Pos:
		return "Sets the entity's Transform position in `[3]f32` world/local coordinates."
	case .Get_Transform_Axes:
		return "Reads the entity's world-space Forward (`-Z`), Right (`+X`), Up (`+Y`), and Local Euler Rotation (`Pitch, Yaw, Roll` in degrees)."
	case .Set_Transform_Euler:
		return "Sets the entity's Local Rotation from Pitch (X), Yaw (Y), and Roll (Z) in degrees — ideal for mouse-look turning."
	case .Math_Float:
		return "Inline native Odin scalar math (`Add`, `Sub`, `Mul`, `Div`, `Sin Wave`, `Exp Damp`)."
	case .Math_Expr:
		return "Typed Wildcard Odin Expression (`a == b || a == c`, `hp <= 0 && !invincible`, `x * 2 + sin(t)`).\nFree identifiers auto-spawn wildcard input pins that adopt any wired type; comparisons/logic auto-output `bool` for Branch (If)!"
	case .Vec3_Scale_Add:
		return "Computes `Base + Axis * Scale` in native `[3]f32` SIMD-friendly Odin math."
	case .Branch_If:
		return "Conditional execution branch (`True` vs `False` exec flow) [B+Click]."
	case .Sequence:
		return "Executes output pins `Then 0`, `Then 1`, ... strictly in top-to-bottom order [S+Click]."
	case .For_Loop:
		return "Inclusive integer loop from First Index to Last Index, firing Loop Body per index then Completed [F+Click]."
	case .Set_Time_Scale:
		return "Modulates per-object TimeScale (hitstop / local bullet-time) or global simulation TimeScale."
	case .Call_Hot_Proc:
		return "Calls a statically compiled native `@(hot_proc)` Odin procedure."
	case .Odin_Function_Node:
		return "Inline Scoped Odin Procedure Node (`using self`).\nDouble-click header or click `</>` to edit in the Popup Micro-IDE!"
	case .Anim_Clip_Eval:
		return "[Unified Anim Domain] Advances and evaluates normalized clip phase & pose weight on the native Odin VM (no separate AnimBP VM!)."
	case .Anim_Blend_Layered:
		return "[Unified Anim Domain] Blends Base & Layer channels by Alpha (`lerp(base, layer, clamp(alpha, 0, 1))`)."
	case .Anim_Spring_Damper:
		return "[Unified Anim Domain] Framerate-independent damped harmonic spring toward Target."
	case .Anim_IK_Target:
		return "[Unified Anim Domain] Solves blended Two-Bone / Effector IK target position."
	case .VFX_Emitter_Spawn:
		return "[Unified VFX Domain] Accumulates `Rate * dt + Burst` and outputs integer spawn count for this frame."
	case .VFX_GPU_Curl_Force:
		return "[Unified VFX GPU Stage] Evaluates trigonometric curl turbulence + velocity drag (CPU preview & GPU compute-compatible math)."
	case .VFX_Color_Size_Life:
		return "[Unified VFX Domain] Evaluates particle size & emissive curve over normalized age `[0..1]`."
	case .Audio_Random_Container:
		return "[Audio SoundScape] Selects a randomized sound index `[0..Count-1]` from Seed without repeating boilerplate."
	case .Audio_Modulate_Pitch_Vol:
		return "[Audio SoundScape] Jitters base pitch/volume symmetrically by `+-Range` from Seed."
	case .Audio_Bus_Send:
		return "[Audio SoundScape] Drives an Audio Submix Bus volume & 2-pole Biquad low-pass filter cutoff (Hz)."
	case .Audio_Play_Spatial_3D:
		return "[Audio SoundScape] Triggers a spatialized 3D audio cue with occlusion and pitch/volume modulation."
	case .AI_Find_Path_Move:
		return "[AI Navigation] Computes a multi-core baked NavMesh A* path to Target Pos and steers NavMeshAgent."
	case .AI_Check_Arrival:
		return "[AI Navigation] Returns true once the entity's NavMeshAgent has reached its destination within Tolerance."
	case .EQS_Run_Query:
		return "[AI EQS] Dispatches an async multi-core Environment Query (Nav2D/Air3D + Wall Clearance + Physics LoS) and invokes On Complete on the main thread."
	case .Break_Loop:
		return "[Flow Loop] Immediately breaks out of the enclosing For Loop (`break`)."
	case .Continue_Loop:
		return "[Flow Loop] Skips the remainder of the current iteration and continues the enclosing For Loop (`continue`)."
	case .Switch_Value:
		return "[Odin Switch] Multi-pin branch over all declared `enum u8` variants or integer cases (zero missing cases!)."
	case .BitSet_Op:
		return "[Odin BitSet] Sets, clears, toggles, or tests bit flags in a compact 1-byte `bit_set[Enum; u8]` mask."
	case .Make_Struct:
		return "[Odin POD Struct] Packs fields (including flattened `using` parent fields) into a value-type struct."
	case .Break_Struct:
		return "[Odin POD Struct] Unpacks every field (including `using` parent fields) from a value-type struct."
	case .Array_Op:
		return "[Odin Array] Indexed Copy (`T`), Mutable Pointer (`^T`), `Len`, `Set`, or `Bounded_Array` `Append`/`Pop`/`Swap_Remove`/`Clear`."
	case .Defer_Exec:
		return "[Odin Defer] Runs primary `Exec` first, then guarantees `Deferred Cleanup` runs on scope exit in LIFO order."
	case .Or_Branch:
		return "[Odin Error Idiom] Checks `(Value, Ok)` — routes `Valid` when `ok`, or handles fallback on `Failed`."
	case .Auto_Cast:
		return "[Odin Explicit Cast] Auto-inserted typed conversion pill between compatible scalar/vector widths (`T(val)`)."
	case .Reroute_Knot:
		return "[Wire Reroute] Clean pass-through knot keeping complex Exec and Data wiring readable."
	case .Delay_Timer:
		return "[Async Timer] Fires `Active` immediately and fires `Completed` once `Duration` seconds elapse."
	case .Cooldown_Gate:
		return "[Ability Gate] Fires `Ready` and enters cooldown when off timer, or routes `Blocked` with `Remaining` time."
	case .Spawn_Prefab:
		return "[World Bridge] Spawns a Prefab entity at `Pos` and `Rot` via `Engine_Hot_API`."
	case .Destroy_Entity:
		return "[World Bridge] Safely queues `Target` entity for destruction at end of frame."
	case .Physics_Raycast:
		return "[Physics3D Bridge] Casts a masked ray from `Origin` along `Dir` returning `Hit`, `Point`, `Normal`, `Dist`, and `Entity`."
	case .Physics_Overlap_Sphere:
		return "[Physics3D Bridge] Queries physics colliders inside a sphere returning `Count` and `Closest Entity`."
	case .Physics_Add_Impulse:
		return "[Physics3D Bridge] Applies an instant impulse or velocity change to `Target`'s Rigidbody."
	case .Event_On_Trigger:
		return "[Physics3D Event] Fires whenever another physics entity enters this trigger collider (`Other Entity`)."
	case .Event_On_Hit:
		return "[Physics3D Event] Fires on solid physics collision with contact `Other Entity`, `Point`, `Normal`, and solved `Impulse`."
	case .Event_On_Overlap_Enter:
		return "[Physics3D Event] Fires once when another entity enters a Trigger Volume (`Other Entity`)."
	case .Event_On_Overlap_Exit:
		return "[Physics3D Event] Fires once when another entity leaves a Trigger Volume (`Other Entity`)."
	case .Event_On_Gameplay_Event:
		return "[Gameplay Event Bus] Fires whenever a `Hot_Gameplay_Event` matching this hierarchical tag prefix (e.g. `Combat.Damage`) arrives (`Sender`, `Tag`, `Vec`, `Flags`)."
	case .Emit_Gameplay_Event:
		return "[Gameplay Event Bus] Pushes a POD `Hot_Gameplay_Event` onto the double-buffered event bus (leave `Target` unwired to broadcast, or wire an entity for directed delivery)."
	case .Event_Rig_Eval:
		return "[Body Harmonics] Compiled native control-rig evaluator invoked inside Stage 1 `MotionPlayer` worker threads (`job_parallel_for`)."
	case .Rig_Get_Control:
		return "[Body Harmonics] Reads current `Control_Frame` target `Pos`, `Rot`, and `Scalar` (`rot_weight` / toe pitch / residual)."
	case .Rig_Set_Control:
		return "[Body Harmonics] Applies a weighted procedural position/orientation target onto `Control_Frame` during `MotionPlayer` evaluation."
	case .Rig_Get_Blend_Param:
		return "[Body Harmonics] Reads a named float blend parameter from `MotionPlayer.blend_params` with zero heap allocation."
	case .CSG_Brush_Stamp:
		return "[CAD CSG Bridge] Stamps a runtime blast/cut modifier at `World Pos` within `Radius`."
	case .CSG_Bend_Beam:
		return "[Destruct Bridge] Bends CSG / .fmesh beams nonlinearly around the hinge and auto-fractures past `Auto Fracture` rad."
	case .CSG_Dent_Stamp:
		return "[Destruct Bridge] Stamps a localized inward plastic/elastic surface dent at `World Pos`."
	case .CSG_Slice_Plane:
		return "[Destruct Bridge] Slices overlapping CSG / .fmesh volumes in two along `(World Pos, Plane Normal)`."
	case .CSG_Paint_Damage_Mat:
		return "[Destruct Bridge] Assigns a bent/scarred damage submesh material (slot 1) and `Strain Threshold` to `Target`."
	case .Get_Component:
		return "[Entity Bridge] Looks up a sibling/target component pointer by type name (`rawptr`) and `Found` bool."
	case .Print_String:
		return "[Debug] Prints timed text to Game/Scene viewport HUD overlay and Console log."
	case .Print_String_3D:
		return "[Debug] Prints timed billboard text anchored at a 3D world position in Game & Scene viewports and Console log."
	case .Make_Vec2:
		return "[Value] Pure inline `[2]f32{x, y}` constructor (zero heap, zero wrapper overhead)."
	case .Make_Vec3:
		return "[Value] Pure inline `[3]f32{x, y, z}` constructor (zero heap, zero wrapper overhead)."
	case .Make_Vec4:
		return "[Value] Pure inline `[4]f32{x, y, z, w}` constructor (zero heap, zero wrapper overhead)."
	case .Make_Color:
		return "[Value] Pure RGBA `[4]f32` color swatch picker (right-click Color pin -> Split Pin Inline for R/G/B/A float wires)."
	case .Make_Literal:
		return "[Value] Pure reusable Odin value literal (`f32`, `i32`, `bool`, `string`, `u8`) with zero object storage."
	case .Call_Proc:
		return "Universal Odin / Haati / Plugin / Project procedure call backed by the async Proc Catalog."
	case .Make_Array:
		return "[Array] Reusable zero-alloc Odin `[]T{...}` slice literal constructor (supports scalars, vectors, strings, POD structs, and `hot.Hot_Input_Desc` rows)."
	case .Bind_Input_Batch:
		return "[Input] Batch-binds an array of `hot.Hot_Input_Desc` rows into the 16-byte bit_field hot-input table in a single pass."
	}
	return ""
}

@(private)
_active_debug_bb :: proc() -> (^engine.VG_Runtime_Blackboard, engine.Transform_Handle) {
	if bb := engine.visual_script_get_entity_bb(_vs.preview_entity); bb != nil {
		return bb, _vs.preview_entity
	}
	if _vs.preview_bb.initialized {
		return &_vs.preview_bb, _vs.preview_entity
	}
	return nil, _vs.preview_entity
}

@(private)
_format_live_slot :: proc(slot: hot.Hot_Slot) -> string {
	#partial switch slot.pin_type {
	case .Bool:       return slot.val_bool ? "true" : "false"
	case .U8:         return fmt.tprintf("%d (u8)", slot.val_u8)
	case .I8:         return fmt.tprintf("%d (i8)", slot.val_i8)
	case .U16:        return fmt.tprintf("%d (u16)", slot.val_u16)
	case .I16:        return fmt.tprintf("%d (i16)", slot.val_i16)
	case .Int:        return fmt.tprintf("%d", slot.val_int)
	case .U32:        return fmt.tprintf("%d (u32)", slot.val_u32)
	case .Int64:      return fmt.tprintf("%d (i64)", slot.val_i64)
	case .U64:        return fmt.tprintf("%d (u64)", slot.val_u64)
	case .Float:      return fmt.tprintf("%.3f", slot.val_f32)
	case .F64:        return fmt.tprintf("%.4f", slot.val_f64)
	case .Vec2:       return fmt.tprintf("{%.2f, %.2f}", slot.val_vec2.x, slot.val_vec2.y)
	case .Vec3:       return fmt.tprintf("{%.2f, %.2f, %.2f}", slot.val_vec3.x, slot.val_vec3.y, slot.val_vec3.z)
	case .Vec4, .Quat:return fmt.tprintf("{%.2f, %.2f, %.2f, %.2f}", slot.val_vec4.x, slot.val_vec4.y, slot.val_vec4.z, slot.val_vec4.w)
	case .Entity:     return fmt.tprintf("Entity(#%d)", slot.val_ent.index)
	case .Enum_U8:
		if (slot.flags & hot.HOT_SLOT_FLAG_SIGNED) != 0 {
			return fmt.tprintf("#%d (enum)", transmute(i64)slot.val_u64)
		}
		return fmt.tprintf("#%d (enum)", slot.val_u64)
	case .BitSet_U8:  return fmt.tprintf("0x%x (bit_set)", slot.val_u64)
	}
	return "..."
}

@(private)
_resolve_node_doc_tooltip :: proc(n: ^engine.VG_Node, allocator := context.temp_allocator) -> string {
	if n == nil do return ""

	// 1. `@(bp_node)` / `@(hot_proc)` Node -> Reuse AST / `//` doc-comments written above the Odin procedure!
	if n.kind == .Call_Hot_Proc && n.hot_proc_target != "" {
		if meta, ok := engine.hot_proc_find_sig_meta(n.hot_proc_target); ok && meta.doc_comment != "" {
			src_nm := meta.source_proc_name != "" ? meta.source_proc_name : meta.proc_name
			return fmt.tprintf("@(bp_node) %s\n\n%s\n\n(Double-click header to view Odin proc)", src_nm, meta.doc_comment)
		}
		doc := ""
		src_file := "haati/hot_scripts/builtin_hot_scripts.odin"
		for he in engine.hot_proc_entries() {
			if he.name == n.hot_proc_target && he.source_file != "" {
				src_file = he.source_file
				break
			}
		}
		doc = cs.resolve_hot_proc_doc_cached(src_file, n.hot_proc_target)
		if doc != "" {
			return fmt.tprintf("@(hot_proc) %s\n\n%s\n\n(Double-click header to open in Scoped Odin Micro-IDE)", n.hot_proc_target, doc)
		}
	}

	// 1b. Universal `.Call_Proc` -> Show live signature, file location, and extracted doc comment
	if n.kind == .Call_Proc && n.hot_proc_target != "" {
		if ce, ok := engine.proc_catalog_find_entry(n.call_import_path, n.hot_proc_target, allocator); ok {
			if ce.doc != "" {
				return fmt.tprintf("%s\n[%s:%d]\n\n%s", ce.sig, ce.rel_file, ce.line, ce.doc)
			}
			return fmt.tprintf("%s\n[%s:%d]", ce.sig, ce.rel_file, ce.line)
		}
		if n.call_import_alias != "" {
			return fmt.tprintf("%s.%s()  [%s]", n.call_import_alias, n.hot_proc_target, n.call_import_path)
		}
	}

	// 2. Scoped Odin Function Node & Events -> Show extracted `/* ... */` or `//` doc-comment!
	if n.doc_comment != "" {
		if n.kind == .Odin_Function_Node {
			return fmt.tprintf("%s\n\n%s\n\n(Double-click header or click </> to edit Odin code)", n.title, n.doc_comment)
		}
		return fmt.tprintf("%s\n\n%s", n.title, n.doc_comment)
	}
	if n.kind == .Odin_Function_Node && n.odin_body != "" {
		db := strings.builder_make(0, 128, allocator)
		for raw_ln in strings.split_lines(n.odin_body, context.temp_allocator) {
			trimmed := strings.trim_space(strings.trim_suffix(raw_ln, "\r"))
			if strings.has_prefix(trimmed, "//") {
				clean := strings.trim_space(strings.trim_prefix(trimmed, "//"))
				if clean != "" {
					if strings.builder_len(db) > 0 do strings.write_byte(&db, '\n')
					strings.write_string(&db, clean)
				}
			} else if strings.has_prefix(trimmed, "/*") && strings.has_suffix(trimmed, "*/") && len(trimmed) >= 4 {
				clean := strings.trim_space(trimmed[2:len(trimmed) - 2])
				if clean != "" {
					if strings.builder_len(db) > 0 do strings.write_byte(&db, '\n')
					strings.write_string(&db, clean)
				}
			} else if trimmed == "" {
				continue
			} else {
				break
			}
		}
		if strings.builder_len(db) > 0 {
			return fmt.tprintf("%s\n\n%s\n\n(Double-click header or click </> to edit Odin code)", n.title, strings.to_string(db))
		}
	}

	// 3. Blueprint Variable Get/Set -> Show designer `tooltip_text` if authored on the variable!
	if (n.kind == .Get_Variable || n.kind == .Set_Variable) && n.var_name != "" {
		if vi := engine.vg_find_var_index(&_vs.graph, n.var_name); vi >= 0 {
			v := _vs.graph.variables[vi]
			if v.tooltip_text != "" {
				return fmt.tprintf("%s (%s : %s)\n\n%s", n.title, v.name, engine.vg_pin_odin_type(v.pin_type, v.is_array), v.tooltip_text)
			}
		}
	}

	// 4. Built-in technical documentation
	base_doc := _kind_builtin_doc(n.kind)
	if base_doc != "" {
		return fmt.tprintf("%s\n\n%s", n.title, base_doc)
	}
	return n.title
}

// Draws rich, distinct vector pin sockets on the DrawList:
//   - Exec 5-Point Blueprint Pentagon Wedge
//   - Odin Delegate Double-Ring Diamond (`Hot_Delegate`)
//   - Fixed/Bounded Array 3x3 Micro-Grid (`[N]T` / `[<=N]T`)
//   - Dynamic Array 3x3 Grid + `+` Pip (`[dynamic]T`)
//   - Slice Bracketed `[ || ]` View (`[]T`)
//   - Mutable Reference (`^T`) Pointer Diamond
//   - Struct 6-Sided Hexagon (`Struct_Val`)
//   - Value Copy (`T`) Directional Ringed Circle
@(private)
_draw_typed_pin :: proc(dl: ^im.DrawList, pt: im.Vec2, pdef: engine.VG_Pin_Def, hovered: bool, connected: bool, zoom: f32) {
	col := _pin_color(pdef)
	ck  := engine.vg_pin_container_kind(pdef)
	shape: widgets.BP_Pin_Socket_Shape = .Scalar_Copy
	if pdef.pin_type == .Exec {
		shape = .Exec_Wedge
	} else if engine.vg_pin_accepts_delegate(pdef) {
		shape = .Delegate_Hook
		col = thm.studio_pin_color(.Delegate)
	} else if ck == .Slice {
		shape = .Slice_View
	} else if ck == .Dynamic_Array {
		shape = .Dynamic_Array
	} else if ck != .Single {
		shape = .Fixed_Array
	} else if pdef.pass_mode == .By_Reference || pdef.is_addressable {
		shape = .By_Ref_Ptr
	} else if pdef.pin_type == .Struct_Val {
		shape = .Struct_Hex
	}
	widgets.draw_bp_pin_socket(dl, pt, col, shape, connected, hovered, zoom)
}

@(private)
_on_scoped_node_commit :: proc(node_uid: int, updated_body: string, trigger_hot_swap: bool, _user_ptr: rawptr) {
	if n := engine.vg_find_node(&_vs.graph, node_uid); n != nil {
		if n.odin_body != updated_body {
			vs_push_undo()
		}
		_vs_replace_str(&n.odin_body, updated_body)
		_vs.dirty_unbaked = true
	}
	if trigger_hot_swap || _vs.auto_bake_on_save {
		_ = compile_in_ram_only()
	}
}

@(private = "package")
_vs_clone_pin_def :: proc(p: engine.VG_Pin_Def, allocator := context.allocator) -> engine.VG_Pin_Def {
	out := p
	out.name              = p.name              != "" ? strings.clone(p.name, allocator)              : ""
	out.custom_type_name  = p.custom_type_name  != "" ? strings.clone(p.custom_type_name, allocator)  : ""
	out.default_str       = p.default_str       != "" ? strings.clone(p.default_str, allocator)       : ""
	out.split_parent_name = p.split_parent_name != "" ? strings.clone(p.split_parent_name, allocator) : ""
	out.split_field_name  = p.split_field_name  != "" ? strings.clone(p.split_field_name, allocator)  : ""
	out.bound_expr        = p.bound_expr        != "" ? strings.clone(p.bound_expr, allocator)        : ""
	out.enum_variants     = p.enum_variants     != "" ? strings.clone(p.enum_variants, allocator)     : ""
	return out
}

@(private = "package")
_vs_destroy_pin_strings :: proc(p: ^engine.VG_Pin_Def, alloc := context.allocator) {
	if p == nil do return
	if p.name              != "" { delete(p.name, alloc);              p.name = "" }
	if p.custom_type_name  != "" { delete(p.custom_type_name, alloc);  p.custom_type_name = "" }
	if p.default_str       != "" { delete(p.default_str, alloc);       p.default_str = "" }
	if p.split_parent_name != "" { delete(p.split_parent_name, alloc); p.split_parent_name = "" }
	if p.split_field_name  != "" { delete(p.split_field_name, alloc);  p.split_field_name = "" }
	if p.bound_expr        != "" { delete(p.bound_expr, alloc);        p.bound_expr = "" }
	if p.enum_variants     != "" { delete(p.enum_variants, alloc);     p.enum_variants = "" }
}

@(private = "package")
_vs_destroy_pin_list :: proc(list: ^[dynamic]engine.VG_Pin_Def) {
	if list == nil do return
	alloc := list.allocator.procedure != nil ? list.allocator : context.allocator
	for &p in list^ {
		_vs_destroy_pin_strings(&p, alloc)
	}
	delete(list^)
}

@(private = "package")
_copy_pin_defaults :: proc(src: engine.VG_Pin_Def, dst: ^engine.VG_Pin_Def, allocator := context.allocator) {
	if dst == nil do return
	dst.default_f32  = src.default_f32
	dst.default_int  = src.default_int
	dst.default_i64  = src.default_i64
	dst.default_u64  = src.default_u64
	dst.default_f64  = src.default_f64
	dst.default_bool = src.default_bool
	dst.default_vec2 = src.default_vec2
	dst.default_vec3 = src.default_vec3
	dst.default_vec4 = src.default_vec4
	if src.default_str != "" {
		if dst.default_str != "" do delete(dst.default_str, allocator)
		dst.default_str = strings.clone(src.default_str, allocator)
	}
	if src.enum_variants != "" && dst.enum_variants == "" {
		dst.enum_variants = strings.clone(src.enum_variants, allocator)
	}
	if src.bound_expr != "" {
		prev_a := context.allocator
		context.allocator = allocator
		engine.vg_pin_set_bound_expr(dst, src.bound_expr)
		context.allocator = prev_a
	}
}

// Re-expands any `split_expanded` parent pins on `node_uid` matching `old_pins`, copies split-child
// defaults & `bound_expr`, and populates `remap` for both shifted parent indices and split child indices.
@(private = "package")
_vs_reexpand_split_pins :: proc(
	g:        ^engine.Visual_Graph,
	node_uid: int,
	is_out:   bool,
	old_pins: []engine.VG_Pin_Def,
	remap:    []int,
) {
	nd := engine.vg_find_node(g, node_uid)
	if nd == nil do return
	plist := &nd.outputs if is_out else &nd.inputs

	_Pair :: struct { old_idx: int, new_idx: int }
	splits := make([dynamic]_Pair, 0, 4, context.temp_allocator)
	for oi in 0 ..< len(old_pins) {
		if old_pins[oi].split_expanded && oi < len(remap) && remap[oi] >= 0 && remap[oi] < len(plist^) {
			append(&splits, _Pair{old_idx = oi, new_idx = remap[oi]})
		}
	}
	if len(splits) == 0 do return
	// Process from highest `new_idx` downward so earlier parent indices never shift before expansion!
	for i in 1 ..< len(splits) {
		key := splits[i]
		j := i - 1
		for j >= 0 && splits[j].new_idx < key.new_idx {
			splits[j + 1] = splits[j]
			j -= 1
		}
		splits[j + 1] = key
	}

	for sp in splits {
		pre_len := len(plist^)
		if !engine.vg_split_pin_inline(g, node_uid, is_out, sp.new_idx) do continue
		if len(plist^) <= pre_len do continue
		// Note: `vg_split_pin_inline` appends split child pins at `[pre_len ..< len(plist^)]`
		// WITHOUT shifting any existing sibling pins, so sibling `remap` entries stay intact.
		old_pname := old_pins[sp.old_idx].name
		new_pname := plist^[sp.new_idx].name
		for ci in 0 ..< len(old_pins) {
			if old_pins[ci].split_parent_name != old_pname do continue
			for nci := pre_len; nci < len(plist^); nci += 1 {
				if plist^[nci].split_parent_name == new_pname && plist^[nci].split_field_name == old_pins[ci].split_field_name {
					if ci < len(remap) do remap[ci] = nci
					_copy_pin_defaults(old_pins[ci], &plist^[nci])
					break
				}
			}
		}
	}
}

@(private = "file")
_map_parsed_param_to_pin :: proc(
	p:         cs.Parsed_Proc_Param,
	g:         ^engine.Visual_Graph,
	idx:       int,
	is_result: bool,
	allocator  := context.allocator,
) -> engine.VG_Pin_Def {
	raw_t := strings.trim_space(p.type_expr)
	ck := engine.VG_Container_Kind.Single
	elem_t := raw_t
	if strings.has_prefix(raw_t, "[]") {
		ck = .Slice
		elem_t = strings.trim_space(raw_t[2:])
	} else if strings.has_prefix(raw_t, "[dynamic]") {
		ck = .Dynamic_Array
		elem_t = strings.trim_space(raw_t[9:])
	}

	pt, custom, mapped := _map_odin_type_str_to_pin(elem_t, g)
	if !mapped {
		if strings.contains(raw_t, "rawptr") || (p.is_ref && elem_t == "") {
			pt = .Raw_Ptr
		} else {
			pt = .Float
		}
	}

	raw_nm := strings.trim_space(p.name)
	p_nm: string
	if raw_nm == "" {
		if is_result {
			p_nm = idx == 0 ? "result" : fmt.tprintf("result_%d", idx)
		} else {
			p_nm = fmt.tprintf("arg_%d", idx)
		}
	} else {
		p_nm = sanitize_odin_ident(raw_nm, context.temp_allocator)
	}

	return engine.VG_Pin_Def{
		name             = strings.clone(p_nm, allocator),
		pin_type         = pt,
		pass_mode        = p.is_ref ? .By_Reference : .Copy_Value,
		is_addressable   = is_result && p.is_ref,
		is_array         = ck != .Single,
		container_kind   = ck,
		custom_type_name = custom != "" ? strings.clone(custom, allocator) : "",
	}
}

// Formats an `Odin_Function_Node` as a complete editable Odin procedure declaration (no locked banner).
format_node_as_full_odin_proc :: proc(
	n:         ^engine.VG_Node,
	g:         ^engine.Visual_Graph,
	allocator := context.temp_allocator,
) -> string {
	if n == nil do return ""
	sig := build_scoped_node_signature(n, g, context.temp_allocator)
	sb := strings.builder_make(0, len(sig) + len(n.odin_body) + 32, allocator)
	strings.write_string(&sb, sig)
	strings.write_string(&sb, " {\n")
	body_tr := strings.trim_right(n.odin_body, "\r\n")
	if len(body_tr) > 0 {
		for raw_ln in strings.split_lines(body_tr, context.temp_allocator) {
			ln := strings.trim_suffix(raw_ln, "\r")
			if len(strings.trim_space(ln)) > 0 {
				strings.write_byte(&sb, '\t')
				strings.write_string(&sb, ln)
			}
			strings.write_byte(&sb, '\n')
		}
	} else {
		strings.write_string(&sb, "\t// Write Odin code here\n")
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

// Parses a full Odin procedure declaration back into an `Odin_Function_Node`, updating name, body, pins,
// and applying 3-tier smart wire remapping (1: exact name+type, 2: same data slot+type, 3: sever incompatible).
apply_full_odin_proc_to_node :: proc(
	g:         ^engine.Visual_Graph,
	n:         ^engine.VG_Node,
	full_decl: string,
) -> (ok: bool, err_msg: string) {
	if g == nil || n == nil do return false, "Invalid graph or node."
	// Special-case `.Custom_Proc_Entry` tunnel entries: NEVER overwrite their `[Delegate, Exec, param...]`
	// outputs layout with `.Odin_Function_Node` pin indexing! Update `odin_body` (and any interior body card) cleanly.
	if n.kind == .Custom_Proc_Entry {
		proc_name, _, _, body_inner, parsed := cs.parse_odin_proc_decl_header(full_decl, context.temp_allocator)
		if !parsed do return false, "Expected `name :: proc(...) { ... }` declaration."
		graph_alloc := g.nodes.allocator.procedure != nil ? g.nodes.allocator : context.allocator
		prev_a := context.allocator
		context.allocator = graph_alloc
		defer context.allocator = prev_a
		trimmed_body := strings.trim_right(body_inner, "\r\n")
		if trimmed_body == "// Write Odin code here" do trimmed_body = ""
		if n.odin_body != "" do delete(n.odin_body)
		n.odin_body = strings.clone(trimmed_body)
		n.proc_use_odin_body = true
		pnm := n.hot_proc_target
		for &sub in g.nodes {
			if sub.kind == .Odin_Function_Node && sub.owner_proc == pnm {
				if sub.odin_body != "" do delete(sub.odin_body)
				sub.odin_body = strings.clone(trimmed_body)
			}
		}
		if proc_name != "" && proc_name != pnm {
			_ = engine.vg_rename_custom_proc(g, n.uid, proc_name)
		}
		return true, ""
	}
	// Preserve the owning allocator of the graph/node (default_allocator in the live
	// editor even under ODIN_DEBUG Tracking_Allocator) to prevent bad_free crashes.
	graph_alloc := context.allocator
	if g.nodes.allocator.procedure != nil {
		graph_alloc = g.nodes.allocator
	} else if n.inputs.allocator.procedure != nil {
		graph_alloc = n.inputs.allocator
	} else if n.outputs.allocator.procedure != nil {
		graph_alloc = n.outputs.allocator
	}
	prev_alloc := context.allocator
	context.allocator = graph_alloc
	defer context.allocator = prev_alloc

	proc_name, params, results, body_inner, parsed_ok := cs.parse_odin_proc_decl_header(full_decl, context.temp_allocator)
	if !parsed_ok {
		return false, "Invalid Odin procedure declaration syntax."
	}

	new_inputs  := make([dynamic]engine.VG_Pin_Def, 0, len(params) + 1)
	new_outputs := make([dynamic]engine.VG_Pin_Def, 0, len(results) + 1)

	has_in_exec  := len(n.inputs)  > 0 && n.inputs[0].pin_type  == .Exec
	has_out_exec := len(n.outputs) > 0 && n.outputs[0].pin_type == .Exec
	if has_in_exec {
		append(&new_inputs, _vs_clone_pin_def(n.inputs[0]))
	}
	if has_out_exec {
		append(&new_outputs, _vs_clone_pin_def(n.outputs[0]))
	}

	user_pi := 0
	for pr in params {
		switch pr.name {
		case "api", "self", "bp", "_bp", "dt":
			continue
		}
		append(&new_inputs, _map_parsed_param_to_pin(pr, g, user_pi, false))
		user_pi += 1
	}
	for rs, ri in results {
		append(&new_outputs, _map_parsed_param_to_pin(rs, g, ri, true))
	}

	// Build 3-tier pin remapping tables (old pin index -> new pin index, or -1 to sever).
	in_remap  := make([]int, len(n.inputs),  context.temp_allocator)
	out_remap := make([]int, len(n.outputs), context.temp_allocator)
	for i in 0 ..< len(in_remap)  do in_remap[i]  = -1
	for i in 0 ..< len(out_remap) do out_remap[i] = -1

	used_new_in  := make([]bool, len(new_inputs),  context.temp_allocator)
	used_new_out := make([]bool, len(new_outputs), context.temp_allocator)

	in_data_start  := has_in_exec  ? 1 : 0
	out_data_start := has_out_exec ? 1 : 0
	if has_in_exec  { in_remap[0]  = 0; used_new_in[0]  = true }
	if has_out_exec { out_remap[0] = 0; used_new_out[0] = true }

	pins_match_type :: #force_inline proc(op, np: engine.VG_Pin_Def) -> bool {
		return op.pin_type == np.pin_type &&
			op.is_array == np.is_array &&
			engine.vg_pin_container_kind(op) == engine.vg_pin_container_kind(np) &&
			op.pass_mode == np.pass_mode &&
			op.custom_type_name == np.custom_type_name
	}

	// Tier 1: Exact name + compatible type
	for oi := in_data_start; oi < len(n.inputs); oi += 1 {
		op := n.inputs[oi]
		for ni := in_data_start; ni < len(new_inputs); ni += 1 {
			if used_new_in[ni] do continue
			np := new_inputs[ni]
			if op.name == np.name && pins_match_type(op, np) {
				in_remap[oi] = ni
				used_new_in[ni] = true
				_copy_pin_defaults(op, &new_inputs[ni])
				break
			}
		}
	}
	for oi := out_data_start; oi < len(n.outputs); oi += 1 {
		op := n.outputs[oi]
		for ni := out_data_start; ni < len(new_outputs); ni += 1 {
			if used_new_out[ni] do continue
			np := new_outputs[ni]
			if op.name == np.name && pins_match_type(op, np) {
				out_remap[oi] = ni
				used_new_out[ni] = true
				break
			}
		}
	}

	// Tier 2: Same relative data slot + identical type (handles parameter/return renames without dropping wires!)
	for oi := in_data_start; oi < len(n.inputs); oi += 1 {
		if in_remap[oi] >= 0 do continue
		op := n.inputs[oi]
		cand_ni := in_data_start + (oi - in_data_start)
		if cand_ni < len(new_inputs) && !used_new_in[cand_ni] {
			np := new_inputs[cand_ni]
			if pins_match_type(op, np) {
				in_remap[oi] = cand_ni
				used_new_in[cand_ni] = true
				_copy_pin_defaults(op, &new_inputs[cand_ni])
			}
		}
	}
	for oi := out_data_start; oi < len(n.outputs); oi += 1 {
		if out_remap[oi] >= 0 do continue
		op := n.outputs[oi]
		cand_ni := out_data_start + (oi - out_data_start)
		if cand_ni < len(new_outputs) && !used_new_out[cand_ni] {
			np := new_outputs[cand_ni]
			if pins_match_type(op, np) {
				out_remap[oi] = cand_ni
				used_new_out[cand_ni] = true
			}
		}
	}

	// Swap pin lists before Tier 3 so `_vs_reexpand_split_pins` can expand matched split parents
	// on `n` and map split-child wires cleanly without dropping them!
	old_inputs  := n.inputs
	old_outputs := n.outputs
	n.inputs     = new_inputs
	n.outputs    = new_outputs
	_vs_reexpand_split_pins(g, n.uid, false, old_inputs[:],  in_remap[:])
	_vs_reexpand_split_pins(g, n.uid, true,  old_outputs[:], out_remap[:])

	// Tier 3: Apply wire remap & sever removed/incompatible wires
	for wi := len(g.wires) - 1; wi >= 0; wi -= 1 {
		if g.wires[wi].to_uid == n.uid {
			tp := g.wires[wi].to_pin
			mapped := (tp >= 0 && tp < len(in_remap)) ? in_remap[tp] : -1
			if mapped < 0 {
				ordered_remove(&g.wires, wi)
				continue
			}
			g.wires[wi].to_pin = mapped
		}
		if g.wires[wi].from_uid == n.uid {
			fp := g.wires[wi].from_pin
			mapped := (fp >= 0 && fp < len(out_remap)) ? out_remap[fp] : -1
			if mapped < 0 {
				ordered_remove(&g.wires, wi)
				continue
			}
			g.wires[wi].from_pin = mapped
		}
	}

	_vs_destroy_pin_list(&old_inputs)
	_vs_destroy_pin_list(&old_outputs)

	if proc_name != "" {
		if n.title != "" do delete(n.title)
		n.title = strings.clone(proc_name)
		if n.hot_proc_target != "" do delete(n.hot_proc_target)
		n.hot_proc_target = strings.clone(proc_name)
	}
	trimmed_body := strings.trim_right(body_inner, "\r\n")
	if trimmed_body == "// Write Odin code here" do trimmed_body = ""
	if n.odin_body != "" do delete(n.odin_body)
	n.odin_body = strings.clone(trimmed_body)
	return true, ""
}

@(private)
_on_scoped_full_node_commit :: proc(node_uid: int, full_decl: string, trigger_hot_swap: bool, _user_ptr: rawptr) -> (ok: bool, err_msg: string) {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	if n := engine.vg_find_node(&_vs.graph, node_uid); n != nil {
		was_inline := n.inline_expanded
		anchor_p   := n.pos
		vs_push_undo()
		ok, err_msg = apply_full_odin_proc_to_node(&_vs.graph, n, full_decl)
		if !ok do return false, err_msg
		// Live-refresh the visual Comment Bubble if this proc is currently expanded in-place!
		if was_inline {
			if _, _, ok_re := engine.vg_expand_odin_fn_inline(&_vs.graph, node_uid); ok_re {
				measured := _vs_collect_measured_node_sizes(context.temp_allocator)
				_, _, _ = engine.vg_layout_inline_bubble(&_vs.graph, node_uid, anchor_p, measured)
			}
		}
		_vs.dirty_unbaked = true
		_sync_ide_blueprint_context()
	}
	if trigger_hot_swap || _vs.auto_bake_on_save {
		_ = compile_in_ram_only()
	}
	return true, ""
}

@(private)
_on_scoped_dock_to_split :: proc(user_ptr: rawptr) {
	_ = user_ptr
	_vs.view_mode = .Split_Graph_And_Fn
}

@(private)
_current_bodin_zone1_in_ram :: proc(allocator := context.temp_allocator) -> string {
	if _vs.ram_zone1_override != "" {
		return strings.clone(_vs.ram_zone1_override, allocator)
	}
	abs_g := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
	sib_odin := engine.vg_bodin_sibling_odin_path(abs_g, context.temp_allocator)
	src := ""
	if sib_odin != "" {
		if open_s, is_open := cs.get_open_tab_text(sib_odin, context.temp_allocator); is_open {
			src = open_s
		} else if os.exists(sib_odin) {
			if raw, err := os.read_entire_file(sib_odin, context.temp_allocator); err == nil {
				src = string(raw)
			}
		}
	}
	if strings.trim_space(src) != "" && !strings.contains(src, engine.BODIN_GENERATED_BEGIN) {
		return strings.clone(src, allocator)
	}
	if open_s, is_open := cs.get_open_tab_text(abs_g, context.temp_allocator); is_open {
		src = open_s
	} else if abs_g != "" && os.exists(abs_g) {
		if raw, err := os.read_entire_file(abs_g, context.temp_allocator); err == nil {
			src = string(raw)
		}
	}
	if z1, has_z1 := engine.vg_extract_bodin_user_zone(src, allocator); has_z1 && strings.trim_space(z1) != "" {
		return z1
	}
	if strings.trim_space(src) != "" {
		return strings.clone(src, allocator)
	}
	clean_name := sanitize_odin_ident(_vs.graph.name != "" ? _vs.graph.name : "custom_graph", context.temp_allocator)
	return default_bodin_zone1_header(clean_name, allocator)
}

@(private)
_replace_bodin_zone1_ram :: proc(updated_z1: string) {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	if _vs.ram_zone1_override != "" do delete(_vs.ram_zone1_override)
	_vs.ram_zone1_override = strings.clone(updated_z1)
	context.allocator = prev_alloc

	// Pure V2 `.odin` blueprint path: lift directly into graph & sync the sibling `.odin` tab in RAM.
	abs_g := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
	sib_odin := engine.vg_bodin_sibling_odin_path(abs_g, context.temp_allocator)
	is_v2_odin := !strings.contains(updated_z1, engine.BODIN_GENERATED_BEGIN)
	if is_v2_odin {
		saved_b3 := engine.vg_serialize_bodin_v3(&_vs.graph, {_vs.canvas.pan.x, _vs.canvas.pan.y}, _vs.canvas.zoom, int(_vs.canvas.wire_style), context.temp_allocator)
		g_name := _vs.graph.name != "" ? strings.clone(_vs.graph.name, context.temp_allocator) : "blueprint"
		tmp_g: engine.Visual_Graph
		{
			prev_alloc_lift := context.allocator
			context.allocator = runtime.default_allocator()
			defer context.allocator = prev_alloc_lift
			diags, ok := engine.vg_lift_odin_source_to_graph(&tmp_g, _vs.ram_zone1_override, g_name, context.temp_allocator)
			if ok && len(diags) == 0 {
				_, _, _, _ = engine.vg_apply_bodin_v2_layout_overlay(&tmp_g, string(saved_b3))
				_vs_cancel_wire_and_pin_drop()
				engine.vg_destroy_graph(&_vs.graph)
				_vs.graph = tmp_g
			} else {
				engine.vg_destroy_graph(&tmp_g)
				sync_bodin_user_ast_into_graph(&_vs.graph, _vs.ram_zone1_override)
			}
		}
		_vs.dirty_unbaked = true
		_sync_ide_blueprint_context()
		if sib_odin != "" {
			if _, is_open := cs.get_open_tab_text(sib_odin, context.temp_allocator); is_open {
				cs.upsert_open_tab_ram_text(sib_odin, _vs.ram_zone1_override)
			}
		}
		return
	}

	sync_bodin_user_ast_into_graph(&_vs.graph, _vs.ram_zone1_override)
	_vs.dirty_unbaked = true
	_sync_ide_blueprint_context()

	if abs_g != "" {
		if _, is_open := cs.get_open_tab_text(abs_g, context.temp_allocator); is_open {
			full_preview, _ := assemble_bodin_odin_sections(&_vs.graph, _vs.ram_zone1_override, true, context.temp_allocator)
			cs.upsert_open_tab_ram_text(abs_g, full_preview)
		}
	}
}

@(private)
_stage_snippet_to_zone1_ram :: proc(snippet: string) {
	z1 := _current_bodin_zone1_in_ram(context.temp_allocator)
	updated_z1 := strings.concatenate({strings.trim_right_space(z1), "\n\n", strings.trim_space(snippet), "\n"}, context.temp_allocator)
	_replace_bodin_zone1_ram(updated_z1)
}

@(private)
_format_struct_field_type_expr :: proc(elem_odin_type: string, ck: engine.VG_Container_Kind, fixed_len: i32, allocator := context.temp_allocator) -> string {
	et := strings.trim_space(elem_odin_type)
	if et == "" do et = "f32"
	switch ck {
	case .Single:        return strings.clone(et, allocator)
	case .Slice:         return fmt.aprintf("[]%s", et, allocator = allocator)
	case .Dynamic_Array: return fmt.aprintf("[dynamic]%s", et, allocator = allocator)
	case .Fixed_Array:   return fmt.aprintf("[%d]%s", max(fixed_len, 1), et, allocator = allocator)
	case .Bounded_Array: return fmt.aprintf("[%d]%s", max(fixed_len, 1), et, allocator = allocator)
	}
	return strings.clone(et, allocator)
}

@(private)
_add_field_to_active_struct_in_ram :: proc(field_nm: string, raw_type_expr: string, default_expr: string = "", is_hidden: bool = false) -> bool {
	clean_nm := sanitize_odin_ident(strings.trim_space(field_nm), context.temp_allocator)
	if clean_nm == "" do return false

	raw_t := strings.trim_space(raw_type_expr)
	if raw_t == "" do raw_t = "f32"
	pt, ck, flen, custom, canon_t := vs_parse_odin_type_expr(raw_t, &_vs.graph, context.temp_allocator)
	raw_t = canon_t

	if _vs.active_struct_target != "" {
		for &st in _vs.graph.structs {
			if st.name != _vs.active_struct_target do continue
			for &ef in st.fields {
				if ef.name == clean_nm do return false
			}
			if st.code_authored {
				z1 := _current_bodin_zone1_in_ram(context.temp_allocator)
				arena: mem.Dynamic_Arena
				mem.dynamic_arena_init(&arena)
				defer mem.dynamic_arena_destroy(&arena)
				f, _, used_z1 := cs.parse_odin_in_arena(z1, "zone1_struct_add.odin", false, &arena)
				for decl in f.decls {
					vd, is_vd := decl.derived.(^ast.Value_Decl)
					if !is_vd || len(vd.names) == 0 || len(vd.values) == 0 do continue
					if id, is_id := vd.names[0].derived_expr.(^ast.Ident); is_id && id.name == st.name {
						if st_ast, is_st := vd.values[0].derived_expr.(^ast.Struct_Type); is_st && st_ast.fields != nil {
							close_off := clamp(st_ast.end.offset - 1, 0, len(used_z1))
							if close_off > 0 {
								tag_s := " `hide`" if is_hidden else ""
								ins := fmt.tprintf("\t%s: %s%s,\n", clean_nm, raw_t, tag_s)
								upd_z1 := strings.concatenate({used_z1[:close_off], ins, used_z1[close_off:]}, context.temp_allocator)
								_replace_bodin_zone1_ram(upd_z1)
								return true
							}
						}
					}
				}
				return false
			}
			vs_push_undo()
			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			defer context.allocator = prev_alloc
			append(&st.fields, engine.VG_Struct_Field{
				name           = strings.clone(clean_nm),
				pin_type       = pt,
				container_kind = ck,
				fixed_len      = flen,
				custom_type    = custom != "" ? strings.clone(custom) : "",
				is_hidden      = is_hidden || strings.has_prefix(clean_nm, "_"),
			})
			for &gn in _vs.graph.nodes {
				if (gn.kind == .Make_Struct || gn.kind == .Break_Struct) && gn.target_var_or_type == st.name {
					old_in, old_out := _vs_snapshot_node_pins(&gn, context.temp_allocator)
					engine.vg_sync_struct_node_pins(&_vs.graph, &gn, st.name)
					_vs_remap_and_prune_wires_after_reconfig(gn.uid, old_in, old_out)
				}
			}
			_vs.dirty_unbaked = true
			_sync_ide_blueprint_context()
			return true
		}
	}

	if engine.vg_find_var_index(&_vs.graph, clean_nm) >= 0 do return false
	vs_push_undo()
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	vd := engine.VG_Var_Decl{
		name              = strings.clone(clean_nm),
		pin_type          = pt,
		is_array          = ck != .Single,
		container_kind    = ck,
		array_is_bounded  = ck == .Bounded_Array,
		array_count       = int(flen),
		custom_type_name  = custom != "" ? strings.clone(custom) : "",
		instance_editable = !is_hidden && !strings.has_prefix(clean_nm, "_"),
		category          = strings.clone("Default"),
		slider_min        = 0.0,
		slider_max        = 10.0,
	}
	tr_def := strings.trim_space(default_expr)
	if tr_def != "" {
		if pt == .Bool {
			vd.default_bool = (tr_def == "true")
		} else if pt == .Float {
			if val, vok := strconv.parse_f32(tr_def); vok do vd.default_f32 = val
		} else if pt == .F64 {
			if val, vok := strconv.parse_f64(tr_def); vok do vd.default_f64 = val
		} else if pt == .Int || pt == .I8 || pt == .I16 {
			if val, vok := strconv.parse_int(tr_def); vok do vd.default_int = i32(val)
		} else if pt == .String || pt == .Asset {
			vd.default_str = strings.clone(strings.trim(tr_def, "\"`"))
		}
	}
	append(&_vs.graph.variables, vd)
	_vs.selected_var_idx          = len(_vs.graph.variables) - 1
	_vs.selected_struct_idx       = -1
	_vs.selected_struct_field_idx = -1
	_vs.selected_node_uid         = 0
	_vs.preview_bb.initialized    = false
	_vs.dirty_unbaked             = true
	_sync_ide_blueprint_context()
	return true
}

// Finds a named field AST node inside a Zone-1 struct declaration.
@(private = "file")
_find_zone1_struct_field_ast :: proc(f: ^ast.File, struct_name, field_name: string) -> ^ast.Field {
	if f == nil do return nil
	for decl in f.decls {
		vd, is_vd := decl.derived.(^ast.Value_Decl)
		if !is_vd || len(vd.names) == 0 || len(vd.values) == 0 do continue
		id, is_id := vd.names[0].derived_expr.(^ast.Ident)
		if !is_id || id.name != struct_name do continue
		st_ast, is_st := vd.values[0].derived_expr.(^ast.Struct_Type)
		if !is_st || st_ast.fields == nil do continue
		for fld in st_ast.fields.list {
			if fld == nil do continue
			for nm in fld.names {
				if nid, ok_n := nm.derived_expr.(^ast.Ident); ok_n && nid.name == field_name {
					return fld
				}
			}
		}
	}
	return nil
}

// Toggles `` `hide` `` on struct field `(st_idx, fi)` — works on BOTH visual POD structs AND
// Zone-1 `code_authored` `@(component)` structs via non-destructive AST patching!
@(private)
_toggle_struct_field_hide_in_ram :: proc(st_idx, fi: int) -> bool {
	if st_idx < 0 || st_idx >= len(_vs.graph.structs) do return false
	st := &_vs.graph.structs[st_idx]
	if fi < 0 || fi >= len(st.fields) do return false
	fld := &st.fields[fi]
	if strings.has_prefix(fld.name, "_") do return false

	if st.code_authored {
		z1 := _current_bodin_zone1_in_ram(context.temp_allocator)
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		f, _, used_z1 := cs.parse_odin_in_arena(z1, "zone1_struct_hide.odin", false, &arena)
		ast_fld := _find_zone1_struct_field_ast(&f, st.name, fld.name)
		if ast_fld == nil || ast_fld.type == nil do return false
		if len(ast_fld.names) > 1 do return false

		want_hide := !fld.is_hidden
		if ast_fld.tag.text != "" {
			tag_s := clamp(ast_fld.tag.pos.offset, 0, len(used_z1))
			tag_e := clamp(tag_s + len(ast_fld.tag.text), tag_s, len(used_z1))
			inner := strings.trim(ast_fld.tag.text, "`\"'")
			parts := make([dynamic]string, 0, 6, context.temp_allocator)
			cur_i := 0
			for cur_i < len(inner) {
				for cur_i < len(inner) && (inner[cur_i] == ' ' || inner[cur_i] == '\t') do cur_i += 1
				if cur_i >= len(inner) do break
				tok_s := cur_i
				in_dq := false
				for cur_i < len(inner) {
					if inner[cur_i] == '"' && (cur_i == tok_s || inner[cur_i - 1] != '\\') {
						in_dq = !in_dq
					} else if !in_dq && (inner[cur_i] == ' ' || inner[cur_i] == '\t') {
						break
					}
					cur_i += 1
				}
				tok := inner[tok_s:cur_i]
				is_hide_tok := tok == "hide" || tok == `inspect:"-"` || tok == "decor:hide"
				if want_hide {
					append(&parts, tok)
				} else if !is_hide_tok {
					append(&parts, tok)
				}
			}
			if want_hide {
				append(&parts, "hide")
			}
			new_tag := len(parts) > 0 ? fmt.tprintf("`%s`", strings.join(parts[:], " ", context.temp_allocator)) : ""
			cut_s := tag_s
			if new_tag == "" && cut_s > 0 && used_z1[cut_s - 1] == ' ' {
				cut_s -= 1
			}
			upd_z1 := strings.concatenate({used_z1[:cut_s], new_tag, used_z1[tag_e:]}, context.temp_allocator)
			vs_push_undo()
			_replace_bodin_zone1_ram(upd_z1)
			return true
		} else if want_hide {
			ins_off := clamp(ast_fld.type.end.offset, 0, len(used_z1))
			upd_z1 := strings.concatenate({used_z1[:ins_off], " `hide`", used_z1[ins_off:]}, context.temp_allocator)
			vs_push_undo()
			_replace_bodin_zone1_ram(upd_z1)
			return true
		}
		return false
	}

	vs_push_undo()
	fld.is_hidden = !fld.is_hidden
	_vs.dirty_unbaked = true
	_sync_ide_blueprint_context()
	return true
}

// Renames a struct field `(st_idx, fi)` non-destructively (Zone-1 AST patch on code-authored structs,
// or direct RAM rename on visual POD structs) and updates referencing dotted `Get`/`Set` nodes.
@(private)
_rename_struct_field_in_ram :: proc(st_idx, fi: int, raw_new_name: string) -> bool {
	if st_idx < 0 || st_idx >= len(_vs.graph.structs) do return false
	st := &_vs.graph.structs[st_idx]
	if fi < 0 || fi >= len(st.fields) do return false
	clean_nm := sanitize_odin_ident(strings.trim_space(raw_new_name), context.temp_allocator)
	if clean_nm == "" || clean_nm == st.fields[fi].name do return false
	for &ef, efi in st.fields {
		if efi != fi && ef.name == clean_nm do return false
	}
	old_nm := st.fields[fi].name

	if st.code_authored {
		z1 := _current_bodin_zone1_in_ram(context.temp_allocator)
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		f, _, used_z1 := cs.parse_odin_in_arena(z1, "zone1_struct_ren.odin", false, &arena)
		ast_fld := _find_zone1_struct_field_ast(&f, st.name, old_nm)
		if ast_fld == nil do return false
		for nm in ast_fld.names {
			if nid, ok_n := nm.derived_expr.(^ast.Ident); ok_n && nid.name == old_nm {
				ns := clamp(nid.pos.offset, 0, len(used_z1))
				ne := clamp(nid.end.offset, ns, len(used_z1))
				if ne > ns {
					upd_z1 := strings.concatenate({used_z1[:ns], clean_nm, used_z1[ne:]}, context.temp_allocator)
					vs_push_undo()
					_replace_bodin_zone1_ram(upd_z1)
					return true
				}
			}
		}
		return false
	}

	vs_push_undo()
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	old_dotted := fmt.tprintf("%s.%s", st.name, old_nm)
	new_dotted := fmt.tprintf("%s.%s", st.name, clean_nm)
	if st.fields[fi].name != "" do delete(st.fields[fi].name)
	st.fields[fi].name = strings.clone(clean_nm)
	if strings.has_prefix(clean_nm, "_") do st.fields[fi].is_hidden = true
	for &gn in _vs.graph.nodes {
		if (gn.kind == .Get_Variable || gn.kind == .Set_Variable) && gn.var_name == old_dotted {
			delete(gn.var_name)
			gn.var_name = strings.clone(new_dotted)
			if gn.title != "" do delete(gn.title)
			gn.title = strings.clone(fmt.tprintf("%s %s", "Get" if gn.kind == .Get_Variable else "Set", new_dotted))
		} else if (gn.kind == .Make_Struct || gn.kind == .Break_Struct) && gn.target_var_or_type == st.name {
			old_in, old_out := _vs_snapshot_node_pins(&gn, context.temp_allocator)
			engine.vg_sync_struct_node_pins(&_vs.graph, &gn, st.name)
			_vs_remap_and_prune_wires_after_reconfig(gn.uid, old_in, old_out)
		}
	}
	_vs.dirty_unbaked = true
	_sync_ide_blueprint_context()
	return true
}

// Reads the raw backtick tag inner text (without surrounding backticks) of a Zone-1 struct field.
@(private)
_read_struct_field_tag_in_ram :: proc(st_idx, fi: int, allocator := context.temp_allocator) -> string {
	if st_idx < 0 || st_idx >= len(_vs.graph.structs) do return ""
	st := &_vs.graph.structs[st_idx]
	if fi < 0 || fi >= len(st.fields) || !st.code_authored do return ""
	z1 := _current_bodin_zone1_in_ram(context.temp_allocator)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	f, _, _ := cs.parse_odin_in_arena(z1, "zone1_struct_read_tag.odin", false, &arena)
	ast_fld := _find_zone1_struct_field_ast(&f, st.name, st.fields[fi].name)
	if ast_fld == nil || ast_fld.tag.text == "" do return ""
	return strings.clone(strings.trim(ast_fld.tag.text, "`\"'"), allocator)
}

// Sets or clears the backtick tag (`range:"0, 20" tooltip:"..." readonly hide`) on a Zone-1 struct field.
@(private)
_set_struct_field_tag_in_ram :: proc(st_idx, fi: int, raw_inner: string) -> bool {
	if st_idx < 0 || st_idx >= len(_vs.graph.structs) do return false
	st := &_vs.graph.structs[st_idx]
	if fi < 0 || fi >= len(st.fields) || !st.code_authored do return false
	z1 := _current_bodin_zone1_in_ram(context.temp_allocator)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	f, _, used_z1 := cs.parse_odin_in_arena(z1, "zone1_struct_set_tag.odin", false, &arena)
	ast_fld := _find_zone1_struct_field_ast(&f, st.name, st.fields[fi].name)
	if ast_fld == nil || ast_fld.type == nil || len(ast_fld.names) > 1 do return false

	clean_inner := strings.trim_space(strings.trim(raw_inner, "`"))
	if ast_fld.tag.text != "" {
		tag_s := clamp(ast_fld.tag.pos.offset, 0, len(used_z1))
		tag_e := clamp(tag_s + len(ast_fld.tag.text), tag_s, len(used_z1))
		new_tag := fmt.tprintf("`%s`", clean_inner) if clean_inner != "" else ""
		cut_s := tag_s
		if new_tag == "" && cut_s > 0 && used_z1[cut_s - 1] == ' ' {
			cut_s -= 1
		}
		upd_z1 := strings.concatenate({used_z1[:cut_s], new_tag, used_z1[tag_e:]}, context.temp_allocator)
		vs_push_undo()
		_replace_bodin_zone1_ram(upd_z1)
		return true
	} else if clean_inner != "" {
		ins_off := clamp(ast_fld.type.end.offset, 0, len(used_z1))
		upd_z1 := strings.concatenate({used_z1[:ins_off], fmt.tprintf(" `%s`", clean_inner), used_z1[ins_off:]}, context.temp_allocator)
		vs_push_undo()
		_replace_bodin_zone1_ram(upd_z1)
		return true
	}
	return false
}

// Updates a struct field's type directly from a freeform Odin type expression (e.g. `f16`,
// `[dynamic]MyStruct`, `^TestMarker`, `bit_set[MyFlags; u8]`, `[3]f32`, `engine.Color`).
@(private)
_set_struct_field_type_expr_in_ram :: proc(st_idx, fi: int, raw_type_expr: string) -> bool {
	if st_idx < 0 || st_idx >= len(_vs.graph.structs) do return false
	st := &_vs.graph.structs[st_idx]
	if fi < 0 || fi >= len(st.fields) do return false
	tr := strings.trim_space(raw_type_expr)
	if tr == "" do return false
	pt, ck, flen, custom, canon_t := vs_parse_odin_type_expr(tr, &_vs.graph, context.temp_allocator)
	if st.code_authored {
		fld := &st.fields[fi]
		z1 := _current_bodin_zone1_in_ram(context.temp_allocator)
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		f, _, used_z1 := cs.parse_odin_in_arena(z1, "zone1_struct_type_expr.odin", false, &arena)
		ast_fld := _find_zone1_struct_field_ast(&f, st.name, fld.name)
		if ast_fld == nil || ast_fld.type == nil || len(ast_fld.names) > 1 do return false
		ts := clamp(ast_fld.type.pos.offset, 0, len(used_z1))
		te := clamp(ast_fld.type.end.offset, ts, len(used_z1))
		if te <= ts do return false
		if strings.trim_space(used_z1[ts:te]) == canon_t do return false
		upd_z1 := strings.concatenate({used_z1[:ts], canon_t, used_z1[te:]}, context.temp_allocator)
		vs_push_undo()
		_replace_bodin_zone1_ram(upd_z1)
		return true
	}
	return _set_struct_field_type_in_ram(st_idx, fi, pt, ck, flen, custom)
}

// Updates a Self-State Graph Variable's type directly from a freeform Odin type expression.
@(private)
_set_var_type_expr_in_ram :: proc(vi: int, raw_type_expr: string) -> bool {
	if vi < 0 || vi >= len(_vs.graph.variables) do return false
	tr := strings.trim_space(raw_type_expr)
	if tr == "" do return false
	pt, ck, flen, custom, _ := vs_parse_odin_type_expr(tr, &_vs.graph, context.temp_allocator)
	v := &_vs.graph.variables[vi]
	old_ck := engine.vg_resolve_container_kind(v^)
	if v.pin_type == pt && old_ck == ck && v.custom_type_name == custom && v.array_count == int(flen) {
		return false
	}
	vs_push_undo()
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	changed := engine.vg_set_variable_type(&_vs.graph, vi, pt, ck, custom)
	v = &_vs.graph.variables[vi]
	if (ck == .Fixed_Array || ck == .Bounded_Array) && v.array_count != int(flen) {
		v.array_count = int(flen)
		changed = true
	} else if ck != .Fixed_Array && ck != .Bounded_Array && v.array_count != 0 {
		v.array_count = 0
		changed = true
	}
	if changed {
		_vs.preview_bb.initialized = false
		_vs.dirty_unbaked = true
		_sync_ide_blueprint_context()
	}
	return changed
}

// Updates a struct field's element type / container kind / fixed length (supporting `Single`, `[]T`,
// `[dynamic]T`, `[N]T`, `[<=N]T`) for BOTH visual POD structs AND `code_authored` Zone-1 structs!
@(private)
_set_struct_field_type_in_ram :: proc(st_idx, fi: int, new_pt: hot.Hot_Pin_Type, new_ck: engine.VG_Container_Kind, new_flen: i32, new_custom: string = "") -> bool {
	if st_idx < 0 || st_idx >= len(_vs.graph.structs) do return false
	st := &_vs.graph.structs[st_idx]
	if fi < 0 || fi >= len(st.fields) do return false
	fld := &st.fields[fi]

	eff_flen := (new_ck == .Fixed_Array || new_ck == .Bounded_Array) ? clamp(new_flen > 0 ? new_flen : i32(8), i32(1), i32(4096)) : i32(0)
	elem_str := new_custom != "" ? new_custom : (fld.custom_type != "" && new_pt == fld.pin_type ? fld.custom_type : engine.vg_pin_odin_type(new_pt, false))
	if st.code_authored {
		z1 := _current_bodin_zone1_in_ram(context.temp_allocator)
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		f, _, used_z1 := cs.parse_odin_in_arena(z1, "zone1_struct_type.odin", false, &arena)
		ast_fld := _find_zone1_struct_field_ast(&f, st.name, fld.name)
		if ast_fld == nil || ast_fld.type == nil || len(ast_fld.names) > 1 do return false
		ts := clamp(ast_fld.type.pos.offset, 0, len(used_z1))
		te := clamp(ast_fld.type.end.offset, ts, len(used_z1))
		if te <= ts do return false
		type_expr := _format_struct_field_type_expr(elem_str, new_ck, eff_flen, context.temp_allocator)
		upd_z1 := strings.concatenate({used_z1[:ts], type_expr, used_z1[te:]}, context.temp_allocator)
		vs_push_undo()
		_replace_bodin_zone1_ram(upd_z1)
		return true
	}

	vs_push_undo()
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	fld.pin_type       = new_pt
	fld.container_kind = new_ck
	fld.fixed_len      = eff_flen
	if new_custom != "" {
		if fld.custom_type != "" do delete(fld.custom_type)
		fld.custom_type = strings.clone(new_custom)
	} else if fld.custom_type != "" {
		delete(fld.custom_type)
		fld.custom_type = ""
	}
	for &gn in _vs.graph.nodes {
		if (gn.kind == .Make_Struct || gn.kind == .Break_Struct) && gn.target_var_or_type == st.name {
			old_in, old_out := _vs_snapshot_node_pins(&gn, context.temp_allocator)
			engine.vg_sync_struct_node_pins(&_vs.graph, &gn, st.name)
			_vs_remap_and_prune_wires_after_reconfig(gn.uid, old_in, old_out)
		}
	}
	_vs.dirty_unbaked = true
	_sync_ide_blueprint_context()
	return true
}

// Deletes struct field `(st_idx, fi)` from either visual POD structs or `code_authored` Zone-1 structs.
@(private)
_delete_struct_field_in_ram :: proc(st_idx, fi: int) -> bool {
	if st_idx < 0 || st_idx >= len(_vs.graph.structs) do return false
	st := &_vs.graph.structs[st_idx]
	if fi < 0 || fi >= len(st.fields) do return false
	fld := &st.fields[fi]

	if st.code_authored {
		z1 := _current_bodin_zone1_in_ram(context.temp_allocator)
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		f, _, used_z1 := cs.parse_odin_in_arena(z1, "zone1_struct_del.odin", false, &arena)
		ast_fld := _find_zone1_struct_field_ast(&f, st.name, fld.name)
		if ast_fld == nil || len(ast_fld.names) > 1 do return false
		ls := clamp(ast_fld.pos.offset, 0, len(used_z1))
		for ls > 0 && used_z1[ls - 1] != '\n' do ls -= 1
		le := clamp(ast_fld.end.offset, ls, len(used_z1))
		for le < len(used_z1) && used_z1[le] != '\n' do le += 1
		if le < len(used_z1) && used_z1[le] == '\n' do le += 1
		upd_z1 := strings.concatenate({used_z1[:ls], used_z1[le:]}, context.temp_allocator)
		vs_push_undo()
		_replace_bodin_zone1_ram(upd_z1)
		_vs.selected_struct_idx       = -1
		_vs.selected_struct_field_idx = -1
		return true
	}

	vs_push_undo()
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	delete(fld.name)
	delete(fld.custom_type)
	ordered_remove(&st.fields, fi)
	if _vs.selected_struct_idx == st_idx && _vs.selected_struct_field_idx == fi {
		_vs.selected_struct_idx       = -1
		_vs.selected_struct_field_idx = -1
	} else if _vs.selected_struct_idx == st_idx && _vs.selected_struct_field_idx > fi {
		_vs.selected_struct_field_idx -= 1
	}
	for &gn in _vs.graph.nodes {
		if (gn.kind == .Make_Struct || gn.kind == .Break_Struct) && gn.target_var_or_type == st.name {
			old_in, old_out := _vs_snapshot_node_pins(&gn, context.temp_allocator)
			engine.vg_sync_struct_node_pins(&_vs.graph, &gn, st.name)
			_vs_remap_and_prune_wires_after_reconfig(gn.uid, old_in, old_out)
		}
	}
	_vs.dirty_unbaked = true
	_sync_ide_blueprint_context()
	return true
}

@(private)
_revert_ram_sandbox_from_disk :: proc() {
	bodin_async_sync_cancel()
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	if _vs.ram_zone1_override != "" {
		delete(_vs.ram_zone1_override)
		_vs.ram_zone1_override = ""
	}
	context.allocator = prev_alloc
	_vs.clean_preview_user_dirty = false
	_vs.last_g2c_written_hash    = 0
	abs_g := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
	sib_o := engine.vg_bodin_sibling_odin_path(abs_g, context.temp_allocator)
	// Reload sibling `.odin` tab BEFORE reopening the graph so `_load_blueprint_into_studio_internal`
	// never re-lifts discarded RAM edits back into `_vs.graph`!
	if sib_o != "" && os.exists(sib_o) {
		cs.reload_file_tab_from_disk(sib_o)
		cs.clear_tab_dirty(sib_o)
	}
	if abs_g != "" && os.exists(abs_g) {
		cs.reload_file_tab_from_disk(abs_g)
		_ = _open_blueprint_in_studio_impl(_vs.graph_rel_path, force = true)
	}
	_vs.dirty_unbaked = false
}

@(private)
_clone_readonly_proc_to_bodin_cb :: proc(full_decl: string, user_ptr: rawptr) {
	_ = user_ptr
	nm, _, _, _, ok := cs.parse_odin_proc_decl_header(full_decl, context.temp_allocator)
	cloned := full_decl
	if ok && nm != "" {
		custom_nm := fmt.tprintf("%s_custom", nm)
		if !strings.contains(full_decl, "@(bp_node)") && !strings.contains(full_decl, "@(hot_proc)") {
			cloned = strings.concatenate({"@(bp_node)\n", full_decl}, context.temp_allocator)
		}
		cloned, _ = strings.replace(cloned, fmt.tprintf("%s ::", nm), fmt.tprintf("%s ::", custom_nm), 1, context.temp_allocator)
	}
	_stage_snippet_to_zone1_ram(cloned)
	_jump_to_bodin_line(1)
}

@(private)
_clone_builtin_snippet_as_odin_node_cb :: proc(full_decl: string, user_ptr: rawptr) {
	_ = user_ptr
	spawn_p := _canvas_view_spawn_pos(0.45)
	if _vs.selected_node_uid > 0 {
		if sel_n := engine.vg_find_node(&_vs.graph, _vs.selected_node_uid); sel_n != nil {
			spawn_p = {sel_n.pos.x + 280.0, sel_n.pos.y + 40.0}
		}
	}
	new_uid := _spawn_graph_node(.Odin_Function_Node, spawn_p, "Custom_Odin_Node")
	if nn := engine.vg_find_node(&_vs.graph, new_uid); nn != nil {
		_, _ = apply_full_odin_proc_to_node(&_vs.graph, nn, full_decl)
		_vs.dirty_unbaked = true
		_sync_ide_blueprint_context()
		_open_odin_node_in_popup_ide(nn)
	}
}

format_builtin_node_readonly_odin :: proc(
	n:         ^engine.VG_Node,
	g:         ^engine.Visual_Graph,
	allocator := context.temp_allocator,
) -> string {
	if n == nil do return ""
	sb := strings.builder_make(0, 256, allocator)

	// Universal `.Call_Proc` nodes wrap a REAL Odin/Hot API procedure (`hot.print`, `hot.bind_input`, etc.).
	// NEVER fabricate a phantom `custom_hot_print` identifier! Show the real signature/call directly and emit
	// a valid V2 wrapper if the user clicks [Clone as Editable Proc].
	if n.kind == .Call_Proc && n.hot_proc_target != "" {
		call_expr := n.call_import_alias != "" \
			? fmt.tprintf("%s.%s", n.call_import_alias, n.hot_proc_target) \
			: n.hot_proc_target
		wrap_nm := sanitize_odin_ident(fmt.tprintf("call_%s", n.hot_proc_target), context.temp_allocator)
		if wrap_nm == "" do wrap_nm = "call_proc"
		fmt.sbprintf(&sb, "// Procedure Call Node: %s", call_expr)
		if n.call_import_path != "" {
			fmt.sbprintf(&sb, "  (import %s %q)", n.call_import_alias != "" ? n.call_import_alias : "pkg", n.call_import_path)
		}
		strings.write_byte(&sb, '\n')
		if n.doc_comment != "" {
			for dln in strings.split_lines(n.doc_comment, context.temp_allocator) {
				fmt.sbprintf(&sb, "// %s\n", strings.trim_right(dln, "\r"))
			}
		}
		strings.write_string(&sb, "// Direct call in Odin code — or click [Clone] to create an editable wrapper proc:\n")
		fmt.sbprintf(&sb, "%s :: proc(", wrap_nm)
		in_names := make([dynamic]string, 0, len(n.inputs), context.temp_allocator)
		first_in := true
		for inp in n.inputs {
			if inp.pin_type == .Exec || inp.pin_type == .Delegate || inp.split_parent_name != "" do continue
			pnm := sanitize_odin_ident(inp.name, context.temp_allocator)
			append(&in_names, pnm)
			if !first_in do strings.write_string(&sb, ", ")
			first_in = false
			fmt.sbprintf(&sb, "%s: %s", pnm, _pin_odin_type_in_graph(g, inp, context.temp_allocator))
		}
		strings.write_byte(&sb, ')')
		out_names := make([dynamic]string, 0, len(n.outputs), context.temp_allocator)
		for outp in n.outputs {
			if outp.pin_type == .Exec || outp.pin_type == .Delegate || outp.split_parent_name != "" do continue
			append(&out_names, sanitize_odin_ident(outp.name, context.temp_allocator))
		}
		if len(out_names) > 0 {
			strings.write_string(&sb, " -> (")
			first_out := true
			for outp in n.outputs {
				if outp.pin_type == .Exec || outp.pin_type == .Delegate || outp.split_parent_name != "" do continue
				if !first_out do strings.write_string(&sb, ", ")
				first_out = false
				fmt.sbprintf(&sb, "%s: %s", sanitize_odin_ident(outp.name, context.temp_allocator), _pin_odin_type_in_graph(g, outp, context.temp_allocator))
			}
			strings.write_byte(&sb, ')')
		}
		strings.write_string(&sb, " {\n\t")
		if len(out_names) > 0 {
			strings.write_string(&sb, "return ")
		}
		fmt.sbprintf(&sb, "%s(", call_expr)
		for inm, ii in in_names {
			if ii > 0 do strings.write_string(&sb, ", ")
			strings.write_string(&sb, inm)
		}
		strings.write_string(&sb, ")\n}\n")
		return strings.to_string(sb)
	}

	clean_nm := sanitize_odin_ident(n.title != "" ? n.title : "builtin_node", context.temp_allocator)
	in_names := make([dynamic]string, 0, len(n.inputs), context.temp_allocator)
	out_names := make([dynamic]string, 0, len(n.outputs), context.temp_allocator)

	fmt.sbprintf(&sb, "// Built-in Visual Node (Read-Only Preview): %s\n", n.title)
	strings.write_string(&sb, "// Copy as text or click [Clone as Editable Proc in .bodin] to convert into an editable Odin BP_Node.\n")
	fmt.sbprintf(&sb, "custom_%s :: proc(api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32", clean_nm)
	for inp in n.inputs {
		if inp.pin_type == .Exec || inp.pin_type == .Delegate || inp.split_parent_name != "" do continue
		pnm := sanitize_odin_ident(inp.name, context.temp_allocator)
		append(&in_names, pnm)
		fmt.sbprintf(&sb, ", %s: %s", pnm, _pin_odin_type_in_graph(g, inp, context.temp_allocator))
	}
	strings.write_byte(&sb, ')')
	for outp in n.outputs {
		if outp.pin_type == .Exec || outp.pin_type == .Delegate || outp.split_parent_name != "" do continue
		onm := sanitize_odin_ident(outp.name, context.temp_allocator)
		append(&out_names, onm)
	}
	has_out := len(out_names) > 0
	if has_out {
		strings.write_string(&sb, " -> (")
		first := true
		for outp in n.outputs {
			if outp.pin_type == .Exec || outp.pin_type == .Delegate || outp.split_parent_name != "" do continue
			if !first do strings.write_string(&sb, ", ")
			first = false
			fmt.sbprintf(&sb, "%s: %s", sanitize_odin_ident(outp.name, context.temp_allocator), _pin_odin_type_in_graph(g, outp, context.temp_allocator))
		}
		strings.write_byte(&sb, ')')
	}
	strings.write_string(&sb, " {\n")
	strings.write_string(&sb, "\t_ = api; _ = self; _ = dt\n")
	for inm in in_names {
		fmt.sbprintf(&sb, "\t_ = %s\n", inm)
	}
	#partial switch n.kind {
	case .Branch_If:
		cond_nm := len(in_names) > 0 ? in_names[0] : "true"
		fmt.sbprintf(&sb, "\tif %s {{\n\t\t// Execute True branch\n\t}} else {{\n\t\t// Execute False branch\n\t}}\n", cond_nm)
	case .Math_Float:
		ia := len(in_names) > 0 ? in_names[0] : "f32(0)"
		ib := len(in_names) > 1 ? in_names[1] : "f32(0)"
		ires := len(out_names) > 0 ? out_names[0] : ""
		if ires != "" {
			switch n.math_op {
			case .Add:      fmt.sbprintf(&sb, "\t%s = %s + %s\n", ires, ia, ib)
			case .Sub:      fmt.sbprintf(&sb, "\t%s = %s - %s\n", ires, ia, ib)
			case .Mul:      fmt.sbprintf(&sb, "\t%s = %s * %s\n", ires, ia, ib)
			case .Div:      fmt.sbprintf(&sb, "\t%s = %s != 0 ? %s / %s : 0\n", ires, ib, ia, ib)
			case .Sin_Wave: fmt.sbprintf(&sb, "\t%s = math.sin(%s * math.TAU) * %s\n", ires, ia, ib)
			case .Damp:     fmt.sbprintf(&sb, "\t%s = hot.damp_f32(%s, %s, 10.0, dt)\n", ires, ia, ib)
			}
		} else {
			fmt.sbprintf(&sb, "\t// Math_Float Op: %v\n", n.math_op)
		}
	case .Get_Transform_Pos:
		out0 := len(out_names) > 0 ? out_names[0] : ""
		if out0 != "" {
			fmt.sbprintf(&sb, "\tif pos := hot.pos_ref(api, self); pos != nil {{\n\t\t%s = pos^\n\t}}\n", out0)
		} else {
			strings.write_string(&sb, "\tpos := hot.get_pos(api, self)\n\t_ = pos\n")
		}
	case .Set_Transform_Pos:
		in0 := len(in_names) > 0 ? in_names[0] : "[3]f32{}"
		fmt.sbprintf(&sb, "\thot.set_pos(api, self, %s)\n", in0)
	case .Print_String:
		in0 := len(in_names) > 0 ? in_names[0] : "\"Hello\""
		fmt.sbprintf(&sb, "\thot.printf(api, \"%%v\", %s)\n", in0)
	case .Print_String_3D:
		in0 := len(in_names) > 0 ? in_names[0] : "\"Hello\""
		in1 := len(in_names) > 1 ? in_names[1] : "[3]f32{0, 2, 0}"
		fmt.sbprintf(&sb, "\thot.print_3d(api, cstring(%s), %s)\n", in0, in1)
	case .EQS_Run_Query:
		org_nm := len(in_names) > 0 ? in_names[0] : "[3]f32{}"
		tgt_nm := len(in_names) > 1 ? in_names[1] : "[3]f32{}"
		rad_nm := len(in_names) > 2 ? in_names[2] : "f32(16.0)"
		stp_nm := len(in_names) > 3 ? in_names[3] : "f32(2.0)"
		fmt.sbprintf(&sb, "\tdesc := hot.Hot_EQS_Query_Desc{{owner = self, origin = %s, target_pos = %s, radius = %s, step_size = %s}}\n", org_nm, tgt_nm, rad_nm, stp_nm)
		strings.write_string(&sb, "\tq_id := ai.eqs_run_query(api, &desc)\n\t_ = q_id\n")
	case .Make_Vec2:
		ix := len(in_names) > 0 ? in_names[0] : "0"
		iy := len(in_names) > 1 ? in_names[1] : "0"
		fmt.sbprintf(&sb, "\treturn [2]f32{{%s, %s}}\n", ix, iy)
	case .Make_Vec3:
		ix := len(in_names) > 0 ? in_names[0] : "0"
		iy := len(in_names) > 1 ? in_names[1] : "0"
		iz := len(in_names) > 2 ? in_names[2] : "0"
		fmt.sbprintf(&sb, "\treturn [3]f32{{%s, %s, %s}}\n", ix, iy, iz)
	case .Make_Vec4:
		ix := len(in_names) > 0 ? in_names[0] : "0"
		iy := len(in_names) > 1 ? in_names[1] : "0"
		iz := len(in_names) > 2 ? in_names[2] : "0"
		iw := len(in_names) > 3 ? in_names[3] : "1"
		fmt.sbprintf(&sb, "\treturn [4]f32{{%s, %s, %s, %s}}\n", ix, iy, iz, iw)
	case .Make_Color, .Make_Literal:
		iv := len(in_names) > 0 ? in_names[0] : "0"
		fmt.sbprintf(&sb, "\treturn %s\n", iv)
	case .For_Loop:
		i0 := len(in_names) > 0 ? in_names[0] : "0"
		i1 := len(in_names) > 1 ? in_names[1] : "10"
		fmt.sbprintf(&sb, "\tfor i in %s ..= %s {{\n\t\t_ = i\n\t}}\n", i0, i1)
	case:
		doc := _kind_builtin_doc(n.kind)
		if doc != "" {
			fmt.sbprintf(&sb, "\t// %s\n", doc)
		}
		fmt.sbprintf(&sb, "\t// Visual graph node kind: %v\n", n.kind)
	}
	if has_out {
		strings.write_string(&sb, "\treturn\n")
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

collect_node_scoped_pin_badges :: proc(
	g: ^engine.Visual_Graph,
	n: ^engine.VG_Node,
	allocator := context.temp_allocator,
) -> []cs.Scoped_Pin_Badge {
	badges := make([dynamic]cs.Scoped_Pin_Badge, allocator)
	if n != nil && (n.kind == .Odin_Function_Node || n.kind == .Custom_Proc_Entry) {
		append(&badges,
			cs.Scoped_Pin_Badge{name = "self", odin_type = "hot.Hot_Entity (scope)", pass_mode = .Copy_Value},
			cs.Scoped_Pin_Badge{name = "dt",   odin_type = "f32 (scope)",            pass_mode = .Copy_Value},
		)
		if g != nil && len(g.variables) > 0 {
			state_t := fmt.tprintf("%s_Blueprint_State (scope)", sanitize_odin_ident(g.name != "" ? g.name : "Blueprint", context.temp_allocator))
			append(&badges, cs.Scoped_Pin_Badge{
				name      = "bp",
				odin_type = strings.clone(state_t, allocator),
				pass_mode = .By_Reference,
			})
		}
	}
	for p in n.inputs {
		if p.pin_type == .Exec || p.pin_type == .Delegate do continue
		append(&badges, cs.Scoped_Pin_Badge{
			name      = p.name,
			odin_type = _pin_odin_type_in_graph(g, p, allocator),
			pass_mode = p.pass_mode,
			is_output = false,
		})
	}
	for p in n.outputs {
		if p.pin_type == .Exec || p.pin_type == .Delegate do continue
		append(&badges, cs.Scoped_Pin_Badge{
			name      = p.name,
			odin_type = _pin_odin_type_in_graph(g, p, allocator),
			pass_mode = .Copy_Value,
			is_output = n.kind != .Custom_Proc_Entry,
		})
	}
	return badges[:]
}

@(private)
_open_odin_node_in_popup_ide :: proc(n: ^engine.VG_Node) {
	_sync_ide_blueprint_context()
	badges := collect_node_scoped_pin_badges(&_vs.graph, n, context.temp_allocator)
	full_decl := format_node_as_full_odin_proc(n, &_vs.graph, context.temp_allocator)
	sig := build_scoped_node_signature(n, &_vs.graph, context.temp_allocator)
	backing_abs := _vs.graph_rel_path != "" ? _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator) : ""
	if backing_abs != "" && strings.has_suffix(strings.to_lower(backing_abs, context.temp_allocator), ".bodin") {
		sib_odin := fmt.tprintf("%s.odin", backing_abs[:len(backing_abs) - len(".bodin")])
		if os.exists(sib_odin) {
			backing_abs = sib_odin
		}
	}
	proc_nm := n.hot_proc_target != "" ? n.hot_proc_target : sanitize_odin_ident(n.title, context.temp_allocator)
	cs.open_scoped_node_popup(
		n.uid,
		n.title,
		sig,
		badges,
		full_decl,
		_on_scoped_node_commit,
		nil,
		is_full_decl = true,
		full_commit_cb = _on_scoped_full_node_commit,
		dock_split_cb = _on_scoped_dock_to_split,
		dock_user_ptr = nil,
		backing_file_abs = backing_abs,
		proc_name = proc_nm,
	)
}
