package engine

// Core Visual Script AST types, VisualScriptRunner component, subsystem bridges, runtime state, disk cache & instance overrides.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import hot "hot_api"

VG_MAX_LOOP_ITERATIONS :: 10_000

VG_Node_Kind :: enum u8 {
	// Legacy / Core Node IDs (0..10 preserved for 100% `.mhgraph` backward compatibility)
	Event_Tick          = 0,
	Get_Variable        = 1,
	Set_Variable        = 2,
	Get_Transform_Pos   = 3,
	Set_Transform_Pos   = 4,
	Math_Float          = 5,
	Vec3_Scale_Add      = 6,
	Branch_If           = 7,
	Set_Time_Scale      = 8,
	Call_Hot_Proc       = 9,
	Odin_Function_Node  = 10, // Scoped inline Odin code node (`</>` Popup Micro-IDE!)

	// V3 Blueprint Lifecycle, Odin Procedures ("Events"), Input & Delegate Bindings
	Event_Init          = 11, // Fires once on Play start / entity spawn
	Event_Destroy       = 12, // Fires on component/entity teardown
	Custom_Proc_Entry   = 13, // User-authored Blueprint Procedure/Event with outgoing `◇ Delegate` pin!
	Call_Blueprint_Proc = 14, // Direct synchronous call to a `Custom_Proc_Entry`
	Bind_Input_Action   = 15, // Claims prioritized `input_manager` action -> `◇ Target Procedure`
	Unbind_Input_Action = 16, // Releases action binding on `self`
	Bind_Input_Vector   = 17, // Claims Move `[2]f32` or Look `[2]f32` vector -> `◇ Target Procedure`
	Unbind_Input_Vector = 18, // Releases Move / Look vector binding on `self`
	Bind_Debug_Key      = 19, // `[DEV]` Direct scancode debug trigger -> `◇ Target Procedure`
	Unbind_Debug_Key    = 20, // `[DEV]` Releases debug key binding on `self`
	Unbind_All_Inputs   = 21, // Releases every input & debug key bound by `self`
	Delegate_Bind       = 22, // Appends `◇ Target Procedure` to a Blueprint Odin Delegate
	Delegate_Unbind     = 23, // Clears/removes bindings on a Blueprint Odin Delegate
	Delegate_Broadcast  = 24, // Invokes all bound listeners on a Blueprint Odin Delegate

	// V4 Unified Graph Studio — Character Motion / Anim Layer & Niagara Particle / GPU VFX Nodes
	Anim_Clip_Eval      = 25, // Evaluates an Animation Clip phase/weight on the same native Odin VM
	Anim_Blend_Layered  = 26, // Layered Pose / Weight Blend (Base + Layer * Alpha)
	Anim_Spring_Damper  = 27, // Second-order damped harmonic motion spring
	Anim_IK_Target      = 28, // Procedural Foot/Hand Two-Bone IK effector target
	VFX_Emitter_Spawn        = 29, // Niagara Particle continuous rate / burst emitter stage
	VFX_GPU_Curl_Force       = 30, // On-GPU SIMD / Compute Vector Curl & Drag Force stage
	VFX_Color_Size_Life      = 31, // Particle Size / Glow curve over normalized lifetime [0..1]

	// Audio & SoundScape Domain (Domain #5 — MetaSound-style procedural audio on unified VM)
	Audio_Random_Container   = 32, // Randomly chooses between clip index 0/1/2/3 by Seed
	Audio_Modulate_Pitch_Vol = 33, // Jitters base volume and pitch within +-Range
	Audio_Bus_Send           = 34, // Sets submix bus target volume & low-pass cutoff (Hz)
	Audio_Play_Spatial_3D    = 35, // Triggers spatial 3D sound at Position with pitch/volume

	// AI & NavMesh Pathfinding Nodes (`.bodin`)
	AI_Find_Path_Move        = 36, // Computes NavMesh A* path to Target Pos and starts NavMeshAgent movement
	AI_Check_Arrival         = 37, // Pure query returning true when NavMeshAgent arrived within Tolerance

	// V5 Unreal-Style Flow Control
	Sequence                 = 38, // Multi-pin sequential execution (`Then 0`, `Then 1`, ... + `+ Add Pin`)
	For_Loop                 = 39, // Universal 4-Mode Odin `for` loop (`Range`, `For_In_Value`, `For_In_Ref`, `Condition`)

	// V6 Odin-Native Type Power, Universal Loops, Auto-Casts, Timers & Real Gameplay Bridges (40..59)
	Break_Loop               = 40, // Breaks out of the enclosing `For_Loop`
	Continue_Loop            = 41, // Jumps to next iteration of the enclosing `For_Loop`
	Switch_Value             = 42, // Exhaustive Odin `switch val { case ... }` multi-pin router
	BitSet_Op                = 43, // `bit_set[Enum; u8]` operations (`Set_Flag`, `Clear_Flag`, `Toggle_Flag`, `Has_Flag`, `Is_Empty`)
	Make_Struct              = 44, // Packs a user-declared POD `struct` from its field pins
	Break_Struct             = 45, // Unpacks a user-declared POD `struct` into field output pins
	Array_Op                 = 46, // Fixed `[N]T` & `Bounded_Array` operations (`Get_Copy`, `Get_Ref`, `Set`, `Append`, `Pop`, `Clear`, `Len`, `Swap_Remove`)
	Defer_Exec               = 47, // Odin `defer { ... }` scoped cleanup execution pin on exit from scope
	Or_Branch                = 48, // Odin `val, ok -> Valid / Failed` multi-return error branch
	Auto_Cast                = 49, // Compact implicit numeric conversion / `.xy` / `.xz` vector swizzle micro-pill
	Reroute_Knot             = 50, // Zero-overhead wire reroute junction dot
	Delay_Timer              = 51, // Hot-swap-safe elapsed timer (`Duration`, `Reset` -> `Elapsed`, `Completed`)
	Cooldown_Gate            = 52, // Hot-swap-safe cooldown gate (`Duration`, `Reset` -> `Ready`, `Blocked`, `Remaining`)
	Spawn_Prefab             = 53, // Instantiates a prefab scene by GUID/path at `Pos` & `Rot`
	Destroy_Entity           = 54, // Safely destroys target `Hot_Entity` at frame boundary
	Physics_Raycast          = 55, // SDF channel-masked narrowphase raycast (`Hit`, `Point`, `Normal`, `Dist`, `Entity`)
	Physics_Overlap_Sphere   = 56, // Sphere overlap query returning count & closest entity
	Physics_Add_Impulse      = 57, // Applies impulse or velocity change to target `Rigidbody`
	Event_On_Trigger         = 58, // Event fired when physics trigger sensor / contact begins on `self` (`Exec`, `Other Entity`)
	CSG_Brush_Stamp          = 59, // Runtime Faker-CSG / Destructible CSG spherical cut/stamp on active scene volumes
	Get_Component            = 60, // Sibling/target component lookup by type name -> `Raw_Ptr`, `Found: bool`
	Print_String             = 61, // Unreal-style timed viewport HUD + log string print
	Make_Vec2                = 62, // Pure inline `[2]f32` constructor (X, Y)
	Make_Vec3                = 63, // Pure inline `[3]f32` constructor (X, Y, Z)
	Make_Vec4                = 64, // Pure inline `[4]f32` constructor (X, Y, Z, W)
	Make_Color               = 65, // Pure inline RGBA color literal/constructor (`[4]f32`)
	Make_Literal             = 66, // Pure inline scalar/string/bool literal constructor (`f32`, `i32`, `bool`, `string`, `u8`)
	Print_String_3D          = 67, // 3D world-space billboard debug print + log
	EQS_Run_Query            = 68, // Async multi-core Environment Query System (Nav2D/Air3D + Physics LoS + Wall Clearance)
	Math_Expr                = 69, // Inline Odin Math Expression node (`x * 2 + sin(t)` -> `result`, exec-less, < 1 ms VM)
	CSG_Bend_Beam            = 70, // Nonlinear cantilevered steel/CSG bend around hinge with optional auto-fracture
	CSG_Dent_Stamp           = 71, // Localized inward plastic/elastic surface dent stamp
	CSG_Slice_Plane          = 72, // Plane slice `.Split_Both` across intersecting CSG / `.fmesh` volumes
	CSG_Paint_Damage_Mat     = 73, // Assigns damage submesh material (slot 1) + strain threshold
	Get_Transform_Axes       = 74, // World Forward (-Z), Right (+X), Up (+Y), and Local Euler Degrees
	Set_Transform_Euler      = 75, // Sets local XYZ Euler rotation in degrees
	Call_Proc                = 79, // Universal Odin / Haati / Plugin / Project procedure call backed by Proc_Catalog
	Make_Array               = 80, // Reusable typed `[]T{...}` literal constructor (scalars, vectors, strings, structs, `hot.Hot_Input_Desc`!)
	Bind_Input_Batch         = 81, // Batch-binds a `[]hot.Hot_Input_Desc` array into the 16-byte hot-input table in 1 pass
	Proc_Return              = 82, // Expandable Procedure Tunnel exit node (`return r0, r1, ...`) supporting pure & exec returning procs!
	Event_On_Hit             = 83, // Solid physics collision event (`Exec`, `Other Entity`, `Point`, `Normal`, `Impulse`)
	Event_On_Overlap_Enter   = 84, // Trigger volume enter event (`Exec`, `Other Entity`)
	Event_On_Overlap_Exit    = 85, // Trigger volume exit event (`Exec`, `Other Entity`)
	Event_On_Gameplay_Event  = 86, // Tag-filtered gameplay event (`Exec`, `Sender`, `Tag`, `Vec`, `Flags`)
	Emit_Gameplay_Event      = 87, // Emits a POD `Hot_Gameplay_Event` onto the double-buffered event bus
	Event_Rig_Eval           = 88, // Native Body Harmonics control rig evaluation event (`Exec`, `Entity`, `Dt`, `Time`)
	Rig_Get_Control          = 89, // Pure read of canonical rig control (`Pos`, `Rot`, `Scalar`) inside `.Anim_Motion`
	Rig_Set_Control          = 90, // Weighted write of canonical rig control (`Target`, `Pos`, `Rot`, `Weight`)
	Rig_Get_Blend_Param      = 91, // Reads named `MotionPlayer` blend parameter with fallback inside `.Anim_Motion`
}

RIG_CONTROL_TARGET_ENUM_VARIANTS :: "Pelvis,Spine,Chest,Head,Look_At,Left_Foot,Right_Foot,Left_Knee_Pole,Right_Knee_Pole,Left_Hand,Right_Hand,Left_Elbow_Pole,Right_Elbow_Pole,Left_Toe,Right_Toe,Residual"

VG_Graph_Domain :: enum u8 {
	Gameplay_Ability = 0, // Gameplay, Abilities, Input & Odin Delegates (`.bodin`)
	Anim_Motion      = 1, // Character Motion & Layered Pose Graph (`.bodin`)
	Particle_VFX     = 2, // Niagara Particle & On-GPU VFX Math Graph (`.bodin`)
	Material_Shader  = 3, // Material Fragment Shader Graph (`.mat` / `.glsl`)
	Audio_SoundScape = 4, // Audio & Procedural SoundScape Graph (`.bodin`)
}

VG_Math_Op :: enum u8 {
	Add      = 0,
	Sub      = 1,
	Mul      = 2,
	Div      = 3,
	Sin_Wave = 4, // `sin(a * TAU) * b`
	Damp     = 5, // exponential damp `a` toward `b`
}

VG_For_Mode :: enum u8 {
	Range_Inclusive = 0, // `for i in first..=last` (legacy default)
	Range_Half_Open = 1, // `for i in first..<last`
	For_In_Value    = 2, // `for elem, i in arr`
	For_In_Ref      = 3, // `for &elem, i in arr` (exposes addressable `◆ Element (^T)`)
	Condition       = 4, // `for cond` (Odin while loop)
}

