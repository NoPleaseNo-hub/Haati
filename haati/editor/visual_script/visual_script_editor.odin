package visual_script

// =============================================================================
// UNIFIED GRAPH STUDIO (`visual_script_editor.odin`)
// =============================================================================
// Unifies Gameplay & Ability Blueprints, Character Motion / Layered Anim Graphs,
// Particle / GPU VFX Graphs, Audio SoundScapes, and Material Shader Graphs into a
// single 3-Column Studio with Blueprint vs Material content switching and
// Unreal-style Namespace node organization (`VG_Namespace`):
//   1. Mode Switcher Bar:
//        - `Blueprint Graph (.bodin)` (Unified native Data-Oriented Odin graph covering
//           Events, Flow, Input, Delegates, Variables, Transform, Math, Anim, VFX, Audio, AI)
//        - `Material Shader (.mat/.glsl)` (Material Fragment Shader Graph + live preview)
//   2. Unreal-Style 3-Column Layout:
//        - Left Dock (*My Graph*): Events & Procedures, Variables (Instance-Editable),
//          and Odin Delegates
//        - Center Column: Auto-Sizing Node Block Canvas with 4 Pin Disciplines:
//            Exec Flow, Odin Delegate (`Hot_Delegate`), Copy (`T`), Mutable Ref (`^T`)
//        - Right Dock (*Details Inspector*): Context-sensitive Inspector for Variables,
//          Input Bindings, Custom Odin Delegates, Procedures, and Scoped Odin Nodes
//   3. Stationary Idle-Delay Hover Tooltips reusing IDE `//` doc-comments above procedures!

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:odin/ast"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import cs "haati:editor/code_studio"
import "haati:editor/icons"
import nc "haati:editor/node_canvas"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import wnd "haati:editor/window"
import "haati:engine"
import gfx "haati:engine/gfx"
import "haati:engine/input"
import hot "haati:engine/hot_api"
import im "haati:external/odin-imgui"

@(private)
_Pin_Endpoint :: struct {
	node_uid: int,
	pin_idx:  int,
	is_out:   bool,
	screen_p: im.Vec2,
	pin_def:  engine.VG_Pin_Def,
}

@(private)
_Debug_Key_Preset :: struct {
	label: cstring,
	code:  i32,
}

@(private)
_DEBUG_KEY_PRESETS := [16]_Debug_Key_Preset{
	{"G (Dev Trigger)", i32(input.Key.G)},
	{"H (Dev Toggle)",  i32(input.Key.H)},
	{"J (Dev Step)",    i32(input.Key.J)},
	{"K (Dev Kill/Alt)",i32(input.Key.K)},
	{"L (Dev Log)",     i32(input.Key.L)},
	{"T (Dev Test)",    i32(input.Key.T)},
	{"Y (Dev Aux 1)",   i32(input.Key.Y)},
	{"U (Dev Aux 2)",   i32(input.Key.U)},
	{"F1",              i32(input.Key.F1)},
	{"F2",              i32(input.Key.F2)},
	{"F3",              i32(input.Key.F3)},
	{"F4",              i32(input.Key.F4)},
	{"F5",              i32(input.Key.F5)},
	{"F6",              i32(input.Key.F6)},
	{"F8",              i32(input.Key.F8)},
	{"F9",              i32(input.Key.F9)},
}

@(private)
_FALLBACK_INPUT_ACTIONS := [8]string{
	"Jump",
	"Interact",
	"Fire",
	"Aim",
	"Sprint",
	"Dash",
	"Crouch",
	"Reload",
}

@(private)
_Palette_Node_Spec :: struct {
	label:  string,
	kind:   engine.VG_Node_Kind,
	arg:    string,
	domain: engine.VG_Graph_Domain,
	shared: bool, // true = core Odin flow/math/delegate available across Gameplay, Anim & VFX
}

@(private)
_PALETTE_CATALOG := [?]_Palette_Node_Spec{
	// Structural Events, Flow Control, Conversions, Expressions, Variables, Values & Inline Odin
	// (All Odin stdlib / Haati engine / hot_api / plugin / project procedures are indexed in `Proc_Catalog` as `.Call_Proc` nodes!)
	{"[Proc] + Custom Procedure / Event Entry",             .Custom_Proc_Entry,       "On_Custom_Event", .Gameplay_Ability, true},
	{"[Event] On Init (BeginPlay / Spawn)",                 .Event_Init,              "",                .Gameplay_Ability, true},
	{"[Event] On Tick (Opt-In Frame Update)",               .Event_Tick,              "",                .Gameplay_Ability, true},
	{"[Event] On Destroy (EndPlay Cleanup)",                .Event_Destroy,           "",                .Gameplay_Ability, true},
	{"[Odin] Scoped Odin BP_Node (`</>` + `using`)",        .Odin_Function_Node,      "",                .Gameplay_Ability, true},
	{"[Math] Math Expression (`x * 2 + sin(t)` -> result)", .Math_Expr,               "a + b",           .Gameplay_Ability, true},
	{"[Math] Float Math (Add / Mul / Sin / Damp)",          .Math_Float,              "",                .Gameplay_Ability, true},
	{"[Math] Vec3 + Axis * Scale",                          .Vec3_Scale_Add,          "",                .Gameplay_Ability, true},
	{"[Math] Odin BitSet Op (+ / - / ~ / Has / Empty)",     .BitSet_Op,               "",                .Gameplay_Ability, true},
	{"[Convert] Odin Explicit Cast (Auto_Cast)",            .Auto_Cast,               "",                .Gameplay_Ability, true},
	{"[Variable] Array Op (Get / ^Ref / Append / Pop)",     .Array_Op,                "",                .Gameplay_Ability, true},
	{"[Variable] Make POD Struct",                          .Make_Struct,             "",                .Gameplay_Ability, true},
	{"[Variable] Break POD Struct",                         .Break_Struct,            "",                .Gameplay_Ability, true},
	{"[Value] Make Color (RGBA Swatch)",                    .Make_Color,              "",                .Gameplay_Ability, true},
	{"[Value] Make Vec2 (X, Y)",                            .Make_Vec2,               "",                .Gameplay_Ability, true},
	{"[Value] Make Vec3 (X, Y, Z)",                         .Make_Vec3,               "",                .Gameplay_Ability, true},
	{"[Value] Make Vec4 (X, Y, Z, W)",                      .Make_Vec4,               "",                .Gameplay_Ability, true},
	{"[Value] Make Literal Float (f32)",                    .Make_Literal,            "f32",             .Gameplay_Ability, true},
	{"[Value] Make Literal Int (i32)",                      .Make_Literal,            "i32",             .Gameplay_Ability, true},
	{"[Value] Make Literal Bool",                           .Make_Literal,            "bool",            .Gameplay_Ability, true},
	{"[Value] Make Literal String",                         .Make_Literal,            "string",          .Gameplay_Ability, true},
	{"[Value] Make Literal Byte (u8)",                      .Make_Literal,            "u8",              .Gameplay_Ability, true},
	{"[Flow] Branch (If / Else) [B+Click]",                 .Branch_If,               "",                .Gameplay_Ability, true},
	{"[Flow] Sequence (Then 0..N) [S+Click]",               .Sequence,                "",                .Gameplay_Ability, true},
	{"[Flow] For Loop (Range / For-In / ^Ref / While) [F]", .For_Loop,                "",                .Gameplay_Ability, true},
	{"[Flow] Break Loop",                                   .Break_Loop,              "",                .Gameplay_Ability, true},
	{"[Flow] Continue Loop",                                .Continue_Loop,           "",                .Gameplay_Ability, true},
	{"[Flow] Switch on Enum / Int",                         .Switch_Value,            "",                .Gameplay_Ability, true},
	{"[Flow] Odin Defer (Scoped LIFO Cleanup)",             .Defer_Exec,              "",                .Gameplay_Ability, true},
	{"[Flow] Odin Or-Else Branch (val, ok)",                .Or_Branch,               "",                .Gameplay_Ability, true},
	{"[Flow] Delay Timer (Async Wait)",                     .Delay_Timer,             "",                .Gameplay_Ability, true},
	{"[Flow] Cooldown Gate (Ready / Blocked)",              .Cooldown_Gate,           "",                .Gameplay_Ability, true},
	{"[Flow] Reroute Wire Knot",                            .Reroute_Knot,            "",                .Gameplay_Ability, true},
}

Studio_View_Mode :: enum u8 {
	Blueprint_Graph    = 0,
	Split_Graph_And_Fn = 1,
	Full_Odin_Script   = 2,
}

// Unreal-inspired node Namespaces classifying all graph operations without redundant VM silos.
VG_Namespace :: thm.Studio_Namespace

@(private)
_NAMESPACE_PALETTE_ORDER := [12]VG_Namespace{
	.Event,
	.Flow,
	.Input,
	.Delegate,
	.Variable,
	.Transform,
	.Math,
	.Odin,
	.Anim,
	.VFX,
	.Audio,
	.AI,
}

VS_UNDO_MAX :: 64

VS_Undo_Entry :: struct {
	graph:    engine.Visual_Graph,
	sel_uid:  int,
	sel_var:  int,
	subgraph: string,
}

@(private)
_VS_Node_Syntax_Err_Cache :: struct {
	hash:    u64,
	has_err: bool,
}

@(private)
_VS_Editor_State :: struct {
	initialized:            bool,
	canvas:                 nc.Node_Canvas,
	graph:                  engine.Visual_Graph,
	preview_bb:             engine.VG_Runtime_Blackboard,
	graph_rel_path:         string,
	last_baked_odin:        string,
	dirty_unbaked:            bool,
	pure_odin_mode:           bool,
	layout_cache_dirty:       bool,
	layout_cache_dirty_since: f64,
	auto_bake_on_save:        bool,
	node_err_cache:         map[int]_VS_Node_Syntax_Err_Cache,
	compile_block_err:      string,

	// Hybrid View & Sub-Graph Navigation State
	view_mode:              Studio_View_Mode,
	active_subgraph:        [64]byte,
	show_all_subgraph_nodes: bool,
	nav_history:            [16][64]byte,
	nav_hist_len:           int,
	nav_hist_cursor:        int,

	// Blueprint Studio Domain Content Filter & Focus State
	active_domain:          engine.VG_Graph_Domain,
	show_cross_domain:      bool,
	window_hovered:         bool,
	window_focused:         bool,
	focus_frame:            u64,

	// 3-Column Selection State (drives Right *Details Inspector*)
	selected_node_uid:      int,
	selected_var_idx:       int, // >= 0 when inspecting a Blueprint Variable in Right Details

	// Interactive wire drag state (Left OR Right drag)
	dragging_wire:          bool,
	drag_from_out:          bool,
	drag_node_uid:          int,
	drag_pin_idx:           int,
	drag_pin_def:           engine.VG_Pin_Def,
	drag_mouse_btn:         im.MouseButton,
	drag_start_screen:      im.Vec2,

	// Context-sensitive Pin-Drop Spawner Popup State (Right/Left drag off pin -> empty canvas)
	pin_drop_pending:       bool,
	pin_drop_from_uid:      int,
	pin_drop_from_pin:      int,
	pin_drop_from_out:      bool,
	pin_drop_pin_def:       engine.VG_Pin_Def,
	pin_drop_canvas:        im.Vec2,
	pin_drop_screen:        im.Vec2,
	pin_drop_search_buf:    [128]byte,
	pin_drop_focus_search:  bool,

	// Search & Creation Buffers
	ctx_search_buf:         [128]byte,
	toolbar_add_search_buf: [128]byte,
	ctx_spawn_canvas:       im.Vec2,
	using_search_buf:       [64]byte,
	new_bp_name_buf:        [64]byte,
	new_bp_include_tick:    bool,
	canvas_needs_auto_frame: bool,
	new_proc_buf:           [64]byte,
	new_enum_buf:           [64]byte,
	new_enum_var_buf:       [64]byte,
	new_struct_buf:         [64]byte,
	new_struct_field_buf:   [64]byte,
	new_struct_field_type:  i32,
	new_var_buf:            [64]byte,
	new_var_type:           i32,
	new_var_is_array:       bool,
	new_var_container:      engine.VG_Container_Kind,
	new_var_array_len:      i32,
	new_pin_buf:            [48]byte,
	new_pin_type:           i32,
	new_pin_is_ref:         bool,
	new_pin_is_slice:       bool,
	new_proc_param_buf:     [64]byte,
	new_proc_param_type:    i32,
	proc_rename_buf:        [64]byte,
	proc_rename_uid:        int,
	pending_var_drop_name:  [64]byte,
	pending_var_drop_pos:   [2]f32,

	// Right-click Pin Context Menu & Live Play Debugger Entity
	pin_ctx_uid:            int,
	pin_ctx_idx:            int,
	pin_ctx_is_out:         bool,
	preview_entity:         engine.Transform_Handle,

	// Details Inspector edit buffers
	rename_buf:             [64]byte,
	rename_target_uid:      int,
	rename_target_var:      int,
	cat_buf:                [64]byte,
	tip_buf:                [128]byte,
	action_custom_buf:      [64]byte,

	// Discovered `.bodin` / `.mhgraph` assets in `assets/scripts/`
	discovered_graphs:      [dynamic]string,

	// 64-Step Graph Undo / Redo Stacks
	undo_stack:             [dynamic]VS_Undo_Entry,
	redo_stack:             [dynamic]VS_Undo_Entry,
	last_undo_redo_frame:   i32,
	drag_undo_armed:        bool,

	// Stage 3: Unified Structs & Fields Target + RAM-Only Sandbox + `::` Scratchpad
	active_struct_target:   string, // `""` = Self State (Component), else POD struct name
	ram_zone1_override:     string, // Unsaved Zone-1 edits held in RAM until Bake / F7
	scratchpad:             cs.Scratchpad_Surface,
	scratchpad_seeded_for:  string,

	// `.bodin` V2 Inception DockSpace & Code Drawer state
	show_my_bp_panel:       bool,
	show_details_panel:     bool,
	show_code_panel:        bool,
	code_drawer_tab:        int, // 0 = Clean `.odin`, 1 = Scoped Node, 2 = Inspect Generated ABI
	code_dock_preset:       int, // 0 = Bottom (classic), 1 = Right (side-by-side), 2 = Left
	last_synced_node_uid:   int,
	reset_inner_layout:     bool,
	last_compile_ok:        bool,
	lift_diag_summary:      string,

	// Async live `.odin` <-> Blueprint sync tracking (no Compile required!)
	async_sync_dirty_rev:   u64,
	async_sync_last_path:   string,

	// Async Proc_Catalog palette filter/request tracking
	catalog_source_mask:    bit_set[engine.Proc_Catalog_Source; u8],
	catalog_last_query:     [128]byte,
	catalog_last_mask:      bit_set[engine.Proc_Catalog_Source; u8],
	catalog_last_pin_sig:   u64,
	catalog_last_gen:       u64,
	catalog_init_requested: bool,
	pending_create_ev_uid:  int,
	pending_create_ev_pin:  int,
}

@(private)
_vs: _VS_Editor_State

vg_node_namespace :: proc(kind: engine.VG_Node_Kind, hint: string = "") -> VG_Namespace {
	if hint != "" && (kind == .Call_Hot_Proc || kind == .Call_Proc || kind == .Odin_Function_Node) {
		lh := strings.to_lower(hint, context.temp_allocator)
		switch lh {
		case "event":     return .Event
		case "flow":      return .Flow
		case "input":     return .Input
		case "math":      return .Math
		case "transform": return .Transform
		case "anim":      return .Anim
		case "vfx":       return .VFX
		case "audio":     return .Audio
		case "ai":        return .AI
		case "delegate":  return .Delegate
		case "variable":  return .Variable
		case "odin", "odin_hot": return .Odin
		}
		if strings.contains(lh, "anim") || strings.contains(lh, "pose") || strings.contains(lh, "spring") || strings.contains(lh, "_ik") {
			return .Anim
		}
		if strings.contains(lh, "vfx") || strings.contains(lh, "particle") || strings.contains(lh, "emitter") || strings.contains(lh, "curl") {
			return .VFX
		}
		if strings.contains(lh, "audio") || strings.contains(lh, "sound") || strings.contains(lh, "submix") || strings.contains(lh, "cue") {
			return .Audio
		}
		if strings.contains(lh, "nav") || strings.contains(lh, "ai_") || strings.contains(lh, "path") || strings.contains(lh, "arrival") {
			return .AI
		}
		if strings.contains(lh, "math") || strings.contains(lh, "lerp") || strings.contains(lh, "damp") || strings.contains(lh, "sin") || strings.contains(lh, "cos") || strings.contains(lh, "remap") || strings.contains(lh, "u8") {
			return .Math
		}
		if strings.contains(lh, "transform") || strings.contains(lh, "pos_") || strings.contains(lh, "position") || strings.contains(lh, "rot") || strings.contains(lh, "dir") || strings.contains(lh, "quat") {
			return .Transform
		}
		if strings.contains(lh, "input") || strings.contains(lh, "action") || strings.contains(lh, "key") {
			return .Input
		}
		if strings.contains(lh, "delegate") || strings.contains(lh, "signal") {
			return .Delegate
		}
	}
	switch kind {
	case .Event_Init, .Event_Tick, .Event_Destroy, .Custom_Proc_Entry, .Event_On_Trigger:
		return .Event
	case .Branch_If, .Sequence, .For_Loop, .Call_Blueprint_Proc, .Set_Time_Scale,
	     .Break_Loop, .Continue_Loop, .Switch_Value, .Defer_Exec, .Or_Branch,
	     .Delay_Timer, .Cooldown_Gate, .Reroute_Knot:
		return .Flow
	case .Bind_Input_Action, .Unbind_Input_Action, .Bind_Input_Vector, .Unbind_Input_Vector, .Bind_Debug_Key, .Unbind_Debug_Key, .Unbind_All_Inputs:
		return .Input
	case .Math_Float, .Math_Expr, .Vec3_Scale_Add, .BitSet_Op, .Auto_Cast, .Make_Vec2, .Make_Vec3, .Make_Vec4:
		return .Math
	case .Get_Transform_Pos, .Set_Transform_Pos, .Get_Transform_Axes, .Set_Transform_Euler,
	     .Spawn_Prefab, .Destroy_Entity, .Get_Component,
	     .Physics_Raycast, .Physics_Overlap_Sphere, .Physics_Add_Impulse,
	     .Character_Move, .Character_Jump, .Character_Get_State, .CSG_Brush_Stamp,
	     .CSG_Bend_Beam, .CSG_Dent_Stamp, .CSG_Slice_Plane, .CSG_Paint_Damage_Mat:
		return .Transform
	case .Print_String, .Print_String_3D:
		return .Flow
	case .Anim_Clip_Eval, .Anim_Blend_Layered, .Anim_Spring_Damper, .Anim_IK_Target:
		return .Anim
	case .VFX_Emitter_Spawn, .VFX_GPU_Curl_Force, .VFX_Color_Size_Life:
		return .VFX
	case .Audio_Random_Container, .Audio_Modulate_Pitch_Vol, .Audio_Bus_Send, .Audio_Play_Spatial_3D:
		return .Audio
	case .AI_Find_Path_Move, .AI_Check_Arrival, .EQS_Run_Query:
		return .AI
	case .Delegate_Bind, .Delegate_Unbind, .Delegate_Broadcast:
		return .Delegate
	case .Odin_Function_Node, .Call_Hot_Proc, .Call_Proc:
		return .Odin
	case .Get_Variable, .Set_Variable, .Make_Struct, .Break_Struct, .Array_Op, .Make_Color, .Make_Literal:
		return .Variable
	}
	return .Odin
}

vg_namespace_style :: proc(ns: VG_Namespace) -> (badge: string, accent: im.Vec4) {
	b, _, col := thm.studio_namespace_style(ns)
	return string(b), col
}

@(private = "file")
_vs_free_undo_entry :: proc(e: ^VS_Undo_Entry) {
	engine.vg_destroy_graph(&e.graph)
	if e.subgraph != "" do delete(e.subgraph)
	e^ = {}
}

vs_clear_undo :: proc() {
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	for &e in _vs.undo_stack do _vs_free_undo_entry(&e)
	clear(&_vs.undo_stack)
	for &e in _vs.redo_stack do _vs_free_undo_entry(&e)
	clear(&_vs.redo_stack)
	_vs.drag_undo_armed      = false
	_vs.last_undo_redo_frame = -1
}

vs_can_undo :: proc() -> bool {
	return _vs.initialized && len(_vs.undo_stack) > 0
}

vs_can_redo :: proc() -> bool {
	return _vs.initialized && len(_vs.redo_stack) > 0
}

@(private)
_vs_capture_undo_entry :: proc() -> (entry: VS_Undo_Entry, ok: bool) {
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	entry.graph    = engine.vg_clone_graph(&_vs.graph, runtime.default_allocator())
	entry.sel_uid  = _vs.selected_node_uid
	entry.sel_var  = _vs.selected_var_idx
	entry.subgraph = strings.clone(_active_subgraph_str())
	return entry, true
}

vs_push_undo :: proc() {
	if !_vs.initialized do return
	if n := len(_vs.undo_stack); n > 0 && engine.vg_graphs_equal(&_vs.undo_stack[n - 1].graph, &_vs.graph) {
		return
	}
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	entry := VS_Undo_Entry{
		graph    = engine.vg_clone_graph(&_vs.graph, runtime.default_allocator()),
		sel_uid  = _vs.selected_node_uid,
		sel_var  = _vs.selected_var_idx,
		subgraph = strings.clone(_active_subgraph_str()),
	}
	for &r in _vs.redo_stack do _vs_free_undo_entry(&r)
	clear(&_vs.redo_stack)
	if len(_vs.undo_stack) >= VS_UNDO_MAX {
		oldest := _vs.undo_stack[0]
		_vs_free_undo_entry(&oldest)
		ordered_remove(&_vs.undo_stack, 0)
	}
	append(&_vs.undo_stack, entry)
}

@(private)
_record_undo_on_widget_activate :: #force_inline proc() {
	if im.IsItemActivated() {
		vs_push_undo()
	}
}

@(private)
_vs_apply_undo_stack :: proc(src: ^[dynamic]VS_Undo_Entry, dst: ^[dynamic]VS_Undo_Entry) -> bool {
	if !_vs.initialized || len(src^) == 0 do return false
	cur_entry, cap_ok := _vs_capture_undo_entry()
	if !cap_ok do return false

	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	popped := src[len(src^) - 1]
	ordered_remove(src, len(src^) - 1)

	engine.vg_destroy_graph(&_vs.graph)
	_vs.graph = popped.graph
	engine.vg_ensure_default_spaces(&_vs.graph)

	if len(dst^) >= VS_UNDO_MAX {
		oldest := dst[0]
		_vs_free_undo_entry(&oldest)
		ordered_remove(dst, 0)
	}
	append(dst, cur_entry)

	_vs.selected_node_uid = popped.sel_uid
	_vs.selected_var_idx  = popped.sel_var
	if _vs.selected_var_idx >= len(_vs.graph.variables) do _vs.selected_var_idx = -1
	_set_c_buf(_vs.active_subgraph[:], popped.subgraph)
	if popped.subgraph != "" do delete(popped.subgraph)

	_vs.preview_bb.initialized = false
	_vs.dirty_unbaked          = true
	_vs.rename_target_uid      = 0
	_vs.rename_target_var      = -1
	_vs.proc_rename_uid        = 0
	nc.canvas_clear_selection(&_vs.canvas)
	for n, ni in _vs.graph.nodes {
		if n.uid == _vs.selected_node_uid {
			nc.canvas_set_selected(&_vs.canvas, ni, true)
			break
		}
	}
	clear(&_vs.node_err_cache)
	_sync_graph_to_canvas_comments()
	_sync_ide_blueprint_context()
	if im.GetCurrentContext() != nil {
		_vs.last_undo_redo_frame = im.GetFrameCount()
	}
	return true
}

