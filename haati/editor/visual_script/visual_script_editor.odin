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
import "core:strings"
import cs "haati:editor/code_studio"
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

// Read-only introspection of the built-in Blueprint Studio structural palette catalog.
palette_catalog_count :: proc() -> int {
	return len(_PALETTE_CATALOG)
}

palette_catalog_entry :: proc(idx: int) -> (label: string, kind: engine.VG_Node_Kind, ok: bool) {
	if idx < 0 || idx >= len(_PALETTE_CATALOG) do return "", {}, false
	spec := _PALETTE_CATALOG[idx]
	return spec.label, spec.kind, true
}

@(private)
_PALETTE_CATALOG := [?]_Palette_Node_Spec{
	// Structural Events, Flow Control, Conversions, Expressions, Variables, Values & Inline Odin
	// (All Odin stdlib / Haati engine / hot_api / plugin / project procedures are indexed in `Proc_Catalog` as `.Call_Proc` nodes!)
	{"[Proc] + Custom Procedure / Event Entry",             .Custom_Proc_Entry,       "On_Custom_Event", .Gameplay_Ability, true},
	{"[Proc] Return Values (Tunnel Exit)",                  .Proc_Return,             "",                .Gameplay_Ability, true},
	{"[Event] On Init (BeginPlay / Spawn)",                 .Event_Init,              "",                .Gameplay_Ability, true},
	{"[Event] On Tick (Opt-In Frame Update)",               .Event_Tick,              "",                .Gameplay_Ability, true},
	{"[Event] On Destroy (EndPlay Cleanup)",                .Event_Destroy,           "",                .Gameplay_Ability, true},
	{"[Event] On Hit (Solid Physics Impulse)",              .Event_On_Hit,            "",                .Gameplay_Ability, true},
	{"[Event] On Overlap Enter (Trigger Volume)",           .Event_On_Overlap_Enter,  "",                .Gameplay_Ability, true},
	{"[Event] On Overlap Exit (Trigger Volume)",            .Event_On_Overlap_Exit,   "",                .Gameplay_Ability, true},
	{"[Event] On Gameplay Event (Tag-Filtered)",            .Event_On_Gameplay_Event, "Gameplay.Custom", .Gameplay_Ability, true},
	{"[Event] Emit Gameplay Event (POD Tag Bus)",           .Emit_Gameplay_Event,     "Gameplay.Custom", .Gameplay_Ability, true},
	{"[Rig] Event: Rig Eval (Body Harmonics)",              .Event_Rig_Eval,          "Body_Harmonics_Custom", .Anim_Motion, true},
	{"[Rig] Get Control (Pos / Rot / Scalar)",              .Rig_Get_Control,         "Pelvis",          .Anim_Motion, true},
	{"[Rig] Set Control (Weighted Target)",                 .Rig_Set_Control,         "Pelvis",          .Anim_Motion, true},
	{"[Rig] Add Control Offset (Additive Layer)",           .Rig_Set_Control,         "add:Pelvis",      .Anim_Motion, true},
	{"[Rig] Set Control Scalar (Toe Pitch / Weight)",       .Rig_Set_Control,         "scalar:Left_Toe", .Anim_Motion, true},
	{"[Rig] Get Blend Param (MotionPlayer)",                .Rig_Get_Blend_Param,     "move_speed",      .Anim_Motion, true},
	{"[Odin] Scoped Odin BP_Node (`</>` + `using`)",        .Odin_Function_Node,      "",                .Gameplay_Ability, true},
	{"[Logic / Compare] Condition (`a == b || a == c` -> bool)", .Math_Expr,             "a == b",          .Gameplay_Ability, true},
	{"[Math / Logic] Expression (`x * 2 + sin(t)`, wildcard)", .Math_Expr,               "a + b",           .Gameplay_Ability, true},
	{"[Math] Float Math (Add / Mul / Sin / Damp)",          .Math_Float,              "",                .Gameplay_Ability, true},
	{"[Math] Vec3 + Axis * Scale",                          .Vec3_Scale_Add,          "",                .Gameplay_Ability, true},
	{"[Math] Odin BitSet Op (+ / - / ~ / Has / Empty)",     .BitSet_Op,               "",                .Gameplay_Ability, true},
	{"[Convert] Odin Explicit Cast (Auto_Cast)",            .Auto_Cast,               "",                .Gameplay_Ability, true},
	{"[Variable] Array Op (Get / ^Ref / Append / Pop)",     .Array_Op,                "",                .Gameplay_Ability, true},
	{"[Variable] Make Array ([]T)",                         .Make_Array,              "f32",             .Gameplay_Ability, true},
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

@(private)
_VS_Edit_Origin :: enum u8 {
	None         = 0,
	Visual_Graph = 1,
	Text_Tab     = 2,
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
_VS_Pending_Switch_Kind :: enum u8 {
	None = 0,
	Open_Path,
	New_Asset,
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
	f12_entry_tab_hash:     u64,
	active_subgraph:        [64]byte,
	show_all_subgraph_nodes: bool,
	nav_history:            [16][64]byte,
	nav_hist_len:           int,
	nav_hist_cursor:        int,

	// Blueprint Studio Domain Content Filter & Focus State
	active_domain:          engine.VG_Graph_Domain,
	window_hovered:         bool,
	window_focused:         bool,
	focus_frame:            u64,

	// 3-Column Selection State (drives Right *Details Inspector*)
	selected_node_uid:      int,
	selected_var_idx:       int, // >= 0 when inspecting a Blueprint Variable in Right Details
	clipboard:              engine.VG_Graph_Clipboard,
	clipboard_paste_count:  int,

	// Interactive wire drag state (Left OR Right drag)
	dragging_wire:          bool,
	drag_from_out:          bool,
	drag_node_uid:          int,
	drag_pin_idx:           int,
	drag_mouse_btn:         im.MouseButton,
	drag_start_screen:      im.Vec2,

	// Context-sensitive Pin-Drop Spawner Popup State (Right/Left drag off pin -> empty canvas)
	pin_drop_pending:       bool,
	pin_drop_from_uid:      int,
	pin_drop_from_pin:      int,
	pin_drop_from_out:      bool,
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
	new_bp_anim_motion:     bool,
	canvas_needs_auto_frame: bool,
	new_proc_buf:           [64]byte,
	new_enum_buf:           [64]byte,
	new_enum_var_buf:       [64]byte,
	new_struct_buf:             [64]byte,
	new_struct_field_buf:       [64]byte,
	new_struct_field_type_buf:  [96]byte,
	new_struct_field_type:      i32,
	new_struct_field_container: engine.VG_Container_Kind,
	new_struct_field_array_len: i32,
	selected_struct_idx:        int, // >= 0 when inspecting a struct field in Right Details
	selected_struct_field_idx:  int,
	sf_edit_target_st:          int,
	sf_edit_target_fi:          int,
	sf_rename_buf:              [64]byte,
	sf_type_buf:                [96]byte,
	sf_tag_buf:                 [192]byte,
	add_event_show_all_domains: bool,
	new_var_buf:            [64]byte,
	new_var_type_buf:       [96]byte,
	new_var_type:           i32,
	new_var_container:      engine.VG_Container_Kind,
	new_var_array_len:      i32,
	var_type_buf:           [96]byte,
	// Inline row editing inside Structs & Fields (`kind`: 0=none, 1=self var, 2=struct field)
	inline_field_edit_kind: int,
	inline_field_edit_st:   int,
	inline_field_edit_idx:  int,
	inline_field_name_buf:  [64]byte,
	inline_field_type_buf:  [96]byte,
	inline_field_focus_req: bool,
	focus_new_var_name:     bool,
	focus_new_var_type:     bool,
	focus_new_sf_name:      bool,
	focus_new_sf_type:      bool,
	new_pin_buf:            [48]byte,
	new_pin_type:           i32,
	new_pin_is_ref:         bool,
	new_pin_is_slice:       bool,
	new_proc_param_buf:     [64]byte,
	new_proc_param_type:    i32,
	new_proc_ret_buf:       [64]byte,
	new_proc_ret_type:      i32,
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
	scratchpad:               cs.Scratchpad_Surface,
	scratchpad_seeded_for:    string,
	clean_preview_sp:         cs.Scratchpad_Surface,
	clean_preview_gen_hash:   u64,
	clean_preview_vm_hash:    u64,
	clean_preview_cached_dir: string,
	clean_preview_cached_pkg: string,
	clean_preview_user_dirty: bool,

	// `.bodin` V2 Inception DockSpace & Code Drawer state
	show_my_bp_panel:       bool,
	show_details_panel:     bool,
	show_code_panel:        bool,
	code_drawer_tab:        int, // 0 = Clean `.odin`, 1 = Scoped Node
	code_dock_preset:       int, // 0 = Bottom (classic), 1 = Right (side-by-side), 2 = Left
	last_synced_node_uid:   int,
	reset_inner_layout:     bool,
	last_compile_ok:        bool,
	lift_diag_summary:      string,

	// Async live `.odin` <-> Blueprint sync tracking (no Compile required!)
	async_sync_dirty_rev:   u64,
	async_sync_last_path:   string,
	last_synced_graph_hash: u64,
	last_g2c_written_hash:  u64, // FNV-1a64 of normalized Odin last written by Graph->Code sync (prevents compile re-lift wiping visual nodes!)
	last_seen_sib_tab_hash: u64, // FNV-1a64 of sibling `.odin` RAM tab last observed (prevents unrelated tab edits from triggering false re-lifts!)
	emb_edit_undo_uid:      int, // Coalesce rapid embedded Scoped Node typing undo snapshots
	emb_edit_undo_time:     f64,
	last_edit_origin:       _VS_Edit_Origin,
	pending_switch_kind:    _VS_Pending_Switch_Kind,
	pending_switch_path:    string,
	pending_new_name:       string,
	pending_new_dir:        string,
	pending_new_tick:       bool,
	pending_new_anim:       bool,
	open_unsaved_modal:     bool,

	// Sub-pixel measured per-node pin row Y offsets (canvas-unit offsets relative to `n.pos.y`) for unified single-row node rendering!
	pin_row_offsets:        map[u64]f32, // key = (u64(uid) << 17) | (is_out ? (1 << 16) : 0) | u64(pin_idx)

	// Quick inline `+ Param` & full visual Edit Parameter state for Custom Event nodes
	ctx_param_node_uid:     int,
	ctx_param_buf:          [96]byte,
	ctx_param_type:         i32,
	ctx_rename_ev_uid:      int,
	ctx_rename_ev_buf:      [64]byte,
	inline_param_open_uid:  int,
	inline_param_focus:     bool,
	inline_param_buf:       [96]byte,
	inline_param_type:      i32,
	edit_param_uid:         int,
	edit_param_pin_idx:     int,
	edit_param_open_req:    bool,
	edit_param_spec_buf:    [96]byte,
	edit_param_name_buf:    [64]byte,

	// Stylized inline `F2` / double-click title rename focus tracking
	proc_rename_focus_req:   bool,
	proc_rename_armed_frame: i32,
	var_rename_focus_req:    bool,

	// Docked Side Live Node Preview state for Add-BP_Node & Pin-Drop pickers (zero per-frame allocs!)
	picker_preview_key:      u64,
	picker_preview_since:    f64,
	picker_preview_seen_frm: i32,
	picker_preview_has_node: bool,
	picker_preview_node:     engine.VG_Node,
	picker_preview_pkg:      string,
	picker_preview_sig:      string,
	picker_preview_doc:      string,
	edit_param_custom_buf:  [64]byte,
	edit_param_arr_len:     i32,
	det_param_edit_uid:     int,
	det_param_edit_idx:     int,
	det_param_name_buf:     [64]byte,
	det_add_param_buf:      [96]byte,
	det_add_param_type:     i32,
	det_add_param_ck:       engine.VG_Container_Kind,
	det_add_param_arr_len:  i32,
	det_add_param_is_ref:   bool,
	det_add_param_custom:   [64]byte,

	// Async Proc_Catalog palette filter/request tracking
	catalog_source_mask:    bit_set[engine.Proc_Catalog_Source; u8],
	catalog_last_query:     [128]byte,
	catalog_last_mask:      bit_set[engine.Proc_Catalog_Source; u8],
	catalog_last_pin_sig:   u64,
	catalog_last_gen:       u64,
	catalog_init_requested: bool,
	catalog_flat_mode:      bool, // false (default) = Grouped Package Tree; true = Flat 3-bucket relevance list
	show_engine_internals:  bool, // false (default) = hide native rawptr/callback engine internals (e.g. input_manager.claim_*)
	show_debug_node_uids:   bool, // false (default) = clean Unreal-style headers without `#1`/`#2` internal UID badges

	// Option C Hybrid A+B: Clean one-shot post-measure bubble re-layout queue + delta-shift table
	bubble_shifts:            VS_Bubble_Shift_Map,
	pending_relayout_bubbles: [dynamic]int,
	bubble_notice_buf:        [128]byte,
	bubble_notice_until:    f64,
	pkg_tree:               widgets.Package_Catalog_Tree_State,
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
	case .Event_Init, .Event_Tick, .Event_Destroy, .Custom_Proc_Entry, .Event_On_Trigger,
	     .Event_On_Hit, .Event_On_Overlap_Enter, .Event_On_Overlap_Exit, .Event_On_Gameplay_Event, .Event_Rig_Eval:
		return .Event
	case .Emit_Gameplay_Event:
		return .Delegate
	case .Branch_If, .Sequence, .For_Loop, .Call_Blueprint_Proc, .Proc_Return, .Set_Time_Scale,
	     .Break_Loop, .Continue_Loop, .Switch_Value, .Defer_Exec, .Or_Branch,
	     .Delay_Timer, .Cooldown_Gate, .Reroute_Knot:
		return .Flow
	case .Bind_Input_Action, .Unbind_Input_Action, .Bind_Input_Vector, .Unbind_Input_Vector, .Bind_Debug_Key, .Unbind_Debug_Key, .Unbind_All_Inputs, .Bind_Input_Batch:
		return .Input
	case .Math_Float, .Math_Expr, .Vec3_Scale_Add, .BitSet_Op, .Auto_Cast, .Make_Vec2, .Make_Vec3, .Make_Vec4:
		return .Math
	case .Get_Transform_Pos, .Set_Transform_Pos, .Get_Transform_Axes, .Set_Transform_Euler,
	     .Spawn_Prefab, .Destroy_Entity, .Get_Component,
	     .Physics_Raycast, .Physics_Overlap_Sphere, .Physics_Add_Impulse,
	     .CSG_Brush_Stamp,
	     .CSG_Bend_Beam, .CSG_Dent_Stamp, .CSG_Slice_Plane, .CSG_Paint_Damage_Mat:
		return .Transform
	case .Print_String, .Print_String_3D:
		return .Flow
	case .Anim_Clip_Eval, .Anim_Blend_Layered, .Anim_Spring_Damper, .Anim_IK_Target,
	     .Rig_Get_Control, .Rig_Set_Control, .Rig_Get_Blend_Param:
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
	case .Get_Variable, .Set_Variable, .Make_Struct, .Break_Struct, .Array_Op, .Make_Array, .Make_Color, .Make_Literal:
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
	bodin_async_sync_cancel()
	_vs.last_edit_origin         = .Visual_Graph
	_vs.clean_preview_user_dirty = false
	_vs.clean_preview_gen_hash   = 0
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

// Resolves the live `VG_Pin_Def` from `_vs.graph` on demand so no borrowed string slices
// from `VG_Pin_Def` are ever cached across frames or graph replacements (prevents UAF).
@(private)
_vs_live_pin_def :: proc(uid, pin_idx: int, is_out: bool) -> (engine.VG_Pin_Def, bool) {
	if uid <= 0 || pin_idx < 0 do return {}, false
	n := engine.vg_find_node(&_vs.graph, uid)
	if n == nil do return {}, false
	pins := is_out ? n.outputs[:] : n.inputs[:]
	if pin_idx >= len(pins) do return {}, false
	return pins[pin_idx], true
}

@(private)
_vs_cancel_wire_and_pin_drop :: proc() {
	_vs.dragging_wire         = false
	_vs.drag_node_uid         = 0
	_vs.drag_pin_idx          = -1
	_vs.pin_drop_pending      = false
	_vs.pin_drop_from_uid     = 0
	_vs.pin_drop_from_pin     = -1
	_vs.pin_ctx_uid           = 0
	_vs.pin_ctx_idx           = -1
	_vs.edit_param_uid        = 0
	_vs.edit_param_pin_idx    = -1
	_vs.edit_param_open_req   = false
	_vs.inline_param_open_uid = 0
	_vs.ctx_param_node_uid    = 0
	_vs.ctx_rename_ev_uid     = 0
	_vs.proc_rename_uid       = 0
}

@(private)
_vs_apply_undo_stack :: proc(src: ^[dynamic]VS_Undo_Entry, dst: ^[dynamic]VS_Undo_Entry) -> bool {
	if !_vs.initialized || len(src^) == 0 do return false
	bodin_async_sync_cancel()
	_vs_cancel_wire_and_pin_drop()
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
	widgets.buf_set(_vs.active_subgraph[:], popped.subgraph)
	if popped.subgraph != "" do delete(popped.subgraph)

	_vs.preview_bb.initialized  = false
	_vs.dirty_unbaked           = true
	_vs.clean_preview_user_dirty = false
	_vs.last_edit_origin        = .Visual_Graph
	_vs.rename_target_uid       = 0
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
	vs_bubble_shift_map_clear(&_vs.bubble_shifts)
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
	active_indices: [nc.CANVAS_MAX_COMMENTS]int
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
		if n.var_name == "" {
			return n.var_name, true
		}
		if engine.vg_find_var_index(g, n.var_name) >= 0 {
			return "", false
		}
		// Allow dotted struct / proc-parameter member references (`TestMarker.speed`, `c.speed`)
		if dot := strings.index_byte(n.var_name, '.'); dot > 0 && dot + 1 < len(n.var_name) {
			lhs := n.var_name[:dot]
			fld := n.var_name[dot + 1:]
			for &sd in g.structs {
				if sd.name == lhs {
					for &f in sd.fields {
						if f.name == fld do return "", false
					}
				}
			}
			// Also accept `<param>.<field>` inside an inline-expanded or custom proc
			for &pn in g.nodes {
				if pn.kind == .Custom_Proc_Entry {
					for pi := 2; pi < len(pn.outputs); pi += 1 {
						if pn.outputs[pi].name == lhs do return "", false
					}
				}
			}
		}
		return n.var_name, true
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
	if len(g.variables) > engine.VG_MAX_VARS {
		return fmt.aprintf(
			"Compile blocked: graph declares %d state variables, exceeding VM/blackboard limit (%d) — group related fields into a struct variable.",
			len(g.variables),
			engine.VG_MAX_VARS,
			allocator = allocator,
		), false
	}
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
	_vs.emb_edit_undo_uid = 0
	return _vs_apply_undo_stack(&_vs.undo_stack, &_vs.redo_stack)
}

vs_redo :: proc() -> bool {
	_vs.emb_edit_undo_uid = 0
	return _vs_apply_undo_stack(&_vs.redo_stack, &_vs.undo_stack)
}

active_visual_graph :: proc() -> ^engine.Visual_Graph {
	ensure_visual_script_init()
	return &_vs.graph
}

@(private = "package")
_vs_alloc :: #force_inline proc() -> runtime.Allocator {
	return runtime.default_allocator()
}

// Replaces a persistent owned string inside `_vs.graph` using `_vs_alloc()`,
// never mutating `context.allocator`.
@(private = "package")
_vs_replace_str :: #force_inline proc(dst: ^string, val: string) {
	alloc := _vs_alloc()
	if dst^ != "" do delete(dst^, alloc)
	dst^ = val != "" ? strings.clone(val, alloc) : ""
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
	return _vs_is_live_this_frame() && _vs.window_focused
}

set_studio_view_mode_graph :: proc() {
	ensure_visual_script_init()
	_vs.view_mode = .Blueprint_Graph
	if _vs.active_domain == .Material_Shader {
		_vs.active_domain = _vs.graph.domain == .Material_Shader ? .Gameplay_Ability : _vs.graph.domain
	}
	wnd.open("haati_visual_script")
}

owns_keyboard_shortcuts :: proc() -> bool {
	if !_vs.initialized do return false
	return _vs_is_live_this_frame() && _vs.window_focused
}

has_unsaved_changes :: proc() -> bool {
	return _vs.initialized && (_vs.dirty_unbaked || _vs.ram_zone1_override != "" || _vs.clean_preview_user_dirty)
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
	wnd.open("haati_visual_script")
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
_normalize_graph_match_path :: proc(p: string, allocator := context.temp_allocator) -> string {
	s, _ := strings.replace_all(strings.trim_space(p), "\\", "/", allocator)
	s = strings.trim_prefix(s, "./")
	return strings.to_lower(s, allocator)
}

@(private)
_graph_matches_runner :: proc(graph_path: string) -> bool {
	if _vs.graph_rel_path == "" || graph_path == "" do return false
	if graph_path == _vs.graph_rel_path do return true
	gp := _normalize_graph_match_path(graph_path, context.temp_allocator)
	vp := _normalize_graph_match_path(_vs.graph_rel_path, context.temp_allocator)
	if gp == vp do return true
	// Match sibling `.bodin` <-> `.odin` pairs for the exact same graph path
	sib_odin  := _normalize_graph_match_path(engine.vg_bodin_sibling_odin_path(_vs.graph_rel_path, context.temp_allocator), context.temp_allocator)
	sib_bodin := _normalize_graph_match_path(engine.vg_odin_sibling_bodin_path(_vs.graph_rel_path, context.temp_allocator), context.temp_allocator)
	if (sib_odin != "" && gp == sib_odin) || (sib_bodin != "" && gp == sib_bodin) do return true
	// Only fall back to bare-stem matching when at least one path has no directory prefix
	// (prevents `assets/player/controller.bodin` from hijacking `assets/enemies/controller.bodin`!)
	gp_has_dir := strings.contains_rune(gp, '/')
	vp_has_dir := strings.contains_rune(vp, '/')
	if _vs.graph.name != "" && (!gp_has_dir || !vp_has_dir) {
		stem := strings.to_lower(_vs.graph.name, context.temp_allocator)
		for ext in ([2]string{".bodin", ".odin"}) {
			exact := fmt.tprintf("%s%s", stem, ext)
			suff  := fmt.tprintf("/%s%s", stem, ext)
			if gp == exact || strings.has_suffix(gp, suff) do return true
		}
	}
	return false
}

// Invalidates cached disk graphs and re-arms matching live scene runners (`init_fired = false`)
// after Compile (`F7`) or Compile & Save (`Ctrl+S`) so `Event_Init` re-binds inputs cleanly!
@(private)
_rearm_matching_runners_for_live_graph :: proc() {
	if _vs.graph_rel_path != "" {
		engine.visual_script_invalidate_cached_graph(_vs.graph_rel_path)
		sib_odin  := engine.vg_bodin_sibling_odin_path(_vs.graph_rel_path, context.temp_allocator)
		sib_bodin := engine.vg_odin_sibling_bodin_path(_vs.graph_rel_path, context.temp_allocator)
		if sib_odin != "" && sib_odin != _vs.graph_rel_path {
			engine.visual_script_invalidate_cached_graph(sib_odin)
		}
		if sib_bodin != "" && sib_bodin != _vs.graph_rel_path {
			engine.visual_script_invalidate_cached_graph(sib_bodin)
		}
	}
	w := engine.ctx_world()
	if w == nil do return
	pool := engine.visual_script_runners(w)
	if pool == nil do return
	it := engine.pool_iterator(pool)
	for r, _ in engine.pool_next(&it) {
		if r == nil || !r.enabled do continue
		if !_graph_matches_runner(r.graph_path) do continue
		if r.graph_path != "" && r.graph_path != _vs.graph_rel_path {
			engine.visual_script_invalidate_cached_graph(r.graph_path)
		}
		engine.visual_script_unbind_all_for_entity(r.owner)
		r.init_fired = false
	}
}

@(private)
_live_editor_hook :: proc(graph_path: string, tH: engine.Transform_Handle, dt: f32, r: ^engine.VisualScriptRunner) -> bool {
	if !_vs.initialized do return false
	if _graph_matches_runner(graph_path) {
		_vs.preview_entity = tH
	}
	if !_vs.dirty_unbaked do return false
	if !_graph_matches_runner(graph_path) do return false

	bb := engine.visual_script_get_or_init_live_bb(tH, &_vs.graph, r)
	if bb == nil do return false

	if !r.init_fired {
		r.init_fired = true
		engine.vg_eval_event_live(&_vs.graph, bb, tH, dt, .Event_Init)
		if w := engine.ctx_world(); w == nil || !engine.pool_valid(&w.transforms, engine.Handle(tH)) {
			return true
		}
		bb = engine.visual_script_get_or_init_live_bb(tH, &_vs.graph, r)
		if bb == nil do return true
	}
	if engine.vg_has_tick_event(&_vs.graph) {
		engine.vg_eval_graph_live(&_vs.graph, bb, tH, dt)
	}
	return true
}

@(private)
_live_editor_event_hook :: proc(graph_path: string, tH: engine.Transform_Handle, dt: f32, r: ^engine.VisualScriptRunner, ev_kind: engine.VG_Node_Kind) -> bool {
	if !_vs.initialized || !_vs.dirty_unbaked do return false
	if !_graph_matches_runner(graph_path) do return false
	bb := engine.visual_script_get_or_init_live_bb(tH, &_vs.graph, r)
	if bb == nil do return false
	engine.vg_eval_event_live(&_vs.graph, bb, tH, dt, ev_kind)
	return true
}

@(private)
_live_callback_hook :: proc(tH: engine.Transform_Handle, node_uid: int, proc_name: string, dt: f32, payload_f32: f32, payload_v2: [2]f32, pressed: bool) -> bool {
	if !_vs.initialized do return false
	if !_vs.dirty_unbaked do return false
	// Only intercept callbacks belonging to an entity actually running THIS open Blueprint graph!
	w := engine.ctx_world()
	if w == nil || !engine.pool_valid(&w.transforms, engine.Handle(tH)) do return false
	_, r := engine.transform_get_comp(tH, engine.VisualScriptRunner)
	if r == nil || !r.live_preview || !_graph_matches_runner(r.graph_path) do return false

	_vs.preview_entity = tH
	bb := engine.visual_script_get_or_init_live_bb(tH, &_vs.graph, r)
	if bb == nil do return false
	bb.last_payload_f32 = payload_f32
	bb.last_payload_v2  = payload_v2
	bb.last_pressed     = pressed

	short_proc := proc_name
	if sep := strings.index(proc_name, "__proc_"); sep >= 0 {
		short_proc = proc_name[sep + len("__proc_"):]
	}

	if node_uid > 0 {
		if nd := engine.vg_find_node(&_vs.graph, node_uid); nd != nil {
			uid_ok := false
			if nd.kind == .Custom_Proc_Entry {
				uid_ok = (short_proc == "" || nd.hot_proc_target == short_proc || nd.title == short_proc)
			} else if nd.kind == .Delay_Timer || proc_name == "" {
				uid_ok = true
			}
			if uid_ok {
				engine.vg_eval_from_entry_uid_sandboxed(&_vs.graph, bb, tH, dt, node_uid)
				return true
			}
		}
	}
	if short_proc != "" && engine.vg_find_custom_proc_node(&_vs.graph, short_proc) != nil {
		engine.vg_eval_custom_proc_live(&_vs.graph, bb, tH, dt, short_proc, payload_f32, payload_v2, pressed)
		return true
	}
	return false
}

@(private)
_live_gameplay_event_hook :: proc(tH: engine.Transform_Handle, proc_name: string, dt: f32, ev: hot.Hot_Gameplay_Event) -> bool {
	if !_vs.initialized || !_vs.dirty_unbaked do return false
	w := engine.ctx_world()
	if w == nil || !engine.pool_valid(&w.transforms, engine.Handle(tH)) do return false
	_, r := engine.transform_get_comp(tH, engine.VisualScriptRunner)
	if r == nil || !r.live_preview || !_graph_matches_runner(r.graph_path) do return false
	_vs.preview_entity = tH
	bb := engine.visual_script_get_or_init_live_bb(tH, &_vs.graph, r)
	if bb == nil do return false
	if proc_name == "" {
		_ = engine.vg_eval_gameplay_event_nodes_live(&_vs.graph, bb, tH, dt, ev)
		return true
	}
	if engine.vg_find_custom_proc_node(&_vs.graph, proc_name) != nil {
		_ = engine.vg_eval_gameplay_event_proc_live(&_vs.graph, bb, tH, dt, proc_name, ev)
		return true
	}
	return false
}

@(private)
_active_subgraph_str :: proc() -> string {
	return widgets.buf_str(_vs.active_subgraph[:])
}

@(private)
_is_node_visible_in_subgraph :: proc(n: ^engine.VG_Node) -> bool {
	if n == nil do return false

	// In-place expanded hosts (non-pocket Option A) are replaced visually by their Comment-Bubble
	// Frame + contained visual nodes; keep Option B pocket hosts (`inline_tether_origin_uid != 0`)
	// visible at the callsite so the dashed tether originates cleanly from the card!
	if n.inline_expanded && n.inline_tether_origin_uid == 0 && n.kind != .Custom_Proc_Entry {
		return false
	}

	if _vs.show_all_subgraph_nodes do return true
	sub := _active_subgraph_str()

	// Transient nodes lifted inside an inline Comment Bubble are visible iff every ancestor bubble
	// up to the root host is currently expanded AND the root host belongs to the active view (`sub`).
	if n.inline_parent_uid != 0 {
		cur_u := n.inline_parent_uid
		root_host: ^engine.VG_Node
		for _ in 0 ..< 24 {
			anc := engine.vg_find_node(&_vs.graph, cur_u)
			if anc == nil || !anc.inline_expanded do return false
			root_host = anc
			if anc.inline_parent_uid == 0 do break
			cur_u = anc.inline_parent_uid
		}
		if root_host == nil do return false
		if sub == "" {
			if root_host.owner_proc == "" || root_host.kind == .Custom_Proc_Entry do return true
			if en := engine.vg_find_custom_proc_node(&_vs.graph, root_host.owner_proc); en != nil && en.inline_expanded {
				return true
			}
			return false
		}
		r_nm := root_host.hot_proc_target != "" ? root_host.hot_proc_target : root_host.title
		if r_nm == sub || root_host.owner_proc == sub do return true
		// Also show if `n` belongs to an ancestor bubble whose proc name equals `sub` (Pop-Out of a nested bubble!)
		cur_u = n.inline_parent_uid
		for _ in 0 ..< 24 {
			anc := engine.vg_find_node(&_vs.graph, cur_u)
			if anc == nil do break
			a_nm := anc.hot_proc_target != "" ? anc.hot_proc_target : anc.title
			if a_nm == sub do return true
			if anc.inline_parent_uid == 0 do break
			cur_u = anc.inline_parent_uid
		}
		return false
	}

	if sub == "" {
		if n.kind == .Custom_Proc_Entry {
			if n.inline_expanded do return true
			// Keep standalone delegate/event entries visible on EventGraph, but keep collapsed returning
			// procedure tunnels cleanly inside their dedicated Framed Tunnel Subgraph tab!
			if n.hot_proc_target != "" && engine.vg_find_proc_return_node(&_vs.graph, n.hot_proc_target) != nil {
				return false
			}
			return true
		}
		if n.owner_proc != "" {
			if en := engine.vg_find_custom_proc_node(&_vs.graph, n.owner_proc); en != nil && en.inline_expanded {
				return true
			}
			return false
		}
		return true
	}
	return n.owner_proc == sub
}

@(private)
_navigate_to_subgraph :: proc(target: string, push_hist: bool = true) {
	cur := _active_subgraph_str()
	if push_hist && (target != cur || _vs.nav_hist_len == 0) {
		if _vs.nav_hist_len == 0 {
			widgets.buf_set(_vs.nav_history[0][:], cur)
			_vs.nav_hist_len    = 1
			_vs.nav_hist_cursor = 0
		}
		if _vs.nav_hist_cursor + 1 < len(_vs.nav_history) {
			_vs.nav_hist_cursor += 1
			widgets.buf_set(_vs.nav_history[_vs.nav_hist_cursor][:], target)
			_vs.nav_hist_len = _vs.nav_hist_cursor + 1
		} else {
			for i in 0 ..< len(_vs.nav_history) - 1 {
				_vs.nav_history[i] = _vs.nav_history[i + 1]
			}
			widgets.buf_set(_vs.nav_history[len(_vs.nav_history) - 1][:], target)
			_vs.nav_hist_cursor = len(_vs.nav_history) - 1
			_vs.nav_hist_len    = len(_vs.nav_history)
		}
	}
	widgets.buf_set(_vs.active_subgraph[:], target)
	_vs.proc_rename_uid = 0
	if target != "" {
		if pn := engine.vg_find_custom_proc_node(&_vs.graph, target); pn != nil {
			_focus_canvas_on_node(pn)
		} else if loc := engine.vg_find_local_proc_node(&_vs.graph, target); loc != nil && loc.kind == .Odin_Function_Node {
			// Pop-Out of a regular Odin proc: ensure its lifted visual body exists before focusing!
			if !loc.inline_expanded {
				prev_a := context.allocator
				context.allocator = runtime.default_allocator()
				_, _ = vs_compound_expand_node(&_vs.graph, loc.uid, &_vs.bubble_shifts, false)
				append(&_vs.pending_relayout_bubbles, loc.uid)
				context.allocator = prev_a
			}
			if en := engine.vg_find_inline_entry_node(&_vs.graph, loc.uid); en != nil {
				_focus_canvas_on_node(en)
			}
		}
	}
}

@(private)
_nav_go_back :: proc() {
	if _vs.nav_hist_cursor > 0 {
		_vs.nav_hist_cursor -= 1
		widgets.buf_set(_vs.active_subgraph[:], widgets.buf_str(_vs.nav_history[_vs.nav_hist_cursor][:]))
	}
}

@(private)
_nav_go_forward :: proc() {
	if _vs.nav_hist_cursor + 1 < _vs.nav_hist_len {
		_vs.nav_hist_cursor += 1
		widgets.buf_set(_vs.active_subgraph[:], widgets.buf_str(_vs.nav_history[_vs.nav_hist_cursor][:]))
	}
}

// Spawns a real V15 `hot.bind_input` `.Call_Proc` node (zero hardcoded legacy `.Bind_Input_Action` cards!),
// pre-filling `action_name` and optional `target_proc` cleanly.
@(private)
_spawn_hot_bind_input_node :: proc(pos: [2]f32, action_name: string = "", target_proc: string = "") -> int {
	bi_ent, ok_bi := engine.proc_catalog_find_entry("haati:engine/hot_api", "bind_input", context.temp_allocator)
	if !ok_bi {
		bi_ent, ok_bi = engine.proc_catalog_find_entry_readonly("haati:engine/hot_api", "bind_input", context.temp_allocator)
	}
	if !ok_bi do return 0
	uid := _spawn_call_proc_node(bi_ent, pos)
	if bn := engine.vg_find_node(&_vs.graph, uid); bn != nil {
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		for &ip in bn.inputs {
			if ip.name == "action_name" && action_name != "" {
				if ip.default_str != "" do delete(ip.default_str)
				ip.default_str = strings.clone(action_name)
			} else if ip.name == "target_proc" && target_proc != "" {
				if ip.default_str != "" do delete(ip.default_str)
				ip.default_str = strings.clone(target_proc)
			}
		}
		context.allocator = prev_a
		_vs.dirty_unbaked    = true
		_vs.last_edit_origin = .Visual_Graph
		_sync_ide_blueprint_context()
	}
	return uid
}

@(private)
_spawn_call_proc_node :: proc(entry: engine.Proc_Catalog_Entry, pos: [2]f32) -> int {
	vs_push_undo()
	prev_a := context.allocator
	context.allocator = _vs_alloc()
	uid := engine.vg_add_call_proc_node(&_vs.graph, entry, pos)
	context.allocator = prev_a
	sub := _active_subgraph_str()
	if sub != "" {
		if nn := engine.vg_find_node(&_vs.graph, uid); nn != nil {
			_vs_replace_str(&nn.owner_proc, sub)
		}
	}
	_vs.selected_node_uid        = uid
	_vs.selected_var_idx         = -1
	_vs.selected_struct_idx      = -1
	_vs.selected_struct_field_idx = -1
	_vs.dirty_unbaked     = true
	nc.canvas_clear_selection(&_vs.canvas)
	for n, ni in _vs.graph.nodes {
		if n.uid == uid {
			nc.canvas_set_selected(&_vs.canvas, ni, true)
			break
		}
	}
	engine.proc_catalog_record_mru(entry.import_alias, entry.name)
	_sync_ide_blueprint_context()
	return uid
}

@(private)
_spawn_graph_node :: proc(kind: engine.VG_Node_Kind, pos: [2]f32, arg: string = "") -> int {
	vs_push_undo()
	prev_a := context.allocator
	context.allocator = _vs_alloc()
	defer context.allocator = prev_a
	sub := _active_subgraph_str()
	eff_arg := (kind == .Proc_Return && arg == "" && sub != "") ? sub : arg
	uid := engine.vg_add_node(&_vs.graph, kind, pos, eff_arg)
	if kind == .Custom_Proc_Entry {
		if sub != "" {
			_navigate_to_subgraph(arg != "" ? arg : fmt.tprintf("On_Custom_Event_%d", uid))
		}
	} else if sub != "" && kind != .Event_Init && kind != .Event_Tick && kind != .Event_Destroy && kind != .Event_On_Hit && kind != .Event_On_Overlap_Enter && kind != .Event_On_Overlap_Exit && kind != .Event_On_Gameplay_Event && kind != .Event_Rig_Eval {
		if nn := engine.vg_find_node(&_vs.graph, uid); nn != nil {
			if nn.owner_proc != "" do delete(nn.owner_proc)
			nn.owner_proc = strings.clone(sub)
		}
	}
	_vs.selected_node_uid        = uid
	_vs.selected_var_idx         = -1
	_vs.selected_struct_idx      = -1
	_vs.selected_struct_field_idx = -1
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

// Builds a temporary UID -> measured canvas size map from `_vs.canvas` for accurate
// Sugiyama layout, delta-shift overlap avoidance, and free-space pocket probing.
@(private)
_vs_collect_measured_node_sizes :: proc(allocator := context.temp_allocator) -> map[int][2]f32 {
	m := make(map[int][2]f32, max(len(_vs.graph.nodes), 1), allocator)
	for &nd, ni in _vs.graph.nodes {
		csz := nc.canvas_get_node_size(&_vs.canvas, ni, {0, 0})
		if csz.x > 1.0 && csz.y > 1.0 {
			m[nd.uid] = {csz.x, csz.y}
		}
	}
	return m
}

// Option C Hybrid A+B Compound Expand:
// Non-destructively lifts `host_uid`'s Odin body (or target local proc for `Call_Blueprint_Proc` /
// local `Call_Proc`) into real visual nodes inside a collapsible in-place Comment-Bubble Frame!
// Works on ANY `.odin` or `.bodin` script (including read-only / core engine files!) without
// corrupting disk sources or spawning recursive `_mhnode_1_2` Matryoshka shells.
// Hold Shift (`prefer_pocket = true`) to place the expanded bubble in the nearest open Free-Space
// Pocket connected by a dashed tether wire instead of delta-shifting siblings!
@(private)
_expand_node_inline_compound :: proc(host_uid: int, prefer_pocket: bool = false) -> bool {
	host := engine.vg_find_node(&_vs.graph, host_uid)
	if host == nil || engine.vg_is_inline_odin_stmt_node(host) do return false

	vs_push_undo()
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	measured := _vs_collect_measured_node_sizes(context.temp_allocator)
	ok, blocked_rec := vs_compound_expand_node(&_vs.graph, host_uid, &_vs.bubble_shifts, prefer_pocket, measured)
	if blocked_rec {
		tgt_nm := host.hot_proc_target != "" ? host.hot_proc_target : host.title
		widgets.buf_set(_vs.bubble_notice_buf[:], fmt.tprintf("Recursive call '%s()' is already expanded in an enclosing bubble.", tgt_nm))
		if im.GetCurrentContext() != nil {
			_vs.bubble_notice_until = im.GetTime() + 3.5
		}
		return false
	}
	if !ok do return false

	clear(&_vs.canvas.node_sizes)
	append(&_vs.pending_relayout_bubbles, host_uid)
	_vs_cancel_wire_and_pin_drop()
	if _vs.pure_odin_mode {
		_vs.layout_cache_dirty       = true
		_vs.layout_cache_dirty_since = im.GetCurrentContext() != nil ? im.GetTime() : 0
	} else {
		_vs.dirty_unbaked = true
	}
	return true
}

// Collapses an inline Comment-Bubble Compound Frame (`host_uid`), destroying its transient lifted
// visual nodes (and any nested expanded sub-bubbles inside it) and restoring every delta-shifted
// sibling back to its exact original pre-expansion coordinate!
@(private)
_collapse_node_inline_compound :: proc(host_uid: int) -> bool {
	host := engine.vg_find_node(&_vs.graph, host_uid)
	if host == nil || !host.inline_expanded do return false

	vs_push_undo()
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	if !vs_compound_collapse_node(&_vs.graph, host_uid, &_vs.bubble_shifts) do return false
	clear(&_vs.canvas.node_sizes)
	_vs_cancel_wire_and_pin_drop()
	if _vs.pure_odin_mode {
		_vs.layout_cache_dirty       = true
		_vs.layout_cache_dirty_since = im.GetCurrentContext() != nil ? im.GetTime() : 0
	} else {
		_vs.dirty_unbaked = true
	}
	return true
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
	_vs_cancel_wire_and_pin_drop()
	for wi := len(_vs.graph.wires) - 1; wi >= 0; wi -= 1 {
		w := _vs.graph.wires[wi]
		if w.from_uid == uid || w.to_uid == uid {
			ordered_remove(&_vs.graph.wires, wi)
		}
	}
	prev_a := context.allocator
	context.allocator = _vs_alloc()
	for ni := len(_vs.graph.nodes) - 1; ni >= 0; ni -= 1 {
		if _vs.graph.nodes[ni].uid == uid {
			engine.vg_destroy_node(&_vs.graph.nodes[ni])
			ordered_remove(&_vs.graph.nodes, ni)
			break
		}
	}
	context.allocator = prev_a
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

vs_has_duplicable_selection :: proc() -> bool {
	if !_vs.initialized do return false
	for &n, ni in _vs.graph.nodes {
		if !_is_node_visible_in_subgraph(&n) do continue
		if n.kind == .Event_Init || n.kind == .Event_Tick || n.kind == .Event_Destroy || n.kind == .Event_On_Trigger ||
		   n.kind == .Event_On_Hit || n.kind == .Event_On_Overlap_Enter || n.kind == .Event_On_Overlap_Exit {
			continue
		}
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
	if !_vs_is_live_this_frame() || !_vs.window_focused do return false
	if im.GetCurrentContext() != nil && im.GetIO().WantTextInput do return false
	return vs_has_duplicable_selection()
}

// Duplicates all selected visible graph nodes (including Custom Events & Procedures + their body subgraphs!)
// reusing canonical `engine.vg_duplicate_nodes_in_graph` so unique names & internal wires are preserved cleanly.
vs_duplicate_selected_nodes :: proc(offset := [2]f32{40, 40}) -> int {
	ensure_visual_script_init()
	src_uids := make([dynamic]int, 0, 8, context.temp_allocator)
	for &n, ni in _vs.graph.nodes {
		if !_is_node_visible_in_subgraph(&n) do continue
		if nc.canvas_is_selected(&_vs.canvas, ni) || n.uid == _vs.selected_node_uid {
			already := false
			for u in src_uids do if u == n.uid { already = true; break }
			if !already do append(&src_uids, n.uid)
		}
	}
	if len(src_uids) == 0 do return 0

	if im.GetCurrentContext() != nil {
		_vs.last_undo_redo_frame = im.GetFrameCount()
	}
	vs_push_undo()

	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a

	new_uids := make([dynamic]int, 0, len(src_uids), context.temp_allocator)
	n_created := engine.vg_duplicate_nodes_in_graph(&_vs.graph, src_uids[:], offset, _active_subgraph_str(), &new_uids)
	if n_created <= 0 do return 0

	nc.canvas_clear_selection(&_vs.canvas)
	last_new_uid := 0
	for &n, ni in _vs.graph.nodes {
		if !_is_node_visible_in_subgraph(&n) do continue
		for nuid in new_uids {
			if n.uid == nuid {
				nc.canvas_set_selected(&_vs.canvas, ni, true)
				if last_new_uid == 0 || n.kind == .Custom_Proc_Entry {
					last_new_uid = nuid
				}
				break
			}
		}
	}
	_vs.selected_node_uid = last_new_uid
	_vs.selected_var_idx  = -1
	_vs.dirty_unbaked     = true
	_vs.last_edit_origin  = .Visual_Graph
	_sync_ide_blueprint_context()
	return n_created
}

// Starts stylized inline rename (`F2`, double-click title, or context menu) for a Custom Event,
// Returning Procedure Tunnel, or Scoped Odin Function Node!
vs_start_inline_rename_for_node :: proc(uid: int) -> bool {
	if uid <= 0 do return false
	n := engine.vg_find_node(&_vs.graph, uid)
	if n == nil || (n.kind != .Custom_Proc_Entry && n.kind != .Odin_Function_Node) do return false
	cur_nm := (n.kind == .Custom_Proc_Entry && n.hot_proc_target != "") ? n.hot_proc_target : n.title
	_vs.proc_rename_uid         = n.uid
	_vs.proc_rename_focus_req   = true
	_vs.proc_rename_armed_frame = im.GetCurrentContext() != nil ? im.GetFrameCount() : 0
	widgets.buf_set(_vs.proc_rename_buf[:], cur_nm)
	return true
}

// Draws a glowing stylized inline rename pill right inside a Custom Event / Odin Function node header!
@(private)
_draw_stylized_inline_proc_rename_overlay :: proc(n: ^engine.VG_Node, card_min: im.Vec2, card_w, hdr_h, zm: f32) {
	if n == nil || (n.kind != .Custom_Proc_Entry && n.kind != .Odin_Function_Node) || _vs.proc_rename_uid != n.uid do return
	p  := thm.palette()
	dl := im.GetWindowDrawList()

	pill_x := card_min.x + 28.0 * zm
	pill_y := card_min.y + 4.0 * zm
	pill_w := max(card_w - 64.0 * zm, 150.0 * zm)
	pill_h := max(hdr_h - 8.0 * zm, 20.0 * zm)

	raw_nm := strings.trim_space(widgets.buf_str(_vs.proc_rename_buf[:]))
	clean  := sanitize_odin_ident(raw_nm, context.temp_allocator)
	cur_nm := (n.kind == .Custom_Proc_Entry && n.hot_proc_target != "") ? n.hot_proc_target : n.title
	clash  := false
	if clean != "" && clean != cur_nm {
		if n.kind == .Custom_Proc_Entry {
			clash = engine.vg_find_custom_proc_node(&_vs.graph, clean) != nil
		} else {
			for &other in _vs.graph.nodes {
				if other.uid != n.uid && other.kind == .Odin_Function_Node && other.title == clean {
					clash = true
					break
				}
			}
		}
	}
	invalid := clean == "" || clash

	brd_col := invalid ? p.status_error : p.accent
	im.DrawList_AddRectFilled(dl, {pill_x - 3, pill_y - 2}, {pill_x + pill_w + 3, pill_y + pill_h + 2}, im.GetColorU32ImVec4(thm.with_alpha(p.bg_canvas, 0.98)), 5.0)
	im.DrawList_AddRect(dl, {pill_x - 3, pill_y - 2}, {pill_x + pill_w + 3, pill_y + pill_h + 2}, im.GetColorU32ImVec4(brd_col), 5.0, 1.8)

	im.SetCursorScreenPos({pill_x, pill_y})
	im.SetNextItemWidth(pill_w)
	if _vs.proc_rename_focus_req {
		im.SetKeyboardFocusHere()
		_vs.proc_rename_focus_req = false
	}
	im.PushStyleColorImVec4(.FrameBg, thm.with_alpha(p.bg_elevated, 0.98))
	im.PushStyleColorImVec4(.Border, brd_col)
	submitted := im.InputText(
		fmt.ctprintf("##inl_proc_ren_%d", n.uid),
		cstring(raw_data(_vs.proc_rename_buf[:])),
		len(_vs.proc_rename_buf),
		{.EnterReturnsTrue, .AutoSelectAll},
	)
	im.PopStyleColor(2)

	// 1-frame grace period prevents the opening F2 / double-click mouse-up from immediately blurring the InputText!
	just_armed := im.GetFrameCount() <= _vs.proc_rename_armed_frame + 1
	esc  := im.IsKeyPressed(.Escape, false)
	blur := !just_armed && im.IsItemDeactivated() && !submitted && !esc
	if clash {
		im.DrawList_AddText(dl, {pill_x, card_min.y - 16.0 * zm}, im.GetColorU32ImVec4(p.status_error), "Name already exists")
	} else {
		im.DrawList_AddText(dl, {pill_x, card_min.y - 16.0 * zm}, im.GetColorU32ImVec4(p.accent), "Enter: Rename  |  Esc: Cancel")
	}

	if esc {
		_vs.proc_rename_uid = 0
		return
	}
	if submitted || blur {
		if !invalid && clean != cur_nm {
			vs_push_undo()
			prev_a := context.allocator
			context.allocator = runtime.default_allocator()
			if n.kind == .Custom_Proc_Entry {
				was_sub := _active_subgraph_str() == cur_nm
				if engine.vg_rename_custom_proc(&_vs.graph, n.uid, clean) {
					if was_sub do widgets.buf_set(_vs.active_subgraph[:], clean)
					_vs.dirty_unbaked    = true
					_vs.last_edit_origin = .Visual_Graph
					_sync_ide_blueprint_context()
				}
			} else {
				delete(n.title)
				n.title = strings.clone(clean)
				_vs.dirty_unbaked    = true
				_vs.last_edit_origin = .Visual_Graph
				_sync_ide_blueprint_context()
			}
			context.allocator = prev_a
		}
		_vs.proc_rename_uid = 0
	}
}