VG_Array_Op_Mode :: enum u8 {
	Get_Copy    = 0,
	Get_Ref     = 1,
	Set_Elem    = 2,
	Append      = 3,
	Pop         = 4,
	Clear       = 5,
	Len         = 6,
	Swap_Remove = 7,
	Sub_Slice   = 8, // Zero-copy `arr[Start:End]` slice view
}

VG_BitSet_Op_Mode :: enum u8 {
	Set_Flag    = 0,
	Clear_Flag  = 1,
	Toggle_Flag = 2,
	Has_Flag    = 3,
	Is_Empty    = 4,
}

VG_Container_Kind :: enum u8 {
	Single        = 0,
	Fixed_Array   = 1,
	Bounded_Array = 2,
	Slice         = 3,
	Dynamic_Array = 4,
}

VG_Enum_Decl :: struct {
	name:                string,
	backing_type:        string,
	variants:            [dynamic]string,
	variant_values:      [dynamic]string,
	has_bitset:          bool,
	bitset_name:         string,
	bitset_backing_type: string,
	code_authored:       bool `json:"-"`,
	source_line:         int `json:"-"`,
	lifted_hash:         u64 `json:"-"`,
}

VG_Struct_Field :: struct {
	name:           string,
	pin_type:       hot.Hot_Pin_Type,
	container_kind: VG_Container_Kind,
	fixed_len:      i32,
	custom_type:    string,
	default_f32:    f32,
	default_int:    i32,
	default_u64:    u64,
	default_f64:    f64,
	default_bool:   bool,
	default_vec2:   [2]f32,
	default_vec3:   [3]f32,
	default_vec4:   [4]f32,
	is_hidden:      bool,
	is_odin_string: bool,
	is_using:       bool,
}

VG_Struct_Decl :: struct {
	name:                 string,
	using_parent_name:    string,
	using_field_name:     string,
	fields:               [dynamic]VG_Struct_Field,
	code_authored:        bool `json:"-"`,
	source_line:          int `json:"-"`,
	lifted_hash:          u64 `json:"-"`,
	has_rich_odin_syntax: bool `json:"-"`,
}

VG_Bit_Field_Member :: struct {
	name:      string,
	type_name: string,
	bit_width: int,
}

VG_Bit_Field_Decl :: struct {
	name:          string,
	backing_type:  string,
	fields:        [dynamic]VG_Bit_Field_Member,
	code_authored: bool `json:"-"`,
	source_line:   int `json:"-"`,
	lifted_hash:   u64 `json:"-"`,
}

VG_Pin_Def :: struct {
	name:              string,
	pin_type:          hot.Hot_Pin_Type,
	pass_mode:         hot.Hot_Pass_Mode, // `.Copy_Value` (`●`) or `.By_Reference` (`◆ ^T`)
	is_addressable:    bool,              // For output pins: `true` if output carries a mutable lvalue pointer (`^T`)
	is_array:          bool,              // Container pin (`Fixed_Array`, `Bounded_Array`, `Slice`, `Dynamic_Array`)
	container_kind:    VG_Container_Kind,
	custom_type_name:  string,            // Enum / BitSet / Struct type name when applicable
	default_f32:       f32,
	default_int:       i32,
	default_i64:       i64,
	default_u64:       u64,
	default_f64:       f64,
	default_bool:      bool,
	default_vec2:      [2]f32,
	default_vec3:      [3]f32,
	default_vec4:      [4]f32,
	default_str:       string,
	split_expanded:    bool,   // Original pin expanded inline into sub-pins
	split_parent_name: string, // Non-empty on child sub-pins created by splitting `split_parent_name`
	split_field_name:  string, // Component (`x`,`y`,`z`,`w`) or struct field name on split child pins
	enum_variants:     string, // Comma-separated enum variants for catalog enums (e.g. "Pressed,Released,Both")
	bound_expr:        string, // AnimGraph-style inline binding expression (e.g. "st.Color", "self") when unwired
}

VG_Var_Decl :: struct {
	name:              string,
	pin_type:          hot.Hot_Pin_Type,
	is_array:          bool,              // Fixed / Bounded / Slice / Dynamic container flag
	container_kind:    VG_Container_Kind, // `Single`, `Fixed_Array`, `Bounded_Array`, `Slice` (`[]T`), `Dynamic_Array` (`[dynamic]T`)
	array_count:       int,               // `0` -> legacy `[8]T` when Fixed/Bounded; `> 0` -> `[array_count]T`
	array_is_bounded:  bool,              // `true` -> zero-heap C-ABI `struct { data: [Cap]T, count: i32 }`
	custom_type_name:  string,            // Enum / BitSet / Struct type name
	default_f32:       f32,
	default_f32_list:  [dynamic]f32,      // Default element values for Slice / Dynamic / Fixed float arrays
	default_int:       i32,
	default_i64:       i64,
	default_u64:       u64,
	default_f64:       f64,
	default_bool:      bool,
	default_vec2:      [2]f32,
	default_vec3:      [3]f32,
	default_vec4:      [4]f32,
	default_str:       string,
	instance_editable: bool,   // `👁` Exposed per-entity in the Scene Inspector!
	is_using:          bool,   // Preserves `using field: Type` on lifted `State` structs across round-trips
	category:          string, // Optional grouping category in Right Details & Scene Inspector
	tooltip_text:      string, // Designer documentation tooltip
	slider_min:        f32,
	slider_max:        f32,
}

VG_Node :: struct {
	uid:                int,
	kind:               VG_Node_Kind,
	title:              string,
	pos:                [2]f32,
	enabled:            bool,
	owner_proc:               string,               // `""` = EventGraph, `"<proc>"` = owned by Custom_Proc_Entry sub-graph
	proc_use_odin_body:       bool,                 // `Custom_Proc_Entry`: compile/edit body directly as Odin code
	inline_expanded:          bool,                 // Expanded in-place as a Comment-Bubble Compound Frame on canvas
	inline_parent_uid:        int `transient`,      // Non-zero for transient visual nodes lifted inside an inline-expanded bubble
	inline_tether_origin_uid: int `transient`,      // Non-zero when expanded into a free-space pocket with tether wire from origin UID

	// Node-specific configuration
	var_name:           string,               // `Get_Variable` / `Set_Variable`
	var_as_ref:         bool,                 // `Get_Variable`: `true` -> `◆ ^Ref` output, `false` -> `● Copy` output
	math_op:            VG_Math_Op,           // `Math_Float`
	per_object_ts:      bool,                 // `Set_Time_Scale`: `true` = entity hierarchy, `false` = global world
	hot_proc_target:    string,               // `Call_Hot_Proc` / `Call_Proc` / `Odin_Function_Node` / `Custom_Proc_Entry` / fallback target
	call_import_path:   string,               // `Call_Proc`: Odin import path (e.g. "haati:engine/hot_api" or "core:math/linalg")
	call_import_alias:  string,               // `Call_Proc`: qualifier alias in generated Odin (e.g. "hot", "linalg", "math", "" if local)
	odin_body:          string,               // `Odin_Function_Node` / `Custom_Proc_Entry`: scoped Odin body statements!
	is_pure:            bool,                 // `Odin_Function_Node`: true = exec-less Unreal-style Pure Function!
	math_expr:          string,               // `Math_Expr`: inline Odin scalar expression (`x * 2 + sin(t)`)

	// V6 Loop / Switch / Array / Struct / Cast configuration
	for_mode:           VG_For_Mode,
	loop_reverse:       bool,
	sub_op:             int,                  // `VG_Array_Op_Mode` / `VG_BitSet_Op_Mode` / `Switch_Value` case count
	target_var_or_type: string,               // Var name (`Array_Op`/`For_Loop`), Enum name (`Switch`/`BitSet_Op`), or Struct name (`Make`/`Break_Struct`)

	// V3 Input & Odin Delegate configuration
	action_name:       string,               // `Bind_Input_Action` / `Unbind_Input_Action` (e.g. `"Jump"`, `"Interact"`)
	trigger_edge:      hot.Hot_Trigger_Edge, // `.Pressed`, `.Released`, `.Both`
	input_priority:    i32,                  // `input_manager` listener priority (higher runs first)
	consume_input:     bool,                 // When `true`, blocks lower-priority listeners on trigger
	is_look_vector:    bool,                 // `Bind_Input_Vector`: `false` = Move `[2]f32`, `true` = Look `[2]f32`
	debug_key_code:    i32,                  // `Bind_Debug_Key`: `i32(input.Key)` scancode
	delegate_name:     string,               // `Delegate_Bind` / `Delegate_Unbind` / `Delegate_Broadcast`

	// AST Lifter & Doc-Comment metadata (not serialized to .bodin JSON)
	code_authored:         bool `json:"-"`,
	has_rich_odin_syntax:  bool `json:"-"`,
	lifted_no_state_param: bool `json:"-"`,
	lifted_hash:           u64 `json:"-"`,
	lifted_delay_proc:    string `json:"-"`, // Preserves spliced `after_delay_N` proc name across reopen+save while keeping `hot_proc_target == ""`
	doc_comment:          string `json:"-"`,

	inputs:            [dynamic]VG_Pin_Def,
	outputs:           [dynamic]VG_Pin_Def,
}

VG_Wire :: struct {
	from_uid: int,
	from_pin: int,
	to_uid:   int,
	to_pin:   int,
}

VG_Comment_Box :: struct {
	title: string,
	pos:   [2]f32,
	size:  [2]f32,
	color: [4]f32,
}

Visual_Graph :: struct {
	name:                 string,
	domain:               VG_Graph_Domain, // Content filter domain (`Gameplay_Ability`, `Anim_Motion`, `Particle_VFX`, `Material_Shader`)
	package_target:       string,          // defaults to `"haati/hot_scripts"`
	primary_state_name:   string,          // Explicit Odin type name of primary component struct (displayed as `This.<Name>`)
	next_uid:             int,
	code_authored_source: bool `json:"-"`,
	lifted_state_hash:    u64 `json:"-"`,
	using_spaces:   [dynamic]string, // Active `Using / Import` spaces (`"self"`, `"hot"`, `"math"`, `"linalg"`, ...)
	delegates:      [dynamic]string, // User-declared Odin Delegate slots in *My Blueprint*
	enums:          [dynamic]VG_Enum_Decl,
	structs:        [dynamic]VG_Struct_Decl,
	bit_fields:     [dynamic]VG_Bit_Field_Decl,
	variables:      [dynamic]VG_Var_Decl,
	nodes:          [dynamic]VG_Node,
	wires:          [dynamic]VG_Wire,
	comments:       [dynamic]VG_Comment_Box,
	vm_prog:          ^VG_VM_Program `json:"-"`, // Cached <1ms Register Bytecode VM program
	vm_retired_progs: [dynamic]^VG_VM_Program `json:"-"`, // Retired in-flight VM programs awaiting exec_depth == 0
}

// Explicit primary component struct type name (replaces vague `"Self"` across UI & pin bindings).
vg_primary_state_name :: proc(g: ^Visual_Graph) -> string {
	if g != nil && g.primary_state_name != "" do return g.primary_state_name
	return "State"
}