@(private)
_sync_graph_to_canvas_comments :: proc() {
	_vs.canvas.comments = {}
	limit := min(len(_vs.graph.comments), len(_vs.canvas.comments))
	for i in 0 ..< limit {
		sc := &_vs.graph.comments[i]
		dst := &_vs.canvas.comments[i]
		dst.active = true
		dst.pos    = {sc.pos[0], sc.pos[1]}
		dst.size   = {max(sc.size[0], 140.0), max(sc.size[1], 90.0)}
		dst.color  = {sc.color[0], sc.color[1], sc.color[2], sc.color[3]}
		dst.title_buf = {}
		if len(sc.title) > 0 {
			n := min(len(sc.title), len(dst.title_buf) - 1)
			copy(dst.title_buf[:n], sc.title[:n])
		}
	}
}

@(private)
_sync_canvas_to_graph_comments :: proc(g: ^engine.Visual_Graph) -> bool {
	if g == nil do return false
	active_indices: [8]int
	active_cnt := 0
	for &c, i in _vs.canvas.comments {
		if c.active {
			active_indices[active_cnt] = i
			active_cnt += 1
		}
	}
	changed := len(g.comments) != active_cnt
	if !changed {
		for k in 0 ..< active_cnt {
			cb := &_vs.canvas.comments[active_indices[k]]
			gb := &g.comments[k]
			t_str := string(cstring(&cb.title_buf[0]))
			if gb.title != t_str ||
			   abs(gb.pos[0] - cb.pos.x) > 0.01 || abs(gb.pos[1] - cb.pos.y) > 0.01 ||
			   abs(gb.size[0] - cb.size.x) > 0.01 || abs(gb.size[1] - cb.size.y) > 0.01 ||
			   abs(gb.color[0] - cb.color.x) > 0.001 || abs(gb.color[1] - cb.color.y) > 0.001 ||
			   abs(gb.color[2] - cb.color.z) > 0.001 || abs(gb.color[3] - cb.color.w) > 0.001 {
				changed = true
				break
			}
		}
	}
	if !changed do return false

	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	for &old in g.comments do delete(old.title)
	clear(&g.comments)
	for k in 0 ..< active_cnt {
		cb := &_vs.canvas.comments[active_indices[k]]
		t_str := string(cstring(&cb.title_buf[0]))
		append(&g.comments, engine.VG_Comment_Box{
			title = t_str != "" ? strings.clone(t_str) : "",
			pos   = {cb.pos.x, cb.pos.y},
			size  = {cb.size.x, cb.size.y},
			color = {cb.color.x, cb.color.y, cb.color.z, cb.color.w},
		})
	}
	return true
}

// Returns the missing variable name if `n` references a variable that does not exist in `g`.
vg_node_missing_var_name :: proc(g: ^engine.Visual_Graph, n: ^engine.VG_Node) -> (missing_name: string, is_missing: bool) {
	if g == nil || n == nil do return "", false
	#partial switch n.kind {
	case .Get_Variable, .Set_Variable:
		if n.var_name == "" || engine.vg_find_var_index(g, n.var_name) < 0 {
			return n.var_name, true
		}
	case .Array_Op:
		if n.target_var_or_type != "" && engine.vg_find_var_index(g, n.target_var_or_type) < 0 {
			return n.target_var_or_type, true
		}
	case .For_Loop:
		if (n.for_mode == .For_In_Value || n.for_mode == .For_In_Ref) && n.target_var_or_type != "" && engine.vg_find_var_index(g, n.target_var_or_type) < 0 {
			return n.target_var_or_type, true
		}
	}
	return "", false
}

// Validates that `g` has no broken/missing variable references before compiling or hot-swapping.
vg_validate_graph_for_compile :: proc(g: ^engine.Visual_Graph, allocator := context.temp_allocator) -> (err_msg: string, ok: bool) {
	if g == nil do return "", true
	missing_names := make([dynamic]string, 0, 8, context.temp_allocator)
	broken_count := 0
	for &n in g.nodes {
		if mn, miss := vg_node_missing_var_name(g, &n); miss {
			broken_count += 1
			lbl := mn != "" ? mn : "<unnamed>"
			seen := false
			for ex in missing_names {
				if ex == lbl {
					seen = true
					break
				}
			}
			if !seen do append(&missing_names, lbl)
		}
	}
	if broken_count == 0 do return "", true
	joined := strings.join(missing_names[:], ", ", context.temp_allocator)
	return fmt.aprintf(
		"Compile blocked: %d node(s) reference missing variable(s): %s — recreate, rebind, or delete the red node(s).",
		broken_count,
		joined,
		allocator = allocator,
	), false
}

@(private)
_recreate_missing_var_from_node :: proc(n: ^engine.VG_Node) -> bool {
	if n == nil do return false
	miss_nm, is_miss := vg_node_missing_var_name(&_vs.graph, n)
	if !is_miss || miss_nm == "" do return false
	if engine.vg_find_var_index(&_vs.graph, miss_nm) >= 0 do return false

	pt := hot.Hot_Pin_Type.Float
	ck := engine.VG_Container_Kind.Single
	custom_type := ""
	val_pin: engine.VG_Pin_Def
	has_val_pin := false
	if n.kind == .Get_Variable && len(n.outputs) > 0 {
		val_pin = n.outputs[0]
		has_val_pin = true
	} else if n.kind == .Set_Variable && len(n.inputs) > 1 {
		val_pin = n.inputs[1]
		has_val_pin = true
	} else if n.kind == .Array_Op && len(n.outputs) > 1 {
		val_pin = n.outputs[1]
		has_val_pin = true
		ck = .Dynamic_Array
	} else if n.kind == .For_Loop && len(n.outputs) > 3 {
		val_pin = n.outputs[3]
		has_val_pin = true
		ck = .Dynamic_Array
	}
	if has_val_pin {
		pt = val_pin.pin_type
		if n.kind != .Array_Op && n.kind != .For_Loop {
			ck = engine.vg_pin_container_kind(val_pin)
		}
		custom_type = val_pin.custom_type_name
	}

	vs_push_undo()
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	append(&_vs.graph.variables, engine.VG_Var_Decl{
		name              = strings.clone(miss_nm),
		pin_type          = pt,
		is_array          = ck != .Single,
		container_kind    = ck,
		array_is_bounded  = ck == .Bounded_Array,
		custom_type_name  = custom_type != "" ? strings.clone(custom_type) : "",
		instance_editable = !strings.has_prefix(miss_nm, "_"),
		category          = strings.clone("Default"),
		slider_max        = 10.0,
	})
	if _, now_ok := vg_validate_graph_for_compile(&_vs.graph, context.temp_allocator); now_ok {
		if _vs.compile_block_err != "" {
			delete(_vs.compile_block_err)
			_vs.compile_block_err = ""
		}
	}
	_vs.dirty_unbaked          = true
	_vs.preview_bb.initialized = false
	_sync_ide_blueprint_context()
	return true
}

@(private)
_vs_node_has_error :: proc(n: ^engine.VG_Node, hot_st: engine.Hot_Reload_Status, hot_stderr: string) -> bool {
	if n == nil do return false
	if _, is_miss := vg_node_missing_var_name(&_vs.graph, n); is_miss {
		return true
	}
	if hot_st == .Compile_Failed && hot_stderr != "" {
		if n.hot_proc_target != "" && strings.contains(hot_stderr, n.hot_proc_target) {
			return true
		}
		if n.owner_proc != "" && strings.contains(hot_stderr, n.owner_proc) {
			return true
		}
		if len(n.title) >= 4 && strings.contains(hot_stderr, n.title) {
			return true
		}
		clean_t := sanitize_odin_ident(n.title, context.temp_allocator)
		if len(clean_t) >= 4 && strings.contains(hot_stderr, clean_t) {
			return true
		}
	}
	if n.kind == .Odin_Function_Node && strings.trim_space(n.odin_body) != "" {
		h := hash.fnv64a(transmute([]u8)n.odin_body)
		if _vs.node_err_cache != nil {
			if cached, ok := _vs.node_err_cache[n.uid]; ok && cached.hash == h {
				return cached.has_err
			}
		}
		is_scoped := !cs.odin_source_has_package_decl(n.odin_body) && !strings.contains(n.odin_body, ":: proc")
		diags, _ := cs.check_odin_syntax_in_ram(n.odin_body, is_scoped, context.temp_allocator)
		has_err := false
		for d in diags {
			if !d.is_warning {
				has_err = true
				break
			}
		}
		if _vs.node_err_cache == nil {
			_vs.node_err_cache = make(map[int]_VS_Node_Syntax_Err_Cache, 16, runtime.default_allocator())
		}
		_vs.node_err_cache[n.uid] = _VS_Node_Syntax_Err_Cache{hash = h, has_err = has_err}
		return has_err
	}
	return false
}

vs_undo :: proc() -> bool {
	return _vs_apply_undo_stack(&_vs.undo_stack, &_vs.redo_stack)
}

vs_redo :: proc() -> bool {
	return _vs_apply_undo_stack(&_vs.redo_stack, &_vs.undo_stack)
}

active_visual_graph :: proc() -> ^engine.Visual_Graph {
	ensure_visual_script_init()
	return &_vs.graph
}

vs_undo_depth :: proc() -> (undo_n, redo_n: int) {
	return len(_vs.undo_stack), len(_vs.redo_stack)
}

vs_add_node :: proc(kind: engine.VG_Node_Kind, pos: [2]f32, custom_name: string = "") -> int {
	ensure_visual_script_init()
	context.allocator = runtime.default_allocator()
	return engine.vg_add_node(&_vs.graph, kind, pos, custom_name)
}

@(private = "file")
_vs_is_live_this_frame :: #force_inline proc() -> bool {
	return _vs.focus_frame > 0 && _vs.focus_frame >= gfx.frame_index
}

visual_script_is_hovered_now :: proc() -> bool {
	if !_vs.initialized do return false
	return _vs_is_live_this_frame() && _vs.window_hovered
}

visual_script_has_focus :: proc() -> bool {
	if !_vs.initialized do return false
	if cs.code_studio_has_focus() do return false
	return _vs_is_live_this_frame() && (_vs.window_focused || _vs.window_hovered)
}

set_studio_view_mode_graph :: proc() {
	ensure_visual_script_init()
	_vs.view_mode = .Blueprint_Graph
	if _vs.active_domain == .Material_Shader {
		_vs.active_domain = _vs.graph.domain == .Material_Shader ? .Gameplay_Ability : _vs.graph.domain
	}
	wnd.open("mh_visual_script")
}

owns_keyboard_shortcuts :: proc() -> bool {
	if !_vs.initialized do return false
	return _vs_is_live_this_frame() && (_vs.window_hovered || _vs.window_focused)
}

configure_graph_studio_defaults :: proc(electronic_wires: bool, auto_bake_on_save: bool) {
	ensure_visual_script_init()
	_vs.canvas.wire_style = electronic_wires ? .Electronic_45 : .Smooth_Bezier
	_vs.auto_bake_on_save = auto_bake_on_save
}

open_unified_graph_domain :: proc(domain: engine.VG_Graph_Domain, asset_path: string = "") {
	ensure_visual_script_init()
	if domain == .Material_Shader {
		wnd.open("material_editor")
		return
	}
	_vs.active_domain = domain
	_vs.graph.domain  = domain
	if asset_path != "" {
		open_blueprint_in_studio(asset_path)
		_vs.active_domain = domain
		_vs.graph.domain  = domain
	}
	wnd.open("mh_visual_script")
}

@(private)
_c_str :: #force_inline proc(buf: []byte) -> string {
	return widgets.buf_str(buf)
}

@(private)
_set_c_buf :: proc(buf: []byte, s: string) {
	widgets.buf_set(buf, s)
}

@(private)
_canvas_view_spawn_pos :: proc(frac: f32 = 0.38) -> [2]f32 {
	c := (_vs.canvas.size * frac) / max(_vs.canvas.zoom, 0.2) - _vs.canvas.pan
	return {c.x, c.y}
}

@(private)
_merged_input_actions :: proc(allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 16, allocator)
	for act in engine.visual_script_list_input_actions(context.temp_allocator) {
		if act != "" do append(&out, act)
	}
	for fb in _FALLBACK_INPUT_ACTIONS {
		exists := false
		for ex in out do if ex == fb { exists = true; break }
		if !exists do append(&out, fb)
	}
	return out[:]
}

@(private)
_graph_matches_runner :: proc(graph_path: string) -> bool {
	if _vs.graph_rel_path == "" do return false
	if graph_path == _vs.graph_rel_path do return true
	return strings.has_suffix(graph_path, fmt.tprintf("%s.bodin", _vs.graph.name)) ||
	       strings.has_suffix(graph_path, fmt.tprintf("%s.mhgraph", _vs.graph.name))
}

@(private)
_live_editor_hook :: proc(graph_path: string, tH: engine.Transform_Handle, dt: f32, r: ^engine.VisualScriptRunner) -> bool {
	if !_vs.initialized do return false
	if _graph_matches_runner(graph_path) {
		_vs.preview_entity = tH
	}
	if !_vs.dirty_unbaked do return false
	if !_graph_matches_runner(graph_path) do return false

	engine.vg_sync_blackboard(&_vs.graph, &_vs.preview_bb)
	if r.instance_overrides != "" {
		engine.vg_apply_instance_overrides(&_vs.graph, &_vs.preview_bb, r.instance_overrides)
	} else {
		if len(_vs.graph.variables) > 0 && _vs.graph.variables[0].pin_type == .Float {
			_vs.preview_bb.slots[0].val_f32 = r.param_a
		}
		if len(_vs.graph.variables) > 1 && _vs.graph.variables[1].pin_type == .Float {
			_vs.preview_bb.slots[1].val_f32 = r.param_b
		}
	}

	if !r.init_fired {
		r.init_fired = true
		engine.vg_eval_event_live(&_vs.graph, &_vs.preview_bb, tH, dt, .Event_Init)
	}
	if engine.vg_has_tick_event(&_vs.graph) {
		engine.vg_eval_graph_live(&_vs.graph, &_vs.preview_bb, tH, dt)
	}
	return true
}

@(private)
_live_callback_hook :: proc(tH: engine.Transform_Handle, node_uid: int, proc_name: string, dt: f32, payload_f32: f32, payload_v2: [2]f32, pressed: bool) -> bool {
	if !_vs.initialized do return false
	_vs.preview_entity = tH
	if !_vs.dirty_unbaked do return false
	engine.vg_sync_blackboard(&_vs.graph, &_vs.preview_bb)
	_vs.preview_bb.last_payload_f32 = payload_f32
	_vs.preview_bb.last_payload_v2  = payload_v2
	_vs.preview_bb.last_pressed     = pressed

	if node_uid > 0 && engine.vg_find_node(&_vs.graph, node_uid) != nil {
		engine.vg_eval_from_entry_uid(&_vs.graph, &_vs.preview_bb, tH, dt, node_uid)
		return true
	}
	clean_prefix := fmt.tprintf("mhgraph_%s__proc_", sanitize_odin_ident(_vs.graph.name, context.temp_allocator))
	short_proc := proc_name
	if strings.has_prefix(proc_name, clean_prefix) {
		short_proc = proc_name[len(clean_prefix):]
	}
	if short_proc != "" && engine.vg_find_custom_proc_node(&_vs.graph, short_proc) != nil {
		engine.vg_eval_custom_proc_live(&_vs.graph, &_vs.preview_bb, tH, dt, short_proc, payload_f32, payload_v2, pressed)
		return true
	}
	return false
}

@(private)
_active_subgraph_str :: proc() -> string {
	return _c_str(_vs.active_subgraph[:])
}

@(private)
_is_node_visible_in_subgraph :: proc(n: ^engine.VG_Node) -> bool {
	if n == nil do return false
	if _vs.show_all_subgraph_nodes do return true
	sub := _active_subgraph_str()
	if sub == "" {
		return n.owner_proc == "" || n.kind == .Custom_Proc_Entry
	}
	return n.owner_proc == sub
}

@(private)
_navigate_to_subgraph :: proc(target: string, push_hist: bool = true) {
	cur := _active_subgraph_str()
	if push_hist && (target != cur || _vs.nav_hist_len == 0) {
		if _vs.nav_hist_len == 0 {
			_set_c_buf(_vs.nav_history[0][:], cur)
			_vs.nav_hist_len    = 1
			_vs.nav_hist_cursor = 0
		}
		if _vs.nav_hist_cursor + 1 < len(_vs.nav_history) {
			_vs.nav_hist_cursor += 1
			_set_c_buf(_vs.nav_history[_vs.nav_hist_cursor][:], target)
			_vs.nav_hist_len = _vs.nav_hist_cursor + 1
		} else {
			for i in 0 ..< len(_vs.nav_history) - 1 {
				_vs.nav_history[i] = _vs.nav_history[i + 1]
			}
			_set_c_buf(_vs.nav_history[len(_vs.nav_history) - 1][:], target)
			_vs.nav_hist_cursor = len(_vs.nav_history) - 1
			_vs.nav_hist_len    = len(_vs.nav_history)
		}
	}
	_set_c_buf(_vs.active_subgraph[:], target)
	_vs.proc_rename_uid = 0
	if target != "" {
		if pn := engine.vg_find_custom_proc_node(&_vs.graph, target); pn != nil {
			_focus_canvas_on_node(pn)
		}
	}
}

@(private)
_nav_go_back :: proc() {
	if _vs.nav_hist_cursor > 0 {
		_vs.nav_hist_cursor -= 1
		_set_c_buf(_vs.active_subgraph[:], _c_str(_vs.nav_history[_vs.nav_hist_cursor][:]))
	}
}

@(private)
_nav_go_forward :: proc() {
	if _vs.nav_hist_cursor + 1 < _vs.nav_hist_len {
		_vs.nav_hist_cursor += 1
		_set_c_buf(_vs.active_subgraph[:], _c_str(_vs.nav_history[_vs.nav_hist_cursor][:]))
	}
}

@(private)
_spawn_call_proc_node :: proc(entry: engine.Proc_Catalog_Entry, pos: [2]f32) -> int {
	vs_push_undo()
	context.allocator = runtime.default_allocator()
	uid := engine.vg_add_call_proc_node(&_vs.graph, entry, pos)
	sub := _active_subgraph_str()
	if sub != "" {
		if nn := engine.vg_find_node(&_vs.graph, uid); nn != nil {
			if nn.owner_proc != "" do delete(nn.owner_proc)
			nn.owner_proc = strings.clone(sub)
		}
	}
	_vs.selected_node_uid = uid
	_vs.selected_var_idx  = -1
	_vs.dirty_unbaked     = true
	nc.canvas_clear_selection(&_vs.canvas)
	for n, ni in _vs.graph.nodes {
		if n.uid == uid {
			nc.canvas_set_selected(&_vs.canvas, ni, true)
			break
		}
	}
	_sync_ide_blueprint_context()
	return uid
}

@(private)
_spawn_graph_node :: proc(kind: engine.VG_Node_Kind, pos: [2]f32, arg: string = "") -> int {
	vs_push_undo()
	context.allocator = runtime.default_allocator()
	uid := engine.vg_add_node(&_vs.graph, kind, pos, arg)
	sub := _active_subgraph_str()
	if kind == .Custom_Proc_Entry {
		if sub != "" {
			_navigate_to_subgraph(arg != "" ? arg : fmt.tprintf("On_Custom_Event_%d", uid))
		}
	} else if sub != "" && kind != .Event_Init && kind != .Event_Tick && kind != .Event_Destroy {
		if nn := engine.vg_find_node(&_vs.graph, uid); nn != nil {
			if nn.owner_proc != "" do delete(nn.owner_proc)
			nn.owner_proc = strings.clone(sub)
		}
	}
	_vs.selected_node_uid = uid
	_vs.selected_var_idx  = -1
	_vs.dirty_unbaked     = true
	nc.canvas_clear_selection(&_vs.canvas)
	for n, ni in _vs.graph.nodes {
		if n.uid == uid {
			nc.canvas_set_selected(&_vs.canvas, ni, true)
			break
		}
	}
	_sync_ide_blueprint_context()
	return uid
}

@(private)
_vs_resolve_graph_path :: proc(graph_rel_path: string, allocator := context.temp_allocator) -> string {
	if graph_rel_path == "" do return ""
	if filepath.is_abs(graph_rel_path) {
		out, _ := strings.clone(graph_rel_path, allocator)
		return out
	}
	if proj_root := engine.active_project_root(); proj_root != "" {
		proj_cand, _ := filepath.join({proj_root, graph_rel_path}, context.temp_allocator)
		if os.exists(proj_cand) {
			out, _ := strings.clone(proj_cand, allocator)
			return out
		}
	}
	repo_root := engine.resolve_repo_root(context.temp_allocator)
	repo_cand, _ := filepath.join({repo_root, graph_rel_path}, context.temp_allocator)
	if os.exists(repo_cand) {
		out, _ := strings.clone(repo_cand, allocator)
		return out
	}
	haati_cand, _ := filepath.join({repo_root, "haati", graph_rel_path}, context.temp_allocator)
	if os.exists(haati_cand) {
		out, _ := strings.clone(haati_cand, allocator)
		return out
	}
	if proj_root := engine.active_project_root(); proj_root != "" {
		proj_cand, _ := filepath.join({proj_root, graph_rel_path}, allocator)
		return proj_cand
	}
	out, _ := strings.clone(repo_cand, allocator)
	return out
}

@(private = "file")
_strip_bodin_marker_lines :: proc(src: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, len(src), allocator)
	for raw_ln in strings.split_lines(src, context.temp_allocator) {
		ln := strings.trim_suffix(raw_ln, "\r")
		trimmed := strings.trim_space(ln)
		if trimmed == engine.BODIN_GENERATED_BEGIN || trimmed == engine.BODIN_GENERATED_END {
			continue
		}
		strings.write_string(&sb, ln)
		strings.write_byte(&sb, '\n')
	}
	return strings.trim_right_space(strings.to_string(sb))
}

@(private = "file")
_ast_node_slice :: #force_inline proc(src: string, node: ^ast.Node) -> string {
	if node == nil do return ""
	s := node.pos.offset
	e := node.end.offset
	if s < 0 || e < s || e > len(src) do return ""
	return strings.trim_space(src[s:e])
}

@(private = "file")
_map_odin_type_str_to_pin :: proc(raw_t: string, g: ^engine.Visual_Graph) -> (pt: hot.Hot_Pin_Type, custom: string, ok: bool) {
	t := strings.trim_space(raw_t)
	if t == "" do return .Float, "", false
	if idx := strings.last_index_byte(t, '.'); idx >= 0 && strings.has_prefix(t, "hot.") {
		if t == "hot.Hot_Entity" do return .Entity, "", true
	}
	switch t {
	case "f32":                     return .Float, "", true
	case "f64":                     return .F64, "", true
	case "i32", "int":              return .Int, "", true
	case "i64":                     return .Int64, "", true
	case "u8", "byte":              return .U8, "", true
	case "i8":                      return .I8, "", true
	case "u16":                     return .U16, "", true
	case "i16":                     return .I16, "", true
	case "u32":                     return .U32, "", true
	case "u64":                     return .U64, "", true
	case "bool":                    return .Bool, "", true
	case "string", "cstring":       return .String, (t == "string" ? "string" : ""), true
	case "rawptr":                  return .Raw_Ptr, "", true
	case "Gameplay_Tag", "Hot_Gameplay_Tag", "hot.Hot_Gameplay_Tag", "engine.Gameplay_Tag":
		return .Gameplay_Tag, "", true
	case "[2]f32":                  return .Vec2, "", true
	case "[3]f32":                  return .Vec3, "", true
	case "[4]f32":                  return .Vec4, "", true
	case "Hot_Entity", "Transform_Handle":
		return .Entity, "", true
	}
	if g != nil {
		for ed in g.enums {
			if ed.name == t do return .Enum_U8, ed.name, true
			if ed.has_bitset && ed.bitset_name == t do return .BitSet_U8, ed.name, true
		}
		for sd in g.structs {
			if sd.name == t do return .Struct_Val, sd.name, true
		}
	}
	return .Float, "", false
}