// Exact byte size and alignment of an Odin `bit_field` declaration from its backing type
// (supporting scalar integers AND fixed-array backing types like `[3]u8` or `[2]u16`).
vg_bit_field_size_align :: proc(bf: VG_Bit_Field_Decl) -> (size: int, align: int) {
	bt := strings.trim_space(bf.backing_type)
	if strings.has_prefix(bt, "[") {
		if rb := strings.index_byte(bt, ']'); rb > 1 && rb + 1 < len(bt) {
			if cnt, ok_c := strconv.parse_int(strings.trim_space(bt[1:rb])); ok_c && cnt > 0 {
				elem_t := strings.trim_space(bt[rb + 1:])
				esz := 0
				switch elem_t {
				case "u8", "i8", "byte":                                              esz = 1
				case "u16", "i16", "u16le", "u16be", "i16le", "i16be":                esz = 2
				case "u32", "i32", "u32le", "u32be", "i32le", "i32be":                esz = 4
				case "u64", "i64", "u64le", "u64be", "i64le", "i64be", "uint", "int", "uintptr": esz = 8
				case "u128", "i128", "u128le", "u128be", "i128le", "i128be":          esz = 16
				}
				if esz > 0 {
					return cnt * esz, esz
				}
			}
		}
	}
	switch bt {
	case "u8", "i8", "byte":                                              return 1, 1
	case "u16", "i16", "u16le", "u16be", "i16le", "i16be":                return 2, 2
	case "u32", "i32", "u32le", "u32be", "i32le", "i32be":                return 4, 4
	case "u64", "i64", "u64le", "u64be", "i64le", "i64be", "uint", "int", "uintptr": return 8, 8
	case "u128", "i128", "u128le", "u128be", "i128le", "i128be":          return 16, 16
	}
	tot_bits := 0
	for f in bf.fields do tot_bits += max(f.bit_width, 1)
	bsz := max((tot_bits + 7) / 8, 1)
	al := 1
	for al < bsz && al < 16 do al <<= 1
	return bsz, al
}

vg_bit_field_byte_size :: proc(bf: VG_Bit_Field_Decl) -> int {
	sz, _ := vg_bit_field_size_align(bf)
	return sz
}

vg_bit_field_align :: proc(bf: VG_Bit_Field_Decl) -> int {
	_, al := vg_bit_field_size_align(bf)
	return al
}

// Runtime Blackboard held per entity (or preview session) for Tier-1 & Tier-2 execution.
VG_MAX_VARS :: 128

VG_Timer_Entry :: struct {
	remaining:           f32,
	duration:            f32,
	is_cooldown:         bool,
	last_tick_epoch:     u64,
	last_step_epoch:     u64,
	async_armed:         bool,
	async_completed:     bool,
	async_done_node_uid: int,
	async_done_proc:     string,
	async_done_slot:     i32,
}

VG_Raw_Seq_Entry :: struct {
	data:       rawptr,
	length:     int,
	capacity:   int,
	elem_size:  int,
	elem_align: int,
	owns_alloc: bool,
}

VG_BLOB_CANARY_HEAD :: u64(0xDEAD_4841_4154_0001)
VG_BLOB_CANARY_TAIL :: u64(0xBEEF_4841_4154_0002)
VG_BLOB_TAIL_BYTES  :: 16

VG_Migrated_Field_Meta :: struct {
	name_hash: u64,
	offset:    u32,
	byte_size: u32,
	pin_type:  hot.Hot_Pin_Type,
	type_tag:  u64,
}

VG_State_Blob :: struct {
	layout_hash:   u64,
	payload_size:  int,
	last_seen_gen: int,
	buf:           [dynamic]u8,
	fields:        [dynamic]VG_Migrated_Field_Meta,
}

VG_State_Blob_Snapshot :: struct {
	key:           string,
	layout_hash:   u64,
	payload_size:  int,
	last_seen_gen: int,
	buf:           []u8,
	fields:        []VG_Migrated_Field_Meta,
}

VG_Var_Blob_Snapshot :: struct {
	key: string,
	buf: []u8,
}

VG_Entity_Swap_Checkpoint :: struct {
	valid:            bool,
	entity:           Transform_Handle,
	has_transform:    bool,
	pre_pos:          [3]f32,
	pre_rot:          [4]f32,
	pre_scale:        [3]f32,
	has_runner:       bool,
	pre_state_accum:  f32,
	pre_state_vec:    [3]f32,
	had_entity_state:  bool,
	slots:             [VG_MAX_VARS]hot.Hot_Slot,
	str_heap:          [VG_MAX_VARS][]u8,
	slot_blob_keys:    [VG_MAX_VARS]string,
	slot_blob_offsets: [VG_MAX_VARS]int,
	var_blobs:         []VG_Var_Blob_Snapshot,
	state_blobs:       []VG_State_Blob_Snapshot,
}

VG_Runtime_Blackboard :: struct {
	initialized:             bool,
	slots:                   [VG_MAX_VARS]hot.Hot_Slot,
	str_heap:                [VG_MAX_VARS][dynamic]u8,
	override_cstrs:          [dynamic]cstring,
	interned_cstrs:          map[string]cstring,
	interned_cap_warned:     bool,
	live_pin_blobs:          map[u64][dynamic]u8,
	var_blobs:               map[string][dynamic]u8,
	state_blobs:             map[string]VG_State_Blob,
	var_f32_seqs:            map[string][dynamic]f32,
	var_seqs:                map[string]VG_Raw_Seq_Entry,
	node_timers:             map[u32]VG_Timer_Entry,
	live_pin_values:         map[u64]hot.Hot_Slot,
	loop_indices:            [8]struct{ node_uid: int, cur_idx: i32, elem_ptr: rawptr, elem_pin_type: hot.Hot_Pin_Type, active: bool },
	loop_break_requested:    bool,
	loop_continue_requested: bool,
	loop_fuse_tripped_uid:   int,
	trigger_other_entity:    Transform_Handle,
	hit_point:               [3]f32,
	hit_normal:              [3]f32,
	hit_impulse:             f32,
	last_delegate_sender:    Transform_Handle,
	last_exec_path:          [dynamic]int,
	last_payload_f32:        f32,
	last_payload_v2:         [2]f32,
	last_pressed:            bool,
	last_event_sender:       Transform_Handle,
	last_event_target:       Transform_Handle,
	last_event_tag:          hot.Hot_Gameplay_Tag,
	last_event_vec:          [4]f32,
	last_event_flags:        u32,
	custom_call_args:        [hot.HOT_MAX_ARGS]hot.Hot_Slot,
	custom_call_arg_count:   int,
	custom_return_vals:      [hot.HOT_MAX_ARGS]hot.Hot_Slot,
	custom_return_count:     int,
	custom_returned:         bool,
	last_eqs_best_pos:       [3]f32,
	last_eqs_count:          i32,
	last_eqs_result_ptr:     rawptr,
	last_rig_time:           f32,
}

// =============================================================================
// ECS `@(component)` Visual Script / Blueprint Runner
// =============================================================================

@(component={max=1024, menu="Scripting/Blueprint Script Runner"})
@(typ_guid={guid = "7b84c3d2-51e9-4a8c-94f2-6d1820ab39c4"})
VisualScriptRunner :: struct {
	using base: CompData,
	graph_path:         string,
	compiled_proc_name: string,
	live_preview:       bool,
	param_a:            f32,
	param_b:            f32,
	instance_overrides: string, // Serialized `key=val;key2=val2` overrides for `👁 Instance Editable` vars
	state_accum:        f32 `json:"-" inspect:"-"`,
	state_vec:          [3]f32 `json:"-" inspect:"-"`,
	init_fired:         bool `json:"-" inspect:"-"`,
}

on_destroy_VisualScriptRunner :: proc(r: ^VisualScriptRunner) {
	if r != nil && Handle(r.owner).generation != 0 && ctx_is_live_world() {
		_fire_runner_destroy_event(r)
		visual_script_destroy_entity_state(r.owner)
	}
}

cleanup_VisualScriptRunner :: proc(r: ^VisualScriptRunner) {
	if r.graph_path != ""         do delete(r.graph_path)
	if r.compiled_proc_name != "" do delete(r.compiled_proc_name)
	if r.instance_overrides != "" do delete(r.instance_overrides)
	comp_zero(r)
}

reset_VisualScriptRunner :: proc(r: ^VisualScriptRunner) {
	cleanup_VisualScriptRunner(r)
	r.graph_path         = strings.clone("assets/scripts/hover_oscillator.bodin")
	r.compiled_proc_name = strings.clone("mhgraph_hover_oscillator")
	r.live_preview       = true
	r.param_a            = 0.35
	r.param_b            = 1.75
	r.instance_overrides = ""
	r.state_accum        = 0.0
	r.state_vec          = {0, 0, 0}
	r.init_fired         = false
}

// =============================================================================
// Input Action List & Hot-Swap-Safe Odin Delegate Registry (`0.00 ms` idle)
// =============================================================================

Visual_Script_Trigger_Hit :: struct {
	self_entity:  Transform_Handle,
	other_entity: Transform_Handle,
}

Visual_Script_Hit_Event :: struct {
	a, b:         Transform_Handle,
	point:        [3]f32,
	normal:       [3]f32,
	rel_velocity: [3]f32,
	impulse:      f32,
	penetration:  f32,
	channel_a:    u8,
	channel_b:    u8,
}

Visual_Script_Overlap_Event :: struct {
	trigger: Transform_Handle,
	other:   Transform_Handle,
	entered: bool,
	point:   [3]f32,
	normal:  [3]f32,
}

Visual_Script_Physics_Bridge :: struct {
	raycast_masked:      proc(origin, dir: [3]f32, max_dist: f32, mask: u32, ignore_owner: Transform_Handle) -> (hit: hot.Hot_Raycast_Hit, ok: bool),
	line_of_sight:       proc(from, to: [3]f32, mask: u32, ignore_owner: Transform_Handle) -> bool,
	raycast_all:         proc(origin, dir: [3]f32, max_dist: f32, mask: u32, ignore_owner: Transform_Handle, out: []hot.Hot_Raycast_Hit) -> int,
	sphere_cast:         proc(origin, dir: [3]f32, radius, max_dist: f32, mask: u32, ignore_owner: Transform_Handle) -> (hit: hot.Hot_Raycast_Hit, ok: bool),
	capsule_cast:        proc(p0, p1: [3]f32, radius: f32, dir: [3]f32, max_dist: f32, mask: u32, ignore_owner: Transform_Handle) -> (hit: hot.Hot_Raycast_Hit, ok: bool),
	overlap_sphere:      proc(center: [3]f32, radius: f32, mask: u32, ignore_owner: Transform_Handle) -> (count: i32, closest: Transform_Handle),
	overlap_sphere_all:  proc(center: [3]f32, radius: f32, mask: u32, ignore_owner: Transform_Handle, out: []Transform_Handle) -> int,
	add_impulse:         proc(target: Transform_Handle, impulse: [3]f32, is_velocity_change: bool),
	poll_triggers:       proc(allocator: runtime.Allocator) -> []Visual_Script_Trigger_Hit,
	poll_hits:           proc(allocator: runtime.Allocator) -> []Visual_Script_Hit_Event,
	poll_overlaps:       proc(allocator: runtime.Allocator) -> []Visual_Script_Overlap_Event,
	move_depenetrate:    proc(ignore_owner: Transform_Handle, pos: [3]f32, shape: hot.Move_Shape, mask: u32, iters: i32) -> (resolved_pos: [3]f32, was_penetrating: bool),
	move_probe_surface:  proc(ignore_owner: Transform_Handle, pos: [3]f32, shape: hot.Move_Shape, dir: [3]f32, max_dist, max_slope_deg: f32, mask: u32) -> hot.Surface_Contact,
	move_collide_slide:  proc(ignore_owner: Transform_Handle, pos, vel: [3]f32, shape: hot.Move_Shape, cfg: hot.Slide_Config, dt: f32) -> hot.Slide_Result,
	move_try_step_up:    proc(ignore_owner: Transform_Handle, pos, delta: [3]f32, shape: hot.Move_Shape, max_step, max_slope_deg: f32, mask: u32) -> (new_pos: [3]f32, stepped: bool),
	move_stick_surface:  proc(ignore_owner: Transform_Handle, pos: [3]f32, shape: hot.Move_Shape, snap_dist, max_slope_deg: f32, mask: u32) -> (new_pos: [3]f32, contact: hot.Surface_Contact),
	get_velocity:        proc(target: Transform_Handle) -> (lin_vel, ang_vel: [3]f32, ok: bool),
	set_velocity:        proc(target: Transform_Handle, lin_vel, ang_vel: [3]f32),
	add_force_at_point:  proc(target: Transform_Handle, force, world_point: [3]f32, dt: f32),
	add_torque:          proc(target: Transform_Handle, torque: [3]f32, dt: f32),
	sample_gravity:      proc(world_pos: [3]f32) -> (gravity: [3]f32, overridden: bool),
	set_axis_locks:      proc(target: Transform_Handle, lock_bits: u8),
	get_axis_locks:      proc(target: Transform_Handle) -> u8,
}

Visual_Script_Debug_Draw_Bridge :: struct {
	draw_line:    proc(a, b: [3]f32, color: [4]f32, duration: f32),
	draw_ray:     proc(origin, dir: [3]f32, length: f32, color: [4]f32, duration: f32),
	draw_sphere:  proc(center: [3]f32, radius: f32, color: [4]f32, duration: f32),
	draw_box:     proc(center, size: [3]f32, color: [4]f32, duration: f32),
	draw_capsule: proc(a, b: [3]f32, radius: f32, color: [4]f32, duration: f32),
}

Visual_Script_Audio_Bridge :: struct {
	bus_send:            proc(bus_name: string, volume, cutoff_hz: f32),
	play_spatial_3d:     proc(self: Transform_Handle, cue_name: string, pos: [3]f32, volume, pitch: f32),
	play_2d:             proc(cue_name: string, volume, pitch: f32, bus_name: string, loop: bool) -> u32,
	play_3d_handle:      proc(cue_name: string, pos: [3]f32, volume, pitch: f32, bus_name: string, loop: bool) -> u32,
	stop_voice:          proc(voice_id: u32, fade_ms: i32),
	pause_voice:         proc(voice_id: u32, paused: bool),
	set_voice_pos:       proc(voice_id: u32, pos: [3]f32),
	set_voice_vol_pitch: proc(voice_id: u32, volume, pitch: f32),
	is_voice_playing:    proc(voice_id: u32) -> bool,
}

Visual_Script_Anim_Bridge :: struct {
	set_ik_target:   proc(target: Transform_Handle, effector_name: string, effector_pos: [3]f32, weight: f32),
	play:            proc(target: Transform_Handle, clip_or_state: string, fade_sec: f32, layer: i32) -> bool,
	stop:            proc(target: Transform_Handle, layer: i32),
	set_speed:       proc(target: Transform_Handle, speed: f32),
	set_blend_param: proc(target: Transform_Handle, entry_name: string, value: f32) -> bool,
	is_playing:      proc(target: Transform_Handle) -> bool,
	get_time:        proc(target: Transform_Handle) -> f32,
	play_sequence:   proc(target: Transform_Handle) -> bool,
	stop_sequence:   proc(target: Transform_Handle),
}

Visual_Script_UI_Bridge :: struct {
	set_text:        proc(target: Transform_Handle, text: string),
	set_color:       proc(target: Transform_Handle, rgba: [4]f32),
	set_fill:        proc(target: Transform_Handle, amount: f32),
	bind_on_click:   proc(target: Transform_Handle, target_proc: string),
	unbind_on_click: proc(target: Transform_Handle),
}

Visual_Script_CSG_Bridge :: struct {
	brush_stamp:          proc(world_pos: [3]f32, radius, impulse: f32, cut_mat_str: string) -> i32,
	bend_beam:            proc(world_pos, hit_dir, beam_axis: [3]f32, radius, angle_rad, auto_fracture_rad: f32) -> (i32, bool),
	dent_stamp:           proc(world_pos, normal: [3]f32, radius, depth: f32) -> i32,
	slice_plane:          proc(world_pos, plane_normal: [3]f32, split_gap: f32, cut_mat_str: string) -> i32,
	paint_damage_mat:     proc(target: Transform_Handle, mat_str: string, strain_threshold: f32) -> bool,
	mesh_stamp:           proc(target: Transform_Handle, shape_u8: u8, world_pos: [3]f32, world_rot: [4]f32, size: [3]f32, quality: u8, cut_mat_str: string) -> i32,
	mesh_stamp_impact:    proc(target: Transform_Handle, hit_pos, hit_normal: [3]f32, impulse, radius: f32, quality: u8, cut_mat_str: string) -> i32,
	stamp_entity:         proc(target: Transform_Handle, world_pos: [3]f32, radius, impulse: f32, cut_mat_str: string) -> i32,
	slice_entity:         proc(target: Transform_Handle, world_pos, plane_normal: [3]f32, split_gap: f32, cut_mat_str: string) -> i32,
}

@(private = "package") _vs_physics_bridge:    Visual_Script_Physics_Bridge
@(private = "package") _vs_audio_bridge:      Visual_Script_Audio_Bridge
@(private = "package") _vs_anim_bridge:       Visual_Script_Anim_Bridge
@(private = "package") _vs_ui_bridge:         Visual_Script_UI_Bridge
@(private = "package") _vs_csg_bridge:        Visual_Script_CSG_Bridge
@(private = "package") _vs_debug_draw_bridge: Visual_Script_Debug_Draw_Bridge

visual_script_install_physics_bridge    :: proc(b: Visual_Script_Physics_Bridge)    { _vs_physics_bridge = b }
visual_script_install_audio_bridge      :: proc(b: Visual_Script_Audio_Bridge)      { _vs_audio_bridge = b }
visual_script_install_csg_bridge        :: proc(b: Visual_Script_CSG_Bridge)        { _vs_csg_bridge = b }
visual_script_install_debug_draw_bridge :: proc(b: Visual_Script_Debug_Draw_Bridge) { _vs_debug_draw_bridge = b }

// Additive merge so `animation`, `control_rig`, and `sequencer` each install their slice without overwriting each other!
visual_script_install_anim_bridge :: proc(b: Visual_Script_Anim_Bridge) {
	if b.set_ik_target   != nil do _vs_anim_bridge.set_ik_target   = b.set_ik_target
	if b.play            != nil do _vs_anim_bridge.play            = b.play
	if b.stop            != nil do _vs_anim_bridge.stop            = b.stop
	if b.set_speed       != nil do _vs_anim_bridge.set_speed       = b.set_speed
	if b.set_blend_param != nil do _vs_anim_bridge.set_blend_param = b.set_blend_param
	if b.is_playing      != nil do _vs_anim_bridge.is_playing      = b.is_playing
	if b.get_time        != nil do _vs_anim_bridge.get_time        = b.get_time
	if b.play_sequence   != nil do _vs_anim_bridge.play_sequence   = b.play_sequence
	if b.stop_sequence   != nil do _vs_anim_bridge.stop_sequence   = b.stop_sequence
}

// Additive merge so `mhgui` and `text` each install their UI callbacks cleanly!
visual_script_install_ui_bridge :: proc(b: Visual_Script_UI_Bridge) {
	if b.set_text        != nil do _vs_ui_bridge.set_text        = b.set_text
	if b.set_color       != nil do _vs_ui_bridge.set_color       = b.set_color
	if b.set_fill        != nil do _vs_ui_bridge.set_fill        = b.set_fill
	if b.bind_on_click   != nil do _vs_ui_bridge.bind_on_click   = b.bind_on_click
	if b.unbind_on_click != nil do _vs_ui_bridge.unbind_on_click = b.unbind_on_click
}

// Returns live action names directly from the L2 pure-Odin Input Action registry (zero bridge needed!).
visual_script_list_input_actions :: proc(allocator := context.temp_allocator) -> []string {
	names := input_action_list_names(allocator)
	if len(names) > 0 do return names
	fallback := [?]string{"Jump", "Sprint", "Crouch", "Interact", "Primary_Action", "Secondary_Action", "Ability_Q", "Ability_E", "Reload"}
	out := make([]string, len(fallback), allocator)
	for s, i in fallback do out[i] = strings.clone(s, allocator)
	return out
}

@(private = "package")
_VS_Debug_Key_Binding :: struct {
	token_id:    u32,
	entity:      Transform_Handle,
	key_code:    int,
	trigger:     hot.Hot_Trigger_Edge,
	target_proc: string,
	proc_slot:   i32,
	node_uid:    int,
}

@(private = "package")
_VS_Custom_Delegate_Listener :: struct {
	listener_entity: Transform_Handle, // `{}` = emitter itself (backward-compatible default)
	target_proc:     string,
	proc_slot:       i32,
	node_uid:        int,
}

@(private = "package")
_VS_Entity_State :: struct {
	entity:           Transform_Handle,
	bb:               VG_Runtime_Blackboard,
	graph_path_bound: string,
	custom_delegates: map[string][dynamic]_VS_Custom_Delegate_Listener,
	on_hit_proc:      string,
	on_hit_slot:      i32,
	on_overlap_proc:  string,
	on_overlap_slot:  i32,
	exec_depth:       i32,
	pending_free:     bool,
}

@(private = "package")
_VS_Runtime_State :: struct {
	initialized:         bool,
	next_token_id:       u32,
	tick_epoch:          u64,
	inside_runners_tick: bool,
	debug_bindings:      [dynamic]_VS_Debug_Key_Binding,
	entities:            map[u64]^_VS_Entity_State,
	disk_graphs:         map[string]^Visual_Graph,
	last_dt:             f32,
}

@(private = "package")
_vs_rt: _VS_Runtime_State

// Optional editor live-graph hooks so unsaved changes in Blueprint Studio evaluate in 0.00 ms!
Visual_Script_Live_Hook_Fn                :: #type proc(graph_path: string, tH: Transform_Handle, dt: f32, r: ^VisualScriptRunner) -> bool
Visual_Script_Live_Callback_Hook_Fn       :: #type proc(tH: Transform_Handle, node_uid: int, proc_name: string, dt: f32, payload_f32: f32, payload_v2: [2]f32, pressed: bool) -> bool
Visual_Script_Live_Gameplay_Event_Hook_Fn :: #type proc(tH: Transform_Handle, proc_name: string, dt: f32, ev: hot.Hot_Gameplay_Event) -> bool

visual_script_live_editor_hook:         Visual_Script_Live_Hook_Fn
visual_script_live_callback_hook:       Visual_Script_Live_Callback_Hook_Fn
visual_script_live_gameplay_event_hook: Visual_Script_Live_Gameplay_Event_Hook_Fn

@(private = "package")
_entity_key :: #force_inline proc(tH: Transform_Handle) -> u64 {
	h := Handle(tH)
	return (u64(h.generation) << 32) | u64(h.index)
}

@(private = "package")
_vs_rt_alloc :: #force_inline proc() -> runtime.Allocator {
	return runtime.default_allocator()
}

@(private = "package")
_ensure_vs_rt :: proc() {
	if _vs_rt.initialized do return
	alloc := _vs_rt_alloc()
	_vs_rt.initialized     = true
	_vs_rt.next_token_id   = 1
	_vs_rt.last_dt         = 1.0 / 60.0
	_vs_rt.debug_bindings  = make([dynamic]_VS_Debug_Key_Binding, 0, 16, alloc)
	_vs_rt.entities        = make(map[u64]^_VS_Entity_State, 32, alloc)
	_vs_rt.disk_graphs     = make(map[string]^Visual_Graph, 16, alloc)
}

// Canonicalizes any Blueprint `.bodin` / `.odin` path (relative or absolute, active project or engine root)
// to one lowercase, slash-normalized, extensionless key shared by the disk graph cache and live-override set.
@(private = "package")
_vg_canonical_graph_cache_key :: proc(path: string, allocator := context.temp_allocator) -> string {
	trimmed := strings.trim_space(path)
	if trimmed == "" do return ""
	cleaned, _ := filepath.clean(trimmed, context.temp_allocator)
	norm, _ := strings.replace_all(cleaned, "\\", "/", context.temp_allocator)
	low := strings.to_lower(norm, context.temp_allocator)

	// Strip active project root, repo/haati root, or repo root so abs and project-relative keys always collide.
	roots: [3]string
	root_n := 0
	if pr := active_project_root(); pr != "" {
		roots[root_n] = pr
		root_n += 1
	}
	if rr := resolve_repo_root(context.temp_allocator); rr != "" {
		if hh, jerr := filepath.join({rr, "haati"}, context.temp_allocator); jerr == nil {
			roots[root_n] = hh
			root_n += 1
		}
		roots[root_n] = rr
		root_n += 1
	}
	for ri in 0 ..< root_n {
		rc, _ := filepath.clean(roots[ri], context.temp_allocator)
		rn, _ := strings.replace_all(rc, "\\", "/", context.temp_allocator)
		rl := strings.trim_right(strings.to_lower(rn, context.temp_allocator), "/")
		if rl != "" && strings.has_prefix(low, rl) && len(low) > len(rl) && low[len(rl)] == '/' {
			low = low[len(rl) + 1:]
			break
		}
	}
	for strings.has_prefix(low, "./") {
		low = low[2:]
	}
	low = strings.trim_left(low, "/")
	if strings.has_prefix(low, "haati/") {
		low = low[len("haati/"):]
	}
	if strings.has_suffix(low, ".bodin") {
		low = low[:len(low) - 6]
	} else if strings.has_suffix(low, ".odin") {
		low = low[:len(low) - 5]
	}
	return strings.clone(low, allocator)
}