// Returns an explicit red `UNSAFE:` warning for low-level Odin features (rawptr, slices, by-ref pointers)
// explaining exactly how improper usage can corrupt heap memory or crash the engine.
bp_unsafe_tooltip_warning :: proc(
	pt:        hot.Hot_Pin_Type,
	ck:        engine.VG_Container_Kind,
	by_ref:    bool,
	node_kind: engine.VG_Node_Kind = .Event_Init,
	sub_op:    int = 0,
) -> cstring {
	if pt == .Raw_Ptr {
		return "Untyped 64-bit memory address (`rawptr`). Dereferencing nil (< 0x10000) or unmapped addresses faults immediately; casting to a larger struct or writing after pool/array relocation overwrites adjacent heap headers (0xC0000374) and can bypass sandbox checks to crash Haati."
	}
	if ck == .Slice {
		return "Non-owning `{data, len}` slice view (`[]T`). Holding a slice across `append()` reallocation, saving a sub-slice into a stack local `[N]T`, or indexing past `len` after freeing backing storage yields a dangling pointer to reused RAM."
	}
	if by_ref || (node_kind == .Array_Op && engine.VG_Array_Op_Mode(sub_op) == .Get_Ref) {
		return "Direct mutable address (`^T`) into caller/blackboard memory. Storing this pointer past entity destruction or dynamic-array reallocation dereferences invalidated memory."
	}
	if node_kind == .Array_Op && engine.VG_Array_Op_Mode(sub_op) == .Sub_Slice {
		return "Returns a non-owning sub-slice into the backing array. Reallocating or clearing that array before reading the slice leaves a dangling view."
	}
	return nil
}

// Parses all Zone-1 Odin enums, bit_sets, and ALL structs from `user_zone` into `g` as
// non-serialized `code_authored` metadata so multiple Zone-1 structs work seamlessly in graphs!
sync_bodin_user_ast_into_graph :: proc(g: ^engine.Visual_Graph, user_zone: string) {
	if g == nil do return
	prev_alloc := context.allocator
	if g == &_vs.graph {
		context.allocator = runtime.default_allocator()
	}
	defer context.allocator = prev_alloc

	// Remove previous `code_authored` entries cleanly
	for ei := len(g.enums) - 1; ei >= 0; ei -= 1 {
		if !g.enums[ei].code_authored do continue
		ed := g.enums[ei]
		if ed.name != "" do delete(ed.name)
		if ed.bitset_name != "" do delete(ed.bitset_name)
		for v in ed.variants do delete(v)
		delete(ed.variants)
		ordered_remove(&g.enums, ei)
	}
	for si := len(g.structs) - 1; si >= 0; si -= 1 {
		if !g.structs[si].code_authored do continue
		sd := g.structs[si]
		if sd.name != "" do delete(sd.name)
		if sd.using_parent_name != "" do delete(sd.using_parent_name)
		for f in sd.fields {
			if f.name != "" do delete(f.name)
			if f.custom_type != "" do delete(f.custom_type)
		}
		delete(sd.fields)
		ordered_remove(&g.structs, si)
	}

	if strings.trim_space(user_zone) == "" do return

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)

	f, _, _ := cs.parse_odin_in_arena(user_zone, "bodin_zone1.odin", false, &arena)
	if len(f.decls) == 0 do return

	// Pass 1: Enums & Struct name stubs (so sibling/self field types resolve regardless of order)
	_Parsed_Zone1_Struct :: struct {
		name: string,
		line: int,
		st:   ^ast.Struct_Type,
	}
	struct_decls := make([dynamic]_Parsed_Zone1_Struct, 0, 8, context.temp_allocator)

	for decl in f.decls {
		vd, is_vd := decl.derived.(^ast.Value_Decl)
		if !is_vd || vd.is_mutable || len(vd.names) == 0 || len(vd.values) == 0 do continue
		id, is_id := vd.names[0].derived_expr.(^ast.Ident)
		if !is_id || id.name == "" do continue

		#partial switch v in vd.values[0].derived_expr {
		case ^ast.Enum_Type:
			already := false
			for &ex in g.enums do if ex.name == id.name { already = true; break }
			if already do continue
			ed := engine.VG_Enum_Decl{
				name          = strings.clone(id.name),
				code_authored = true,
				source_line   = vd.pos.line,
			}
			for ev in v.fields {
				ev_txt := _ast_node_slice(user_zone, ev)
				if eq := strings.index_byte(ev_txt, '='); eq > 0 {
					ev_txt = strings.trim_space(ev_txt[:eq])
				}
				if ev_txt != "" {
					append(&ed.variants, strings.clone(ev_txt))
				}
			}
			append(&g.enums, ed)

		case ^ast.Bit_Set_Type:
			elem_nm := _ast_node_slice(user_zone, v.elem)
			for &ed in g.enums {
				if ed.name == elem_nm && !ed.has_bitset {
					ed.has_bitset = true
					if ed.bitset_name != "" do delete(ed.bitset_name)
					ed.bitset_name = strings.clone(id.name)
				}
			}

		case ^ast.Struct_Type:
			already := false
			for &sx in g.structs do if sx.name == id.name { already = true; break }
			if !already {
				append(&g.structs, engine.VG_Struct_Decl{
					name          = strings.clone(id.name),
					code_authored = true,
					source_line   = vd.pos.line,
				})
				append(&struct_decls, _Parsed_Zone1_Struct{name = id.name, line = vd.pos.line, st = v})
			}
		}
	}

	// Pass 2: Populate fields onto each newly discovered Zone-1 struct!
	for entry in struct_decls {
		if entry.st == nil || entry.st.fields == nil do continue
		target_sd: ^engine.VG_Struct_Decl = nil
		for &sd in g.structs {
			if sd.code_authored && sd.name == entry.name {
				target_sd = &sd
				break
			}
		}
		if target_sd == nil do continue

		for fld in entry.st.fields.list {
			if fld.type == nil do continue
			ft_txt := _ast_node_slice(user_zone, fld.type)
			if .Using in fld.flags {
				if target_sd.using_parent_name == "" && ft_txt != "" && ft_txt != entry.name {
					target_sd.using_parent_name = strings.clone(ft_txt)
				}
				continue
			}
			ft_trimmed := strings.trim_space(ft_txt)
			is_odin_str := ft_trimmed == "string"
			tag_txt := fld.tag.kind != .Invalid ? fld.tag.text : ""
			has_hide_tag := tag_txt != "" && (strings.contains(tag_txt, "hide") || strings.contains(tag_txt, `inspect:"-"`))
			f_ck := engine.VG_Container_Kind.Single
			f_flen: i32 = 0
			pt, custom, mapped := _map_odin_type_str_to_pin(ft_trimmed, g)
			if !mapped {
				if strings.has_prefix(ft_trimmed, "[]") {
					f_ck = .Slice
					pt, custom, mapped = _map_odin_type_str_to_pin(strings.trim_space(ft_trimmed[2:]), g)
				} else if strings.has_prefix(ft_trimmed, "[dynamic]") {
					f_ck = .Dynamic_Array
					pt, custom, mapped = _map_odin_type_str_to_pin(strings.trim_space(ft_trimmed[9:]), g)
				} else if strings.has_prefix(ft_trimmed, "[") {
					if rb := strings.index_byte(ft_trimmed, ']'); rb > 0 && rb + 1 < len(ft_trimmed) {
						f_ck = .Fixed_Array
						if n_val, n_ok := strconv.parse_int(strings.trim_space(ft_trimmed[1:rb])); n_ok {
							f_flen = i32(n_val)
						}
						pt, custom, mapped = _map_odin_type_str_to_pin(strings.trim_space(ft_trimmed[rb + 1:]), g)
					}
				}
			}
			if !mapped do continue
			for fn in fld.names {
				fid, fok := fn.derived_expr.(^ast.Ident)
				if !fok || fid.name == "" || fid.name == "_" do continue
				append(&target_sd.fields, engine.VG_Struct_Field{
					name           = strings.clone(fid.name),
					pin_type       = pt,
					container_kind = f_ck,
					fixed_len      = f_flen,
					custom_type    = (custom != "" && custom != "string") ? strings.clone(custom) : "",
					is_hidden      = strings.has_prefix(fid.name, "_") || has_hide_tag,
					is_odin_string = is_odin_str || (pt == .String && custom == "string"),
				})
			}
		}
	}

	// Keep Make_Struct / Break_Struct pins synchronized whenever Zone-1 structs change.
	for &gn in g.nodes {
		if gn.kind != .Make_Struct && gn.kind != .Break_Struct do continue
		for &sd in g.structs {
			if sd.name == gn.target_var_or_type {
				engine.vg_sync_struct_node_pins(g, &gn, sd.name)
				break
			}
		}
	}
}

@(private = "file")
_free_vg_var_decl :: proc(v: ^engine.VG_Var_Decl) {
	if v == nil do return
	if v.name != "" do delete(v.name)
	if v.custom_type_name != "" do delete(v.custom_type_name)
	if v.default_str != "" do delete(v.default_str)
	if v.category != "" do delete(v.category)
	if v.tooltip_text != "" do delete(v.tooltip_text)
	delete(v.default_f32_list)
}

@(private)
_sync_var_nodes_pins :: proc(g: ^engine.Visual_Graph, var_name: string, pt: hot.Hot_Pin_Type, ck: engine.VG_Container_Kind, custom_type: string) {
	if g == nil || var_name == "" do return
	is_arr := ck != .Single
	for &nd in g.nodes {
		if nd.var_name != var_name do continue
		if nd.kind == .Get_Variable {
			for &op in nd.outputs {
				op.pin_type       = pt
				op.is_array       = is_arr
				op.container_kind = ck
				if op.custom_type_name != custom_type {
					if op.custom_type_name != "" do delete(op.custom_type_name)
					op.custom_type_name = custom_type != "" ? strings.clone(custom_type) : ""
				}
			}
		} else if nd.kind == .Set_Variable {
			if len(nd.inputs) > 1 {
				nd.inputs[1].pin_type       = pt
				nd.inputs[1].is_array       = is_arr
				nd.inputs[1].container_kind = ck
				if nd.inputs[1].custom_type_name != custom_type {
					if nd.inputs[1].custom_type_name != "" do delete(nd.inputs[1].custom_type_name)
					nd.inputs[1].custom_type_name = custom_type != "" ? strings.clone(custom_type) : ""
				}
			}
			if len(nd.outputs) > 1 {
				nd.outputs[1].pin_type       = pt
				nd.outputs[1].is_array       = is_arr
				nd.outputs[1].container_kind = ck
				if nd.outputs[1].custom_type_name != custom_type {
					if nd.outputs[1].custom_type_name != "" do delete(nd.outputs[1].custom_type_name)
					nd.outputs[1].custom_type_name = custom_type != "" ? strings.clone(custom_type) : ""
				}
			}
		}
	}
}

// Synchronizes Zone-1 enums/structs, `<CleanName>_Blueprint_State` variables, `Make_Struct`/`Break_Struct`
// pins, and Zone-2 `_node_<Name>_<uid>_body` bodies from full `.bodin` source (RAM tab or disk) into `g`.
sync_bodin_source_into_graph :: proc(g: ^engine.Visual_Graph, raw_bodin_src: string) -> (changed: bool) {
	if g == nil || strings.trim_space(raw_bodin_src) == "" do return false
	prev_alloc := context.allocator
	if g == &_vs.graph {
		context.allocator = runtime.default_allocator()
	}
	defer context.allocator = prev_alloc

	// 1. Sync Zone-1 enums, bitsets, structs, and Make_Struct/Break_Struct pins
	if z1, has_z1 := engine.vg_extract_bodin_user_zone(raw_bodin_src, context.temp_allocator); has_z1 {
		sync_bodin_user_ast_into_graph(g, z1)
	}

	// Trim trailing `@BODIN_GRAPH_V1` JSON comment section before AST parse
	parse_src := raw_bodin_src
	if g_idx := strings.index(parse_src, engine.BODIN_GRAPH_BEGIN); g_idx >= 0 {
		parse_src = parse_src[:g_idx]
	} else if c_idx := strings.index(parse_src, "/* @BODIN_GRAPH_V1"); c_idx >= 0 {
		parse_src = parse_src[:c_idx]
	}

	clean_name := sanitize_odin_ident(g.name != "" ? g.name : "custom_graph", context.temp_allocator)
	state_struct_name := fmt.tprintf("%s_Blueprint_State", clean_name)

	// 2. Sync `<CleanName>_Blueprint_State :: struct { ... }` fields <-> `g.variables`
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	pf, _, _ := cs.parse_odin_in_arena(parse_src, "bodin_full_sync.odin", false, &arena)

	state_ast: ^ast.Struct_Type = nil
	for decl in pf.decls {
		vd, is_vd := decl.derived.(^ast.Value_Decl)
		if !is_vd || vd.is_mutable || len(vd.names) == 0 || len(vd.values) == 0 do continue
		if id, is_id := vd.names[0].derived_expr.(^ast.Ident); is_id && id.name == state_struct_name {
			if st_v, is_st := vd.values[0].derived_expr.(^ast.Struct_Type); is_st {
				state_ast = st_v
				break
			}
		}
	}

	if state_ast != nil && state_ast.fields != nil {
		_Parsed_Var :: struct {
			name:        string,
			pt:          hot.Hot_Pin_Type,
			ck:          engine.VG_Container_Kind,
			custom_type: string,
			editable:    bool,
		}
		specs := make([dynamic]_Parsed_Var, 0, len(state_ast.fields.list), context.temp_allocator)
		for fld in state_ast.fields.list {
			if fld.type == nil do continue
			if .Using in fld.flags do continue
			ft_txt := strings.trim_space(_ast_node_slice(parse_src, fld.type))
			if ft_txt == "" do continue

			ck := engine.VG_Container_Kind.Single
			pt, custom, mapped := _map_odin_type_str_to_pin(ft_txt, g)
			if !mapped {
				if strings.has_prefix(ft_txt, "[]") {
					ck = .Slice
					pt, custom, mapped = _map_odin_type_str_to_pin(strings.trim_space(ft_txt[2:]), g)
				} else if strings.has_prefix(ft_txt, "[dynamic]") {
					ck = .Dynamic_Array
					pt, custom, mapped = _map_odin_type_str_to_pin(strings.trim_space(ft_txt[9:]), g)
				} else if strings.has_prefix(ft_txt, "[") {
					if rb := strings.index_byte(ft_txt, ']'); rb > 0 && rb + 1 < len(ft_txt) {
						ck = .Fixed_Array
						pt, custom, mapped = _map_odin_type_str_to_pin(strings.trim_space(ft_txt[rb + 1:]), g)
					}
				}
			}
			if !mapped do continue

			tag_txt := fld.tag.kind != .Invalid ? fld.tag.text : ""
			has_hide := tag_txt != "" && (strings.contains(tag_txt, "hide") || strings.contains(tag_txt, `inspect:"-"`))
			for fn in fld.names {
				fid, fok := fn.derived_expr.(^ast.Ident)
				if !fok || fid.name == "" || fid.name == "_" || fid.name == "_reserved" do continue
				append(&specs, _Parsed_Var{
					name        = fid.name,
					pt          = pt,
					ck          = ck,
					custom_type = custom,
					editable    = !strings.has_prefix(fid.name, "_") && !has_hide,
				})
			}
		}

		spec_names := make(map[string]bool, len(specs) + 4, context.temp_allocator)
		for sp in specs {
			spec_names[sp.name] = true
		}

		// Remove deleted variables
		removed_vars := false
		for vi := len(g.variables) - 1; vi >= 0; vi -= 1 {
			clean_vn := sanitize_odin_ident(g.variables[vi].name, context.temp_allocator)
			if !(clean_vn in spec_names) && !(g.variables[vi].name in spec_names) {
				_free_vg_var_decl(&g.variables[vi])
				ordered_remove(&g.variables, vi)
				changed = true
				removed_vars = true
			}
		}
		if removed_vars && g == &_vs.graph {
			if _vs.selected_var_idx >= len(g.variables) do _vs.selected_var_idx = -1
			_vs.rename_target_var      = -1
			_vs.preview_bb.initialized = false
		}

		// Update existing & append newly added variables
		for sp in specs {
			found_idx := -1
			for &ev, ei in g.variables {
				if ev.name == sp.name || sanitize_odin_ident(ev.name, context.temp_allocator) == sp.name {
					found_idx = ei
					break
				}
			}
			if found_idx >= 0 {
				v := &g.variables[found_idx]
				var_changed := false
				if v.pin_type != sp.pt {
					v.pin_type = sp.pt
					var_changed = true
				}
				if engine.vg_resolve_container_kind(v^) != sp.ck {
					v.container_kind   = sp.ck
					v.is_array         = sp.ck != .Single
					v.array_is_bounded = sp.ck == .Bounded_Array
					var_changed = true
				}
				if v.custom_type_name != sp.custom_type {
					if v.custom_type_name != "" do delete(v.custom_type_name)
					v.custom_type_name = sp.custom_type != "" ? strings.clone(sp.custom_type) : ""
					var_changed = true
				}
				if v.instance_editable != sp.editable {
					v.instance_editable = sp.editable
					changed = true
				}
				if var_changed {
					changed = true
					_sync_var_nodes_pins(g, v.name, v.pin_type, sp.ck, v.custom_type_name)
				}
			} else {
				append(&g.variables, engine.VG_Var_Decl{
					name              = strings.clone(sp.name),
					pin_type          = sp.pt,
					is_array          = sp.ck != .Single,
					container_kind    = sp.ck,
					array_is_bounded  = sp.ck == .Bounded_Array,
					custom_type_name  = sp.custom_type != "" ? strings.clone(sp.custom_type) : "",
					instance_editable = sp.editable,
					category          = strings.clone("Default"),
					slider_min        = 0.0,
					slider_max        = 10.0,
				})
				changed = true
			}
		}
	}

	// 3. Sync Zone-2 `_node_<CleanName>_<uid>_body` edits into Odin_Function_Node bodies
	for &nd in g.nodes {
		if nd.kind != .Odin_Function_Node do continue
		proc_nm := fmt.tprintf("_node_%s_%d_body", clean_name, nd.uid)
		if sliced, sok := cs.slice_odin_procedure(parse_src, proc_nm, context.temp_allocator); sok {
			stripped := _strip_node_body_boilerplate(sliced.body_text, &nd, g, context.temp_allocator)
			if stripped != strings.trim_right_space(nd.odin_body) {
				if nd.odin_body != "" do delete(nd.odin_body)
				nd.odin_body = strings.clone(stripped)
				changed = true
			}
		}
	}
	return changed
}

@(private = "file")
_strip_node_body_boilerplate :: proc(sliced_body: string, n: ^engine.VG_Node, g: ^engine.Visual_Graph, allocator := context.temp_allocator) -> string {
	lines := strings.split_lines(sliced_body, context.temp_allocator)
	out := make([dynamic]string, 0, len(lines), context.temp_allocator)

	for ln, li in lines {
		cr := strings.trim_suffix(ln, "\r")
		tr := strings.trim_space(cr)
		if li < 8 {
			if tr == "using math" || tr == "using linalg" || tr == "_ = api; _ = self; _ = bp; _ = dt" {
				continue
			}
			is_pin_supp := false
			if strings.has_prefix(tr, "_ = ") {
				pname_sup := strings.trim_space(tr[4:])
				for p in n.inputs {
					if p.pin_type != .Exec && sanitize_odin_ident(p.name, context.temp_allocator) == pname_sup {
						is_pin_supp = true
						break
					}
				}
			}
			if is_pin_supp do continue
		}
		append(&out, cr)
	}
	// Trim single synthetic trailing `return` inserted by transpiler if original node body didn't end with one
	if len(out) > 0 && strings.trim_space(out[len(out) - 1]) == "return" && !strings.has_suffix(strings.trim_right_space(n.odin_body), "return") {
		pop(&out)
	}
	_ = g
	return strings.trim_right_space(strings.join(out[:], "\n", allocator))
}

@(private)
_sync_bodin_file_edits_and_hot_swap :: proc(abs_bodin: string, trigger_hotswap: bool) {
	if abs_bodin == "" do return
	raw_txt := ""
	if open_s, is_open := cs.get_open_tab_text(abs_bodin, context.temp_allocator); is_open {
		raw_txt = open_s
	} else if data, err := os.read_entire_file(abs_bodin, context.temp_allocator); err == nil {
		raw_txt = string(data)
	}
	if raw_txt == "" do return

	norm_in, _ := strings.replace_all(abs_bodin, "\\", "/", context.temp_allocator)
	cur_abs, _ := strings.replace_all(_vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator), "\\", "/", context.temp_allocator)
	is_active_graph := strings.equal_fold(norm_in, cur_abs)

	tg: ^engine.Visual_Graph
	tmp_g: engine.Visual_Graph
	use_tmp := false
	if is_active_graph {
		tg = &_vs.graph
	} else {
		if !engine.vg_load_from_file(&tmp_g, abs_bodin) {
			return
		}
		tg = &tmp_g
		use_tmp = true
	}
	defer if use_tmp do engine.vg_destroy_graph(&tmp_g)

	_ = sync_bodin_source_into_graph(tg, raw_txt)

	if _, _, baked_ok := bake_graph_to_odin_file(tg, is_active_graph ? _vs.graph_rel_path : abs_bodin); baked_ok {
		if is_active_graph {
			_vs.preview_bb.initialized = false
			_vs.dirty_unbaked = false
			_sync_ide_blueprint_context()
		}
		cs.reload_file_tab_from_disk(abs_bodin)
		if trigger_hotswap {
			engine.hot_cartridge_trigger_async_build(false)
		}
	}
}

@(private)
_on_bodin_saved_or_hotswapped :: proc(abs_path: string, trigger_hotswap: bool) {
	_sync_bodin_file_edits_and_hot_swap(abs_path, trigger_hotswap)
}

@(private)
_on_bodin_sandbox_hotswap :: proc(abs_path: string, ram_src: string) -> bool {
	if ram_src == "" do return false
	norm_in, _ := strings.replace_all(abs_path, "\\", "/", context.temp_allocator)
	cur_abs, _ := strings.replace_all(_vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator), "\\", "/", context.temp_allocator)

	tg: ^engine.Visual_Graph
	tmp_g: engine.Visual_Graph
	use_tmp := false
	if strings.equal_fold(norm_in, cur_abs) {
		tmp_g = engine.vg_clone_graph(&_vs.graph)
		tg = &tmp_g
		use_tmp = true
	} else if engine.vg_load_from_file(&tmp_g, abs_path) {
		tg = &tmp_g
		use_tmp = true
	} else {
		return false
	}
	defer if use_tmp do engine.vg_destroy_graph(&tmp_g)

	clean_name := sanitize_odin_ident(tg.name != "" ? tg.name : "custom_graph", context.temp_allocator)
	_ = sync_bodin_source_into_graph(tg, ram_src)

	z1, has_z1 := engine.vg_extract_bodin_user_zone(ram_src, context.temp_allocator)
	if !has_z1 || strings.trim_space(z1) == "" {
		z1 = default_bodin_zone1_header(clean_name, context.temp_allocator)
	}
	flat_odin, _ := assemble_bodin_odin_sections(tg, z1, false, context.temp_allocator)
	rel_hot := fmt.tprintf("%s_mhgraph_generated.odin", clean_name)
	return engine.hot_cartridge_trigger_sandbox_build({engine.Sandbox_File_Override{
		rel_hot_name = rel_hot,
		content      = flat_odin,
	}})
}