@(private = "package")
_get_or_load_disk_graph :: proc(rel_or_abs: string) -> ^Visual_Graph {
	if rel_or_abs == "" do return nil
	_ensure_vs_rt()
	cache_key := _vg_canonical_graph_cache_key(rel_or_abs, context.temp_allocator)
	if cache_key == "" do return nil
	if g, ok := _vs_rt.disk_graphs[cache_key]; ok {
		return g
	}
	abs_p := rel_or_abs
	if !vfs_has_file(rel_or_abs) && !filepath.is_abs(abs_p) {
		if vfs_exists(rel_or_abs) {
			abs_p = rel_or_abs
			if os.exists(rel_or_abs) {
				abs_p, _ = filepath.abs(rel_or_abs, context.temp_allocator)
			}
		} else if proj_dir := active_project_root(); proj_dir != "" {
			proj_cand, _ := filepath.join({proj_dir, rel_or_abs}, context.temp_allocator)
			if vfs_exists(proj_cand) do abs_p = proj_cand
		}
		if !vfs_exists(abs_p) {
			root := resolve_repo_root(context.temp_allocator)
			abs_p, _ = filepath.join({root, rel_or_abs}, context.temp_allocator)
			if !vfs_exists(abs_p) {
				alt_moon, _ := filepath.join({root, "haati", rel_or_abs}, context.temp_allocator)
				if vfs_exists(alt_moon) do abs_p = alt_moon
			}
		}
	}
	alloc := _vs_rt_alloc()
	if !vfs_exists(abs_p) {
		_vs_rt.disk_graphs[strings.clone(cache_key, alloc)] = nil
		return nil
	}

	g := new(Visual_Graph, alloc)
	prev_a := context.allocator
	context.allocator = alloc
	loaded := vg_load_from_file(g, abs_p)
	context.allocator = prev_a
	if !loaded {
		free(g, alloc)
		_vs_rt.disk_graphs[strings.clone(cache_key, alloc)] = nil
		return nil
	}
	_vs_rt.disk_graphs[strings.clone(cache_key, alloc)] = g
	return g
}

// Returns the cached `Visual_Graph` for `rel_or_abs` (loading once from disk if needed).
visual_script_get_cached_graph :: proc(rel_or_abs: string) -> ^Visual_Graph {
	return _get_or_load_disk_graph(rel_or_abs)
}

// Invalidates the cached disk `.mhgraph` after saving/baking in the Blueprint Studio!
visual_script_invalidate_cached_graph :: proc(graph_path: string = "") {
	if !_vs_rt.initialized do return
	alloc := _vs_rt_alloc()
	prev_a := context.allocator
	context.allocator = alloc
	defer context.allocator = prev_a
	if graph_path == "" {
		for k, g in _vs_rt.disk_graphs {
			delete(k, alloc)
			if g != nil {
				vg_destroy_graph(g)
				free(g, alloc)
			}
		}
		clear(&_vs_rt.disk_graphs)
		return
	}
	cache_key := _vg_canonical_graph_cache_key(graph_path, context.temp_allocator)
	if cache_key == "" do return
	if g, ok := _vs_rt.disk_graphs[cache_key]; ok {
		old_k, _ := delete_key(&_vs_rt.disk_graphs, cache_key)
		if old_k != "" do delete(old_k, alloc)
		if g != nil {
			vg_destroy_graph(g)
			free(g, alloc)
		}
	}
}

// Parses `instance_overrides` (`"speed=12.5;is_boss=true;offset=1,2,3"`) onto a Blackboard!
_is_unescaped_at :: proc(s: string, idx: int) -> bool {
	bs := 0
	for j := idx - 1; j >= 0 && s[j] == '\\'; j -= 1 {
		bs += 1
	}
	return (bs & 1) == 0
}

_split_unescaped_semicolons :: proc(s: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 8, allocator)
	start := 0
	for i := 0; i < len(s); i += 1 {
		if s[i] == ';' && _is_unescaped_at(s, i) {
			append(&out, s[start:i])
			start = i + 1
		}
	}
	append(&out, s[start:])
	return out[:]
}

_index_unescaped_byte :: proc(s: string, needle: u8) -> int {
	for i := 0; i < len(s); i += 1 {
		if s[i] == needle && _is_unescaped_at(s, i) {
			return i
		}
	}
	return -1
}

// Escapes `\`, `;`, and `=` in `instance_overrides` names/values so literal delimiters round-trip safely.
vg_escape_override_token :: proc(s: string, allocator := context.temp_allocator) -> string {
	if !strings.contains_any(s, "\\;=") {
		return strings.clone(s, allocator)
	}
	sb := strings.builder_make(0, len(s) + 8, allocator)
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c == '\\' || c == ';' || c == '=' {
			strings.write_byte(&sb, '\\')
		}
		strings.write_byte(&sb, c)
	}
	return strings.to_string(sb)
}

// Decodes `\\`, `\;`, and `\=` escapes while keeping legacy unescaped backslashes intact.
vg_unescape_override_token :: proc(s: string, allocator := context.temp_allocator) -> string {
	if strings.index_byte(s, '\\') < 0 {
		return strings.clone(s, allocator)
	}
	sb := strings.builder_make(0, len(s), allocator)
	for i := 0; i < len(s); i += 1 {
		if s[i] == '\\' && i + 1 < len(s) {
			nxt := s[i + 1]
			if nxt == '\\' || nxt == ';' || nxt == '=' {
				strings.write_byte(&sb, nxt)
				i += 1
				continue
			}
		}
		strings.write_byte(&sb, s[i])
	}
	return strings.to_string(sb)
}

@(private = "package")
_bb_write_string_slot :: proc(bb: ^VG_Runtime_Blackboard, vi: int, s: string) {
	if bb == nil || vi < 0 || vi >= VG_MAX_VARS do return
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	needed := len(s) + 1
	if bb.str_heap[vi] == nil {
		bb.str_heap[vi] = make([dynamic]u8, needed)
	} else {
		resize(&bb.str_heap[vi], needed)
	}
	if len(s) > 0 do copy(bb.str_heap[vi][:len(s)], s)
	bb.str_heap[vi][len(s)] = 0
	cs := cstring(&bb.str_heap[vi][0])
	bb.slots[vi].val_cstr   = cs
	bb.slots[vi].str_inline = false
	bb.slots[vi].str_ptr    = len(s) > 0 ? raw_data(bb.str_heap[vi][:]) : nil
	bb.slots[vi].str_len    = i32(len(s))
}

@(private = "package")
_bb_sync_ref_string_slots_after_call :: proc(bb: ^VG_Runtime_Blackboard, frame: ^hot.Hot_Call_Frame) {
	if bb == nil || frame == nil do return
	n := clamp(int(frame.input_count), 0, len(frame.inputs))
	base := uintptr(&bb.slots[0])
	end  := base + uintptr(VG_MAX_VARS * size_of(hot.Hot_Slot))
	for i in 0 ..< n {
		inp := &frame.inputs[i]
		if inp.pass_mode != .By_Reference || inp.ref_ptr == nil do continue
		if inp.pin_type != .String && inp.pin_type != .Asset do continue
		du := uintptr(inp.ref_ptr)
		if du < base || du >= end do continue
		vi := int((du - base) / uintptr(size_of(hot.Hot_Slot)))
		if rawptr(&bb.slots[vi].val_cstr) != inp.ref_ptr do continue
		cs := bb.slots[vi].val_cstr
		s := cs != nil ? string(cs) : ""
		cur_heap := len(bb.str_heap[vi]) > 0 ? rawptr(&bb.str_heap[vi][0]) : nil
		want_ptr := len(s) > 0 ? raw_data(bb.str_heap[vi][:]) : nil
		if cur_heap == nil || rawptr(cs) != cur_heap || int(bb.slots[vi].str_len) != len(s) || bb.slots[vi].str_ptr != want_ptr || bb.slots[vi].str_inline {
			_bb_write_string_slot(bb, vi, s)
		}
	}
}

@(private = "file")
_parse_tag_override :: proc(vval: string) -> Gameplay_Tag {
	t := strings.trim_space(vval)
	if t == "" || t == "None" || t == "0" do return GAMEPLAY_TAG_NONE
	if uv, ok := strconv.parse_u64(t); ok {
		return Gameplay_Tag(u32(uv))
	}
	return gameplay_tag_make(t)
}

@(private = "file")
_vg_read_bitfield_bits :: proc(payload: []u8, bit_offset, bit_width: int) -> (val: u64, ok: bool) {
	if bit_offset < 0 || bit_width <= 0 || bit_width > 64 do return 0, false
	if bit_offset + bit_width > len(payload) * 8 do return 0, false
	acc: u64 = 0
	for bi in 0 ..< bit_width {
		abs_b := bit_offset + bi
		if ((payload[abs_b / 8] >> uint(abs_b % 8)) & 1) != 0 {
			acc |= u64(1) << uint(bi)
		}
	}
	return acc, true
}

@(private = "file")
_vg_write_bitfield_bits :: proc(payload: []u8, bit_offset, bit_width: int, val: u64) -> bool {
	if bit_offset < 0 || bit_width <= 0 || bit_width > 64 do return false
	if bit_offset + bit_width > len(payload) * 8 do return false
	for bi in 0 ..< bit_width {
		abs_b := bit_offset + bi
		byte_i := abs_b / 8
		mask := u8(1) << uint(abs_b % 8)
		if ((val >> uint(bi)) & 1) != 0 {
			payload[byte_i] |= mask
		} else {
			payload[byte_i] &~= mask
		}
	}
	return true
}

@(private = "file")
_vg_sign_extend_bits :: #force_inline proc "contextless" (raw_bits: u64, bit_width: int) -> i64 {
	if bit_width > 0 && bit_width < 64 && (raw_bits & (u64(1) << uint(bit_width - 1))) != 0 {
		return transmute(i64)(raw_bits | (~u64(0) << uint(bit_width)))
	}
	return transmute(i64)raw_bits
}

// Safely reads a single scalar or bit-field member from a struct/bit_field blob
// into a `hot.Hot_Slot` (plus optional string preview). Strictly rejects
// container fields, respects `bit_width`/`bit_offset`, converts `[3]u8` RGB
// colors, and validates exact `f.size` before every typed dereference.
vg_read_struct_field_slot :: proc(blob: []u8, f: VG_Struct_Field_Layout) -> (slot: hot.Hot_Slot, init_str: string) {
	slot = hot.Hot_Slot{pin_type = f.pin_type, pass_mode = .Copy_Value}
	if f.container_kind != .Single do return slot, ""
	if f.bit_width > 0 {
		raw_bits, ok := _vg_read_bitfield_bits(blob, f.bit_offset, f.bit_width)
		if !ok do return slot, ""
		#partial switch f.pin_type {
		case .Bool:
			slot.val_bool = raw_bits != 0
		case .Int:
			sv := _vg_sign_extend_bits(raw_bits, f.bit_width)
			slot.val_int = i32(sv)
			slot.val_i64 = sv
		case .Int64:
			sv := _vg_sign_extend_bits(raw_bits, f.bit_width)
			slot.val_i64 = sv
			slot.val_int = i32(sv)
		case .I8:
			sv := _vg_sign_extend_bits(raw_bits, f.bit_width)
			slot.val_i8  = i8(sv)
			slot.val_int = i32(sv)
		case .I16:
			sv := _vg_sign_extend_bits(raw_bits, f.bit_width)
			slot.val_i16 = i16(sv)
			slot.val_int = i32(sv)
		case .U8, .Enum_U8, .BitSet_U8:
			slot.val_u8  = u8(raw_bits)
			slot.val_u64 = raw_bits
			slot.val_int = i32(raw_bits)
		case .U16:
			slot.val_u16 = u16(raw_bits)
			slot.val_u64 = raw_bits
			slot.val_int = i32(raw_bits)
		case .U32, .Gameplay_Tag:
			slot.val_u32 = u32(raw_bits)
			slot.val_u64 = raw_bits
		case .U64:
			slot.val_u64 = raw_bits
		}
		return slot, ""
	}
	if f.offset < 0 || f.size <= 0 || f.offset + f.size > len(blob) do return slot, ""
	src := rawptr(&blob[f.offset])
	#partial switch f.pin_type {
	case .Bool:
		switch f.size {
		case 1: slot.val_bool = (cast(^bool)src)^
		case 2: slot.val_bool = bool((cast(^b16)src)^)
		case 4: slot.val_bool = bool((cast(^b32)src)^)
		case 8: slot.val_bool = bool((cast(^b64)src)^)
		}
	case .Float:
		if f.size == 4 {
			slot.val_f32 = (cast(^f32)src)^
		} else if f.size == 8 {
			slot.val_f32 = f32((cast(^f64)src)^)
		}
	case .F64:
		if f.size == 8 {
			slot.val_f64 = (cast(^f64)src)^
		} else if f.size == 4 {
			slot.val_f64 = f64((cast(^f32)src)^)
		}
	case .Int:
		switch f.size {
		case 1: slot.val_int = i32((cast(^i8)src)^)
		case 2: slot.val_int = i32((cast(^i16)src)^)
		case 4: slot.val_int = (cast(^i32)src)^
		case 8:
			sv := (cast(^i64)src)^
			slot.val_int = i32(sv)
			slot.val_i64 = sv
		}
	case .Int64:
		if f.size == 8 {
			slot.val_i64 = (cast(^i64)src)^
		} else if f.size == 4 {
			slot.val_i64 = i64((cast(^i32)src)^)
		}
	case .U8:
		if f.size == 1 {
			slot.val_u8  = (cast(^u8)src)^
			slot.val_u64 = u64(slot.val_u8)
			slot.val_int = i32(slot.val_u8)
		}
	case .Enum_U8, .BitSet_U8:
		v: u64 = 0
		switch f.size {
		case 1: v = u64((cast(^u8)src)^)
		case 2: v = u64((cast(^u16)src)^)
		case 4: v = u64((cast(^u32)src)^)
		case 8: v = (cast(^u64)src)^
		case:   return slot, ""
		}
		slot.val_u8  = u8(v)
		slot.val_u64 = v
		slot.val_int = i32(v)
	case .I8:
		if f.size == 1 {
			slot.val_i8  = (cast(^i8)src)^
			slot.val_int = i32(slot.val_i8)
		}
	case .U16:
		if f.size == 2 {
			slot.val_u16 = (cast(^u16)src)^
			slot.val_u64 = u64(slot.val_u16)
			slot.val_int = i32(slot.val_u16)
		}
	case .I16:
		if f.size == 2 {
			slot.val_i16 = (cast(^i16)src)^
			slot.val_int = i32(slot.val_i16)
		}
	case .U32, .Gameplay_Tag:
		if f.size == 4 {
			slot.val_u32 = (cast(^u32)src)^
			slot.val_u64 = u64(slot.val_u32)
		}
	case .U64:
		if f.size == 8 {
			slot.val_u64 = (cast(^u64)src)^
		}
	case .Vec2:
		if f.size == 8 {
			slot.val_vec2 = (cast(^[2]f32)src)^
		} else if f.size == 16 {
			v := (cast(^[2]f64)src)^
			slot.val_vec2 = {f32(v.x), f32(v.y)}
		}
	case .Vec3:
		if f.size == 12 {
			slot.val_vec3 = (cast(^[3]f32)src)^
		} else if f.size == 3 {
			slot.val_vec3 = vg_rgb_u8_to_vec3((cast(^[3]u8)src)^)
		} else if f.size == 24 {
			v := (cast(^[3]f64)src)^
			slot.val_vec3 = {f32(v.x), f32(v.y), f32(v.z)}
		}
	case .Vec4:
		if f.size == 16 {
			slot.val_vec4 = (cast(^[4]f32)src)^
		} else if f.size == 4 {
			c := (cast(^[4]u8)src)^
			slot.val_vec4 = {f32(c[0]) / 255.0, f32(c[1]) / 255.0, f32(c[2]) / 255.0, f32(c[3]) / 255.0}
		} else if f.size == 32 {
			v := (cast(^[4]f64)src)^
			slot.val_vec4 = {f32(v.x), f32(v.y), f32(v.z), f32(v.w)}
		}
	case .Quat:
		if f.size == 16 {
			slot.val_quat = (cast(^[4]f32)src)^
			slot.val_vec4 = slot.val_quat
		}
	case .String, .Asset:
		if f.size == 16 {
			init_str = (cast(^string)src)^
		} else if f.size == 8 {
			cs := (cast(^cstring)src)^
			if cs != nil do init_str = string(cs)
		}
	}
	return slot, init_str
}

@(private = "file")
_apply_struct_field_override :: proc(g: ^Visual_Graph, bb: ^VG_Runtime_Blackboard, root_var, field_name, vval: string) {
	vi := vg_find_var_index(g, root_var)
	if vi < 0 || vi >= VG_MAX_VARS do return
	vd := g.variables[vi]
	if vd.pin_type != .Struct_Val || vd.custom_type_name == "" do return
	fl, total_sz, _ := vg_struct_layout(g, vd.custom_type_name, context.temp_allocator)
	if total_sz <= 0 do return
	payload := _vg_ensure_canary_blob_bb(bb, root_var, total_sz)
	if len(payload) < total_sz do return

	for f in fl {
		if f.name != field_name do continue
		if f.container_kind != .Single do break
		if f.bit_width > 0 {
			raw_bits: u64 = 0
			parsed := false
			#partial switch f.pin_type {
			case .Bool:
				raw_bits = (vval == "true" || vval == "1") ? 1 : 0
				parsed = true
			case .Int, .Int64, .I8, .I16:
				if iv, ok := strconv.parse_i64(vval); ok {
					raw_bits = transmute(u64)iv
					parsed = true
				}
			case .U8, .U16, .U32, .U64:
				if uv, ok := strconv.parse_u64(vval); ok {
					raw_bits = uv
					parsed = true
				}
			case .Enum_U8, .BitSet_U8:
				if iv, ok_i := strconv.parse_i64(vval); ok_i {
					raw_bits = transmute(u64)iv
					parsed = true
				} else if uv, ok_u := strconv.parse_u64(vval); ok_u {
					raw_bits = uv
					parsed = true
				}
			case .Gameplay_Tag:
				raw_bits = u64(_parse_tag_override(vval))
				parsed = true
			}
			if parsed {
				_vg_write_bitfield_bits(payload, f.bit_offset, f.bit_width, raw_bits)
			}
			if total_sz <= hot.HOT_MAX_STRUCT_BYTES {
				copy(bb.slots[vi].val_bytes[:total_sz], payload[:total_sz])
				bb.slots[vi].val_byte_len = u8(total_sz)
			}
			bb.slots[vi].byte_size = u32(total_sz)
			break
		}
		if f.offset < 0 || f.size <= 0 || f.offset + f.size > len(payload) do break
		dst := rawptr(&payload[f.offset])
		#partial switch f.pin_type {
		case .Float:
			if v, ok := strconv.parse_f32(vval); ok {
				if f.size == 4 do (cast(^f32)dst)^ = v
				else if f.size == 8 do (cast(^f64)dst)^ = f64(v)
			}
		case .F64:
			if v, ok := strconv.parse_f64(vval); ok {
				if f.size == 8 do (cast(^f64)dst)^ = v
				else if f.size == 4 do (cast(^f32)dst)^ = f32(v)
			}
		case .Int:
			if v, ok := strconv.parse_i64(vval); ok {
				switch f.size {
				case 1: (cast(^i8)dst)^  = i8(clamp(v, -128, 127))
				case 2: (cast(^i16)dst)^ = i16(clamp(v, -32768, 32767))
				case 4: (cast(^i32)dst)^ = i32(v)
				case 8: (cast(^i64)dst)^ = v
				}
			}
		case .Int64:
			if v, ok := strconv.parse_i64(vval); ok {
				if f.size == 8 do (cast(^i64)dst)^ = v
				else if f.size == 4 do (cast(^i32)dst)^ = i32(v)
			}
		case .U8:
			if f.size == 1 {
				if v, ok := strconv.parse_u64(vval); ok do (cast(^u8)dst)^ = u8(clamp(v, 0, 255))
			}
		case .Enum_U8, .BitSet_U8:
			raw_v: u64 = 0
			parsed_eb := false
			if iv, ok_i := strconv.parse_i64(vval); ok_i {
				raw_v = transmute(u64)iv
				parsed_eb = true
			} else if uv, ok_u := strconv.parse_u64(vval); ok_u {
				raw_v = uv
				parsed_eb = true
			}
			if parsed_eb {
				switch f.size {
				case 1: (cast(^u8)dst)^  = u8(raw_v)
				case 2: (cast(^u16)dst)^ = u16(raw_v)
				case 4: (cast(^u32)dst)^ = u32(raw_v)
				case 8: (cast(^u64)dst)^ = raw_v
				}
			}
		case .I8:
			if f.size == 1 {
				if v, ok := strconv.parse_i64(vval); ok do (cast(^i8)dst)^ = i8(clamp(v, -128, 127))
			}
		case .U16:
			if f.size == 2 {
				if v, ok := strconv.parse_u64(vval); ok do (cast(^u16)dst)^ = u16(clamp(v, 0, 65535))
			}
		case .I16:
			if f.size == 2 {
				if v, ok := strconv.parse_i64(vval); ok do (cast(^i16)dst)^ = i16(clamp(v, -32768, 32767))
			}
		case .U32:
			if f.size == 4 {
				if v, ok := strconv.parse_u64(vval); ok do (cast(^u32)dst)^ = u32(v)
			}
		case .U64:
			if f.size == 8 {
				if v, ok := strconv.parse_u64(vval); ok do (cast(^u64)dst)^ = v
			}
		case .Gameplay_Tag:
			if f.size == 4 {
				(cast(^u32)dst)^ = u32(_parse_tag_override(vval))
			}
		case .Bool:
			bv := (vval == "true" || vval == "1")
			switch f.size {
			case 1: (cast(^bool)dst)^ = bv
			case 2: (cast(^b16)dst)^  = b16(bv)
			case 4: (cast(^b32)dst)^  = b32(bv)
			case 8: (cast(^b64)dst)^  = b64(bv)
			}
		case .Vec2:
			parts := strings.split(vval, ",", context.temp_allocator)
			if len(parts) == 2 {
				x, xok := strconv.parse_f32(strings.trim_space(parts[0]))
				y, yok := strconv.parse_f32(strings.trim_space(parts[1]))
				if xok && yok {
					if f.size == 8 do (cast(^[2]f32)dst)^ = {x, y}
					else if f.size == 16 do (cast(^[2]f64)dst)^ = {f64(x), f64(y)}
				}
			}
		case .Vec3:
			parts := strings.split(vval, ",", context.temp_allocator)
			if len(parts) == 3 {
				x, xok := strconv.parse_f32(strings.trim_space(parts[0]))
				y, yok := strconv.parse_f32(strings.trim_space(parts[1]))
				z, zok := strconv.parse_f32(strings.trim_space(parts[2]))
				if xok && yok && zok {
					if f.size == 12 {
						(cast(^[3]f32)dst)^ = {x, y, z}
					} else if f.size == 3 {
						(cast(^[3]u8)dst)^ = vg_vec3_to_rgb_u8({x, y, z})
					} else if f.size == 24 {
						(cast(^[3]f64)dst)^ = {f64(x), f64(y), f64(z)}
					}
				}
			}
		case .Vec4, .Quat:
			parts := strings.split(vval, ",", context.temp_allocator)
			if len(parts) == 4 {
				x, xok := strconv.parse_f32(strings.trim_space(parts[0]))
				y, yok := strconv.parse_f32(strings.trim_space(parts[1]))
				z, zok := strconv.parse_f32(strings.trim_space(parts[2]))
				w, wok := strconv.parse_f32(strings.trim_space(parts[3]))
				if xok && yok && zok && wok {
					if f.size == 16 {
						(cast(^[4]f32)dst)^ = {x, y, z, w}
					} else if f.size == 4 && f.pin_type == .Vec4 {
						(cast(^[4]u8)dst)^ = {
							u8(clamp(x, 0, 1) * 255.0 + 0.5),
							u8(clamp(y, 0, 1) * 255.0 + 0.5),
							u8(clamp(z, 0, 1) * 255.0 + 0.5),
							u8(clamp(w, 0, 1) * 255.0 + 0.5),
						}
					} else if f.size == 32 && f.pin_type == .Vec4 {
						(cast(^[4]f64)dst)^ = {f64(x), f64(y), f64(z), f64(w)}
					}
				}
			}
		case .String, .Asset:
			if f.size == 16 || f.size == 8 {
				prev := context.allocator
				context.allocator = runtime.default_allocator()
				cs := strings.clone_to_cstring(vval, runtime.default_allocator())
				append(&bb.override_cstrs, cs)
				context.allocator = prev
				if f.size == 16 {
					(cast(^string)dst)^ = string(cs)
				} else {
					(cast(^cstring)dst)^ = cs
				}
			}
		}
		if total_sz <= hot.HOT_MAX_STRUCT_BYTES {
			copy(bb.slots[vi].val_bytes[:total_sz], payload[:total_sz])
			bb.slots[vi].val_byte_len = u8(total_sz)
		}
		bb.slots[vi].byte_size = u32(total_sz)
		break
	}
}