@(private)
_ensure_bodin_backed_without_clobbering :: proc() -> string {
	if _vs.graph_rel_path == "" {
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		if _vs.graph.name == "" do _vs.graph.name = strings.clone("new_blueprint")
		clean := sanitize_odin_ident(_vs.graph.name, context.temp_allocator)
		_vs.graph_rel_path = strings.clone(fmt.tprintf("assets/scripts/%s.bodin", clean != "" ? clean : "new_blueprint"))
		_vs.dirty_unbaked  = true
		context.allocator  = prev_alloc
	}
	abs_p := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
	sib_odin := engine.vg_bodin_sibling_odin_path(abs_p, context.temp_allocator)

	is_v1 := false
	is_v2 := false
	if os.exists(abs_p) {
		if raw, err := os.read_entire_file(abs_p, context.temp_allocator); err == nil {
			if engine.vg_is_bodin_sidecar_bytes(raw) {
				is_v2 = true
			} else if _, has_z1 := engine.vg_extract_bodin_user_zone(string(raw), context.temp_allocator); has_z1 {
				is_v1 = true
			}
		}
	}
	if !is_v1 && os.exists(sib_odin) {
		is_v2 = true
	}

	if is_v1 {
		if _vs.dirty_unbaked {
			if gen_abs, _, ok := bake_graph_to_odin_file(&_vs.graph, _vs.graph_rel_path); ok {
				prev_alloc := context.allocator
				context.allocator = runtime.default_allocator()
				if _vs.last_baked_odin != "" do delete(_vs.last_baked_odin)
				_vs.last_baked_odin = strings.clone(gen_abs)
				_vs.dirty_unbaked   = false
				context.allocator   = prev_alloc
				_rescan_blueprint_assets()
				_sync_ide_blueprint_context()
			}
		}
		return abs_p
	}

	// Pure `.odin` / V2 (`.odin` + `.bodin` layout) path: NEVER overwrite with legacy V1 or spuriously create `.bodin` in Pure `.odin` mode!
	if _vs.pure_odin_mode {
		if !os.exists(sib_odin) {
			if _, ok_po := save_pure_odin_only(&_vs.graph, _vs.graph_rel_path, "", {_vs.canvas.pan.x, _vs.canvas.pan.y}, _vs.canvas.zoom, int(_vs.canvas.wire_style)); ok_po {
				prev_alloc := context.allocator
				context.allocator = runtime.default_allocator()
				if _vs.last_baked_odin != "" do delete(_vs.last_baked_odin)
				_vs.last_baked_odin = strings.clone(sib_odin)
				_vs.dirty_unbaked   = false
				context.allocator   = prev_alloc
				_rescan_blueprint_assets()
				_sync_ide_blueprint_context()
			}
		}
		return os.exists(sib_odin) ? sib_odin : abs_p
	}

	if !is_v2 || !os.exists(sib_odin) {
		if _, _, ok_v2 := save_bodin_v2_clean_pair(&_vs.graph, _vs.graph_rel_path, "", {_vs.canvas.pan.x, _vs.canvas.pan.y}, _vs.canvas.zoom, int(_vs.canvas.wire_style)); ok_v2 {
			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			if _vs.last_baked_odin != "" do delete(_vs.last_baked_odin)
			_vs.last_baked_odin = strings.clone(sib_odin)
			_vs.dirty_unbaked   = false
			context.allocator   = prev_alloc
			_rescan_blueprint_assets()
			_sync_ide_blueprint_context()
		}
	}
	return os.exists(sib_odin) ? sib_odin : abs_p
}

// Ensures the active Blueprint is backed cleanly on disk (never overwriting V2 `.bodin` with V1 Chimera)
// and returns the canonical script path (`.odin` for V2, `.bodin` for legacy V1).
ensure_active_blueprint_script_path :: proc() -> string {
	if !_vs.initialized do return ""
	return _ensure_bodin_backed_without_clobbering()
}

@(private)
_jump_to_bodin_line :: proc(line: int) {
	abs_p := _ensure_bodin_backed_without_clobbering()
	_vs.view_mode = .Full_Odin_Script
	if abs_p != "" {
		cs.open_file_in_studio(abs_p, max(line, 1))
	}
}

@(private)
_find_bodin_proc_line :: proc(proc_name: string) -> int {
	if proc_name == "" do return 0
	abs_p := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
	src := ""
	if open_s, is_open := cs.get_open_tab_text(abs_p, context.temp_allocator); is_open {
		src = open_s
	} else if data, err := os.read_entire_file(abs_p, context.temp_allocator); err == nil {
		src = string(data)
	}
	if src == "" do return 0
	for sym in cs.extract_odin_outline_symbols(src, context.temp_allocator) {
		if sym.name == proc_name do return sym.line
	}
	return 0
}

// Syncs Blueprint Variables, Custom Procedures, and `using` namespaces into `code_studio` Autocomplete!
@(private)
_sync_ide_blueprint_context :: proc() {
	vars  := make([dynamic]cs.Scoped_Pin_Badge, 0, len(_vs.graph.variables), context.temp_allocator)
	procs := make([dynamic]string, 0, 8, context.temp_allocator)
	for v in _vs.graph.variables {
		append(&vars, cs.Scoped_Pin_Badge{
			name      = v.name,
			odin_type = engine.vg_var_odin_type_ex(&_vs.graph, v, context.temp_allocator),
			pass_mode = .By_Reference,
			is_output = false,
		})
	}
	for n in _vs.graph.nodes {
		if n.kind == .Custom_Proc_Entry && n.hot_proc_target != "" {
			append(&procs, n.hot_proc_target)
		}
	}
	cs.set_blueprint_autocomplete_context(vars[:], procs[:], _vs.graph.using_spaces[:])
}

@(private)
_on_scoped_using_toggle :: proc(space_id: string, user_ptr: rawptr) -> string {
	_ = user_ptr
	vs_push_undo()
	engine.vg_toggle_using_space(&_vs.graph, space_id)
	_vs.dirty_unbaked = true
	_sync_ide_blueprint_context()
	if _vs.selected_node_uid > 0 {
		if n := engine.vg_find_node(&_vs.graph, _vs.selected_node_uid); n != nil && n.kind == .Odin_Function_Node {
			return build_scoped_node_signature(n, &_vs.graph, context.temp_allocator)
		}
	}
	return ""
}

@(private)
_on_scoped_using_query :: proc(space_id: string, _user_ptr: rawptr) -> bool {
	return engine.vg_has_using_space(&_vs.graph, space_id)
}

@(private = "file")
_scan_blueprint_dir_recursive :: proc(
	base_abs:  string,
	rel_root:  string,
	res:       ^[dynamic]string,
	seen:      ^map[string]bool,
	allocator: runtime.Allocator,
) {
	h, err := os.open(base_abs)
	if err != nil do return
	defer os.close(h)
	entries, rerr := os.read_dir(h, -1, context.temp_allocator)
	if rerr != nil do return
	for e in entries {
		if e.name == "" || e.name[0] == '.' do continue
		child_abs, _ := filepath.join({base_abs, e.name}, context.temp_allocator)
		child_rel := rel_root != "" ? fmt.tprintf("%s/%s", rel_root, e.name) : e.name
		if e.type == .Directory {
			_scan_blueprint_dir_recursive(child_abs, child_rel, res, seen, allocator)
		} else if strings.has_suffix(e.name, ".bodin") || strings.has_suffix(e.name, ".mhgraph") || strings.has_suffix(e.name, ".odin") {
			// Skip `.odin` sibling when a `.bodin` pair already exists in the same folder so dropdown stays clean
			if strings.has_suffix(e.name, ".odin") {
				sib_bodin := engine.vg_odin_sibling_bodin_path(child_abs, context.temp_allocator)
				if os.exists(sib_bodin) do continue
			}
			if !seen^[child_rel] {
				seen^[strings.clone(child_rel, context.temp_allocator)] = true
				append(res, strings.clone(child_rel, allocator))
			}
		}
	}
}

// Returns the live in-RAM graph currently open in Blueprint Studio when `graph_path` matches it.
get_live_graph_if_open :: proc(graph_path: string) -> ^engine.Visual_Graph {
	if _vs.graph_rel_path == "" || graph_path == "" do return nil
	norm_in, _ := strings.replace_all(strings.trim_space(graph_path), "\\", "/", context.temp_allocator)
	norm_cur, _ := strings.replace_all(strings.trim_space(_vs.graph_rel_path), "\\", "/", context.temp_allocator)
	if strings.equal_fold(norm_in, norm_cur) do return &_vs.graph
	abs_in := _vs_resolve_graph_path(norm_in, context.temp_allocator)
	abs_cur := _vs_resolve_graph_path(norm_cur, context.temp_allocator)
	abs_in, _ = strings.replace_all(abs_in, "\\", "/", context.temp_allocator)
	abs_cur, _ = strings.replace_all(abs_cur, "\\", "/", context.temp_allocator)
	if abs_in != "" && strings.equal_fold(abs_in, abs_cur) do return &_vs.graph
	return nil
}

list_blueprint_assets_for_roots :: proc(proj_root: string, repo_root: string, allocator := context.allocator) -> []string {
	res := make([dynamic]string, allocator)
	seen := make(map[string]bool, 16, context.temp_allocator)
	Scan_Root :: struct { abs, rel: string }
	roots := make([dynamic]Scan_Root, context.temp_allocator)
	if proj_root != "" {
		if d, err := filepath.join({proj_root, "assets"}, context.temp_allocator); err == nil {
			append(&roots, Scan_Root{d, "assets"})
		}
	} else {
		for sd in ([?]string{"assets/scripts", "haati/assets/scripts"}) {
			if d, err := filepath.join({repo_root, sd}, context.temp_allocator); err == nil {
				append(&roots, Scan_Root{d, "assets/scripts"})
			}
		}
	}
	for rt in roots {
		_scan_blueprint_dir_recursive(rt.abs, rt.rel, &res, &seen, allocator)
	}
	if proj_root == "" && len(res) == 0 {
		append(&res, strings.clone("assets/scripts/hover_oscillator.bodin", allocator))
	}
	slice.sort(res[:])
	return res[:]
}

@(private = "file")
_bp_assets_cache:       [dynamic]string
@(private = "file")
_bp_assets_cache_root:  string
@(private = "file")
_bp_assets_cache_tick:  time.Tick
@(private = "file")
_bp_assets_cache_valid: bool
@(private = "file")
_bp_assets_cache_scans: u64

list_blueprint_assets :: proc(allocator := context.allocator) -> []string {
	return list_blueprint_assets_for_roots(engine.active_project_root(), engine.resolve_repo_root(context.temp_allocator), allocator)
}

invalidate_blueprint_assets_cache :: proc() {
	_bp_assets_cache_valid = false
}

blueprint_assets_cache_scan_count :: proc() -> u64 {
	return _bp_assets_cache_scans
}

clear_blueprint_assets_cache :: proc() {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	for s in _bp_assets_cache do delete(s)
	delete(_bp_assets_cache)
	if _bp_assets_cache_root != "" do delete(_bp_assets_cache_root)
	_bp_assets_cache       = nil
	_bp_assets_cache_root  = ""
	_bp_assets_cache_tick  = {}
	_bp_assets_cache_valid = false
}

list_blueprint_assets_cached :: proc(allocator := context.temp_allocator, force_refresh := false, ttl_sec: f64 = 2.0) -> []string {
	proj_root := engine.active_project_root()
	cache_hit := !force_refresh &&
		_bp_assets_cache_valid &&
		_bp_assets_cache_root == proj_root &&
		time.duration_seconds(time.tick_since(_bp_assets_cache_tick)) < ttl_sec

	if !cache_hit {
		listed := list_blueprint_assets_for_roots(proj_root, engine.resolve_repo_root(context.temp_allocator), context.temp_allocator)
		{
			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			defer context.allocator = prev_alloc
			for s in _bp_assets_cache do delete(s)
			clear(&_bp_assets_cache)
			for s in listed {
				append(&_bp_assets_cache, strings.clone(s))
			}
			if _bp_assets_cache_root != "" {
				delete(_bp_assets_cache_root)
				_bp_assets_cache_root = ""
			}
			if proj_root != "" {
				_bp_assets_cache_root = strings.clone(proj_root)
			}
		}
		_bp_assets_cache_tick  = time.tick_now()
		_bp_assets_cache_valid = true
		_bp_assets_cache_scans += 1
	}

	if len(_bp_assets_cache) == 0 do return nil
	out := make([]string, len(_bp_assets_cache), allocator)
	for s, i in _bp_assets_cache {
		out[i] = strings.clone(s, allocator)
	}
	return out
}

@(private)
_delete_blueprint_variable :: proc(vi: int) {
	if vi < 0 || vi >= len(_vs.graph.variables) do return
	vs_push_undo()
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	_free_vg_var_decl(&_vs.graph.variables[vi])
	ordered_remove(&_vs.graph.variables, vi)
	if _vs.selected_var_idx == vi {
		_vs.selected_var_idx = -1
	} else if _vs.selected_var_idx > vi {
		_vs.selected_var_idx -= 1
	}
	_vs.rename_target_var      = -1
	_vs.preview_bb.initialized = false
	_vs.dirty_unbaked          = true
	_sync_ide_blueprint_context()
}

@(private = "file")
_init_empty_scratch_graph :: proc(g: ^engine.Visual_Graph) {
	if g == nil do return
	engine.vg_destroy_graph(g)
	g^ = {
		name     = strings.clone("new_blueprint"),
		domain   = .Gameplay_Ability,
		next_uid = 1,
	}
	for sp in ([3]string{"self", "hot", "math"}) {
		append(&g.using_spaces, strings.clone(sp))
	}
	_ = engine.vg_add_node(g, .Event_Init, {60, 80})
	_ = engine.vg_add_node(g, .Event_Tick, {60, 240})
	engine.vg_infer_missing_owner_procs(g)
}

@(private = "file")
_pick_most_recent_blueprint :: proc(paths: []string) -> string {
	if len(paths) == 0 do return ""
	best := paths[0]
	best_ns: i64 = -1
	for rel in paths {
		abs_p := _vs_resolve_graph_path(rel, context.temp_allocator)
		if abs_p == "" || !os.exists(abs_p) do continue
		if info, sterr := os.stat(abs_p, context.temp_allocator); sterr == nil {
			if info.modification_time._nsec > best_ns {
				best_ns = info.modification_time._nsec
				best = rel
			}
		}
	}
	return best
}

@(private = "file")
_on_cs_semantic_rename :: proc(file_path, _old_name, _new_name: string) {
	if !_vs.initialized || _vs.graph_rel_path == "" do return
	abs_p := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
	sib_odin := engine.vg_bodin_sibling_odin_path(abs_p, context.temp_allocator)
	if sib_odin == "" do return
	if open_ram, sib_is_open := cs.get_open_tab_text(sib_odin, context.temp_allocator); sib_is_open && strings.trim_space(open_ram) != "" {
		if !strings.contains(open_ram, engine.BODIN_GENERATED_BEGIN) {
			g_name := _vs.graph.name != "" ? _vs.graph.name : "blueprint"
			bodin_async_sync_notify_edit(sib_odin, g_name, open_ram, &_vs.graph, immediate = true)
			_vs.async_sync_dirty_rev = cs.dirty_tabs_revision()
			_ = file_path
		}
	}
}

@(private = "file")
_on_cs_live_state_hover :: proc(ident, receiver: string, allocator: mem.Allocator) -> (string, bool) {
	if !_vs.initialized || ident == "" do return "", false
	if receiver != "" && receiver != "st" && receiver != "bp" && receiver != "self" {
		return "", false
	}
	bb, _ := _active_debug_bb()
	if bb == nil do return "", false
	for v, vi in _vs.graph.variables {
		if v.name == ident && vi < len(bb.slots) {
			return strings.clone(_format_live_slot(bb.slots[vi]), allocator), true
		}
	}
	return "", false
}

@(private = "file")
_list_blueprints_for_se :: proc(allocator: mem.Allocator) -> []string {
	return list_blueprint_assets_cached(allocator)
}

@(private)
_rescan_blueprint_assets :: proc() {
	invalidate_blueprint_assets_cache()
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	for s in _vs.discovered_graphs do delete(s)
	clear(&_vs.discovered_graphs)
	listed := list_blueprint_assets_cached(context.temp_allocator, force_refresh = true)
	for s in listed {
		append(&_vs.discovered_graphs, strings.clone(s))
	}
}

ensure_visual_script_init :: proc(auto_open_project_bp := true) {
	if _vs.initialized do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	_vs.initialized             = true
	_vs.auto_bake_on_save       = true
	_vs.show_all_subgraph_nodes = true
	_vs.selected_var_idx        = -1
	_vs.rename_target_var       = -1
	nc.canvas_init(&_vs.canvas)
	_vs.canvas.wire_style = nc.global_wire_style
	_vs.new_var_type        = i32(hot.Hot_Pin_Type.Float)
	_vs.new_pin_type        = i32(hot.Hot_Pin_Type.Float)
	_vs.new_proc_param_type = i32(hot.Hot_Pin_Type.Float)
	_vs.show_my_bp_panel    = true
	_vs.show_details_panel  = true
	_vs.show_code_panel     = true
	_vs.last_compile_ok     = true

	engine.visual_script_live_editor_hook   = _live_editor_hook
	engine.visual_script_live_callback_hook = _live_callback_hook
	cs.set_scoped_using_hooks(_on_scoped_using_toggle, _on_scoped_using_query)
	cs.register_bodin_save_hook(_on_bodin_saved_or_hotswapped)
	cs.register_bodin_sandbox_hook(_on_bodin_sandbox_hotswap)
	cs.set_semantic_rename_hook(_on_cs_semantic_rename)
	cs.set_live_state_hover_provider(_on_cs_live_state_hover)
	cs.set_blueprint_search_hooks(_list_blueprints_for_se, open_blueprint_in_studio)
	bodin_async_sync_init()
	_rescan_blueprint_assets()

	opened_existing := false
	if auto_open_project_bp && len(_vs.discovered_graphs) > 0 {
		best_rel := _pick_most_recent_blueprint(_vs.discovered_graphs[:])
		if best_rel != "" {
			abs_p := _vs_resolve_graph_path(best_rel, context.temp_allocator)
			if abs_p != "" && os.exists(abs_p) {
				if raw_b, rerr := os.read_entire_file(abs_p, context.temp_allocator); rerr == nil && len(raw_b) > 0 {
					if engine.vg_load_from_bytes(&_vs.graph, raw_b) {
						_ = sync_bodin_source_into_graph(&_vs.graph, string(raw_b))
						_vs.graph_rel_path = strings.clone(best_rel)
						opened_existing = true
					}
				}
			}
		}
	}
	if !opened_existing {
		_init_empty_scratch_graph(&_vs.graph)
		_vs.graph_rel_path = ""
	}
	_sync_graph_to_canvas_comments()
	if len(_vs.graph.nodes) > 0 {
		_vs.selected_node_uid = _vs.graph.nodes[0].uid
		nc.canvas_set_selected(&_vs.canvas, 0, true)
	}
	_sync_ide_blueprint_context()
}

shutdown_visual_script_studio :: proc() {
	engine.vg_local_layout_cache_wait_idle()
	clear_blueprint_assets_cache()
	bodin_async_sync_shutdown()
	if !_vs.initialized do return
	engine.visual_script_live_editor_hook   = nil
	engine.visual_script_live_callback_hook = nil
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	vs_clear_undo()
	delete(_vs.undo_stack)
	delete(_vs.redo_stack)
	engine.vg_destroy_graph(&_vs.graph)
	nc.canvas_destroy(&_vs.canvas)
	delete(_vs.node_err_cache)
	if _vs.compile_block_err     != "" do delete(_vs.compile_block_err)
	if _vs.lift_diag_summary     != "" do delete(_vs.lift_diag_summary)
	delete(_vs.preview_bb.last_exec_path)
	if _vs.graph_rel_path        != "" do delete(_vs.graph_rel_path)
	if _vs.last_baked_odin       != "" do delete(_vs.last_baked_odin)
	if _vs.active_struct_target  != "" do delete(_vs.active_struct_target)
	if _vs.ram_zone1_override    != "" do delete(_vs.ram_zone1_override)
	if _vs.scratchpad_seeded_for != "" do delete(_vs.scratchpad_seeded_for)
	if _vs.async_sync_last_path  != "" do delete(_vs.async_sync_last_path)
	cs.scratchpad_destroy(&_vs.scratchpad)
	for s in _vs.discovered_graphs do delete(s)
	delete(_vs.discovered_graphs)
	_vs = {}
}