vg_apply_instance_overrides :: proc(g: ^Visual_Graph, bb: ^VG_Runtime_Blackboard, overrides_str: string) {
	if g == nil || bb == nil || overrides_str == "" do return
	for pair in _split_unescaped_semicolons(overrides_str, context.temp_allocator) {
		kv := strings.trim_space(pair)
		if kv == "" do continue
		eq := _index_unescaped_byte(kv, '=')
		if eq <= 0 do continue
		vname := vg_unescape_override_token(strings.trim_space(kv[:eq]), context.temp_allocator)
		vval  := vg_unescape_override_token(strings.trim_space(kv[eq + 1:]), context.temp_allocator)
		if dot := strings.index_byte(vname, '.'); dot > 0 && dot + 1 < len(vname) {
			_apply_struct_field_override(g, bb, vname[:dot], vname[dot + 1:], vval)
			continue
		}
		vi := vg_find_var_index(g, vname)
		if vi < 0 || vi >= VG_MAX_VARS do continue
		#partial switch g.variables[vi].pin_type {
		case .Float:
			if f, ok := strconv.parse_f32(vval); ok do bb.slots[vi].val_f32 = f
		case .F64:
			if f, ok := strconv.parse_f64(vval); ok do bb.slots[vi].val_f64 = f
		case .Int:
			if iv, ok := strconv.parse_int(vval); ok do bb.slots[vi].val_int = i32(iv)
		case .Int64:
			if iv, ok := strconv.parse_i64(vval); ok do bb.slots[vi].val_i64 = iv
		case .U8:
			if uv, ok := strconv.parse_u64(vval); ok do bb.slots[vi].val_u8 = u8(clamp(uv, 0, 255))
		case .I8:
			if iv, ok := strconv.parse_i64(vval); ok do bb.slots[vi].val_i8 = i8(clamp(iv, -128, 127))
		case .U16:
			if uv, ok := strconv.parse_u64(vval); ok do bb.slots[vi].val_u16 = u16(clamp(uv, 0, 65535))
		case .I16:
			if iv, ok := strconv.parse_i64(vval); ok do bb.slots[vi].val_i16 = i16(clamp(iv, -32768, 32767))
		case .U32:
			if uv, ok := strconv.parse_u64(vval); ok do bb.slots[vi].val_u32 = u32(uv)
		case .Gameplay_Tag:
			bb.slots[vi].val_u32 = u32(_parse_tag_override(vval))
		case .U64:
			if uv, ok := strconv.parse_u64(vval); ok do bb.slots[vi].val_u64 = uv
		case .Enum_U8:
			if iv, ok := strconv.parse_i64(vval); ok {
				bb.slots[vi].val_u64 = transmute(u64)iv
			} else if uv, uok := strconv.parse_u64(vval); uok {
				bb.slots[vi].val_u64 = uv
			} else {
				if ed := vg_find_enum_decl(g, g.variables[vi].custom_type_name); ed != nil {
					for vname, eidx in ed.variants {
						if vname == vval {
							bb.slots[vi].val_u64 = transmute(u64)vg_enum_variant_value(ed^, eidx)
							break
						}
					}
				}
			}
		case .BitSet_U8:
			if uv, ok := strconv.parse_u64(vval); ok {
				bb.slots[vi].val_u64 = uv
			}
		case .Bool:
			bb.slots[vi].val_bool = (vval == "true" || vval == "1")
		case .Vec2:
			parts := strings.split(vval, ",", context.temp_allocator)
			if len(parts) == 2 {
				x, xok := strconv.parse_f32(strings.trim_space(parts[0]))
				y, yok := strconv.parse_f32(strings.trim_space(parts[1]))
				if xok && yok do bb.slots[vi].val_vec2 = {x, y}
			}
		case .Vec3:
			parts := strings.split(vval, ",", context.temp_allocator)
			if len(parts) == 3 {
				x, xok := strconv.parse_f32(strings.trim_space(parts[0]))
				y, yok := strconv.parse_f32(strings.trim_space(parts[1]))
				z, zok := strconv.parse_f32(strings.trim_space(parts[2]))
				if xok && yok && zok do bb.slots[vi].val_vec3 = {x, y, z}
			}
		case .Vec4, .Quat:
			parts := strings.split(vval, ",", context.temp_allocator)
			if len(parts) == 4 {
				x, xok := strconv.parse_f32(strings.trim_space(parts[0]))
				y, yok := strconv.parse_f32(strings.trim_space(parts[1]))
				z, zok := strconv.parse_f32(strings.trim_space(parts[2]))
				w, wok := strconv.parse_f32(strings.trim_space(parts[3]))
				if xok && yok && zok && wok {
					if g.variables[vi].pin_type == .Quat {
						bb.slots[vi].val_quat = {x, y, z, w}
					} else {
						bb.slots[vi].val_vec4 = {x, y, z, w}
					}
				}
			}
		case .String, .Asset:
			_bb_write_string_slot(bb, vi, vval)
		case .Entity:
			resolved_e: Transform_Handle
			if colon := strings.index_byte(vval, ':'); colon > 0 && colon + 1 < len(vval) {
				idx_v, iok := strconv.parse_u64(strings.trim_space(vval[:colon]))
				gen_v, gok := strconv.parse_u64(strings.trim_space(vval[colon + 1:]))
				if iok && gok {
					cand := Transform_Handle(Handle{index = u32(idx_v), generation = u16(gen_v), type_key = .Transform})
					if w := ctx_world(); w != nil && pool_valid(&w.transforms, Handle(cand)) {
						resolved_e = cand
					}
				}
			} else if lid, lok := strconv.parse_u64(vval); lok && lid != 0 {
				if s := sm_scene_get_active(); s != nil {
					if h, hok := bimap_get(&s.local_ids, Local_ID(lid)); hok {
						if w := ctx_world(); w != nil && pool_valid(&w.transforms, h) {
							th := Transform_Handle(h)
							th.type_key = .Transform
							resolved_e = th
						}
					}
				}
			} else if vval != "" {
				if w := ctx_world(); w != nil {
					it_e := pool_iterator(&w.transforms)
					for tr, th in pool_next(&it_e) {
						if tr.is_active && !tr.destroy && tr.name == vval {
							t_out := Transform_Handle(th)
							t_out.type_key = .Transform
							resolved_e = t_out
							break
						}
					}
				}
			}
			bb.slots[vi].val_ent = transform_to_hot_entity(resolved_e)
		}
		if g.variables[vi].pin_type == .Float && vg_resolve_container_kind(g.variables[vi]) != .Single {
			seq := _vg_ensure_f32_seq_bb(g, bb, g.variables[vi].name)
			if seq != nil {
				trim_list := strings.trim(strings.trim_space(vval), "[]")
				clear(seq)
				for item in strings.split(trim_list, ",", context.temp_allocator) {
					ts := strings.trim_space(item)
					if ts == "" do continue
					if fv, fok := strconv.parse_f32(ts); fok {
						append(seq, fv)
					}
				}
			}
		}
	}
}

// Formats an updated `instance_overrides` string when editing an `👁 Instance Editable` variable in the Inspector!
vg_set_instance_override_value :: proc(existing: string, var_name: string, formatted_val: string, allocator := context.allocator) -> string {
	entries := make([dynamic]string, 0, 8, context.temp_allocator)
	replaced := false
	esc_key := vg_escape_override_token(var_name, context.temp_allocator)
	for pair in _split_unescaped_semicolons(existing, context.temp_allocator) {
		kv := strings.trim_space(pair)
		if kv == "" do continue
		eq := _index_unescaped_byte(kv, '=')
		if eq <= 0 do continue
		k := vg_unescape_override_token(strings.trim_space(kv[:eq]), context.temp_allocator)
		if k == var_name {
			if formatted_val != "" {
				esc_val := vg_escape_override_token(formatted_val, context.temp_allocator)
				append(&entries, fmt.tprintf("%s=%s", esc_key, esc_val))
			}
			replaced = true
		} else {
			append(&entries, kv)
		}
	}
	if !replaced && formatted_val != "" {
		esc_val := vg_escape_override_token(formatted_val, context.temp_allocator)
		append(&entries, fmt.tprintf("%s=%s", esc_key, esc_val))
	}
	return strings.join(entries[:], ";", allocator)
}

vg_get_instance_override_value :: proc(existing: string, var_name: string, allocator := context.temp_allocator) -> (val: string, found: bool) {
	for pair in _split_unescaped_semicolons(existing, context.temp_allocator) {
		kv := strings.trim_space(pair)
		if kv == "" do continue
		eq := _index_unescaped_byte(kv, '=')
		if eq <= 0 do continue
		k := vg_unescape_override_token(strings.trim_space(kv[:eq]), context.temp_allocator)
		if k == var_name {
			return vg_unescape_override_token(strings.trim_space(kv[eq + 1:]), allocator), true
		}
	}
	return "", false
}

@(private = "package")
_get_or_create_entity_state :: proc(tH: Transform_Handle, g_opt: ^Visual_Graph = nil, r_opt: ^VisualScriptRunner = nil) -> ^_VS_Entity_State {
	_ensure_vs_rt()
	if w := ctx_world(); w != nil && tH != {} && !pool_valid(&w.transforms, Handle(tH)) {
		return nil
	}
	ek := _entity_key(tH)
	st, exists := _vs_rt.entities[ek]
	if !exists || st == nil {
		alloc := _vs_rt_alloc()
		st = new(_VS_Entity_State, alloc)
		st.entity             = tH
		st.bb.last_exec_path  = make([dynamic]int, 0, 16, alloc)
		st.bb.var_blobs       = make(map[string][dynamic]u8, 4, alloc)
		st.bb.node_timers     = make(map[u32]VG_Timer_Entry, 4, alloc)
		st.bb.live_pin_values = make(map[u64]hot.Hot_Slot, 16, alloc)
		st.custom_delegates   = make(map[string][dynamic]_VS_Custom_Delegate_Listener, 4, alloc)
		for i in 0 ..< VG_MAX_VARS {
			st.bb.slots[i].pin_type = .Float
		}
		_vs_rt.entities[ek] = st
	} else if st.entity == {} {
		st.entity = tH
	}

	g := g_opt
	r := r_opt
	if r == nil {
		if w := ctx_world(); w != nil && pool_valid(&w.transforms, Handle(tH)) {
			_, r = transform_get_comp(tH, VisualScriptRunner)
		}
	}
	if g == nil && r != nil && r.graph_path != "" {
		g = _get_or_load_disk_graph(r.graph_path)
	}
	if !st.bb.initialized && g != nil {
		vg_sync_blackboard(g, &st.bb)
		if r != nil && r.instance_overrides != "" {
			vg_apply_instance_overrides(g, &st.bb, r.instance_overrides)
		}
	}
	return st
}

@(private = "file")
_bb_live_key :: #force_inline proc(uid, pin_idx: int) -> u64 {
	return (u64(u32(uid)) << 16) | u64(u16(pin_idx))
}

@(private)
_bb_intern_cstring :: proc(bb: ^VG_Runtime_Blackboard, s: string) -> cstring {
	if s == "" do return cstring("")
	if bb == nil do return strings.clone_to_cstring(s, context.temp_allocator)
	alloc := _vs_rt_alloc()
	if bb.interned_cstrs == nil {
		bb.interned_cstrs = make(map[string]cstring, 16, alloc)
	}
	if cs, exists := bb.interned_cstrs[s]; exists {
		return cs
	}
	// Never evict/free live interned cstrings while the blackboard is alive (prevents dangling
	// pointers stored inside struct fields or slots); bound memory cleanly at 16,384 unique entries.
	if len(bb.interned_cstrs) >= 16384 {
		if !bb.interned_cap_warned {
			bb.interned_cap_warned = true
			fmt.printf("[VisualScript] warning: blackboard string intern table reached 16384 cap; returning empty string\n")
		}
		return cstring("")
	}
	cs := strings.clone_to_cstring(s, alloc)
	bb.interned_cstrs[string(cs)] = cs
	return cs
}

@(private)
_bb_record_exec_uid :: #force_inline proc(bb: ^VG_Runtime_Blackboard, uid: int) {
	if bb != nil && len(bb.last_exec_path) < VG_VM_MAX_EXEC_PATH {
		append(&bb.last_exec_path, uid)
	}
}

_bb_set_live_pin :: proc(bb: ^VG_Runtime_Blackboard, uid, pin_idx: int, slot: hot.Hot_Slot) {
	if bb == nil do return
	alloc := _vs_rt_alloc()
	if bb.live_pin_values == nil {
		bb.live_pin_values = make(map[u64]hot.Hot_Slot, 16, alloc)
	}
	key := _bb_live_key(uid, pin_idx)
	safe_slot := slot
	// Never persist `context.temp_allocator` pointers or ephemeral `ref_ptr` across frames!
	if safe_slot.pin_type == .String || safe_slot.pin_type == .Asset {
		s := hot.slot_read_string(&safe_slot)
		orig_pt := safe_slot.pin_type
		safe_slot.pass_mode = .Copy_Value
		safe_slot.ref_ptr   = nil
		if len(s) < hot.HOT_MAX_STRUCT_BYTES {
			hot.slot_write_string(&safe_slot, s)
			safe_slot.pin_type = orig_pt
		} else {
			if bb.live_pin_blobs == nil {
				bb.live_pin_blobs = make(map[u64][dynamic]u8, 8, alloc)
			}
			prev := context.allocator
			context.allocator = alloc
			buf := bb.live_pin_blobs[key]
			resize(&buf, len(s) + 1)
			copy(buf[:len(s)], s)
			buf[len(s)] = 0
			bb.live_pin_blobs[key] = buf
			context.allocator = prev
			safe_slot.str_inline   = false
			safe_slot.val_byte_len = 0
			safe_slot.str_ptr      = raw_data(buf)
			safe_slot.str_len      = i32(len(s))
			safe_slot.val_cstr     = cstring(raw_data(buf))
		}
	} else if safe_slot.pin_type == .Struct_Val {
		nbytes := int(safe_slot.byte_size != 0 ? safe_slot.byte_size : u32(safe_slot.val_byte_len))
		src := hot.slot_ref_struct_bytes(&safe_slot)
		safe_slot.pass_mode = .Copy_Value
		safe_slot.ref_ptr   = nil
		if nbytes > 0 && src != nil {
			if nbytes <= hot.HOT_MAX_STRUCT_BYTES {
				if src != &safe_slot.val_bytes[0] {
					runtime.mem_copy(&safe_slot.val_bytes[0], src, nbytes)
				}
				safe_slot.val_byte_len = u8(nbytes)
				safe_slot.byte_size    = u32(nbytes)
			} else {
				if bb.live_pin_blobs == nil {
					bb.live_pin_blobs = make(map[u64][dynamic]u8, 8, alloc)
				}
				prev := context.allocator
				context.allocator = alloc
				buf := bb.live_pin_blobs[key]
				resize(&buf, nbytes)
				runtime.mem_copy(raw_data(buf), src, nbytes)
				bb.live_pin_blobs[key] = buf
				context.allocator = prev
				safe_slot.val_byte_len = 0
				safe_slot.byte_size    = u32(nbytes)
				safe_slot.ref_ptr      = raw_data(buf)
			}
		}
	} else if safe_slot.pass_mode == .By_Reference && safe_slot.ref_ptr != nil {
		cb := safe_slot.byte_size > 0 ? int(safe_slot.byte_size) : int(safe_slot.val_byte_len)
		safe_slot = _slot_read_from_ptr(safe_slot.ref_ptr, safe_slot.pin_type, false, cb, bb, (safe_slot.flags & hot.HOT_SLOT_FLAG_SIGNED) != 0)
	}
	bb.live_pin_values[key] = safe_slot
}

_bb_get_live_pin :: proc(bb: ^VG_Runtime_Blackboard, uid, pin_idx: int) -> (slot: hot.Hot_Slot, ok: bool) {
	if bb == nil || bb.live_pin_values == nil do return {}, false
	return bb.live_pin_values[_bb_live_key(uid, pin_idx)]
}

visual_script_get_entity_bb :: proc(tH: Transform_Handle) -> ^VG_Runtime_Blackboard {
	if !_vs_rt.initialized do return nil
	if st, ok := _vs_rt.entities[_entity_key(tH)]; ok && st != nil {
		return &st.bb
	}
	return nil
}

// Returns the per-entity runtime blackboard synchronized to `g` (applying instance_overrides
// once on first creation), so live Blueprint Studio preview hooks share authentic per-entity
// variable state and `Delay_Timer` timers without overwriting mutations every frame.
visual_script_get_or_init_live_bb :: proc(tH: Transform_Handle, g: ^Visual_Graph, r: ^VisualScriptRunner = nil) -> ^VG_Runtime_Blackboard {
	st := _get_or_create_entity_state(tH, g, r)
	if st == nil do return nil
	if g != nil {
		vg_sync_blackboard(g, &st.bb)
	}
	return &st.bb
}

visual_script_get_live_pin_value :: proc(tH: Transform_Handle, node_uid, out_pin_idx: int) -> (hot.Hot_Slot, bool) {
	bb := visual_script_get_entity_bb(tH)
	if bb == nil do return {}, false
	return _bb_get_live_pin(bb, node_uid, out_pin_idx)
}

visual_script_reset_loop_fuse :: proc(tH: Transform_Handle) {
	if bb := visual_script_get_entity_bb(tH); bb != nil {
		bb.loop_fuse_tripped_uid = 0
		for &li in bb.loop_indices {
			li.active   = false
			li.elem_ptr = nil
		}
	}
}

// Converts a normalized `[0..1]` (or direct `0..255`) `[3]f32` pin color to pure `[3]u8` RGB (0..255).
vg_vec3_to_rgb_u8 :: #force_inline proc(v: [3]f32) -> [3]u8 {
	return hot.vec3_to_rgb_u8(v)
}

vg_rgb_u8_to_vec3 :: #force_inline proc(c: [3]u8) -> [3]f32 {
	return {f32(c[0]) / 255.0, f32(c[1]) / 255.0, f32(c[2]) / 255.0}
}

visual_script_report_loop_fuse :: proc(tH: Transform_Handle, node_uid: u32) {
	st := _get_or_create_entity_state(tH)
	if st == nil do return
	first_trip := st.bb.loop_fuse_tripped_uid != int(node_uid)
	st.bb.loop_fuse_tripped_uid = int(node_uid)
	if first_trip {
		print_screen(
			fmt.tprintf("[Loop Fuse] Infinite loop stopped cleanly (node #%d) — WolfGuard saved the frame", node_uid),
			6.0,
			{255, 89, 64},
			key_id = u64(0xF05E_0000) | u64(node_uid),
			also_log = true,
		)
	}
}

// Returns a direct addressable raw pointer (`^f32`, `^i32`, `^bool`, `^[3]f32`, `^u8`, ...) to per-entity
// Blueprint state variable `var_index`, allowing `On_Init`, `On_Tick`, AND bound `Input` / `Delegate`
// `@(hot_proc)` callbacks to read & mutate persistent `self.<var>` fields at native pointer speed!
_bb_slot_value_ptr :: proc(bb: ^VG_Runtime_Blackboard, var_index: int, fallback_pt: hot.Hot_Pin_Type = .Float) -> rawptr {
	if bb == nil || var_index < 0 || var_index >= VG_MAX_VARS do return nil
	s := &bb.slots[var_index]
	pt := s.pin_type != .Exec ? s.pin_type : fallback_pt
	#partial switch pt {
	case .Bool:       return &s.val_bool
	case .Int:        return &s.val_int
	case .Int64:      return &s.val_i64
	case .Float:      return &s.val_f32
	case .Vec2:       return &s.val_vec2
	case .Vec3:       return &s.val_vec3
	case .Vec4:       return &s.val_vec4
	case .Quat:       return &s.val_quat
	case .Entity:     return &s.val_ent
	case .Delegate:   return &s.val_delegate
	case .U8:         return &s.val_u8
	case .I8:         return &s.val_i8
	case .U16:        return &s.val_u16
	case .I16:        return &s.val_i16
	case .U32, .Gameplay_Tag: return &s.val_u32
	case .U64, .Enum_U8, .BitSet_U8: return &s.val_u64
	case .F64:        return &s.val_f64
	case .Struct_Val: return s.ref_ptr != nil ? s.ref_ptr : &s.val_bytes[0]
	case .String, .Asset: return &s.val_cstr
	case .Raw_Ptr:    return &s.val_ptr
	}
	return &s.val_f32
}

// Single canonical muted-node exec passthrough pin shared by VM, Live Evaluator, and Transpiler:
// - For_Loop -> pin 2 (`Completed`), never entering Loop Body (pin 0)
// - Delay_Timer -> pin 1 (`Completed`), bypassing delay without entering Active (pin 0)
// - Branch_If / Switch_Value -> -1 (terminate chain cleanly instead of falling into True / Case 0)
// - All other exec nodes -> pin 0 (normal continuation)
vg_muted_passthrough_exec_pin :: proc "contextless" (kind: VG_Node_Kind) -> int {
	#partial switch kind {
	case .For_Loop:                  return 2
	case .Delay_Timer:               return 1
	case .Branch_If, .Switch_Value:  return -1
	}
	return 0
}

visual_script_get_entity_var_ptr :: proc(tH: Transform_Handle, var_index: int) -> rawptr {
	if var_index < 0 || var_index >= VG_MAX_VARS do return nil
	st := _get_or_create_entity_state(tH)
	if st == nil || !st.bb.initialized do return nil
	return _bb_slot_value_ptr(&st.bb, var_index)
}