// Opens an existing `.bodin` / `.mhgraph` asset inside the Unified Graph Studio (called from Scene Inspector!).
open_blueprint_in_studio :: proc(graph_rel_path: string) -> bool {
	ensure_visual_script_init(auto_open_project_bp = false)
	if graph_rel_path == "" {
		wnd.open("mh_visual_script")
		return true
	}
	abs_p := _vs_resolve_graph_path(graph_rel_path, context.temp_allocator)
	open_ram, has_open_tab := cs.get_open_tab_text(abs_p, context.temp_allocator)
	if os.exists(abs_p) || (has_open_tab && strings.trim_space(open_ram) != "") {
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		defer context.allocator = prev_alloc
		loaded := false
		lifted_diags: []engine.VG_Lift_Diagnostic
		low_abs := strings.to_lower(abs_p, context.temp_allocator)
		canon_rel := graph_rel_path
		if strings.has_suffix(low_abs, ".odin") {
			sib_b2 := engine.vg_odin_sibling_bodin_path(abs_p, context.temp_allocator)
			has_sib_b2 := sib_b2 != "" && os.exists(sib_b2)
			_vs.pure_odin_mode = !has_sib_b2
			canon_rel = has_sib_b2 ? engine.vg_odin_sibling_bodin_path(graph_rel_path, context.temp_allocator) : graph_rel_path

			// Fault-tolerant recursive read of ANY plain `.odin` script (never writes to disk on open!)
			src_odin := (has_open_tab && strings.trim_space(open_ram) != "") ? open_ram : ""
			if src_odin == "" && os.exists(abs_p) {
				if raw_o, oerr := os.read_entire_file(abs_p, context.temp_allocator); oerr == nil {
					src_odin = string(raw_o)
				}
			}
			if src_odin != "" {
				base_nm := strings.trim_suffix(filepath.base(abs_p), ".odin")
				if len(src_odin) > 24576 {
					// Keep huge engine/plugin `.odin` files non-blocking via background AST worker
					engine.vg_destroy_graph(&_vs.graph)
					_vs.graph.name = strings.clone(base_nm)
					engine.vg_ensure_default_spaces(&_vs.graph)
					bodin_async_sync_notify_edit(abs_p, base_nm, src_odin, nil, immediate = true)
					_vs.async_sync_dirty_rev = cs.dirty_tabs_revision()
					loaded = true
				} else {
					lifted_diags, loaded = engine.vg_lift_odin_source_to_graph(&_vs.graph, src_odin, base_nm, context.temp_allocator)
					if has_sib_b2 {
						if bdata, berr := os.read_entire_file(sib_b2, context.temp_allocator); berr == nil && engine.vg_is_bodin_sidecar_bytes(bdata) {
							if loaded {
								pan_v2, zoom_v2, ws_v2, applied := engine.vg_apply_bodin_v2_layout_overlay(&_vs.graph, string(bdata))
								if applied {
									_vs.canvas.pan = {pan_v2.x, pan_v2.y}
									if zoom_v2 > 0.1 do _vs.canvas.zoom = zoom_v2
									if ws_v2 >= 0 && ws_v2 <= 3 do _vs.canvas.wire_style = nc.Canvas_Wire_Style(ws_v2)
								}
							} else {
								pan_v2, zoom_v2, ws_v2, ok_v2 := engine.vg_parse_bodin_sidecar(&_vs.graph, bdata)
								loaded = ok_v2
								if ok_v2 {
									_vs.canvas.pan = {pan_v2.x, pan_v2.y}
									if zoom_v2 > 0.1 do _vs.canvas.zoom = zoom_v2
									if ws_v2 >= 0 && ws_v2 <= 3 do _vs.canvas.wire_style = nc.Canvas_Wire_Style(ws_v2)
								}
							}
						}
					} else if loaded {
						pan_c, zoom_c, ws_c, applied_c := engine.vg_load_local_layout_cache(abs_p, &_vs.graph)
						if applied_c {
							_vs.canvas.pan = {pan_c.x, pan_c.y}
							if zoom_c > 0.1 do _vs.canvas.zoom = zoom_c
							if ws_c >= 0 && ws_c <= 3 do _vs.canvas.wire_style = nc.Canvas_Wire_Style(ws_c)
						}
					}
				}
			}
		} else {
			_vs.pure_odin_mode = false
			sib_o := engine.vg_bodin_sibling_odin_path(abs_p, context.temp_allocator)
			sib_ram, has_sib_tab := cs.get_open_tab_text(sib_o, context.temp_allocator)
			sib_disk := ""
			if os.exists(sib_o) {
				if raw_so, so_err := os.read_entire_file(sib_o, context.temp_allocator); so_err == nil {
					sib_disk = string(raw_so)
				}
			}
			sib_newer := false
			if has_sib_tab && strings.trim_space(sib_ram) != "" && sib_ram != sib_disk {
				sib_newer = true
			} else if os.exists(sib_o) && os.exists(abs_p) {
				t_o, err_o := os.last_write_time_by_name(sib_o)
				t_b, err_b := os.last_write_time_by_name(abs_p)
				if err_o == nil && err_b == nil && time.diff(t_b, t_o) > 0 {
					sib_newer = true
				}
			}
			sib_src := (has_sib_tab && strings.trim_space(sib_ram) != "") ? sib_ram : sib_disk
			if sib_newer && strings.trim_space(sib_src) != "" && !strings.contains(sib_src, engine.BODIN_GENERATED_BEGIN) {
				base_nm := strings.trim_suffix(filepath.base(sib_o), ".odin")
				lifted_diags, loaded = engine.vg_lift_odin_source_to_graph(&_vs.graph, sib_src, base_nm, context.temp_allocator)
				if loaded && os.exists(abs_p) {
					if bdata, berr := os.read_entire_file(abs_p, context.temp_allocator); berr == nil && engine.vg_is_bodin_sidecar_bytes(bdata) {
						pan_v2, zoom_v2, ws_v2, applied := engine.vg_apply_bodin_v2_layout_overlay(&_vs.graph, string(bdata))
						if applied {
							_vs.canvas.pan = {pan_v2.x, pan_v2.y}
							if zoom_v2 > 0.1 do _vs.canvas.zoom = zoom_v2
							if ws_v2 >= 0 && ws_v2 <= 3 do _vs.canvas.wire_style = nc.Canvas_Wire_Style(ws_v2)
						}
					}
				}
			}
			if !loaded && has_open_tab && (engine.vg_is_bodin_sidecar_bytes(transmute([]u8)open_ram) || strings.contains(open_ram, engine.BODIN_GRAPH_BEGIN) || strings.contains(open_ram, "/* @BODIN_GRAPH_V1")) {
				loaded = engine.vg_load_from_bytes(&_vs.graph, transmute([]u8)open_ram)
			}
			if !loaded && os.exists(abs_p) {
				if raw_b2, b2_err := os.read_entire_file(abs_p, context.temp_allocator); b2_err == nil && engine.vg_is_bodin_sidecar_bytes(raw_b2) {
					pan_v2, zoom_v2, ws_v2, ok_v2 := engine.vg_parse_bodin_sidecar(&_vs.graph, raw_b2)
					loaded = ok_v2
					if ok_v2 {
						_vs.canvas.pan = {pan_v2.x, pan_v2.y}
						if zoom_v2 > 0.1 do _vs.canvas.zoom = zoom_v2
						if ws_v2 >= 0 && ws_v2 <= 3 do _vs.canvas.wire_style = nc.Canvas_Wire_Style(ws_v2)
					}
				} else {
					loaded = engine.vg_load_from_file(&_vs.graph, abs_p)
				}
			}
		}
		if loaded {
			no_saved_pan := _vs.canvas.pan.x == 0 && _vs.canvas.pan.y == 0
			_vs.canvas_needs_auto_frame = no_saved_pan
			if _vs.compile_block_err     != "" { delete(_vs.compile_block_err); _vs.compile_block_err = "" }
			if _vs.lift_diag_summary     != "" { delete(_vs.lift_diag_summary); _vs.lift_diag_summary = "" }
			if len(lifted_diags) > 0 {
				_vs.lift_diag_summary = strings.clone(fmt.tprintf("Opened with %d Odin syntax hint(s) — first at Ln %d: %s (disk untouched)", len(lifted_diags), lifted_diags[0].line, lifted_diags[0].message))
			}
			if _vs.graph_rel_path        != "" do delete(_vs.graph_rel_path)
			if _vs.ram_zone1_override    != "" { delete(_vs.ram_zone1_override); _vs.ram_zone1_override = "" }
			if _vs.active_struct_target  != "" { delete(_vs.active_struct_target); _vs.active_struct_target = "" }
			if _vs.scratchpad_seeded_for != "" { delete(_vs.scratchpad_seeded_for); _vs.scratchpad_seeded_for = "" }
			_vs.graph_rel_path         = strings.clone(canon_rel)
			_vs.preview_bb.initialized = false
			_vs.dirty_unbaked          = false
			_vs.selected_var_idx       = -1
			_vs.selected_node_uid      = len(_vs.graph.nodes) > 0 ? _vs.graph.nodes[0].uid : 0
			_vs.active_domain           = _vs.graph.domain == .Material_Shader ? .Gameplay_Ability : _vs.graph.domain
			_vs.active_subgraph[0]      = 0
			_vs.show_all_subgraph_nodes = true
			_vs.nav_hist_len           = 0
			_vs.nav_hist_cursor        = 0
			_vs.proc_rename_uid        = 0
			nc.canvas_clear_selection(&_vs.canvas)
			if len(_vs.graph.nodes) > 0 do nc.canvas_set_selected(&_vs.canvas, 0, true)
			clear(&_vs.node_err_cache)
			_sync_graph_to_canvas_comments()
			vs_clear_undo()

			disk_str := ""
			if os.exists(abs_p) {
				if raw_b, rerr := os.read_entire_file(abs_p, context.temp_allocator); rerr == nil {
					disk_str = string(raw_b)
				}
			}
			sync_src := (has_open_tab && strings.trim_space(open_ram) != "") ? open_ram : disk_str
			if sync_src != "" {
				ram_synced := sync_bodin_source_into_graph(&_vs.graph, sync_src)
				if has_open_tab && open_ram != disk_str {
					if z1_ram, has_z1 := engine.vg_extract_bodin_user_zone(open_ram, context.temp_allocator); has_z1 && strings.trim_space(z1_ram) != "" {
						_vs.ram_zone1_override = strings.clone(z1_ram)
					}
					if ram_synced || open_ram != disk_str {
						_vs.dirty_unbaked = true
					}
				}
			}
			_sync_ide_blueprint_context()
		}
	}
	wnd.open("mh_visual_script")
	return true
}

// Resolves the parent scripts directory for `+ New`, stepping up 1 level if the
// currently open script already lives in its own subpackage folder `<parent>/<name>/<name>.bodin`.
@(private = "file")
_vs_new_script_parent_dir :: proc(allocator := context.temp_allocator) -> string {
	if _vs.graph_rel_path == "" {
		return _vs_resolve_graph_path("assets/scripts", allocator)
	}
	abs_cur := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
	cur_dir := filepath.dir(abs_cur)
	stem := filepath.base(abs_cur)
	for ext in ([3]string{".bodin", ".odin", ".mhgraph"}) {
		if strings.has_suffix(strings.to_lower(stem, context.temp_allocator), ext) {
			stem = stem[:len(stem) - len(ext)]
			break
		}
	}
	if stem != "" && strings.equal_fold(filepath.base(cur_dir), stem) {
		return strings.clone(filepath.dir(cur_dir), allocator)
	}
	return strings.clone(cur_dir, allocator)
}

// Creates a fresh Event-Driven Blueprint V2/V3 pair inside its own Odin subpackage folder
// (`<parent>/<name>/<name>.odin` + `<parent>/<name>/<name>.bodin`), initializes starter
// `Event_Init` (and optional `Event_Tick` when `include_tick` is true), compiles VM in RAM,
// and returns `(rel_path, compiled_proc_name, ok)`.
create_new_blueprint_asset :: proc(blueprint_name: string, target_dir: string = "", include_tick: bool = false) -> (rel_path: string, proc_name: string, ok: bool) {
	ensure_visual_script_init(auto_open_project_bp = false)
	raw_name := strings.trim_space(blueprint_name)
	if strings.has_suffix(strings.to_lower(raw_name, context.temp_allocator), ".bodin") {
		raw_name = raw_name[:len(raw_name) - 6]
	}
	clean := sanitize_odin_ident(raw_name, context.temp_allocator)
	if clean == "" do return "", "", false

	target_dom := _vs.active_domain == .Material_Shader ? engine.VG_Graph_Domain.Gameplay_Ability : _vs.active_domain
	parent_dir := "assets/scripts"
	if dir_t := strings.trim_space(target_dir); dir_t != "" {
		clean_dir, _ := filepath.clean(dir_t, context.temp_allocator)
		norm_dir, _ := strings.replace_all(clean_dir, "\\", "/", context.temp_allocator)
		norm_dir = strings.trim_right(norm_dir, "/")
		if norm_dir != "" && norm_dir != "." {
			parent_dir = norm_dir
		}
	}
	parent_base := filepath.base(parent_dir)
	sub_dir := strings.equal_fold(parent_base, clean) ? parent_dir : fmt.tprintf("%s/%s", parent_dir, clean)
	joined := fmt.tprintf("%s/%s.bodin", sub_dir, clean)

	rel := joined
	for root_cand in ([2]string{engine.active_project_root(), engine.resolve_repo_root(context.temp_allocator)}) {
		if root_cand == "" do continue
		r_norm, _ := strings.replace_all(root_cand, "\\", "/", context.temp_allocator)
		r_norm = strings.trim_right(r_norm, "/")
		if len(joined) > len(r_norm) + 1 && strings.equal_fold(joined[:len(r_norm)], r_norm) && joined[len(r_norm)] == '/' {
			rel = joined[len(r_norm) + 1:]
			break
		}
	}
	{
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		defer context.allocator = prev_alloc
		engine.vg_destroy_graph(&_vs.graph)
		_vs.graph = {
			name     = strings.clone(clean),
			domain   = target_dom,
			next_uid = 1,
		}
		for sp in ([3]string{"self", "hot", "math"}) {
			append(&_vs.graph.using_spaces, strings.clone(sp))
		}

		// Clean event-driven Blueprint starter graph (Event: On Init by default; Event: On Tick opt-in).
		u_init := engine.vg_add_node(&_vs.graph, .Event_Init, {60, 80})
		if include_tick {
			_ = engine.vg_add_node(&_vs.graph, .Event_Tick, {60, 240})
		}
		engine.vg_infer_missing_owner_procs(&_vs.graph)

		if _vs.compile_block_err != "" {
			delete(_vs.compile_block_err)
			_vs.compile_block_err = ""
		}
		if _vs.graph_rel_path != "" do delete(_vs.graph_rel_path)
		_vs.pure_odin_mode          = false
		_vs.layout_cache_dirty      = false
		_vs.graph_rel_path          = strings.clone(rel)
		_vs.selected_node_uid       = u_init
		_vs.selected_var_idx        = -1
		_vs.preview_bb.initialized  = false
		_vs.active_subgraph[0]       = 0
		_vs.show_all_subgraph_nodes = true
		_vs.nav_hist_len            = 0
		_vs.nav_hist_cursor         = 0
		_vs.proc_rename_uid         = 0
		_vs.canvas_needs_auto_frame = true
		nc.canvas_clear_selection(&_vs.canvas)
		nc.canvas_set_selected(&_vs.canvas, 0, true)
		clear(&_vs.node_err_cache)
		_sync_graph_to_canvas_comments()
		vs_clear_undo()
	}

	_, _, saved_v2 := save_bodin_v2_clean_pair(&_vs.graph, _vs.graph_rel_path, "", {_vs.canvas.pan.x, _vs.canvas.pan.y}, _vs.canvas.zoom, int(_vs.canvas.wire_style))
	if !saved_v2 do return "", "", false
	main_proc := fmt.tprintf("mhgraph_%s", clean)
	{
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		_vs.dirty_unbaked   = false
		_vs.last_compile_ok = true
		context.allocator = prev_alloc
	}
	invalidate_blueprint_assets_cache()
	_rescan_blueprint_assets()
	_sync_ide_blueprint_context()
	_, _ = engine.vg_vm_ensure_compiled(&_vs.graph)
	return rel, main_proc, true
}

// Exports a hybrid `.bodin` Blueprint script into a standalone `.odin` source file next to it,
// stripping embedded `@BODIN_GRAPH_V1` serialization comments (or transpiling graph JSON if empty).
export_bodin_to_standalone_odin :: proc(bodin_path: string, allocator := context.temp_allocator) -> (out_odin_path: string, ok: bool) {
	trimmed := strings.trim_space(bodin_path)
	if trimmed == "" do return "", false

	resolved := _vs_resolve_graph_path(trimmed, context.temp_allocator)
	if !os.exists(resolved) && os.exists(trimmed) {
		resolved = trimmed
	}
	raw_bytes, rerr := os.read_entire_file(resolved, context.temp_allocator)
	if rerr != nil do return "", false

	raw := string(raw_bytes)
	odin_src := ""
	if b_idx := strings.index(raw, engine.BODIN_GRAPH_BEGIN); b_idx >= 0 {
		odin_src = _strip_bodin_marker_lines(raw[:b_idx], context.temp_allocator)
	} else if c_idx := strings.index(raw, "/* @BODIN_GRAPH_V1"); c_idx >= 0 {
		odin_src = _strip_bodin_marker_lines(raw[:c_idx], context.temp_allocator)
	} else {
		odin_src = _strip_bodin_marker_lines(raw, context.temp_allocator)
	}

	// If file had only placeholder header or raw graph JSON, synthesize full Odin source via transpiler.
	if odin_src == "" || strings.has_prefix(strings.trim_left_space(odin_src), "{") ||
	   strings.contains(odin_src, "Bake with F7 to populate native procedures") {
		tmp_g: engine.Visual_Graph
		if engine.vg_load_from_file(&tmp_g, resolved) {
			defer engine.vg_destroy_graph(&tmp_g)
			gen_code, _ := transpile_graph_to_odin(&tmp_g, context.temp_allocator)
			if strings.trim_space(gen_code) != "" {
				odin_src = strings.trim_right_space(gen_code)
			}
		}
	}
	if strings.trim_space(odin_src) == "" do return "", false

	norm_res, _ := strings.replace_all(resolved, "\\", "/", context.temp_allocator)
	out_p := norm_res
	if strings.has_suffix(strings.to_lower(norm_res, context.temp_allocator), ".bodin") {
		out_p = fmt.tprintf("%s.odin", norm_res[:len(norm_res) - 6])
	} else {
		out_p = fmt.tprintf("%s.odin", norm_res)
	}

	out_dir: string
	{
		context.allocator = context.temp_allocator
		out_dir = filepath.dir(out_p)
	}
	if out_dir != "" && out_dir != "." {
		_ = os.make_directory_all(out_dir)
	}
	final_src := fmt.tprintf("%s\n", odin_src)
	if os.write_entire_file(out_p, transmute([]u8)final_src) != nil {
		return "", false
	}
	return strings.clone(out_p, allocator), true
}

@(private)
_pin_color :: proc(p: engine.VG_Pin_Def) -> im.Vec4 {
	return thm.studio_pin_color(p.pin_type, p.pass_mode == .By_Reference || p.is_addressable)
}

@(private)
vg_node_kind_icon :: proc(k: engine.VG_Node_Kind) -> cstring {
	switch k {
	case .Event_Init, .Event_Tick, .Event_Destroy, .Event_On_Trigger:
		return icons.ICON_MD_BOLT
	case .Custom_Proc_Entry, .Delegate_Bind, .Delegate_Unbind, .Delegate_Broadcast:
		return icons.ICON_MD_MEDIATION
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
	case .Array_Op:
		return icons.ICON_MD_STACKS
	case .Branch_If, .Switch_Value, .Or_Branch:
		return icons.ICON_MD_CALL_SPLIT
	case .Sequence, .For_Loop, .Break_Loop, .Continue_Loop, .Defer_Exec, .Delay_Timer, .Cooldown_Gate, .Auto_Cast, .Reroute_Knot:
		return icons.ICON_MD_SCHEMA
	case .Bind_Input_Action, .Bind_Input_Vector, .Bind_Debug_Key:
		return icons.ICON_MD_GAMEPAD
	case .Unbind_Input_Action, .Unbind_Input_Vector, .Unbind_Debug_Key, .Unbind_All_Inputs:
		return icons.ICON_MD_LINK_OFF
	case .Anim_Clip_Eval, .Anim_Blend_Layered, .Anim_Spring_Damper, .Anim_IK_Target:
		return icons.ICON_MD_DIRECTIONS_RUN
	case .VFX_Emitter_Spawn, .VFX_GPU_Curl_Force, .VFX_Color_Size_Life:
		return icons.ICON_MD_AUTO_AWESOME
	case .Audio_Random_Container, .Audio_Modulate_Pitch_Vol, .Audio_Bus_Send, .Audio_Play_Spatial_3D:
		return icons.ICON_MD_SPEAKER
	case .AI_Find_Path_Move, .AI_Check_Arrival, .EQS_Run_Query:
		return icons.ICON_MD_ROUTE
	case .Physics_Raycast, .Physics_Overlap_Sphere, .Physics_Add_Impulse,
	     .Character_Move, .Character_Jump, .Character_Get_State:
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
		return "Synchronously invokes a Custom Procedure defined in this graph."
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
		return "Inline Odin Math Expression (`x * 2 + sin(t)`, `clamp(a, 0, 1)`, `lerp(a, b, t)`).\nFree identifiers become input pins automatically — exec-less and compiled in < 1 ms on the Register Bytecode VM!"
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
		return "Calls a native `@(hot_proc)` Odin procedure compiled into `hot_cartridge.dll`."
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
	case .Character_Move:
		return "[Character Controller] Sends a horizontal `[3]f32` movement velocity to `Target`'s CharacterController3D (defaults to self if unwired)."
	case .Character_Jump:
		return "[Character Controller] Applies an upward jump speed to `Target`'s CharacterController3D only if currently grounded; outputs `Jumped`."
	case .Character_Get_State:
		return "[Character Controller] Reads `Is Grounded`, `Velocity`, and `Ground Normal` from `Target`'s CharacterController3D."
	case .Event_On_Trigger:
		return "[Physics3D Event] Fires whenever another physics entity enters this trigger collider (`Other Entity`)."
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
	case .Enum_U8:    return fmt.tprintf("#%d (enum u8)", slot.val_u8)
	case .BitSet_U8:  return fmt.tprintf("0x%02x (bit_set)", slot.val_u8)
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
		doc = cs.extract_odin_proc_doc_from_file(src_file, n.hot_proc_target, allocator)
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
	} else if pdef.pin_type == .Delegate {
		shape = .Delegate_Hook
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
	context.allocator = runtime.default_allocator()
	if n := engine.vg_find_node(&_vs.graph, node_uid); n != nil {
		if n.odin_body != updated_body {
			vs_push_undo()
		}
		delete(n.odin_body)
		n.odin_body = strings.clone(updated_body)
		_vs.dirty_unbaked = true
	}
	if trigger_hot_swap || _vs.auto_bake_on_save {
		_bake_and_hot_swap_current_graph()
	}
}

@(private = "file")
_vs_clone_pin_def :: proc(p: engine.VG_Pin_Def, allocator := context.allocator) -> engine.VG_Pin_Def {
	out := p
	out.name              = p.name              != "" ? strings.clone(p.name, allocator)              : ""
	out.custom_type_name  = p.custom_type_name  != "" ? strings.clone(p.custom_type_name, allocator)  : ""
	out.default_str       = p.default_str       != "" ? strings.clone(p.default_str, allocator)       : ""
	out.split_parent_name = p.split_parent_name != "" ? strings.clone(p.split_parent_name, allocator) : ""
	out.split_field_name  = p.split_field_name  != "" ? strings.clone(p.split_field_name, allocator)  : ""
	return out
}

@(private = "file")
_vs_destroy_pin_list :: proc(list: ^[dynamic]engine.VG_Pin_Def) {
	if list == nil do return
	alloc := list.allocator.procedure != nil ? list.allocator : context.allocator
	for &p in list^ {
		if p.name              != "" do delete(p.name, alloc)
		if p.custom_type_name  != "" do delete(p.custom_type_name, alloc)
		if p.default_str       != "" do delete(p.default_str, alloc)
		if p.split_parent_name != "" do delete(p.split_parent_name, alloc)
		if p.split_field_name  != "" do delete(p.split_field_name, alloc)
	}
	delete(list^)
}

@(private = "file")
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

	// Tier 1: Exact name + compatible type
	for oi := in_data_start; oi < len(n.inputs); oi += 1 {
		op := n.inputs[oi]
		for ni := in_data_start; ni < len(new_inputs); ni += 1 {
			if used_new_in[ni] do continue
			np := new_inputs[ni]
			if op.name == np.name && op.pin_type == np.pin_type && op.is_array == np.is_array {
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
			if op.name == np.name && op.pin_type == np.pin_type && op.is_array == np.is_array {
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
			if op.pin_type == np.pin_type && op.is_array == np.is_array {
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
			if op.pin_type == np.pin_type && op.is_array == np.is_array {
				out_remap[oi] = cand_ni
				used_new_out[cand_ni] = true
			}
		}
	}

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

	_vs_destroy_pin_list(&n.inputs)
	_vs_destroy_pin_list(&n.outputs)
	n.inputs  = new_inputs
	n.outputs = new_outputs

	if proc_name != "" {
		if n.title != "" do delete(n.title)
		n.title = strings.clone(proc_name)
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
		vs_push_undo()
		ok, err_msg = apply_full_odin_proc_to_node(&_vs.graph, n, full_decl)
		if !ok do return false, err_msg
		_vs.dirty_unbaked = true
		_sync_ide_blueprint_context()
	}
	if trigger_hot_swap || _vs.auto_bake_on_save {
		_bake_and_hot_swap_current_graph()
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
	src := ""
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

	sync_bodin_user_ast_into_graph(&_vs.graph, _vs.ram_zone1_override)
	_vs.dirty_unbaked = true
	_sync_ide_blueprint_context()

	abs_g := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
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
_add_field_to_active_struct_in_ram :: proc(field_nm: string, raw_type_expr: string, default_expr: string = "") -> bool {
	clean_nm := sanitize_odin_ident(strings.trim_space(field_nm), context.temp_allocator)
	if clean_nm == "" do return false

	raw_t := strings.trim_space(raw_type_expr)
	if raw_t == "" do raw_t = "f32"
	ck := engine.VG_Container_Kind.Single
	elem_t := raw_t
	if strings.has_prefix(raw_t, "[]") {
		ck = .Slice
		elem_t = strings.trim_space(raw_t[2:])
	} else if strings.has_prefix(raw_t, "[dynamic]") {
		ck = .Dynamic_Array
		elem_t = strings.trim_space(raw_t[9:])
	}
	pt, custom, _ := _map_odin_type_str_to_pin(elem_t, &_vs.graph)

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
								ins := fmt.tprintf("\t%s: %s,\n", clean_nm, raw_t)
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
				name        = strings.clone(clean_nm),
				pin_type    = pt,
				custom_type = custom != "" ? strings.clone(custom) : "",
			})
			for &gn in _vs.graph.nodes {
				if (gn.kind == .Make_Struct || gn.kind == .Break_Struct) && gn.target_var_or_type == st.name {
					engine.vg_sync_struct_node_pins(&_vs.graph, &gn, st.name)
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
		custom_type_name  = custom != "" ? strings.clone(custom) : "",
		instance_editable = true,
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
	_vs.selected_var_idx       = len(_vs.graph.variables) - 1
	_vs.selected_node_uid      = 0
	_vs.preview_bb.initialized = false
	_vs.dirty_unbaked          = true
	_sync_ide_blueprint_context()
	return true
}

@(private)
_revert_ram_sandbox_from_disk :: proc() {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	if _vs.ram_zone1_override != "" {
		delete(_vs.ram_zone1_override)
		_vs.ram_zone1_override = ""
	}
	context.allocator = prev_alloc
	abs_g := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
	if abs_g != "" && os.exists(abs_g) {
		open_blueprint_in_studio(_vs.graph_rel_path)
		cs.reload_file_tab_from_disk(abs_g)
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
		strings.write_string(&sb, "\tq_id := hot.eqs_run_query(api, &desc)\n\t_ = q_id\n")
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
	)
}

has_unbaked_changes :: proc() -> bool {
	return _vs.initialized && (_vs.dirty_unbaked || _vs.ram_zone1_override != "")
}

// Bakes and hot-swaps the active Blueprint graph if initialized and either dirty or focused.
// Returns true if this call took ownership of triggering the hot-swap build.
trigger_bake_and_hot_swap :: proc() -> bool {
	if !_vs.initialized do return false
	if _vs.view_mode == .Full_Odin_Script {
		_sync_open_bodin_ast_to_graph_on_return()
	}
	if _vs.dirty_unbaked || _vs.ram_zone1_override != "" || _vs.window_focused {
		_bake_and_hot_swap_current_graph()
		return true
	}
	return false
}

// Lifts fresh RAM edits from the open sibling `<name>.odin` tab back into `_vs.graph`
// (preserving existing node `(x, y)` positions & comments!) so `Clean .odin` <-> Graph stays 2-way live-synced.
@(private)
_sync_clean_odin_tab_into_graph_if_dirty :: proc(allocator := context.temp_allocator) -> (
	custom_odin_src:  string,
	lifted_from_tab:  bool,
	tab_syntax_err:   string,
	has_open_tab_src: bool,
) {
	if _vs.graph_rel_path == "" do return "", false, "", false
	abs_base := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
	sib_odin := engine.vg_bodin_sibling_odin_path(abs_base, context.temp_allocator)
	open_txt, is_open := cs.get_open_tab_text(sib_odin, context.temp_allocator)
	if !is_open || strings.trim_space(open_txt) == "" do return "", false, "", false
	if strings.contains(open_txt, engine.BODIN_GENERATED_BEGIN) do return "", false, "", false

	disk_txt := ""
	if os.exists(sib_odin) {
		if raw, err := os.read_entire_file(sib_odin, context.temp_allocator); err == nil {
			disk_txt = string(raw)
		}
	}
	if open_txt == disk_txt && _vs.dirty_unbaked {
		// Graph itself was edited while `.odin` tab stayed clean -> let graph regenerate/patch `.odin`
		return "", false, "", false
	}

	// Snapshot current layout (positions + comments + camera) before lifting fresh Odin edits
	saved_b2 := engine.vg_serialize_bodin_v2(&_vs.graph, {_vs.canvas.pan.x, _vs.canvas.pan.y}, _vs.canvas.zoom, int(_vs.canvas.wire_style), context.temp_allocator)
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	g_name := _vs.graph.name != "" ? strings.clone(_vs.graph.name, context.temp_allocator) : "blueprint"
	diags, ok := engine.vg_lift_odin_source_to_graph(&_vs.graph, open_txt, g_name, context.temp_allocator)
	if _vs.lift_diag_summary != "" {
		delete(_vs.lift_diag_summary)
		_vs.lift_diag_summary = ""
	}
	err_msg := ""
	if len(diags) > 0 {
		_vs.lift_diag_summary = strings.clone(fmt.tprintf("%d Odin syntax hint(s) — first at Ln %d: %s", len(diags), diags[0].line, diags[0].message))
		err_msg = fmt.aprintf("Odin syntax Ln %d: %s", diags[0].line, diags[0].message, allocator = allocator)
	} else {
		// Also run fast Stage-A linter (`check_odin_syntax_in_ram`) so valid-grammar typos like `retrun`,
		// `float`, `if a {} esle {}`, `while`, etc. block F7/Ctrl+S cleanly just like Code Studio!
		syn_diags, _ := cs.check_odin_syntax_in_ram(open_txt, false, context.temp_allocator)
		for sd in syn_diags {
			if sd.is_warning do continue
			_vs.lift_diag_summary = strings.clone(fmt.tprintf("Odin Ln %d: %s", sd.line, sd.message))
			err_msg = fmt.aprintf("Odin Ln %d: %s", sd.line, sd.message, allocator = allocator)
			break
		}
	}
	if !ok && err_msg == "" {
		_vs.lift_diag_summary = strings.clone("Odin syntax error prevented lifting into graph")
		err_msg = strings.clone("Odin syntax error prevented lifting into graph", allocator)
	}

	raw_copy := strings.clone(open_txt, allocator)
	if ok {
		_, _, _, _ = engine.vg_apply_bodin_v2_layout_overlay(&_vs.graph, saved_b2)
		return raw_copy, true, err_msg, true
	}
	return raw_copy, false, err_msg, true
}

// Compiles & hot-swaps the current graph in RAM ONLY (never overwrites user `.odin`/`.bodin` on disk).
// Safe for rapid testing (`F7`): if compile fails, disk remains 100% untouched.
compile_in_ram_only :: proc() -> bool {
	if !_vs.initialized do return false
	_, _, tab_syn_err, _ := _sync_clean_odin_tab_into_graph_if_dirty(context.temp_allocator)
	err_msg, valid := vg_validate_graph_for_compile(&_vs.graph, context.temp_allocator)
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	if _vs.compile_block_err != "" {
		delete(_vs.compile_block_err)
		_vs.compile_block_err = ""
	}
	if tab_syn_err != "" {
		_vs.compile_block_err = strings.clone(fmt.tprintf("Compile blocked (%s) — fix syntax before running.", tab_syn_err))
		_vs.last_compile_ok   = false
		return false
	}
	if !valid {
		_vs.compile_block_err = strings.clone(err_msg)
		_vs.last_compile_ok   = false
		return false
	}

	// Fast Option B Register Bytecode VM compile in RAM (< 0.1 ms, zero DLL, zero disk writes!)
	vm_prog, _ := engine.vg_vm_ensure_compiled(&_vs.graph)
	if vm_prog != nil && !engine.vg_vm_program_needs_native_build(vm_prog) && _vs.ram_zone1_override == "" {
		_vs.last_compile_ok = true
		_sync_ide_blueprint_context()
		fmt.printfln("[Blueprint VM RAM] Compiled '%s' (%d ops) in %.3f ms (RAM-only swap, disk untouched)", _vs.graph.name, len(vm_prog.code), vm_prog.compile_ms)
		return true
	}

	// Native Odin path: emit ONLY the hidden ephemeral cartridge ABI file; never touch user `.odin`/`.bodin`!
	clean_name := sanitize_odin_ident(_vs.graph.name != "" ? _vs.graph.name : "custom_graph", context.temp_allocator)
	abi_src, _ := transpile_graph_to_hidden_abi(&_vs.graph, context.temp_allocator)
	repo_root := engine.resolve_repo_root(context.temp_allocator)
	rel_odin := fmt.tprintf("haati/hot_scripts/%s_mhgraph_generated.odin", clean_name)
	abs_odin, _ := filepath.join({repo_root, rel_odin}, context.temp_allocator)
	{
		context.allocator = context.temp_allocator
		_ = os.make_directory_all(filepath.dir(abs_odin))
	}
	if os.write_entire_file(abs_odin, transmute([]u8)abi_src) != nil {
		_vs.compile_block_err = strings.clone("Failed to write hidden ABI shim for native compile")
		_vs.last_compile_ok   = false
		return false
	}
	_vs.last_compile_ok = true
	_sync_ide_blueprint_context()
	engine.hot_cartridge_trigger_async_build(false)
	return true
}

// Explicitly compiles, verifies syntax/sanity, and saves the clean 2-file `.bodin` V2 pair
// (`<name>.odin` + `<name>.bodin`). Refuses to write broken code to disk unless `force_save == true`.
compile_and_save_v2 :: proc(force_save := false) -> bool {
	if !_vs.initialized do return false
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	if _vs.compile_block_err != "" {
		delete(_vs.compile_block_err)
		_vs.compile_block_err = ""
	}

	custom_odin_tab, lifted_tab, tab_syn_err, has_open_tab_src := _sync_clean_odin_tab_into_graph_if_dirty(context.temp_allocator)

	if !force_save {
		if tab_syn_err != "" {
			_vs.compile_block_err = strings.clone(fmt.tprintf("Save blocked (%s) — fix or use 'Save Anyway'", tab_syn_err))
			_vs.last_compile_ok   = false
			return false
		}
		err_msg, valid := vg_validate_graph_for_compile(&_vs.graph, context.temp_allocator)
		if !valid {
			_vs.compile_block_err = strings.clone(fmt.tprintf("Save blocked (compile failed): %s — use 'Save Anyway' to override", err_msg))
			_vs.last_compile_ok   = false
			return false
		}
		// Verify clean V2 `.odin` (either edited tab or generated) parses with 0 syntax errors before touching disk!
		check_abs := _vs.graph_rel_path != "" ? _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator) : _vs_resolve_graph_path("assets/scripts/new_blueprint.bodin", context.temp_allocator)
		check_pkg, _ := engine.expected_odin_package_for_dir(filepath.dir(check_abs), engine.vg_bodin_sibling_odin_path(check_abs, context.temp_allocator), context.temp_allocator)
		check_odin := lifted_tab ? custom_odin_tab : transpile_graph_to_clean_v2_odin(&_vs.graph, "", context.temp_allocator, check_pkg)
		tmp_g: engine.Visual_Graph
		defer engine.vg_destroy_graph(&tmp_g)
		diags, _ := engine.vg_lift_odin_source_to_graph(&tmp_g, check_odin, _vs.graph.name, context.temp_allocator)
		if len(diags) > 0 {
			_vs.compile_block_err = strings.clone(fmt.tprintf("Save blocked (Odin syntax Ln %d: %s) — fix or use 'Save Anyway'", diags[0].line, diags[0].message))
			_vs.last_compile_ok   = false
			return false
		}
	}

	if _vs.graph_rel_path == "" {
		if _vs.graph.name == "" do _vs.graph.name = strings.clone("new_blueprint")
		clean := sanitize_odin_ident(_vs.graph.name, context.temp_allocator)
		_vs.graph_rel_path = strings.clone(fmt.tprintf("assets/scripts/%s.bodin", clean != "" ? clean : "new_blueprint"))
	}

	// Pure `.odin` mode saves ONLY the `.odin` file + async `library/graph_layout/` cache
	if _vs.pure_odin_mode {
		preserve_odin := (has_open_tab_src && custom_odin_tab != "" && (lifted_tab || force_save)) ? custom_odin_tab : ""
		_sync_canvas_to_graph_comments(&_vs.graph)
		_, ok_save := save_pure_odin_only(
			&_vs.graph,
			_vs.graph_rel_path,
			preserve_odin,
			{_vs.canvas.pan.x, _vs.canvas.pan.y},
			_vs.canvas.zoom,
			int(_vs.canvas.wire_style),
		)
		if !ok_save {
			_vs.compile_block_err = strings.clone("Failed to write `.odin` file to disk")
			return false
		}
		_vs.dirty_unbaked      = false
		_vs.layout_cache_dirty = false
		_vs.last_compile_ok    = (tab_syn_err == "" && (!has_open_tab_src || lifted_tab))
		if _vs.ram_zone1_override != "" {
			delete(_vs.ram_zone1_override)
			_vs.ram_zone1_override = ""
		}
		_rescan_blueprint_assets()
		_sync_ide_blueprint_context()
		if !force_save {
			_ = compile_in_ram_only()
		}
		return true
	}

	// Preserve open tab WIP Odin verbatim when saving (`force_save` keeps even unliftable broken WIP code!)
	preserve_odin := (has_open_tab_src && custom_odin_tab != "" && (lifted_tab || force_save)) ? custom_odin_tab : ""
	_sync_canvas_to_graph_comments(&_vs.graph)
	_, _, ok_save := save_bodin_v2_clean_pair(
		&_vs.graph,
		_vs.graph_rel_path,
		preserve_odin,
		{_vs.canvas.pan.x, _vs.canvas.pan.y},
		_vs.canvas.zoom,
		int(_vs.canvas.wire_style),
	)
	if !ok_save {
		_vs.compile_block_err = strings.clone("Failed to write `.odin` + `.bodin` V2 files to disk")
		return false
	}

	_vs.dirty_unbaked   = false
	_vs.last_compile_ok = (tab_syn_err == "" && (!has_open_tab_src || lifted_tab))
	if _vs.ram_zone1_override != "" {
		delete(_vs.ram_zone1_override)
		_vs.ram_zone1_override = ""
	}
	_rescan_blueprint_assets()
	_sync_ide_blueprint_context()

	// Refresh VM or hidden native ABI after clean save
	if !force_save {
		_ = compile_in_ram_only()
	}
	return true
}

@(private)
_bake_and_hot_swap_current_graph :: proc() {
	_ = compile_in_ram_only()
}

@(private)
_focus_canvas_on_node :: proc(n: ^engine.VG_Node) {
	if n == nil do return
	_vs.selected_node_uid = n.uid
	_vs.selected_var_idx  = -1
	nc.canvas_clear_selection(&_vs.canvas)
	for check_n, idx in _vs.graph.nodes {
		if check_n.uid == n.uid {
			nc.canvas_set_selected(&_vs.canvas, idx, true)
			break
		}
	}
	if _vs.canvas.size.x > 40 && _vs.canvas.size.y > 40 {
		zm := max(_vs.canvas.zoom, 0.25)
		_vs.canvas.pan = (_vs.canvas.size * 0.35) / zm - im.Vec2{n.pos.x, n.pos.y}
	}
}

@(private)
_debug_key_label :: proc(code: i32) -> cstring {
	for preset in _DEBUG_KEY_PRESETS {
		if preset.code == code do return preset.label
	}
	return fmt.ctprintf("Key#%d", code)
}

@(private)
_delete_node_by_uid :: proc(uid: int, push_undo := true) {
	if uid <= 0 do return
	if engine.vg_find_node(&_vs.graph, uid) == nil do return
	if push_undo do vs_push_undo()
	context.allocator = runtime.default_allocator()
	for wi := len(_vs.graph.wires) - 1; wi >= 0; wi -= 1 {
		w := _vs.graph.wires[wi]
		if w.from_uid == uid || w.to_uid == uid {
			ordered_remove(&_vs.graph.wires, wi)
		}
	}
	for ni := len(_vs.graph.nodes) - 1; ni >= 0; ni -= 1 {
		if _vs.graph.nodes[ni].uid == uid {
			engine.vg_destroy_node(&_vs.graph.nodes[ni])
			ordered_remove(&_vs.graph.nodes, ni)
			break
		}
	}
	if _vs.selected_node_uid == uid do _vs.selected_node_uid = 0
	nc.canvas_clear_selection(&_vs.canvas)
	_vs.dirty_unbaked = true
	_sync_ide_blueprint_context()
}

// Deletes all currently selected visible graph nodes (`_vs.canvas` multi-selection + `_vs.selected_node_uid`).
@(private)
_delete_selected_graph_nodes :: proc() -> int {
	uids := make([dynamic]int, 0, 8, context.temp_allocator)
	for &n, ni in _vs.graph.nodes {
		if !_is_node_visible_in_subgraph(&n) do continue
		if nc.canvas_is_selected(&_vs.canvas, ni) || n.uid == _vs.selected_node_uid {
			already := false
			for u in uids do if u == n.uid { already = true; break }
			if !already do append(&uids, n.uid)
		}
	}
	if len(uids) > 0 {
		vs_push_undo()
	}
	for uid in uids {
		_delete_node_by_uid(uid, false)
	}
	nc.canvas_clear_selection(&_vs.canvas)
	_vs.selected_node_uid = 0
	return len(uids)
}

@(private = "file")
_vs_clone_pin :: proc(src: engine.VG_Pin_Def) -> engine.VG_Pin_Def {
	dst := src
	dst.name              = src.name != "" ? strings.clone(src.name) : ""
	dst.custom_type_name  = src.custom_type_name != "" ? strings.clone(src.custom_type_name) : ""
	dst.default_str       = src.default_str != "" ? strings.clone(src.default_str) : ""
	dst.split_parent_name = src.split_parent_name != "" ? strings.clone(src.split_parent_name) : ""
	dst.split_field_name  = src.split_field_name != "" ? strings.clone(src.split_field_name) : ""
	return dst
}

@(private = "file")
_vs_clone_node :: proc(src: ^engine.VG_Node, new_uid: int, offset: [2]f32) -> engine.VG_Node {
	dst := src^
	dst.uid                = new_uid
	dst.pos                = {src.pos.x + offset.x, src.pos.y + offset.y}
	dst.title              = src.title != "" ? strings.clone(src.title) : ""
	dst.owner_proc         = src.owner_proc != "" ? strings.clone(src.owner_proc) : ""
	dst.var_name           = src.var_name != "" ? strings.clone(src.var_name) : ""
	dst.hot_proc_target    = src.hot_proc_target != "" ? strings.clone(src.hot_proc_target) : ""
	dst.odin_body          = src.odin_body != "" ? strings.clone(src.odin_body) : ""
	dst.action_name        = src.action_name != "" ? strings.clone(src.action_name) : ""
	dst.delegate_name      = src.delegate_name != "" ? strings.clone(src.delegate_name) : ""
	dst.target_var_or_type = src.target_var_or_type != "" ? strings.clone(src.target_var_or_type) : ""
	dst.inputs             = make([dynamic]engine.VG_Pin_Def, 0, len(src.inputs))
	for p in src.inputs {
		append(&dst.inputs, _vs_clone_pin(p))
	}
	dst.outputs = make([dynamic]engine.VG_Pin_Def, 0, len(src.outputs))
	for p in src.outputs {
		append(&dst.outputs, _vs_clone_pin(p))
	}
	return dst
}

vs_has_duplicable_selection :: proc() -> bool {
	if !_vs.initialized do return false
	for &n, ni in _vs.graph.nodes {
		if !_is_node_visible_in_subgraph(&n) do continue
		if n.kind == .Custom_Proc_Entry do continue
		if nc.canvas_is_selected(&_vs.canvas, ni) || n.uid == _vs.selected_node_uid {
			return true
		}
	}
	return false
}

vs_can_duplicate_selected :: proc() -> bool {
	if !_vs.initialized do return false
	if _vs.view_mode == .Full_Odin_Script do return false
	if cs.code_studio_has_focus() do return false
	if !_vs_is_live_this_frame() || !(_vs.window_hovered || _vs.window_focused) do return false
	if im.GetCurrentContext() != nil && im.GetIO().WantTextInput do return false
	return vs_has_duplicable_selection()
}

// Duplicates all selected visible graph nodes and preserves any internal wires connecting them.
vs_duplicate_selected_nodes :: proc(offset := [2]f32{40, 40}) -> int {
	ensure_visual_script_init()
	src_uids := make([dynamic]int, 0, 8, context.temp_allocator)
	for &n, ni in _vs.graph.nodes {
		if !_is_node_visible_in_subgraph(&n) do continue
		if n.kind == .Custom_Proc_Entry do continue
		if nc.canvas_is_selected(&_vs.canvas, ni) || n.uid == _vs.selected_node_uid {
			already := false
			for u in src_uids do if u == n.uid { already = true; break }
			if !already do append(&src_uids, n.uid)
		}
	}
	if len(src_uids) == 0 do return 0

	vs_push_undo()

	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a

	uid_map := make(map[int]int, len(src_uids) * 2, context.temp_allocator)
	new_uids := make([dynamic]int, 0, len(src_uids), context.temp_allocator)
	for old_uid in src_uids {
		src_n := engine.vg_find_node(&_vs.graph, old_uid)
		if src_n == nil do continue
		_vs.graph.next_uid += 1
		for engine.vg_find_node(&_vs.graph, _vs.graph.next_uid) != nil {
			_vs.graph.next_uid += 1
		}
		new_uid := _vs.graph.next_uid
		cloned := _vs_clone_node(src_n, new_uid, offset)
		append(&_vs.graph.nodes, cloned)
		uid_map[old_uid] = new_uid
		append(&new_uids, new_uid)
	}

	orig_wire_count := len(_vs.graph.wires)
	for wi in 0 ..< orig_wire_count {
		w := _vs.graph.wires[wi]
		new_from, ok_from := uid_map[w.from_uid]
		new_to, ok_to := uid_map[w.to_uid]
		if ok_from && ok_to {
			append(&_vs.graph.wires, engine.VG_Wire{
				from_uid = new_from,
				from_pin = w.from_pin,
				to_uid   = new_to,
				to_pin   = w.to_pin,
			})
		}
	}

	nc.canvas_clear_selection(&_vs.canvas)
	last_new_uid := 0
	for n, ni in _vs.graph.nodes {
		for nuid in new_uids {
			if n.uid == nuid {
				nc.canvas_set_selected(&_vs.canvas, ni, true)
				last_new_uid = nuid
				break
			}
		}
	}
	_vs.selected_node_uid = last_new_uid
	_vs.selected_var_idx  = -1
	_vs.dirty_unbaked     = true
	_sync_ide_blueprint_context()
	return len(new_uids)
}

vs_select_nodes :: proc(uids: []int) {
	ensure_visual_script_init()
	nc.canvas_clear_selection(&_vs.canvas)
	_vs.selected_node_uid = 0
	for uid in uids {
		for n, ni in _vs.graph.nodes {
			if n.uid == uid {
				nc.canvas_set_selected(&_vs.canvas, ni, true)
				_vs.selected_node_uid = uid
				break
			}
		}
	}
}

vs_selected_node_uids :: proc(alloc := context.temp_allocator) -> []int {
	ensure_visual_script_init()
	out := make([dynamic]int, 0, 8, alloc)
	for n, ni in _vs.graph.nodes {
		if nc.canvas_is_selected(&_vs.canvas, ni) || n.uid == _vs.selected_node_uid {
			already := false
			for ex in out do if ex == n.uid { already = true; break }
			if !already do append(&out, n.uid)
		}
	}
	return out[:]
}

// =============================================================================
// Unified Single Top Toolbar + RAM Sandbox Status Pill + Navigate / Usages
// =============================================================================

@(private = "file")
_count_proc_usages_in_graph_and_code :: proc(proc_name: string) -> int {
	if proc_name == "" do return 0
	total := 0
	for gn in _vs.graph.nodes {
		if (gn.kind == .Call_Hot_Proc || gn.kind == .Call_Blueprint_Proc || gn.kind == .Bind_Input_Action || gn.kind == .Bind_Debug_Key || gn.kind == .Delegate_Bind || gn.kind == .EQS_Run_Query) && gn.hot_proc_target == proc_name {
			total += 1
		}
	}
	z1 := _current_bodin_zone1_in_ram(context.temp_allocator)
	if strings.contains(z1, proc_name) {
		total += len(cs.find_odin_proc_call_sites(z1, "zone1.odin", proc_name, context.temp_allocator))
	}
	return total
}

@(private)
_Palette_Item :: struct {
	ns:           VG_Namespace,
	label:        string,
	kind:         engine.VG_Node_Kind,
	arg:          string,
	is_hot:       bool,
	hot_file:     string,
	hot_name:     string,
	doc_override: string,
	compat_pin:   int,
}

@(private)
_collect_palette_items :: proc(allocator := context.temp_allocator) -> [dynamic]_Palette_Item {
	items := make([dynamic]_Palette_Item, 0, len(_PALETTE_CATALOG) + 32, allocator)
	for spec in _PALETTE_CATALOG {
		hint := spec.arg != "" ? spec.arg : spec.label
		append(&items, _Palette_Item{
			ns         = vg_node_namespace(spec.kind, hint),
			label      = spec.label,
			kind       = spec.kind,
			arg        = spec.arg,
			compat_pin = -1,
		})
	}
	for cn in _vs.graph.nodes {
		if cn.kind == .Custom_Proc_Entry && cn.hot_proc_target != "" {
			append(&items, _Palette_Item{
				ns         = .Flow,
				label      = fmt.tprintf("%s Call Graph Proc %s()", icons.ICON_MD_DIAMOND, cn.hot_proc_target),
				kind       = .Call_Blueprint_Proc,
				arg        = cn.hot_proc_target,
				compat_pin = -1,
			})
		}
	}
	for meta in engine.hot_proc_all_sig_metas() {
		src_f := ""
		if he, hok := cs.resolve_hot_proc_info(meta.proc_name); hok {
			src_f = he.source_file
		}
		append(&items, _Palette_Item{
			ns           = vg_node_namespace(.Call_Hot_Proc, meta.namespace_name != "" ? meta.namespace_name : meta.display_title),
			label        = fmt.tprintf("%s @(bp_node) %s", icons.ICON_MD_BOLT, meta.display_title != "" ? meta.display_title : meta.proc_name),
			kind         = .Call_Hot_Proc,
			arg          = meta.proc_name,
			is_hot       = true,
			hot_file     = src_f,
			hot_name     = meta.source_proc_name != "" ? meta.source_proc_name : meta.proc_name,
			doc_override = meta.doc_comment,
			compat_pin   = -1,
		})
	}
	for hp in engine.hot_proc_entries() {
		if strings.has_prefix(hp.name, "__bpwrap_") do continue
		if _, has_sig := engine.hot_proc_find_sig_meta(hp.name); has_sig do continue
		append(&items, _Palette_Item{
			ns         = vg_node_namespace(.Call_Hot_Proc, hp.name),
			label      = fmt.tprintf("%s Call @(hot_proc) %s", icons.ICON_MD_BOLT, hp.name),
			kind       = .Call_Hot_Proc,
			arg        = hp.name,
			is_hot     = true,
			hot_file   = hp.source_file,
			hot_name   = hp.name,
			compat_pin = -1,
		})
	}
	for s in _vs.graph.structs {
		append(&items, _Palette_Item{ns = .Variable, label = fmt.tprintf("Make %s (POD Struct)", s.name), kind = .Make_Struct, arg = s.name, compat_pin = -1})
		append(&items, _Palette_Item{ns = .Variable, label = fmt.tprintf("Break %s (POD Struct)", s.name), kind = .Break_Struct, arg = s.name, compat_pin = -1})
	}
	for e in _vs.graph.enums {
		append(&items, _Palette_Item{ns = .Flow, label = fmt.tprintf("Switch on %s (enum u8)", e.name), kind = .Switch_Value, arg = e.name, compat_pin = -1})
		append(&items, _Palette_Item{ns = .Math, label = fmt.tprintf("BitSet Op (%s)", e.name), kind = .BitSet_Op, arg = e.name, compat_pin = -1})
	}
	for v in _vs.graph.variables {
		append(&items, _Palette_Item{
			ns         = .Variable,
			label      = fmt.tprintf("Get `%s` (Copy & ^Ref)", v.name),
			kind       = .Get_Variable,
			arg        = v.name,
			compat_pin = -1,
		})
		append(&items, _Palette_Item{
			ns         = .Variable,
			label      = fmt.tprintf("Set `%s`", v.name),
			kind       = .Set_Variable,
			arg        = v.name,
			compat_pin = -1,
		})
		if engine.vg_resolve_container_kind(v) != .Single {
			append(&items, _Palette_Item{
				ns         = .Variable,
				label      = fmt.tprintf("Array Op `%s` (Get / Append / Len)", v.name),
				kind       = .Array_Op,
				arg        = v.name,
				compat_pin = -1,
			})
			append(&items, _Palette_Item{
				ns         = .Flow,
				label      = fmt.tprintf("For Elem in `%s`", v.name),
				kind       = .For_Loop,
				arg        = v.name,
				compat_pin = -1,
			})
		}
	}
	return items
}

@(private)
_draw_palette_item_menu :: proc(item: _Palette_Item, spawn_pos: [2]f32, show_badge: bool, auto_wire_pin_drop := false) -> bool {
	badge, accent := vg_namespace_style(item.ns)
	if show_badge {
		im.TextColored(accent, "[%s]", fmt.ctprintf("%s", badge))
		im.SameLine(0, 6)
	}
	has_lead_icon := len(item.label) > 0 && item.label[0] >= 0x80
	disp_lbl := has_lead_icon \
		? fmt.ctprintf("%s##pal_%d_%s_%s_%v", item.label, int(item.kind), item.arg, badge, auto_wire_pin_drop) \
		: fmt.ctprintf("%s %s##pal_%d_%s_%s_%v", vg_node_kind_icon(item.kind), item.label, int(item.kind), item.arg, badge, auto_wire_pin_drop)
	clicked := im.MenuItem(disp_lbl)
	if item.doc_override != "" {
		widgets.tooltip_delayed(fmt.ctprintf("@(bp_node) %s\n\n%s", item.hot_name, item.doc_override))
	} else if item.is_hot {
		if im.IsItemHovered() {
			src_f := item.hot_file != "" ? item.hot_file : "haati/hot_scripts/builtin_hot_scripts.odin"
			doc := cs.extract_odin_proc_doc_from_file(src_f, item.hot_name, context.temp_allocator)
			if doc != "" {
				widgets.tooltip_delayed(fmt.ctprintf("@(hot_proc) %s\n\n%s", item.hot_name, doc))
			}
		}
	} else if tip := _kind_builtin_doc(item.kind); tip != "" {
		widgets.tooltip_delayed(fmt.ctprintf("%s", tip))
	}
	if clicked {
		arg := item.arg
		if item.kind == .Custom_Proc_Entry {
			arg = _next_unique_custom_event_name(arg != "" ? arg : "On_Custom_Event", context.temp_allocator)
		}
		adj_pos := spawn_pos
		if auto_wire_pin_drop && !_vs.pin_drop_from_out {
			adj_pos.x = max(spawn_pos.x - 280.0, 20.0)
		}
		uid := _spawn_graph_node(item.kind, adj_pos, arg)
		if auto_wire_pin_drop {
			if sn := engine.vg_find_node(&_vs.graph, uid); sn != nil {
				compat := engine.vg_find_compatible_pin_on_node(_vs.pin_drop_from_out, _vs.pin_drop_pin_def, sn)
				if compat >= 0 {
					from_uid := _vs.pin_drop_from_out ? _vs.pin_drop_from_uid : uid
					from_pin := _vs.pin_drop_from_out ? _vs.pin_drop_from_pin : compat
					to_uid   := _vs.pin_drop_from_out ? uid                   : _vs.pin_drop_from_uid
					to_pin   := _vs.pin_drop_from_out ? compat                : _vs.pin_drop_from_pin
					_connect_vg_wire_checked(from_uid, from_pin, to_uid, to_pin, push_undo = false)
				}
			}
		}
		if item.kind == .Odin_Function_Node {
			if nn := engine.vg_find_node(&_vs.graph, uid); nn != nil {
				_open_odin_node_in_popup_ide(nn)
			}
		}
		im.CloseCurrentPopup()
		return true
	}
	return false
}

@(private)
_catalog_source_badge_info :: proc(src: engine.Proc_Catalog_Source) -> (label: cstring, col: im.Vec4) {
	p := thm.palette()
	switch src {
	case .Hot_API: return "hot", thm.studio_pin_color(.Delegate)
	case .Stdlib:  return "std", p.accent
	case .Engine:  return "eng", thm.studio_pin_color(.Vec3)
	case .Plugin:  return "plg", thm.studio_pin_color(.Entity)
	case .Project: return "prj", thm.studio_pin_color(.Bool)
	}
	return "odin", p.text_muted
}

@(private)
_draw_proc_catalog_palette_section :: proc(
	spawn_pos:          [2]f32,
	q:                  string,
	pin_filter:         engine.Proc_Catalog_Search_Filter,
	auto_wire_pin_drop: bool,
	id_tag:             string,
	expanded_by_default := false,
) -> (spawned: bool) {
	p := thm.palette()
	snap := engine.proc_catalog_search_snapshot(context.temp_allocator)

	// Draw compact source filter bar
	_Chip :: struct {
		lbl: cstring,
		src: Maybe(engine.Proc_Catalog_Source),
	}
	chips := [6]_Chip{
		{"All", nil},
		{"Hot", engine.Proc_Catalog_Source.Hot_API},
		{"Std", engine.Proc_Catalog_Source.Stdlib},
		{"Eng", engine.Proc_Catalog_Source.Engine},
		{"Plg", engine.Proc_Catalog_Source.Plugin},
		{"Prj", engine.Proc_Catalog_Source.Project},
	}
	for ch, ci in chips {
		if ci > 0 do im.SameLine(0, 3)
		active := false
		if s, has_s := ch.src.?; has_s {
			active = s in _vs.catalog_source_mask
		} else {
			active = _vs.catalog_source_mask == {}
		}
		if active do im.PushStyleColorImVec4(.Button, thm.with_alpha(p.accent, 0.34))
		else      do im.PushStyleColorImVec4(.Button, thm.with_alpha(p.text_muted, 0.14))
		if im.SmallButton(fmt.ctprintf("%s##cat_chip_%s_%d", ch.lbl, id_tag, ci)) {
			if s, has_s := ch.src.?; has_s {
				if _vs.catalog_source_mask == {s} {
					_vs.catalog_source_mask = {}
				} else {
					_vs.catalog_source_mask = {s}
				}
			} else {
				_vs.catalog_source_mask = {}
			}
		}
		im.PopStyleColor()
	}
	im.SameLine(0, 6)
	if snap.indexing || snap.searching {
		im.TextDisabledUnformatted(fmt.ctprintf("(%d, indexing...)", snap.total_entries))
	} else {
		im.TextDisabledUnformatted(fmt.ctprintf("(%d)", snap.total_entries))
	}

	// Dispatch async search only when query, filter, pin signature, or catalog generation changed
	pin_sig: u64 = 0
	if pin_filter.has_pin_filter {
		pin_sig = u64(pin_filter.pin_type) * 131 + (pin_filter.drag_from_out ? 7 : 3) + (pin_filter.is_array ? 17 : 0)
		for b in pin_filter.custom_type do pin_sig = pin_sig * 31 + u64(b)
	}
	eff_filter := pin_filter
	eff_filter.source_mask = _vs.catalog_source_mask
	last_q := _c_str(_vs.catalog_last_query[:])
	if !_vs.catalog_init_requested ||
	   q != last_q ||
	   _vs.catalog_source_mask != _vs.catalog_last_mask ||
	   pin_sig != _vs.catalog_last_pin_sig ||
	   snap.catalog_gen != _vs.catalog_last_gen {
		_vs.catalog_init_requested = true
		_set_c_buf(_vs.catalog_last_query[:], q)
		_vs.catalog_last_mask    = _vs.catalog_source_mask
		_vs.catalog_last_pin_sig = pin_sig
		_vs.catalog_last_gen     = snap.catalog_gen
		_ = engine.proc_catalog_search_request(q, eff_filter, 80)
		snap = engine.proc_catalog_search_snapshot(context.temp_allocator)
	}

	if len(snap.hits) == 0 {
		if snap.searching {
			im.TextDisabled("Searching procedures asynchronously...")
		} else if q != "" || pin_filter.has_pin_filter {
			im.TextDisabled("No matching procedures in catalog.")
		}
		return false
	}

	render_hits :: proc(
		hits: []engine.Proc_Catalog_View_Hit,
		spawn_pos: [2]f32,
		auto_wire_pin_drop: bool,
		id_tag: string,
	) -> bool {
		for h, hi in hits {
			e := h.entry
			badge, scol := _catalog_source_badge_info(e.source)
			widgets.text_coloredf(scol, "[%s]", badge)
			im.SameLine(0, 5)
			disp := e.import_alias != "" ? fmt.tprintf("%s.%s", e.import_alias, e.name) : e.name
			tag  := e.is_pure ? " (pure)" : ""
			clicked := im.MenuItem(fmt.ctprintf("%s %s%s##pcat_%s_%d_%s", icons.ICON_MD_FUNCTIONS, disp, tag, id_tag, hi, e.name))
			if im.IsItemHovered() {
				tip := e.doc != "" \
					? fmt.tprintf("%s\n[%s:%d]\n\n%s", e.sig, e.rel_file, e.line, e.doc) \
					: fmt.tprintf("%s\n[%s:%d]", e.sig, e.rel_file, e.line)
				widgets.tooltip_delayed(fmt.ctprintf("%s", tip))
			}
			if clicked {
				adj := spawn_pos
				if auto_wire_pin_drop && !_vs.pin_drop_from_out {
					adj.x = max(spawn_pos.x - 280.0, 20.0)
				}
				uid := _spawn_call_proc_node(e, adj)
				if auto_wire_pin_drop {
					if sn := engine.vg_find_node(&_vs.graph, uid); sn != nil {
						compat := h.compat_pin >= 0 ? h.compat_pin : engine.vg_find_compatible_pin_on_node(_vs.pin_drop_from_out, _vs.pin_drop_pin_def, sn)
						if compat >= 0 {
							from_uid := _vs.pin_drop_from_out ? _vs.pin_drop_from_uid : uid
							from_pin := _vs.pin_drop_from_out ? _vs.pin_drop_from_pin : compat
							to_uid   := _vs.pin_drop_from_out ? uid                   : _vs.pin_drop_from_uid
							to_pin   := _vs.pin_drop_from_out ? compat                : _vs.pin_drop_from_pin
							_connect_vg_wire_checked(from_uid, from_pin, to_uid, to_pin, push_undo = false)
						}
					}
				}
				im.CloseCurrentPopup()
				return true
			}
		}
		return false
	}

	if q != "" || expanded_by_default {
		if render_hits(snap.hits, spawn_pos, auto_wire_pin_drop, id_tag) do return true
	} else {
		im.SetNextItemOpen(true, .Appearing)
		if im.TreeNodeEx(fmt.ctprintf("All Odin & Haati Procs  (%d shown)##pcat_tree_%s", len(snap.hits), id_tag), {.SpanAvailWidth}) {
			ok_hit := render_hits(snap.hits, spawn_pos, auto_wire_pin_drop, id_tag)
			im.TreePop()
			if ok_hit do return true
		}
	}
	return false
}

@(private)
_draw_namespace_palette_filtered :: proc(
	items: []_Palette_Item,
	spawn_pos: [2]f32,
	q: string,
	only_compat: bool,
	auto_expand_max := 0,
	tree_prefix := "ns",
	auto_wire_pin_drop := false,
	empty_search_msg: cstring = "No matching BP_Nodes in any namespace.",
) -> (spawned: bool) {
	terms := widgets.search_terms(q)
	if len(terms) > 0 {
		matched := 0
		for item in items {
			if only_compat && item.compat_pin < 0 do continue
			badge, _ := vg_namespace_style(item.ns)
			search_hay := fmt.tprintf("%s %s %s %s", item.label, badge, item.hot_name, item.arg)
			if !widgets.search_match(search_hay, terms) do continue
			matched += 1
			if _draw_palette_item_menu(item, spawn_pos, true, auto_wire_pin_drop = auto_wire_pin_drop) {
				return true
			}
		}
		if matched > 0 do im.Separator()
		if !only_compat {
			if _draw_proc_catalog_palette_section(spawn_pos, q, {}, auto_wire_pin_drop, tree_prefix, expanded_by_default = true) {
				return true
			}
		} else if matched == 0 {
			im.TextDisabledUnformatted(empty_search_msg)
		}
		return false
	}

	total_compat := 0
	if auto_expand_max > 0 {
		if only_compat {
			for it in items do if it.compat_pin >= 0 do total_compat += 1
		} else {
			total_compat = len(items)
		}
	}

	for ns in _NAMESPACE_PALETTE_ORDER {
		count := 0
		for item in items {
			if only_compat && item.compat_pin < 0 do continue
			if item.ns == ns do count += 1
		}
		if count == 0 do continue

		badge, accent := vg_namespace_style(ns)
		im.PushStyleColorImVec4(.Text, accent)
		if auto_expand_max > 0 {
			im.SetNextItemOpen(total_compat <= auto_expand_max, .Appearing)
		}
		hdr_lbl := fmt.ctprintf("%s  (%d)##%s_%d", badge, count, tree_prefix, int(ns))
		open := im.TreeNodeEx(hdr_lbl, {.SpanAvailWidth})
		im.PopStyleColor()
		if open {
			for item in items {
				if (only_compat && item.compat_pin < 0) || item.ns != ns do continue
				if _draw_palette_item_menu(item, spawn_pos, false, auto_wire_pin_drop = auto_wire_pin_drop) {
					im.TreePop()
					return true
				}
			}
			im.TreePop()
		}
	}
	if !only_compat {
		im.Separator()
		if _draw_proc_catalog_palette_section(spawn_pos, q, {}, auto_wire_pin_drop, tree_prefix, expanded_by_default = false) {
			return true
		}
	}
	return false
}

@(private)
_draw_namespace_node_palette :: proc(spawn_pos: [2]f32, q: string) -> (spawned: bool) {
	items := _collect_palette_items(context.temp_allocator)
	return _draw_namespace_palette_filtered(items[:], spawn_pos, q, only_compat = false)
}

@(private)
_enter_full_odin_script_mode :: proc() {
	_ = _ensure_bodin_backed_without_clobbering()
	_vs.view_mode = .Full_Odin_Script
}

@(private)
_sync_open_bodin_ast_to_graph_on_return :: proc() {
	abs_p := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
	sib_odin := engine.vg_bodin_sibling_odin_path(abs_p, context.temp_allocator)
	open_ram, sib_is_open := cs.get_open_tab_text(sib_odin, context.temp_allocator)
	if sib_odin != "" && (sib_is_open || os.exists(sib_odin)) {
		if sib_is_open && strings.trim_space(open_ram) != "" && !strings.contains(open_ram, engine.BODIN_GENERATED_BEGIN) {
			g_name := _vs.graph.name != "" ? _vs.graph.name : "blueprint"
			bodin_async_sync_notify_edit(sib_odin, g_name, open_ram, &_vs.graph, immediate = true)
			_vs.async_sync_dirty_rev = cs.dirty_tabs_revision()
		} else if raw_o, rerr := os.read_entire_file(sib_odin, context.temp_allocator); rerr == nil && !strings.contains(string(raw_o), engine.BODIN_GENERATED_BEGIN) {
			g_name := _vs.graph.name != "" ? _vs.graph.name : "blueprint"
			bodin_async_sync_notify_edit(sib_odin, g_name, string(raw_o), &_vs.graph, immediate = true)
		}
		_sync_ide_blueprint_context()
		return
	}

	src := ""
	if open_s, is_open := cs.get_open_tab_text(abs_p, context.temp_allocator); is_open {
		src = open_s
	} else if raw, err := os.read_entire_file(abs_p, context.temp_allocator); err == nil {
		if engine.vg_is_bodin_sidecar_bytes(raw) do return
		src = string(raw)
	}
	if src != "" {
		if sync_bodin_source_into_graph(&_vs.graph, src) {
			_vs.dirty_unbaked = true
		}
		if z1, has_z1 := engine.vg_extract_bodin_user_zone(src, context.temp_allocator); has_z1 {
			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			if _vs.ram_zone1_override != "" do delete(_vs.ram_zone1_override)
			_vs.ram_zone1_override = strings.clone(z1)
			context.allocator = prev_alloc
		}
		_sync_ide_blueprint_context()
	}
}

@(private)
_toolbar_wrap :: #force_inline proc(est_w: f32) {
	im.SameLine()
	if im.GetContentRegionAvail().x < est_w {
		im.NewLine()
	}
}

@(private)
_draw_blueprint_top_toolbar :: proc() {
	p := thm.palette()
	hot_st, hot_gen, hot_ms, hot_msg, hot_stderr := engine.hot_cartridge_status()
	ram_dirty := _vs.dirty_unbaked || _vs.ram_zone1_override != ""

	// 1. Graph Switcher + Compact `[ + ]` New Blueprint button
	cur_base := ""
	if _vs.graph_rel_path != "" {
		b_nm := filepath.base(_vs.graph_rel_path)
		if dot_i := strings.last_index_byte(b_nm, '.'); dot_i > 0 {
			cur_base = b_nm[:dot_i]
		} else {
			cur_base = b_nm
		}
	}
	if cur_base == "" {
		cur_base = (_vs.graph.name != "" && _vs.graph.name != "scripts") ? _vs.graph.name : "Untitled"
	}
	im.SetNextItemWidth(164)
	if im.BeginCombo("##bp_asset_combo", fmt.ctprintf("Graph: %s", cur_base)) {
		for rel in _vs.discovered_graphs {
			is_sel := rel == _vs.graph_rel_path
			if im.Selectable(fmt.ctprintf("%s", filepath.base(rel)), is_sel) {
				open_blueprint_in_studio(rel)
			}
		}
		im.EndCombo()
	}
	widgets.tooltip("Switch active `.bodin` / `.mhgraph` graph asset")

	im.SameLine(0, 2)
	if im.Button(fmt.ctprintf("%s##bp_new_btn", icons.ICON_MD_ADD)) {
		bp_dir := _vs_new_script_parent_dir(context.temp_allocator)
		sug_bp := strings.trim_suffix(engine.suggest_new_script_filename(bp_dir, ".bodin", context.temp_allocator), ".bodin")
		_set_c_buf(_vs.new_bp_name_buf[:], sug_bp)
		im.OpenPopup("##new_bp_popup")
	}
	widgets.tooltip("Create a new Event-Driven Odin subpackage script (`<name>/<name>.odin` + `.bodin`)")

	if im.BeginPopup("##new_bp_popup") {
		bp_dir := _vs_new_script_parent_dir(context.temp_allocator)
		nm_preview := sanitize_odin_ident(strings.trim_space(_c_str(_vs.new_bp_name_buf[:])), context.temp_allocator)
		if nm_preview == "" do nm_preview = "my_script"
		im.TextColored(p.accent, "Create New Subpackage Script (.odin + .bodin V3)")
		im.TextDisabled("%s", fmt.ctprintf("Subpackage: %s/%s/  |  package %s", filepath.base(bp_dir), nm_preview, nm_preview))
		im.SetNextItemWidth(260)
		enter_bp := im.InputTextWithHint("##new_bp_in", "e.g. player_dash", cstring(raw_data(_vs.new_bp_name_buf[:])), len(_vs.new_bp_name_buf), {.EnterReturnsTrue})
		im.Checkbox("Include Event: On Tick (continuous update)", &_vs.new_bp_include_tick)
		widgets.tooltip("Default is Event-Driven (On Init only — zero per-frame overhead until an event fires)")
		if im.Button("Create Subpackage Script", {-1, 0}) || enter_bp {
			nm := strings.trim_space(_c_str(_vs.new_bp_name_buf[:]))
			if nm != "" {
				if _, _, ok := create_new_blueprint_asset(nm, bp_dir, _vs.new_bp_include_tick); ok {
					_vs.new_bp_name_buf[0] = 0
					im.CloseCurrentPopup()
				}
			}
		}
		im.EndPopup()
	}

	// 2. Explicit Compile (RAM-only) + Compile & Save (V2 2-file pair) + Force Save Anyway
	_toolbar_wrap(260.0)
	compiling_now := hot_st == .Compiling
	hs_bg := compiling_now ? thm.with_alpha(p.accent, 0.34) : (ram_dirty ? thm.with_alpha(p.status_warning, 0.28) : thm.with_alpha(p.accent, 0.26))
	hs_lbl := compiling_now \
		? fmt.ctprintf("%s Compiling...", icons.ICON_MD_SYNC) \
		: fmt.ctprintf("%s Compile (F7)", icons.ICON_MD_BOLT)
	im.PushStyleColorImVec4(.Button, hs_bg)
	if im.Button(hs_lbl) {
		_ = compile_in_ram_only()
	}
	im.PopStyleColor()
	widgets.tooltip("Compile & hot-swap in RAM only (< 1 ms VM or native cartridge). Disk files are NEVER modified if compile fails (F7)")

	im.SameLine(0, 2)
	save_bg := ram_dirty ? thm.with_alpha(p.status_success, 0.30) : thm.with_alpha(p.text_muted, 0.16)
	im.PushStyleColorImVec4(.Button, save_bg)
	if im.Button(fmt.ctprintf("%s Compile & Save%s", icons.ICON_MD_SAVE, ram_dirty ? "*" : "")) {
		_ = compile_and_save_v2(false)
	}
	im.PopStyleColor()
	widgets.tooltip("Verifies compile & syntax first, then saves clean `<name>.odin` + compact `<name>.bodin` V2 layout (Ctrl+S). Blocks saving broken code.")

	im.SameLine(0, 1)
	if im.Button("v##bp_save_menu_btn") {
		im.OpenPopup("##bp_save_options_pop")
	}
	widgets.tooltip("Save options (including Force Save Anyway)")
	if im.BeginPopup("##bp_save_options_pop") {
		if im.MenuItem(fmt.ctprintf("%s Compile & Save Clean (.odin + .bodin V2)", icons.ICON_MD_SAVE)) {
			_ = compile_and_save_v2(false)
		}
		if im.MenuItem(fmt.ctprintf("%s Compile in RAM Only (Do Not Save)", icons.ICON_MD_BOLT)) {
			_ = compile_in_ram_only()
		}
		im.Separator()
		im.PushStyleColorImVec4(.Text, p.status_warning)
		if im.MenuItem(fmt.ctprintf("%s Save Anyway (Force Save Broken/WIP Code)", icons.ICON_MD_WARNING)) {
			_ = compile_and_save_v2(true)
		}
		im.PopStyleColor()
		widgets.tooltip("Writes `.odin` + `.bodin` to disk even if compile fails (Wolf Guard / Kernel Vault still guards against crashes)")
		im.EndPopup()
	}

	// 3. Direct Dockable Panel Toggles (`My BP` | `Code` | `Details`) + `Full Code (F12)` + `Layout v`
	_toolbar_wrap(336.0)
	{
		// Direct 1-click panel visibility pills so users never have to hunt in a submenu
		im.PushStyleColorImVec4(.Button, _vs.show_my_bp_panel ? thm.with_alpha(p.accent, 0.34) : thm.with_alpha(p.text_muted, 0.14))
		if im.Button(fmt.ctprintf("%s My BP##bp_tog_mybp", icons.ICON_MD_LIST_ALT)) {
			_vs.show_my_bp_panel = !_vs.show_my_bp_panel
		}
		im.PopStyleColor()
		widgets.tooltip("Toggle My Blueprint panel (Variables, Structs, Enums, Events)")

		im.SameLine(0, 2)
		im.PushStyleColorImVec4(.Button, _vs.show_code_panel ? thm.with_alpha(p.accent, 0.38) : thm.with_alpha(p.text_muted, 0.14))
		if im.Button(fmt.ctprintf("%s Code##bp_tog_code", icons.ICON_MD_CODE)) {
			_vs.show_code_panel = !_vs.show_code_panel
			if _vs.show_code_panel && _vs.view_mode == .Full_Odin_Script {
				_vs.view_mode = .Blueprint_Graph
			}
		}
		im.PopStyleColor()
		widgets.tooltip("Toggle dockable Odin Code panel (Clean .odin / Scoped Node / Inspect ABI). Drag its tab to any edge or pick Layout -> Dock Code Side!")

		im.SameLine(0, 2)
		im.PushStyleColorImVec4(.Button, _vs.show_details_panel ? thm.with_alpha(p.accent, 0.34) : thm.with_alpha(p.text_muted, 0.14))
		if im.Button(fmt.ctprintf("%s Details##bp_tog_det", icons.ICON_MD_TUNE)) {
			_vs.show_details_panel = !_vs.show_details_panel
		}
		im.PopStyleColor()
		widgets.tooltip("Toggle Details Inspector panel")

		im.SameLine(0, 4)
		is_max_code := _vs.view_mode == .Full_Odin_Script
		im.PushStyleColorImVec4(.Button, is_max_code ? thm.with_alpha(p.accent, 0.42) : thm.with_alpha(p.text_muted, 0.16))
		if im.Button(is_max_code ? fmt.ctprintf("%s Restore Studio (F12)", icons.ICON_MD_ACCOUNT_TREE) : fmt.ctprintf("%s Full Code (F12)", icons.ICON_MD_OPEN_IN_FULL)) {
			if is_max_code {
				_sync_open_bodin_ast_to_graph_on_return()
				_vs.view_mode = .Blueprint_Graph
			} else {
				_enter_full_odin_script_mode()
			}
		}
		im.PopStyleColor()
		widgets.tooltip("Maximize full-screen Clean Odin Code View (F12)")

		im.SameLine(0, 2)
		if im.Button(fmt.ctprintf("%s Layout v", icons.ICON_MD_DOCK)) {
			im.OpenPopup("##bp_panels_pop")
		}
		widgets.tooltip("Dock Code Side/Bottom/Left presets, Auto-Arrange graph, or Reset Studio Layout")
		if im.BeginPopup("##bp_panels_pop") {
			im.TextDisabled("Dock Odin Code Panel:")
			if im.MenuItem(fmt.ctprintf("%s Dock Code Right (Side-by-Side)", icons.ICON_MD_DOCK), "", _vs.code_dock_preset == 1) {
				_vs.code_dock_preset   = 1
				_vs.show_code_panel    = true
				_vs.view_mode          = .Blueprint_Graph
				_vs.reset_inner_layout = true
			}
			if im.MenuItem(fmt.ctprintf("%s Dock Code Bottom (Classic)", icons.ICON_MD_DOCK), "", _vs.code_dock_preset == 0) {
				_vs.code_dock_preset   = 0
				_vs.show_code_panel    = true
				_vs.view_mode          = .Blueprint_Graph
				_vs.reset_inner_layout = true
			}
			if im.MenuItem(fmt.ctprintf("%s Dock Code Left", icons.ICON_MD_DOCK), "", _vs.code_dock_preset == 2) {
				_vs.code_dock_preset   = 2
				_vs.show_code_panel    = true
				_vs.view_mode          = .Blueprint_Graph
				_vs.reset_inner_layout = true
			}
			im.Separator()
			im.MenuItemBoolPtr(fmt.ctprintf("%s My Blueprint", icons.ICON_MD_LIST_ALT), nil, &_vs.show_my_bp_panel)
			im.MenuItemBoolPtr(fmt.ctprintf("%s Details Inspector", icons.ICON_MD_TUNE), nil, &_vs.show_details_panel)
			im.MenuItemBoolPtr(fmt.ctprintf("%s Odin Code Panel", icons.ICON_MD_CODE), nil, &_vs.show_code_panel)
			im.Separator()
			if im.MenuItem(fmt.ctprintf("%s Auto-Arrange Graph (Ctrl+Shift+L)", icons.ICON_MD_ACCOUNT_TREE)) {
				vs_push_undo()
				engine.vg_auto_layout_graph(&_vs.graph)
				_vs.dirty_unbaked = true
			}
			if im.MenuItem(fmt.ctprintf("%s Reset Studio Dock Layout", icons.ICON_MD_REFRESH)) {
				_vs.code_dock_preset   = 0
				_vs.show_my_bp_panel   = true
				_vs.show_details_panel = true
				_vs.show_code_panel    = true
				_vs.view_mode          = .Blueprint_Graph
				_vs.reset_inner_layout = true
			}
			im.EndPopup()
		}
	}

	io := im.GetIO()
	can_f12 := _vs.window_focused && im.IsKeyPressed(.F12, false) && (_vs.view_mode == .Full_Odin_Script || (!io.WantTextInput && !im.IsAnyItemActive()))
	if can_f12 {
		if _vs.view_mode == .Full_Odin_Script {
			_sync_open_bodin_ast_to_graph_on_return()
			_vs.view_mode = .Blueprint_Graph
		} else {
			_enter_full_odin_script_mode()
		}
	}
	if _vs.window_focused && io.KeyCtrl && !io.KeyShift && !io.KeyAlt && im.IsKeyPressed(.S, false) && !io.WantTextInput {
		_ = compile_and_save_v2(false)
	}
	if _vs.window_focused && io.KeyCtrl && io.KeyShift && !io.KeyAlt && im.IsKeyPressed(.L, false) && !io.WantTextInput {
		vs_push_undo()
		engine.vg_auto_layout_graph(&_vs.graph)
		_vs.dirty_unbaked = true
	}

	// 4. Compact Undo / Redo Pair
	_toolbar_wrap(64.0)
	im.BeginDisabled(!vs_can_undo())
	if im.Button(fmt.ctprintf("%s##bp_tb_undo", icons.ICON_MD_UNDO)) {
		vs_undo()
	}
	im.EndDisabled()
	widgets.tooltip("Undo (Ctrl+Z)")

	im.SameLine(0, 2)
	im.BeginDisabled(!vs_can_redo())
	if im.Button(fmt.ctprintf("%s##bp_tb_redo", icons.ICON_MD_REDO)) {
		vs_redo()
	}
	im.EndDisabled()
	widgets.tooltip("Redo (Ctrl+Shift+Z / Ctrl+Y)")

	// 5. Single `+ Node` Button (merges `+ Odin Node` & `Add Node` into one palette popup)
	_toolbar_wrap(88.0)
	if im.Button(fmt.ctprintf("%s + Node", icons.ICON_MD_ADD_CIRCLE_OUTLINE)) {
		im.OpenPopup("##vs_toolbar_add_node_popup")
	}
	widgets.tooltip("Add Blueprint or Scoped Odin node (or Right-Click canvas)")
	if im.BeginPopup("##vs_toolbar_add_node_popup") {
		im.PushStyleColorImVec4(.Button, thm.with_alpha(p.accent, 0.26))
		if im.Button(fmt.ctprintf("%s + New Scoped Odin Node (O)", icons.ICON_MD_CODE), {-1, 0}) {
			im.CloseCurrentPopup()
			new_uid := _spawn_graph_node(.Odin_Function_Node, _canvas_view_spawn_pos(0.42))
			if n := engine.vg_find_node(&_vs.graph, new_uid); n != nil {
				_open_odin_node_in_popup_ide(n)
			}
		}
		im.PopStyleColor()
		im.Separator()
		sr := widgets.search_bar(_vs.toolbar_add_search_buf[:], widgets.Search_Bar_Opts{
			id         = "##vs_tb_add_q",
			hint       = "Search nodes, namespaces, @hot_proc, variables...",
			mode       = .Popup,
			width      = 340,
			auto_focus = im.IsWindowAppearing(),
		})
		if sr.escape_close {
			im.CloseCurrentPopup()
		} else {
			im.Separator()
			center_c := _canvas_view_spawn_pos(0.42)
			if im.BeginChild("##vs_tb_add_scroll", {360, 290}) {
				_draw_namespace_node_palette(center_c, sr.query)
			}
			im.EndChild()
		}
		im.EndPopup()
	}

	// 6. Consolidated `Tools v` Menu (Using, Sim Input, Navigate, Wire Style, .bodin, Revert, Settings) + `?` Legend
	_toolbar_wrap(120.0)
	if im.Button(fmt.ctprintf("%s Tools v", icons.ICON_MD_TUNE)) {
		im.OpenPopup("##bp_tools_popup")
	}
	widgets.tooltip("Using namespaces, Sim Input tester, Navigate/Usages, Wire routing, Open `.bodin`, Revert RAM, and IDE Settings")

	im.SameLine(0, 4)
	if im.Button("?##bp_legend_btn") {
		im.OpenPopup("##bp_legend_popup")
	}
	widgets.tooltip("Pin Discipline Legend (Exec, Copy Value T, Mutable Ref ^T)")
	if im.BeginPopup("##bp_legend_popup") {
		im.TextColored(p.accent, "Pin Discipline Legend")
		im.Separator()
		im.TextColored(thm.studio_pin_color(.Exec), "%s", fmt.ctprintf("  %s  Exec Flow", icons.ICON_MD_PLAY_ARROW))
		im.TextColored(thm.studio_pin_color(.Float), "%s", fmt.ctprintf("  %s  Copy Value (T)", icons.ICON_MD_CIRCLE))
		im.TextColored(thm.studio_pin_color(.Float, true), "%s", fmt.ctprintf("  %s  Mutable Ref (^T)", icons.ICON_MD_DIAMOND))
		im.EndPopup()
	}

	if im.BeginPopup("##bp_tools_popup") {
		if im.BeginMenu(fmt.ctprintf("%s Using Namespaces (%d)", icons.ICON_MD_CODE, len(_vs.graph.using_spaces))) {
			sr := widgets.search_bar(_vs.using_search_buf[:], widgets.Search_Bar_Opts{
				id    = "##bp_us_q",
				hint  = "Search self, math, linalg, ease...",
				mode  = .Popup,
				width = 240,
			})
			uterms := widgets.search_terms(sr.query)
			im.Separator()
			for spec in cs.get_using_space_catalog(context.temp_allocator) {
				if !spec.hot_safe do continue
				if len(uterms) > 0 && !widgets.search_match(fmt.tprintf("%s %s", spec.label, spec.description), uterms) {
					continue
				}
				active := engine.vg_has_using_space(&_vs.graph, spec.id)
				if im.MenuItem(fmt.ctprintf("%s %s", active ? icons.ICON_MD_CHECK : " ", spec.label)) {
					vs_push_undo()
					engine.vg_toggle_using_space(&_vs.graph, spec.id)
					_vs.dirty_unbaked = true
					_sync_ide_blueprint_context()
				}
				widgets.tooltip(fmt.ctprintf("%s", spec.description))
			}
			im.EndMenu()
		}

		if im.BeginMenu(fmt.ctprintf("%s Simulate Input", icons.ICON_MD_GAMEPAD)) {
			im.TextDisabled("Fire Bound Input / Debug Event")
			im.Separator()
			for act in _merged_input_actions(context.temp_allocator) {
				if im.MenuItem(fmt.ctprintf("Fire Action: %s (Pressed)", act)) {
					engine.visual_script_fire_action_for_test(act, true)
				}
			}
			im.Separator()
			for kp in _DEBUG_KEY_PRESETS[:6] {
				if im.MenuItem(fmt.ctprintf("Fire [DEV] Key: %s", kp.label)) {
					engine.visual_script_fire_debug_key_for_test(int(kp.code), true)
				}
			}
			im.EndMenu()
		}

		if im.BeginMenu(fmt.ctprintf("%s Navigate / Usages", icons.ICON_MD_ROUTE)) {
			widgets.popup_header(icons.ICON_MD_ACCOUNT_TREE, "Graph Odin Nodes & Procedures", p.accent)
			any_g := false
			for &gn in _vs.graph.nodes {
				if gn.kind == .Odin_Function_Node {
					any_g = true
					u_cnt := _count_proc_usages_in_graph_and_code(gn.title)
					if im.MenuItem(fmt.ctprintf("%s %s [Node #%d] (%d usages)##nav_nd_%d", icons.ICON_MD_CODE, gn.title, gn.uid, u_cnt, gn.uid)) {
						_vs.view_mode = .Blueprint_Graph
						_focus_canvas_on_node(&gn)
					}
				} else if gn.kind == .Custom_Proc_Entry && gn.hot_proc_target != "" {
					any_g = true
					u_cnt := _count_proc_usages_in_graph_and_code(gn.hot_proc_target)
					if im.MenuItem(fmt.ctprintf("%s %s [SubGraph] (%d callers)##nav_sg_%d", icons.ICON_MD_DIAMOND, gn.hot_proc_target, u_cnt, gn.uid)) {
						_vs.view_mode = .Blueprint_Graph
						_navigate_to_subgraph(gn.hot_proc_target)
					}
				}
			}
			if !any_g {
				im.TextDisabled("  (No custom Odin nodes or procedures yet)")
			}
			im.Separator()
			widgets.popup_header(icons.ICON_MD_DESCRIPTION, "Zone 1 Odin Declarations (.bodin)", p.status_info)
			z1 := _current_bodin_zone1_in_ram(context.temp_allocator)
			syms := cs.extract_odin_outline_symbols(z1, context.temp_allocator)
			if len(syms) == 0 {
				im.TextDisabled("  (No declarations in Zone 1)")
			} else {
				for sy, si in syms {
					u_cnt := _count_proc_usages_in_graph_and_code(sy.name)
					if im.MenuItem(fmt.ctprintf("%s %s (Ln %d — %d refs)##nav_z1_%d", icons.ICON_MD_CODE, sy.name, sy.line, u_cnt, si)) {
						_jump_to_bodin_line(sy.line)
					}
				}
			}
			im.EndMenu()
		}

		if im.BeginMenu(fmt.ctprintf("%s Wire Style", icons.ICON_MD_MEDIATION)) {
			style_names := [4]cstring{"Smooth Bezier", "45° Subway", "Electric", "90° Orthogonal"}
			cur_ws := clamp(i32(nc.global_wire_style), 0, 3)
			for sn, sidx in style_names {
				if im.MenuItem(sn, "", i32(sidx) == cur_ws) {
					nc.set_global_wire_style(nc.Canvas_Wire_Style(sidx), true)
					_vs.canvas.wire_style = nc.global_wire_style
				}
			}
			im.EndMenu()
		}

		im.Separator()
		if im.MenuItem(fmt.ctprintf("%s Open .bodin in Odin Micro-Studio", icons.ICON_MD_DESCRIPTION)) {
			target_open := _ensure_bodin_backed_without_clobbering()
			if target_open == "" || !os.exists(target_open) {
				target_open = _vs.last_baked_odin
			}
			if target_open != "" {
				cs.open_file_in_studio(target_open)
				wnd.open("odin_micro_studio")
			}
		}
		if !ram_dirty do im.BeginDisabled()
		if im.MenuItem(fmt.ctprintf("%s Revert Unsaved RAM Changes", icons.ICON_MD_REFRESH)) {
			_revert_ram_sandbox_from_disk()
		}
		if !ram_dirty do im.EndDisabled()
		if im.MenuItem(fmt.ctprintf("%s Code & Script IDE Settings...", icons.ICON_MD_SETTINGS)) {
			wnd.open_settings_tab("Code & Script IDE")
		}
		im.EndPopup()
	}

	// 7. Compact Live Status Badge + Loop Fuse Reset (details live in hover tooltip)
	_toolbar_wrap(120.0)
	has_tick := engine.vg_has_tick_event(&_vs.graph)
	st_col := p.status_success
	st_lbl: cstring
	if hot_st == .Compile_Failed {
		st_col = p.status_error
		st_lbl = fmt.ctprintf("%s Failed", icons.ICON_MD_ERROR)
	} else if hot_st == .Rolled_Back {
		st_col = p.status_warning
		st_lbl = fmt.ctprintf("%s Rolled Back", icons.ICON_MD_WARNING)
	} else if hot_st == .Schema_Changed {
		st_col = p.status_warning
		st_lbl = fmt.ctprintf("%s Schema", icons.ICON_MD_WARNING)
	} else if hot_st == .Compiling {
		st_col = p.accent
		st_lbl = fmt.ctprintf("%s Compiling...", icons.ICON_MD_SYNC)
	} else if ram_dirty {
		st_col = p.status_warning
		st_lbl = fmt.ctprintf("%s Unsaved", icons.ICON_MD_CIRCLE)
	} else if hot_gen > 0 {
		st_col = p.status_success
		st_lbl = fmt.ctprintf("%s Gen #%d", icons.ICON_MD_CHECK, hot_gen)
	} else {
		st_col = p.status_success
		st_lbl = fmt.ctprintf("%s Synced", icons.ICON_MD_CHECK)
	}
	im.PushStyleColorImVec4(.Text, st_col)
	im.TextUnformatted(st_lbl)
	im.PopStyleColor()
	{
		cost_s := has_tick ? "Opt-In Tick Active" : "Event-Driven (0.00 ms Idle)"
		extra_s := hot_stderr != "" ? hot_stderr : (hot_msg != "" ? hot_msg : (hot_gen > 0 ? fmt.tprintf("Swapped in %.0f ms", hot_ms) : "RAM matches `.bodin` on disk"))
		widgets.tooltip(fmt.ctprintf("%s\n%s", cost_s, extra_s))
	}

	// Debounced async layout/WIP-node cache flush for Pure `.odin` files (never touches source folder!)
	if _vs.pure_odin_mode && _vs.layout_cache_dirty && (im.GetTime() - _vs.layout_cache_dirty_since >= 0.60) {
		abs_cur := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
		_sync_canvas_to_graph_comments(&_vs.graph)
		engine.vg_save_local_layout_cache_async(abs_cur, &_vs.graph, {_vs.canvas.pan.x, _vs.canvas.pan.y}, _vs.canvas.zoom, int(_vs.canvas.wire_style))
		_vs.layout_cache_dirty = false
	}

	if _vs.pure_odin_mode {
		im.SameLine(0, 6)
		im.TextColored(p.accent, "[Pure .odin]")
		widgets.tooltip("Editing pure `.odin` directly — no sibling `.bodin` is written; node positions, comment bubbles & loose WIP nodes cache asynchronously under `library/graph_layout/`.")
	}

	bb, ent := _active_debug_bb()
	if bb != nil && bb.loop_fuse_tripped_uid != 0 {
		im.SameLine()
		widgets.text_coloredf(p.status_error, "%s FUSE #%d", icons.ICON_MD_WARNING, bb.loop_fuse_tripped_uid)
		im.SameLine()
		if im.SmallButton("Reset Loop Fuse") {
			engine.visual_script_reset_loop_fuse(ent)
		}
	}
}

draw_runner_perf_and_fuse_status :: proc(
	g: ^engine.Visual_Graph,
	bb: ^engine.VG_Runtime_Blackboard,
	ent: engine.Transform_Handle,
	inline := false,
	reset_btn_id: cstring = "Reset Loop Fuse##bp_fuse",
) {
	p := thm.palette()
	has_tick := engine.vg_has_tick_event(g)
	if !has_tick {
		im.TextColored(p.status_success, "%s", fmt.ctprintf("%s Event-Driven (0.00 ms Idle)", icons.ICON_MD_BOLT))
	} else {
		im.TextColored(p.status_warning, "%s", fmt.ctprintf("%s Opt-In Tick Active", icons.ICON_MD_SYNC))
	}
	widgets.tooltip("Omitting `Event: On Tick` makes this graph 100% Event-Driven (`0.00 ns` per-frame CPU cost when idle)!")

	if inline {
		hot_st, _, _, hot_msg, hot_stderr := engine.hot_cartridge_status()
		if hot_st == .Compile_Failed {
			im.SameLine()
			im.TextColored(p.status_error, "%s", fmt.ctprintf("| %s Compile Failed", icons.ICON_MD_ERROR))
			err_tip := hot_stderr != "" ? hot_stderr : (hot_msg != "" ? hot_msg : "Hot-swap compilation failed")
			widgets.tooltip(fmt.ctprintf("%s", err_tip))
		} else if hot_st == .Rolled_Back {
			im.SameLine()
			im.TextColored(p.status_warning, "%s", fmt.ctprintf("| %s WolfGuard Rolled Back", icons.ICON_MD_WARNING))
			rb_tip := hot_stderr != "" ? fmt.tprintf("%s\n%s", hot_msg, hot_stderr) : hot_msg
			if rb_tip != "" do widgets.tooltip(fmt.ctprintf("%s", rb_tip))
		} else if hot_st == .Schema_Changed {
			im.SameLine()
			im.TextColored(p.status_warning, "%s", fmt.ctprintf("| %s Schema Changed (Relaunch)", icons.ICON_MD_WARNING))
			if hot_msg != "" do widgets.tooltip(fmt.ctprintf("%s", hot_msg))
		} else if hot_st == .Compiling {
			im.SameLine()
			im.TextColored(p.accent, "%s", fmt.ctprintf("| %s Compiling...", icons.ICON_MD_SYNC))
			if hot_msg != "" do widgets.tooltip(fmt.ctprintf("%s", hot_msg))
		} else if _vs.dirty_unbaked {
			im.SameLine()
			im.TextColored(p.status_warning, "%s", fmt.ctprintf("| %s Live Preview (F7 to Bake)", icons.ICON_MD_CIRCLE))
		} else if hot_st == .Swapped_OK && hot_msg != "" {
			im.SameLine()
			im.TextColored(p.status_success, "%s", fmt.ctprintf("| %s %s", icons.ICON_MD_CHECK, hot_msg))
		}
	}
	if bb != nil && bb.loop_fuse_tripped_uid != 0 {
		if inline do im.SameLine()
		widgets.text_coloredf(p.status_error, "%s%s Good job, you played yourself! LOOP FUSE TRIPPED (#%d)", inline ? "| " : "", icons.ICON_MD_WARNING, bb.loop_fuse_tripped_uid)
		im.SameLine()
		if im.SmallButton(reset_btn_id) {
			engine.visual_script_reset_loop_fuse(ent)
		}
	}
}

