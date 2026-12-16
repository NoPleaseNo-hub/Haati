package hot_api

// =============================================================================
// HAATI ENGINE HOT SCRIPTING INTERFACE (`Engine_Hot_API`)
// =============================================================================
// Zero-dependency leaf package shared between `Haati.exe` / standalone `app.exe`,
// `@(hot_proc)` / `@(hot_script)` / `@(hot_event)` native scripts, and Blueprint VMs.
// Uses plain ABI-stable value structs (`Hot_Entity`, `Hot_Gameplay_Event`, `Hot_Raycast_Hit`)
// and explicit function pointers owned by the host executable (zero DLLs).

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:sync"

ENGINE_HOT_API_VERSION :: u32(23)
HOT_MAX_ARGS           :: 16
HOT_MAX_STRUCT_BYTES   :: 64
HOT_MAX_SCHEMA_FIELDS  :: 64
HOT_FIELD_DEFAULT_MAX  :: 16

// Named collision channel bitmasks matching `physics3d` 1:1 (pass to raycast/trace/overlap `channel_mask`).
HOT_CHANNEL_SOLID_WORLD        :: u32(1 << 0)
HOT_CHANNEL_DYNAMIC_BODY       :: u32(1 << 1)
HOT_CHANNEL_CHARACTER          :: u32(1 << 2)
HOT_CHANNEL_GLASS_FENESTRATION :: u32(1 << 3)
HOT_CHANNEL_TRIGGER_SENSOR     :: u32(1 << 4)
HOT_CHANNEL_DEBRIS_COSMETIC    :: u32(1 << 5)
HOT_CHANNEL_CUSTOM_7           :: u32(1 << 6)
HOT_CHANNEL_CUSTOM_8           :: u32(1 << 7)

HOT_MASK_ALL            :: u32(0xFF)
HOT_MASK_SOLID_MOVEMENT :: HOT_CHANNEL_SOLID_WORLD | HOT_CHANNEL_DYNAMIC_BODY | HOT_CHANNEL_CHARACTER | HOT_CHANNEL_GLASS_FENESTRATION
HOT_MASK_VISION_LOS     :: HOT_CHANNEL_SOLID_WORLD | HOT_CHANNEL_DYNAMIC_BODY
HOT_MASK_WEAPON_TRACE   :: HOT_CHANNEL_SOLID_WORLD | HOT_CHANNEL_DYNAMIC_BODY | HOT_CHANNEL_CHARACTER | HOT_CHANNEL_GLASS_FENESTRATION
HOT_MASK_CAMERA_BOOM    :: HOT_CHANNEL_SOLID_WORLD

// ABI-stable 8-byte entity/transform reference (independent of generated `TypeKey` enum size).
Hot_Entity :: struct {
	index:      u32,
	generation: u16,
	_pad:       u16,
}

// 32-bit interned hierarchical gameplay tag (`"State.Dead"`, `"Weapon.Sword"`).
// Fits cleanly in GPU/network/ECS components with zero heap pointers.
Hot_Gameplay_Tag :: distinct u32
#assert(size_of(Hot_Gameplay_Tag) == 4)

// Fixed-size 40-byte POD gameplay event for zero-alloc tag-routed `core.Event_Bus` messaging.
// Senders and name-bound Blueprint / `.bodin` receivers hot-swap live in RAM with zero rebuilds.
Hot_Gameplay_Event :: struct {
	tag:    Hot_Gameplay_Tag, // Interned hierarchical tag (`"Combat.Damage"`, `"Door.Unlock"`, etc.)
	sender: Hot_Entity,
	target: Hot_Entity,       // Zero = broadcast; non-zero = targeted to `target`
	vec:    [4]f32,           // Flat POD payload (damage, radius, world_pos.xyz, etc.)
	flags:  u32,
}
#assert(size_of(Hot_Gameplay_Event) == 40)

// Parameter passing discipline for Niagara Visual Script & Scoped Odin Function Nodes.
Hot_Pass_Mode :: enum u8 {
	Copy_Value   = 0, // `●` Passes an isolated value copy (`T`)
	By_Reference = 1, // `◆` Passes a mutable pointer (`^T`) to an addressable variable/field
}

Hot_Pin_Type :: enum u8 {
	Exec       = 0,
	Bool       = 1,
	Int        = 2,
	Float      = 3,
	Vec3       = 4,
	Quat       = 5,
	Entity     = 6,
	Delegate   = 7,  // `◇` Hot-swap-safe Odin Delegate / Blueprint Procedure reference (`Hot_Delegate`)
	Vec2       = 8,  // `[2]f32` 2D input / movement / look vector
	Vec4       = 9,  // `[4]f32` RGBA / Vector4
	Int64      = 10, // `i64` 64-bit integer / timestamp / ID
	String     = 11, // `cstring` C-ABI string literal / identifier
	Asset      = 12, // `cstring` Asset path / GUID string
	// V3 Native Odin Bit-Widths, Enums, BitSets & POD Structs (Ordinals 13..22 appended cleanly)
	U8         = 13, // `u8` / `byte` (0..255)
	I8         = 14, // `i8` (-128..127)
	U16        = 15, // `u16` (0..65535)
	I16        = 16, // `i16` (-32768..32767)
	U32        = 17, // `u32` (32-bit unsigned)
	U64        = 18, // `u64` (64-bit unsigned)
	F64        = 19, // `f64` double-precision float
	Enum_U8    = 20, // User-declared Odin `enum u8`
	BitSet_U8    = 21, // User-declared Odin `bit_set[MyEnum; u8]` (1-byte bitfield mask)
	Struct_Val   = 22, // User-declared POD `struct` value (inline bytes or spilled `ref_ptr`)
	Raw_Ptr      = 23, // Untyped 64-bit memory address (`rawptr`) — type-tag checked castable
	Gameplay_Tag = 24, // 32-bit interned hierarchical `Hot_Gameplay_Tag` (`u32`)
}

// Input action / debug key trigger edge for `Bind Input Action`, `Bind Input`, & `Bind Debug Key`.
// Fits cleanly in 2 bits (`0..3`) of the 16-bit `Input_Header` bit_field!
Hot_Trigger_Edge :: enum u8 {
	Pressed  = 0,
	Released = 1,
	Both     = 2,
	Held     = 3,
}

// 4-byte generational handle returned by `hot.bind_input` / `hot.bind_move` / `hot.bind_look`.
// Packs `(action_id: u8 | handle_tag: u16 | reset_epoch: u8)` — survives lazy branch-trim reorders
// and rejects stale/unbound handles safely!
Hot_Input_Handle :: distinct u32
#assert(size_of(Hot_Input_Handle) == 4)

// Compact 24-byte POD descriptor for zero-alloc stack-slice batch binding (`hot.bind_inputs`).
Hot_Input_Desc :: struct {
	action:      cstring,
	target_proc: cstring,
	state_mask:  u32,
	edge:        Hot_Trigger_Edge,
	priority:    u8,
	passthrough: bool,
	_pad:        u8,
}
#assert(size_of(Hot_Input_Desc) == 24)

// 16-byte POD Odin-style Delegate handle (`size_of == 16`).
// Stores `_hot_reg` slot index (`proc_slot`) + Tier-1 `node_uid` instead of raw function
// pointers so pressing `F7` to hot-swap `hot_cartridge_<N>.dll` mid-Play-Mode routes all
// already-bound input & custom delegates to the newly compiled machine code with 0 dangling ptrs!
Hot_Delegate :: struct {
	entity:    Hot_Entity,
	proc_slot: i32,
	node_uid:  i32,
}

// Universal C-ABI slot carrying BOTH Copy-by-Value (`val_*`) AND Pass-by-Reference (`ref_ptr`)
// arguments across `Hot_Proc_Fn` calls without `any` or `typeid`.
// Short inline strings (`< HOT_MAX_STRUCT_BYTES`) set `str_inline = true` and store UTF-8 + NUL
// inside `val_bytes` with NO self-referential pointer, so copying `Hot_Slot` by value never dangles.
HOT_SLOT_FLAG_SIGNED :: u32(1 << 0)

Hot_Slot :: struct {
	pin_type:     Hot_Pin_Type,
	pass_mode:    Hot_Pass_Mode,
	val_byte_len: u8,
	str_inline:   bool,                     // True when UTF-8 + NUL lives inline in `val_bytes` (value-copy safe!)
	slice_len:    i32,                      // Element count when slot carries a zero-copy `[]T` or `[dynamic]T` view
	slice_cap:    i32,                      // Capacity (`< 0` for read/write slice views)
	str_len:      i32,                      // Byte length of `str_ptr` (`string` / `cstring`)
	byte_size:    u32,                      // Struct / pointed-to payload size in bytes (`Struct_Val` / `Raw_Ptr`)
	flags:        u32,                      // `HOT_SLOT_FLAG_*` (e.g. signed enum backing)
	ref_ptr:      rawptr,                   // Non-nil when `pass_mode == .By_Reference` (`^T`), `[]T` data, or spilled `>64B` struct
	str_ptr:      [^]u8,                    // UTF-8 byte pointer for arbitrary-length `string` / `cstring`
	val_cstr:     cstring,
	type_tag:     u64,                      // FNV-1a 64-bit type signature for guarded `Raw_Ptr` / `Struct_Val`
	using _: struct #raw_union {
		val_u8:       u8,
		val_i8:       i8,
		val_bool:     bool,
		val_u16:      u16,
		val_i16:      i16,
		val_int:      i32,
		val_u32:      u32,
		val_f32:      f32,
		val_vec2:     [2]f32,
		val_vec3:     [3]f32,
		val_quat:     [4]f32,
		val_vec4:     [4]f32,
		val_i64:      i64,
		val_u64:      u64,
		val_f64:      f64,
		val_ent:      Hot_Entity,
		val_delegate: Hot_Delegate,
		val_ptr:      rawptr,                   // Untyped 64-bit `rawptr` value when `pin_type == .Raw_Ptr`
		val_bytes:    [HOT_MAX_STRUCT_BYTES]u8, // Inline value bytes for small POD `Struct_Val` slots
	},
}
#assert(size_of(Hot_Slot) <= 128)

Hot_Call_Frame :: struct {
	inputs:       [HOT_MAX_ARGS]Hot_Slot,
	outputs:      [HOT_MAX_ARGS]Hot_Slot,
	input_count:  i32,
	output_count: i32,
	user_data:    rawptr,
}

Hot_Raycast_Hit :: struct {
	hit:         bool,
	channel:     u8,
	_pad:        [2]u8,
	entity:      Hot_Entity,
	position:    [3]f32,
	normal:      [3]f32,
	distance:    f32,
	fraction:    f32,
	surface_tag: Hot_Gameplay_Tag, // Resolved open-ended Material / CSG / Entity surface Gameplay Tag
}

Hot_Hit_Info :: struct {
	self_entity:  Hot_Entity,
	other:        Hot_Entity,
	point:        [3]f32,
	normal:       [3]f32,
	rel_velocity: [3]f32,
	impulse:      f32,
	penetration:  f32,
	channel_a:    u8,
	channel_b:    u8,
	_pad:         [2]u8,
}

Hot_Overlap_Info :: struct {
	self_entity: Hot_Entity,
	other:       Hot_Entity,
	entered:     bool,
	_pad:        [3]u8,
	point:       [3]f32,
	normal:      [3]f32,
}

// Geometric stamp shape for `csg.mesh_stamp` (matches `cad_csg.CSG_Stamp_Shape`).
Hot_CSG_Stamp_Shape :: enum u8 {
	Sphere      = 0,
	Box         = 1,
	Cylinder    = 2,
	Plane_Slice = 3,
}

// Composable movement query ABI structs (re-exported cleanly by `haati:engine/move`).
Move_Shape_Kind :: enum u8 {
	Sphere  = 0,
	Capsule = 1,
	Box     = 2,
}

Move_Shape :: struct {
	kind:         Move_Shape_Kind,
	radius:       f32,    // Sphere/Capsule radius (or Box corner rounding)
	half_height:  f32,    // Capsule cylinder half-axis along `up_axis` (0 for Sphere)
	half_extents: [3]f32, // Box half-extents (used when `kind == .Box`)
	up_axis:      [3]f32, // Arbitrary unit up axis (defaults to `{0, 1, 0}` when zero)
	skin_width:   f32,    // Safety sweep clearance (defaults to `0.02` when <= 0)
}

Surface_Contact :: struct {
	hit:          bool,
	walkable:     bool,
	entity:       Hot_Entity,
	point:        [3]f32,
	normal:       [3]f32,
	distance:     f32,
	surface_tag:  Hot_Gameplay_Tag,
	body_lin_vel: [3]f32, // World point velocity of the contacted body (for moving-platform carry)
}

Slide_Config :: struct {
	max_bounces:     i32,  // Default 4 (clamped 1..8)
	max_slope_deg:   f32,  // Default 45 deg
	push_impulse:    f32,  // Max impulse imparted to dynamic rigidbodies (0 = no push)
	channel_mask:    u32,  // 0 defaults to HOT_MASK_SOLID_MOVEMENT
	lock_up_on_wall: bool, // Prevents climbing steep non-walkable walls during horizontal slide
}

Slide_Result :: struct {
	new_pos:     [3]f32,
	new_vel:     [3]f32,
	hit_count:   i32,
	hit_wall:    bool,
	hit_ceiling: bool,
	hit_floor:   bool,
	primary_hit: Surface_Contact,
}

Jump_Buffer_State :: struct {
	coyote_timer: f32,
	buffer_timer: f32,
}

// C-ABI callback signatures & handle for safe script-facing `hot.async_*` primitives.
Hot_Async_Range_Fn    :: #type proc "c" (start_idx, end_idx: i32, user_data: rawptr)
Hot_Async_Work_Fn     :: #type proc "c" (user_data: rawptr)
Hot_Async_Read_Handle :: distinct u64

// =============================================================================
// Environment Query System (EQS) C-ABI Types
// =============================================================================

Hot_EQS_Status :: enum u8 {
	Pending   = 0,
	Success   = 1,
	No_Result = 2,
	Failed    = 3,
}

Hot_EQS_Run_Mode :: enum u8 {
	Single_Best       = 0,
	Random_Best_5Pct  = 1,
	Random_Best_25Pct = 2,
	All_Sorted        = 3,
}

Hot_EQS_Generator_Kind :: enum u8 {
	Nav2D_Grid  = 0,
	Nav2D_Donut = 1,
	Air3D_Grid  = 2,
	Air3D_Donut = 3,
	Custom_Proc = 4,
}

Hot_EQS_Scorer_Kind :: enum u8 {
	Distance_To_Origin    = 0,
	Distance_To_Target    = 1,
	Wall_Clearance_3D     = 2,
	Nav2D_Path_Reachable  = 3,
	Physics_Line_Of_Sight = 4,
	Dot_Facing            = 5,
	Custom_Proc           = 6,
}

Hot_EQS_Item_Kind :: enum u8 {
	Point_Vec3 = 0,
	Entity     = 1,
	Custom_POD = 2,
}

Hot_EQS_Scorer_Spec :: struct {
	kind:        Hot_EQS_Scorer_Kind,
	filter_only: bool,
	invert:      bool,
	_pad:        u8,
	weight:      f32,
	min_val:     f32,
	max_val:     f32,
	ideal_val:   f32,
}

HOT_EQS_MAX_SCORERS :: 8

Hot_EQS_Query_Desc :: struct {
	owner:            Hot_Entity,
	generator:        Hot_EQS_Generator_Kind,
	run_mode:         Hot_EQS_Run_Mode,
	debug_draw:       bool,
	_pad0:            u8,
	origin:           [3]f32,
	target_pos:       [3]f32,
	forward_dir:      [3]f32,
	radius:           f32,
	inner_radius:     f32,
	step_size:        f32,
	vertical_span:    f32,
	vertical_step:    f32,
	max_results:      i32,
	seed:             u32,
	scorer_count:     i32,
	scorers:          [HOT_EQS_MAX_SCORERS]Hot_EQS_Scorer_Spec,
	on_complete_proc: cstring,
	user_data:        rawptr,
}

Hot_EQS_Result :: struct {
	query_id:    u64,
	status:      Hot_EQS_Status,
	kind:        Hot_EQS_Item_Kind,
	_pad:        [2]u8,
	elem_size:   u32,
	type_tag:    u64,
	count:       i32,
	_pad2:       i32,
	items_ptr:   rawptr,
	scores_ptr:  ^f32,
	best_pos:    [3]f32,
	best_entity: Hot_Entity,
	best_score:  f32,
}

// Self-describing pin signature emitted by `hot_cartridge_gen` for `@(bp_node)` and `@(hot_proc)` procs.
Hot_Proc_Pin_Meta :: struct {
	name:         string,
	pin_type:     Hot_Pin_Type,
	is_output:    bool,
	by_ref:       bool,
	default_f32:  f32,
	default_i64:  i64,
	default_bool: bool,
	custom_type:  string,
}

Hot_Proc_Sig_Meta :: struct {
	proc_name:         string, // Canonical callable `@(hot_proc)` name (e.g. `__bpwrap_bp_remap_clamped` or `hot_harmonic_hover`)
	display_title:     string,
	namespace_name:    string,
	doc_comment:       string,
	source_proc_name:  string, // Original typed Odin proc name (e.g. `bp_remap_clamped`)
	is_pure:           bool,
	pins:              []Hot_Proc_Pin_Meta,
}

// C-ABI field descriptor for V2 non-destructive hot-state struct migration.
// Built locally from `type_info_of(T)` inside the calling module so `typeid` NEVER crosses the DLL boundary.
Hot_State_Field_Desc :: struct {
	name:          cstring,
	name_hash:     u64,
	offset:        u32,
	byte_size:     u32,
	pin_type:      Hot_Pin_Type,
	has_default:   bool,
	_pad:          [2]u8,
	type_tag:      u64,
	default_bytes: [HOT_FIELD_DEFAULT_MAX]u8,
}

Hot_State_Schema_Desc :: struct {
	schema_name: cstring,
	layout_hash: u64,
	total_size:  u32,
	total_align: u32,
	field_count: i32,
	_pad:        i32,
	fields:      [^]Hot_State_Field_Desc,
}

Hot_State_Result :: struct {
	was_reset:    bool,
	was_migrated: bool,
	gen_advanced: bool,
}

// Host-owned C-ABI function table passed into every `@(hot_proc)` and transpiled `.mhgraph` / `.bodin`.
Engine_Hot_API :: struct {
	version: u32,
	host_world: rawptr, // Opaque `^engine.World` for host-side callbacks only

	// Entity & Transform Queries / Mutations
	entity_valid:        proc "c" (self: Hot_Entity) -> bool,
	get_local_position:  proc "c" (self: Hot_Entity) -> [3]f32,
	set_local_position:  proc "c" (self: Hot_Entity, pos: [3]f32),
	ptr_local_position:  proc "c" (self: Hot_Entity) -> ^[3]f32, // Direct addressable `^[3]f32` for `◆ ^Ref` pins!
	get_local_rotation:  proc "c" (self: Hot_Entity) -> [4]f32,
	set_local_rotation:  proc "c" (self: Hot_Entity, rot: [4]f32),
	ptr_local_rotation:  proc "c" (self: Hot_Entity) -> ^[4]f32,
	get_local_scale:     proc "c" (self: Hot_Entity) -> [3]f32,
	set_local_scale:     proc "c" (self: Hot_Entity, scl: [3]f32),
	ptr_local_scale:     proc "c" (self: Hot_Entity) -> ^[3]f32,
	get_world_position:  proc "c" (self: Hot_Entity) -> [3]f32,
	get_forward:         proc "c" (self: Hot_Entity) -> [3]f32,
	get_up:              proc "c" (self: Hot_Entity) -> [3]f32,
	get_right:           proc "c" (self: Hot_Entity) -> [3]f32,

	// Unreal-Style Global & Per-Object TimeScale Controls
	get_time_scale:        proc "c" () -> f32,
	set_time_scale:        proc "c" (scale: f32),
	get_object_dt:         proc "c" (self: Hot_Entity, raw_dt: f32) -> f32,
	get_object_time_scale: proc "c" (self: Hot_Entity) -> f32,
	set_object_time_scale: proc "c" (self: Hot_Entity, scale: f32),

	// `typeid`-Free Component Raw Pointer Lookup by 16-byte `Type_GUID` or Component Type Name
	get_component_by_guid: proc "c" (self: Hot_Entity, guid: [16]u8) -> rawptr,
	get_component_by_name: proc "c" (self: Hot_Entity, comp_name: cstring, out_byte_size: ^u32) -> rawptr,

	// Console Logging & Screen Debug Print
	log_info:    proc "c" (msg: cstring),
	print_debug: proc "c" (msg: cstring, to_screen: bool, to_log: bool, duration: f32, color: [3]u8, key_id: u64),

	// V2: Odin-Style Hot-Swap-Safe Delegate, Input Binding & Persistent Blueprint State API
	resolve_proc_slot:         proc "c" (proc_name: cstring) -> i32,
	bind_input_action:         proc "c" (self: Hot_Entity, action_name: cstring, trigger: Hot_Trigger_Edge, priority: i32, consume: bool, target_proc: cstring) -> u32,
	unbind_input_action:       proc "c" (self: Hot_Entity, action_name: cstring),
	bind_input_vector:         proc "c" (self: Hot_Entity, is_look: bool, priority: i32, consume: bool, target_proc: cstring) -> u32,
	unbind_input_vector:       proc "c" (self: Hot_Entity, is_look: bool),
	bind_debug_key:            proc "c" (self: Hot_Entity, key_code: i32, trigger: Hot_Trigger_Edge, target_proc: cstring) -> u32,
	unbind_debug_key:          proc "c" (self: Hot_Entity, key_code: i32),
	unbind_all_inputs:         proc "c" (self: Hot_Entity),
	bind_custom_delegate:      proc "c" (self: Hot_Entity, delegate_name: cstring, target_proc: cstring),
	unbind_custom_delegate:    proc "c" (self: Hot_Entity, delegate_name: cstring),
	broadcast_custom_delegate: proc "c" (self: Hot_Entity, delegate_name: cstring, payload_f32: f32),
	get_blueprint_var_ptr:     proc "c" (self: Hot_Entity, var_index: i32) -> rawptr,

	// V3: Persistent Struct/Array POD Blobs, Timers, Safety Fuse & Gameplay Package Bridges
	var_blob_ptr:          proc "c" (self: Hot_Entity, var_name: cstring, byte_size: i32) -> rawptr,
	var_ptr_raw:           proc "c" (self: Hot_Entity, var_name: cstring, pin_type: Hot_Pin_Type) -> rawptr,
	timer_step:            proc "c" (self: Hot_Entity, node_uid: u32, duration: f32, dt: f32, reset: bool, is_cooldown: bool, out_remaining: ^f32) -> bool,
	report_loop_fuse:      proc "c" (self: Hot_Entity, node_uid: u32),
	spawn_prefab:          proc "c" (prefab_guid_str: cstring, world_pos: [3]f32, world_rot: [4]f32) -> Hot_Entity,
	destroy_entity:        proc "c" (target: Hot_Entity),
	ai_find_path_move:     proc "c" (self: Hot_Entity, goal_pos: [3]f32, speed: f32) -> bool,
	ai_check_arrival:      proc "c" (self: Hot_Entity, goal_pos: [3]f32, accept_radius: f32) -> bool,
	physics_raycast:       proc "c" (ignore_self: Hot_Entity, origin: [3]f32, dir: [3]f32, max_dist: f32, channel_mask: u32, out_hit: ^Hot_Raycast_Hit) -> bool,
	physics_overlap_sphere: proc "c" (ignore_self: Hot_Entity, center: [3]f32, radius: f32, channel_mask: u32, out_closest: ^Hot_Entity) -> i32,
	physics_add_impulse:   proc "c" (target: Hot_Entity, impulse: [3]f32, is_vel_change: bool),
	audio_play_spatial_3d: proc "c" (self: Hot_Entity, cue_str: cstring, world_pos: [3]f32, volume: f32, pitch: f32),
	audio_set_bus_send:    proc "c" (bus_name: cstring, send_level: f32, lowpass_hz: f32),
	vfx_emitter_spawn:     proc "c" (self: Hot_Entity, vfx_str: cstring, spawn_rate: f32, burst_count: i32),
	anim_set_ik_target:    proc "c" (self: Hot_Entity, effector_name: cstring, world_target: [3]f32, weight: f32),
	csg_stamp_brush:       proc "c" (world_pos: [3]f32, radius: f32, impulse: f32, cut_mat_str: cstring) -> i32,
	get_unscaled_dt:       proc "c" () -> f32,

	// V4: Host allocators, Sandbox Fault Capture, and Dynamic Float Sequence Bridge
	host_allocator:        runtime.Allocator,
	host_temp_allocator:   runtime.Allocator,
	report_sandbox_fault:  proc "c" (msg: cstring, file: cstring, proc_name: cstring, line: i32),
	var_f32_seq_ptr:       proc "c" (self: Hot_Entity, var_name: cstring, out_len: ^i32, out_cap: ^i32) -> ^f32,
	var_f32_seq_sync:      proc "c" (self: Hot_Entity, var_name: cstring, data: ^f32, length: i32, capacity: i32),

	// V5: Universal Zero-Copy Strided Sequence Bridge (`[]T` / `[dynamic]T` for ANY Odin type/struct)
	var_seq_ptr:           proc "c" (self: Hot_Entity, var_name: cstring, elem_size: i32, elem_align: i32, out_len: ^i32, out_cap: ^i32) -> rawptr,
	var_seq_sync:          proc "c" (self: Hot_Entity, var_name: cstring, data: rawptr, elem_size: i32, elem_align: i32, length: i32, capacity: i32),

	// V6: Async/Latent Blueprint Delay_Timer continuation arming
	timer_arm_async:       proc "c" (self: Hot_Entity, node_uid: u32, done_proc: cstring),

	// V7: 3D World-Space Billboard Debug Print
	print_world_3d:        proc "c" (msg: cstring, world_pos: [3]f32, to_screen: bool, to_log: bool, duration: f32, color: [3]u8, font_scale: f32, key_id: u64),

	// V8: Async Environment Query System (EQS)
	eqs_run_query:         proc "c" (desc: ^Hot_EQS_Query_Desc) -> u64,
	eqs_get_result:        proc "c" (query_id: u64, out_res: ^Hot_EQS_Result) -> bool,

	// V9: Layout-hash-validated persistent per-entity state blob (survives F7 hot-swap)
	get_state_blob:        proc "c" (self: Hot_Entity, state_key: cstring, byte_size: i32, layout_hash: u64, out_was_reset: ^bool) -> rawptr,

	// V10: Unified Destruction & Nonlinear Bend / Dent / Slice / Damage Material API
	destruct_bend:                  proc "c" (world_pos: [3]f32, hit_dir: [3]f32, beam_axis: [3]f32, radius: f32, angle_rad: f32, auto_fracture_rad: f32, out_fractured: ^bool) -> i32,
	destruct_dent:                  proc "c" (world_pos: [3]f32, normal: [3]f32, radius: f32, depth: f32) -> i32,
	destruct_slice:                 proc "c" (world_pos: [3]f32, plane_normal: [3]f32, split_gap: f32, cut_mat_str: cstring) -> i32,
	destruct_paint_damage_material: proc "c" (target: Hot_Entity, mat_str: cstring, strain_threshold: f32) -> bool,

	// V11: Hot Cartridge V2 — Field-Migrated Stateful Native Scripts & Cartridge Generation Tracking
	get_migrated_state_blob: proc "c" (
		self:             Hot_Entity,
		state_key:        cstring,
		schema:           ^Hot_State_Schema_Desc,
		cartridge_gen:    i32,
		out_was_reset:    ^bool,
		out_was_migrated: ^bool,
		out_gen_advanced: ^bool,
	) -> rawptr,
	active_cartridge_gen: proc "c" () -> i32,

	// V12: Atomic Transform Euler/Axes
	get_local_euler:     proc "c" (self: Hot_Entity) -> [3]f32,
	set_local_euler:     proc "c" (self: Hot_Entity, euler_deg: [3]f32),

	// V13: GPU-Only AAA SDF Particle Engine
	vfx_emit_burst:    proc "c" (target: Hot_Entity, count: i32, pos_override: [3]f32, has_pos_override: bool),
	vfx_set_rate:      proc "c" (target: Hot_Entity, spawn_rate: f32),
	vfx_set_color:     proc "c" (target: Hot_Entity, color_start: [4]f32, color_end: [4]f32),
	vfx_set_attractor: proc "c" (target: Hot_Entity, attractor_pos: [3]f32, strength: f32),
	vfx_set_wind:      proc "c" (wind: [3]f32),
	vfx_bind_contact:  proc "c" (target: Hot_Entity, proc_name: cstring),

	// V14: First-Class Entity-Scoped Async Delay
	delay_schedule:    proc "c" (self: Hot_Entity, seconds: f32, target_proc: cstring, timer_id: u32),

	// V15: 16-Byte bit_field Hot-Input Table, Lazy Branch-Trimming & Local-Enum State Masks
	hot_input_bind:               proc "c" (self: Hot_Entity, action_name: cstring, target_proc: cstring, edge: Hot_Trigger_Edge, priority: u8, state_mask: u32, passthrough: bool) -> Hot_Input_Handle,
	hot_input_bind_vector:        proc "c" (self: Hot_Entity, is_look: bool, target_proc: cstring, priority: u8, state_mask: u32, passthrough: bool) -> Hot_Input_Handle,
	hot_input_bind_batch:         proc "c" (self: Hot_Entity, descs: [^]Hot_Input_Desc, count: i32) -> i32,
	hot_input_swap:               proc "c" (handle: Hot_Input_Handle, target_proc: cstring) -> bool,
	hot_input_set_active:         proc "c" (handle: Hot_Input_Handle, active: bool) -> bool,
	hot_input_unbind:             proc "c" (handle: Hot_Input_Handle) -> bool,
	hot_input_set_mask:           proc "c" (self: Hot_Entity, mask: u32),
	hot_input_set_flag_bit:       proc "c" (self: Hot_Entity, bit_mask: u32),
	hot_input_clear_flag_bit:     proc "c" (self: Hot_Entity, bit_mask: u32),
	hot_input_get_mask:           proc "c" (self: Hot_Entity) -> u32,
	hot_input_set_entity_enabled: proc "c" (self: Hot_Entity, enabled: bool),
	hot_input_bind_id:            proc "c" (self: Hot_Entity, action_id: u8, target_proc: cstring, edge: Hot_Trigger_Edge, priority: u8, state_mask: u32, passthrough: bool) -> Hot_Input_Handle,
	hot_input_action_id:          proc "c" (action_name: cstring) -> u8,

	// V16: Odin-Idiomatic Entity A <-> Entity B Comms, Gameplay Tags, Hierarchy, Multi-Overlap & Direct Physics Events
	try_state_blob:             proc "c" (self: Hot_Entity, state_key: cstring, layout_hash: u64, byte_size: i32) -> rawptr,
	has_tag:                    proc "c" (self: Hot_Entity, tag_name: cstring) -> bool,
	add_tag:                    proc "c" (self: Hot_Entity, tag_name: cstring) -> Hot_Gameplay_Tag,
	remove_tag:                 proc "c" (self: Hot_Entity, tag_name: cstring) -> bool,
	find_by_tag:                proc "c" (tag_name: cstring, out_buf: [^]Hot_Entity, max_count: i32) -> i32,
	get_parent:                 proc "c" (self: Hot_Entity) -> Hot_Entity,
	get_children:               proc "c" (self: Hot_Entity, out_buf: [^]Hot_Entity, max_count: i32) -> i32,
	get_name:                   proc "c" (self: Hot_Entity, out_buf: [^]u8, buf_len: i32) -> i32,
	physics_overlap_sphere_all: proc "c" (ignore_self: Hot_Entity, center: [3]f32, radius: f32, channel_mask: u32, out_buf: [^]Hot_Entity, max_count: i32) -> i32,
	bind_delegate_listener:     proc "c" (emitter: Hot_Entity, delegate_name: cstring, listener: Hot_Entity, target_proc: cstring),
	unbind_delegate_listener:   proc "c" (emitter: Hot_Entity, delegate_name: cstring, listener: Hot_Entity),
	bind_on_hit:                proc "c" (self: Hot_Entity, target_proc: cstring),
	unbind_on_hit:              proc "c" (self: Hot_Entity),
	bind_on_overlap:            proc "c" (self: Hot_Entity, target_proc: cstring),
	unbind_on_overlap:          proc "c" (self: Hot_Entity),

	// V17: Tag-Routed POD Gameplay Event Bus (`Hot_Gameplay_Event`)
	emit_gameplay_event:        proc "c" (tag_name: cstring, sender, target: Hot_Entity, vec: [4]f32, flags: u32) -> Hot_Gameplay_Tag,
	poll_gameplay_events:       proc "c" (tag_prefix: cstring, target_filter: Hot_Entity, out_buf: [^]Hot_Gameplay_Event, max_count: i32) -> i32,
	bind_on_gameplay_event:     proc "c" (listener: Hot_Entity, tag_prefix: cstring, target_proc: cstring),
	unbind_on_gameplay_event:   proc "c" (listener: Hot_Entity, tag_prefix: cstring),

	// V18: Cheap Physics Tracing (LoS, Multi-Hit, Swept Sphere/Capsule, World SDF) & Timed `.Game` Debug Draw
	physics_line_of_sight:      proc "c" (ignore_self: Hot_Entity, from, to: [3]f32, channel_mask: u32) -> bool,
	physics_raycast_all:        proc "c" (ignore_self: Hot_Entity, origin, dir: [3]f32, max_dist: f32, channel_mask: u32, out_buf: [^]Hot_Raycast_Hit, max_count: i32) -> i32,
	physics_sphere_cast:        proc "c" (ignore_self: Hot_Entity, origin, dir: [3]f32, radius, max_dist: f32, channel_mask: u32, out_hit: ^Hot_Raycast_Hit) -> bool,
	physics_capsule_cast:       proc "c" (ignore_self: Hot_Entity, p0, p1: [3]f32, radius: f32, dir: [3]f32, max_dist: f32, channel_mask: u32, out_hit: ^Hot_Raycast_Hit) -> bool,
	physics_sample_sdf:         proc "c" (world_pos: [3]f32, out_normal: ^[3]f32) -> f32,
	debug_draw_line:            proc "c" (a, b: [3]f32, color: [4]f32, duration: f32),
	debug_draw_ray:             proc "c" (origin, dir: [3]f32, length: f32, color: [4]f32, duration: f32),
	debug_draw_sphere:          proc "c" (center: [3]f32, radius: f32, color: [4]f32, duration: f32),
	debug_draw_box:             proc "c" (center, size: [3]f32, color: [4]f32, duration: f32),
	debug_draw_capsule:         proc "c" (a, b: [3]f32, radius: f32, color: [4]f32, duration: f32),

	// V19: Surface Tags, Delayed Gameplay Events, Surface-Spreading VFX & Water Ripples
	get_surface_tag:            proc "c" (entity: Hot_Entity) -> Hot_Gameplay_Tag,
	tag_make:                   proc "c" (tag_name: cstring) -> Hot_Gameplay_Tag,
	tag_matches:                proc "c" (tag: Hot_Gameplay_Tag, prefix_name: cstring) -> bool,
	emit_gameplay_event_delayed:proc "c" (tag_name: cstring, sender, target: Hot_Entity, vec: [4]f32, flags: u32, delay_sec: f32) -> Hot_Gameplay_Tag,
	vfx_spawn_on_entity_surface:proc "c" (target: Hot_Entity, origin_world: [3]f32, preset_u8: u8, spread_radius: f32) -> Hot_Entity,
	water_add_ripple:           proc "c" (water_entity: Hot_Entity, world_pos: [3]f32, strength: f32) -> bool,

	// V20: Gameplay CSG Mesh Stamp (u8 quality 1..255), Physics-Aware Impact & Targeted Entity Stamp/Slice
	csg_mesh_stamp:             proc "c" (target: Hot_Entity, shape: Hot_CSG_Stamp_Shape, world_pos: [3]f32, world_rot: [4]f32, size: [3]f32, quality: u8, cut_mat_str: cstring) -> i32,
	csg_mesh_stamp_impact:      proc "c" (target: Hot_Entity, hit_pos: [3]f32, hit_normal: [3]f32, impulse: f32, radius: f32, quality: u8, cut_mat_str: cstring) -> i32,
	csg_stamp_entity:           proc "c" (target: Hot_Entity, world_pos: [3]f32, radius: f32, impulse: f32, cut_mat_str: cstring) -> i32,
	csg_slice_entity:           proc "c" (target: Hot_Entity, world_pos: [3]f32, plane_normal: [3]f32, split_gap: f32, cut_mat_str: cstring) -> i32,

	// V21: Safe Script-Facing Async Compute & Generic Raw-Byte File I/O (`hot.async_*`)
	async_for:                  proc "c" (count: i32, batch_size: i32, user_data: rawptr, worker_proc: Hot_Async_Range_Fn),
	async_dispatch:             proc "c" (self: Hot_Entity, user_data: rawptr, worker_proc: Hot_Async_Work_Fn, done_event_tag: cstring),
	async_read_file:            proc "c" (path: cstring) -> Hot_Async_Read_Handle,
	async_poll_read:            proc "c" (handle: Hot_Async_Read_Handle, out_ptr: ^rawptr, out_len: ^i32, out_done: ^bool) -> bool,
	async_free_read:            proc "c" (handle: Hot_Async_Read_Handle),
	async_write_file:           proc "c" (path: cstring, data_ptr: rawptr, data_len: i32) -> bool,

	// V22: Composable Movement Primitives, RigidBody Force/Torque/Velocity, Gravity Sampling & Nav Steering
	move_depenetrate:           proc "c" (self: Hot_Entity, pos: [3]f32, shape: Move_Shape, channel_mask: u32, iters: i32, out_pos: ^[3]f32) -> bool,
	move_probe_surface:         proc "c" (self: Hot_Entity, pos: [3]f32, shape: Move_Shape, dir: [3]f32, max_dist, max_slope_deg: f32, channel_mask: u32, out_contact: ^Surface_Contact) -> bool,
	move_collide_and_slide:     proc "c" (self: Hot_Entity, pos, vel: [3]f32, shape: Move_Shape, cfg: Slide_Config, dt: f32, out_res: ^Slide_Result) -> bool,
	move_try_step_up:           proc "c" (self: Hot_Entity, pos, delta: [3]f32, shape: Move_Shape, max_step, max_slope_deg: f32, channel_mask: u32, out_pos: ^[3]f32) -> bool,
	move_stick_to_surface:      proc "c" (self: Hot_Entity, pos: [3]f32, shape: Move_Shape, snap_dist, max_slope_deg: f32, channel_mask: u32, out_pos: ^[3]f32, out_contact: ^Surface_Contact) -> bool,
	physics_get_velocity:       proc "c" (target: Hot_Entity, out_lin_vel, out_ang_vel: ^[3]f32) -> bool,
	physics_set_velocity:       proc "c" (target: Hot_Entity, lin_vel, ang_vel: [3]f32),
	physics_add_force_at_point: proc "c" (target: Hot_Entity, force, world_point: [3]f32, dt: f32),
	physics_add_torque:         proc "c" (target: Hot_Entity, torque: [3]f32, dt: f32),
	physics_sample_gravity:     proc "c" (world_pos: [3]f32, out_gravity: ^[3]f32) -> bool,
	ai_get_desired_velocity:    proc "c" (self: Hot_Entity, out_vel: ^[3]f32) -> bool,

	// V23: Scene/App, SaveGame, Camera/Cursor, Game UI, Animation/Sequencer, Expanded Audio,
	//      Synchronous Input/Remap, Physics Axis Locks & Generic RTTI Component Field Reflection
	scene_load:                 proc "c" (scene_path: cstring) -> bool,
	scene_load_additive:        proc "c" (scene_path: cstring) -> bool,
	scene_unload:               proc "c" (scene_path: cstring) -> bool,
	scene_reload_active:        proc "c" () -> bool,
	scene_active_name:          proc "c" (out_buf: [^]u8, out_cap: i32) -> i32,
	scene_find_by_name:         proc "c" (name: cstring) -> Hot_Entity,
	scene_set_parent:           proc "c" (child, parent: Hot_Entity) -> bool,
	scene_set_world_pos:        proc "c" (e: Hot_Entity, p: [3]f32),
	scene_set_world_rot:        proc "c" (e: Hot_Entity, q: [4]f32),
	scene_set_active:           proc "c" (e: Hot_Entity, active: bool),
	app_quit:                   proc "c" (),
	app_set_fullscreen:         proc "c" (enabled: bool),
	app_set_window_size:        proc "c" (w, h: i32),
	app_set_vsync:              proc "c" (enabled: bool),
	app_set_present_mode:       proc "c" (mode: u8),
	app_is_fullscreen:          proc "c" () -> bool,
	app_set_borderless:         proc "c" (enabled: bool),

	save_begin_slot:            proc "c" (slot_name: cstring) -> bool,
	save_commit_slot:           proc "c" (slot_name: cstring) -> bool,
	save_has_slot:              proc "c" (slot_name: cstring) -> bool,
	save_delete_slot:           proc "c" (slot_name: cstring) -> bool,
	save_has_key:               proc "c" (key: cstring) -> bool,
	save_set_int:               proc "c" (key: cstring, val: i64),
	save_get_int:               proc "c" (key: cstring, fallback: i64) -> i64,
	save_set_f32:               proc "c" (key: cstring, val: f32),
	save_get_f32:               proc "c" (key: cstring, fallback: f32) -> f32,
	save_set_bool:              proc "c" (key: cstring, val: bool),
	save_get_bool:              proc "c" (key: cstring, fallback: bool) -> bool,
	save_set_vec3:              proc "c" (key: cstring, val: [3]f32),
	save_get_vec3:              proc "c" (key: cstring, fallback: [3]f32) -> [3]f32,
	save_set_string:            proc "c" (key: cstring, val: cstring),
	save_get_string:            proc "c" (key: cstring, out_buf: [^]u8, out_cap: i32, fallback: cstring) -> i32,

	cam_active:                 proc "c" () -> Hot_Entity,
	cam_set_active:             proc "c" (target: Hot_Entity) -> bool,
	cam_set_fov:                proc "c" (target: Hot_Entity, fov_deg: f32),
	cam_get_fov:                proc "c" (target: Hot_Entity) -> f32,
	cam_add_shake:              proc "c" (trauma: f32, duration: f32),
	cam_screen_to_world_ray:    proc "c" (screen_px: [2]f32, out_origin, out_dir: ^[3]f32) -> bool,
	cam_world_to_screen:        proc "c" (world_pos: [3]f32, out_screen: ^[2]f32) -> bool,
	cam_set_cursor_locked:      proc "c" (locked: bool),
	cam_is_cursor_locked:       proc "c" () -> bool,

	ui_set_text:                proc "c" (target: Hot_Entity, text: cstring),
	ui_set_color:               proc "c" (target: Hot_Entity, rgba: [4]f32),
	ui_set_fill:                proc "c" (target: Hot_Entity, amount_0_to_1: f32),
	ui_set_visible:             proc "c" (target: Hot_Entity, visible: bool),
	ui_bind_on_click:           proc "c" (target: Hot_Entity, target_proc: cstring),
	ui_unbind_on_click:         proc "c" (target: Hot_Entity),
	ui_is_pointer_over:         proc "c" () -> bool,
	ui_set_selected:            proc "c" (target: Hot_Entity),

	anim_play:                  proc "c" (target: Hot_Entity, clip_or_state: cstring, fade_sec: f32, layer: i32) -> bool,
	anim_stop:                  proc "c" (target: Hot_Entity, layer: i32),
	anim_set_speed:             proc "c" (target: Hot_Entity, speed: f32),
	anim_set_blend_param:       proc "c" (target: Hot_Entity, entry_name: cstring, value: f32) -> bool,
	anim_is_playing:            proc "c" (target: Hot_Entity) -> bool,
	anim_get_time:              proc "c" (target: Hot_Entity) -> f32,
	anim_play_sequence:         proc "c" (target: Hot_Entity) -> bool,
	anim_stop_sequence:         proc "c" (target: Hot_Entity),

	audio_play_2d:              proc "c" (cue_str: cstring, volume, pitch: f32, bus_name: cstring, loop: bool) -> u32,
	audio_play_3d_handle:       proc "c" (cue_str: cstring, world_pos: [3]f32, volume, pitch: f32, bus_name: cstring, loop: bool) -> u32,
	audio_stop_voice:           proc "c" (voice_id: u32, fade_ms: i32),
	audio_pause_voice:          proc "c" (voice_id: u32, paused: bool),
	audio_set_voice_pos:        proc "c" (voice_id: u32, world_pos: [3]f32),
	audio_set_voice_vol_pitch:  proc "c" (voice_id: u32, volume, pitch: f32),
	audio_is_voice_playing:     proc "c" (voice_id: u32) -> bool,

	input_is_action_down:       proc "c" (action_name: cstring) -> bool,
	input_is_action_pressed:    proc "c" (action_name: cstring) -> bool,
	input_is_action_released:   proc "c" (action_name: cstring) -> bool,
	input_get_move_vector:      proc "c" () -> [2]f32,
	input_get_look_vector:      proc "c" () -> [2]f32,
	input_rebind_action_key:    proc "c" (action_name: cstring, key_code: i32) -> bool,
	input_rebind_action_chord:  proc "c" (action_name: cstring, slot: i32, kind: u8, code: u16, mods: u8) -> bool,

	physics_set_axis_locks:     proc "c" (target: Hot_Entity, lock_bits: u8),
	physics_get_axis_locks:     proc "c" (target: Hot_Entity) -> u8,

	comp_has_by_name:           proc "c" (target: Hot_Entity, comp_name: cstring) -> bool,
	comp_get_field_slot:        proc "c" (target: Hot_Entity, comp_name, field_name: cstring, out_slot: ^Hot_Slot) -> bool,
	comp_set_field_slot:        proc "c" (target: Hot_Entity, comp_name, field_name: cstring, val: ^Hot_Slot) -> bool,
	invoke_hot_proc:            proc "c" (proc_name: cstring, self: Hot_Entity, dt: f32, frame: ^Hot_Call_Frame) -> bool,
	intern_persistent_cstr:     proc "c" (data: rawptr, length: i32) -> cstring,
}

// Canonical C-ABI entry signature for every hot-swappable procedure & transpiled `.mhgraph`.
Hot_Proc_Fn :: #type proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, dt: f32, frame: ^Hot_Call_Frame)

// Invokes a registered `@(hot_proc)` / `@(bp_node)` procedure by name through the active Engine_Hot_API.
call_hot_proc :: proc(self: Hot_Entity, dt: f32, proc_name: string, frame: ^Hot_Call_Frame) -> bool {
	api := current_api()
	if api == nil || api.invoke_hot_proc == nil || proc_name == "" do return false
	buf: [256]u8
	return api.invoke_hot_proc(_to_cstr(proc_name, buf[:], api), self, dt, frame)
}

audio_play_spatial_3d :: proc(self: Hot_Entity, cue: string, world_pos: [3]f32, volume: f32 = 1.0, pitch: f32 = 1.0) {
	api := current_api()
	if api == nil || api.audio_play_spatial_3d == nil do return
	buf: [256]u8
	api.audio_play_spatial_3d(self, _to_cstr(cue, buf[:], api), world_pos, volume, pitch)
}

audio_set_bus_send :: proc(bus_name: string, send_level: f32, lowpass_hz: f32 = 22000.0) {
	api := current_api()
	if api == nil || api.audio_set_bus_send == nil do return
	buf: [128]u8
	api.audio_set_bus_send(_to_cstr(bus_name, buf[:], api), send_level, lowpass_hz)
}

vfx_emitter_spawn :: proc(self: Hot_Entity, vfx_name: string, spawn_rate: f32, burst_count: i32) {
	api := current_api()
	if api == nil || api.vfx_emitter_spawn == nil do return
	buf: [256]u8
	api.vfx_emitter_spawn(self, _to_cstr(vfx_name, buf[:], api), spawn_rate, burst_count)
}

anim_set_ik_target :: proc(self: Hot_Entity, effector: string, world_target: [3]f32, weight: f32) {
	api := current_api()
	if api == nil || api.anim_set_ik_target == nil do return
	buf: [128]u8
	api.anim_set_ik_target(self, _to_cstr(effector, buf[:], api), world_target, weight)
}

csg_stamp_brush :: proc(world_pos: [3]f32, radius: f32, impulse: f32, cut_mat: string = "") -> i32 {
	api := current_api()
	if api == nil || api.csg_stamp_brush == nil do return 0
	buf: [256]u8
	return api.csg_stamp_brush(world_pos, radius, impulse, _to_cstr(cut_mat, buf[:], api))
}

destruct_slice :: proc(world_pos: [3]f32, plane_normal: [3]f32, split_gap: f32, cut_mat: string = "") -> i32 {
	api := current_api()
	if api == nil || api.destruct_slice == nil do return 0
	buf: [256]u8
	return api.destruct_slice(world_pos, plane_normal, split_gap, _to_cstr(cut_mat, buf[:], api))
}

destruct_paint_damage_material :: proc(target: Hot_Entity, mat_name: string, strain_threshold: f32) -> bool {
	api := current_api()
	if api == nil || api.destruct_paint_damage_material == nil do return false
	buf: [256]u8
	return api.destruct_paint_damage_material(target, _to_cstr(mat_name, buf[:], api), strain_threshold)
}

// =============================================================================
// Ergonomic Helpers for Scoped Odin Function Nodes & Hot Scripts
// =============================================================================
// Every user-facing helper supports BOTH:
//   1. Explicit `api` C-ABI style:   `hot.set_pos(api, self, p)`
//   2. Context-implicit Odin style: `hot.set_pos(self, p)` / `hot.print("hi")`
//      (reads `api := (^Engine_Hot_API)(context.user_ptr)` set by `make_script_context`).

current_api :: #force_inline proc() -> ^Engine_Hot_API {
	return (^Engine_Hot_API)(context.user_ptr)
}

@(private = "file")
@(thread_local)
_tls_current_entity: Hot_Entity

// Returns the currently executing script entity (`Hot_Entity`) for Clean `.odin` V2 procs (`on_init`, `on_tick`, custom events).
self :: #force_inline proc "c" () -> Hot_Entity {
	return _tls_current_entity
}

// Sets the active script entity on the calling thread and returns the previous value for scoped restore.
set_current_entity :: #force_inline proc "c" (e: Hot_Entity) -> Hot_Entity {
	prev := _tls_current_entity
	_tls_current_entity = e
	return prev
}

@(private = "file")
_to_cstr :: proc(s: string, stack_buf: []byte, api: ^Engine_Hot_API = nil) -> cstring {
	if len(s) == 0 do return cstring("")
	if len(s) < len(stack_buf) {
		return _copy_cstr_buf(stack_buf, s)
	}
	alloc := context.temp_allocator
	if api != nil && api.host_temp_allocator.procedure != nil {
		alloc = api.host_temp_allocator
	}
	if buf, err := runtime.mem_alloc(len(s) + 1, 1, alloc); err == .None && len(buf) == len(s) + 1 {
		copy(buf[:len(s)], s)
		buf[len(s)] = 0
		return cstring(raw_data(buf))
	}
	return _copy_cstr_buf(stack_buf, s)
}

// Shared zero-alloc / host-temp cstring helpers for L0 domain packages (`phys`, `csg`, `vfx`, `audio`).
to_cstr_temp :: #force_inline proc(s: string, stack_buf: []byte, api: ^Engine_Hot_API = nil) -> cstring {
	return _to_cstr(s, stack_buf, api)
}
copy_cstr_buf :: #force_inline proc "contextless" (dst: []byte, s: string) -> cstring {
	return _copy_cstr_buf(dst, s)
}

get_pos_api :: #force_inline proc "c" (api: ^Engine_Hot_API, e: Hot_Entity) -> [3]f32 {
	if api == nil || api.get_local_position == nil do return {}
	return api.get_local_position(e)
}
get_pos_ctx :: #force_inline proc(e: Hot_Entity) -> [3]f32 {
	return get_pos_api(current_api(), e)
}
get_pos :: proc{get_pos_api, get_pos_ctx}

set_pos_api :: #force_inline proc "c" (api: ^Engine_Hot_API, e: Hot_Entity, p: [3]f32) {
	if api != nil && api.set_local_position != nil {
		api.set_local_position(e, p)
	}
}
set_pos_ctx :: #force_inline proc(e: Hot_Entity, p: [3]f32) {
	set_pos_api(current_api(), e, p)
}
set_pos :: proc{set_pos_api, set_pos_ctx}

pos_ref_api :: #force_inline proc "c" (api: ^Engine_Hot_API, e: Hot_Entity) -> ^[3]f32 {
	if api == nil || api.ptr_local_position == nil do return nil
	return api.ptr_local_position(e)
}
pos_ref_ctx :: #force_inline proc(e: Hot_Entity) -> ^[3]f32 {
	return pos_ref_api(current_api(), e)
}
pos_ref :: proc{pos_ref_api, pos_ref_ctx}

get_rot_api :: #force_inline proc "c" (api: ^Engine_Hot_API, e: Hot_Entity) -> [4]f32 {
	if api == nil || api.get_local_rotation == nil do return {0, 0, 0, 1}
	return api.get_local_rotation(e)
}
get_rot_ctx :: #force_inline proc(e: Hot_Entity) -> [4]f32 {
	return get_rot_api(current_api(), e)
}
get_rot :: proc{get_rot_api, get_rot_ctx}

set_rot_api :: #force_inline proc "c" (api: ^Engine_Hot_API, e: Hot_Entity, q: [4]f32) {
	if api != nil && api.set_local_rotation != nil {
		api.set_local_rotation(e, q)
	}
}
set_rot_ctx :: #force_inline proc(e: Hot_Entity, q: [4]f32) {
	set_rot_api(current_api(), e, q)
}
set_rot :: proc{set_rot_api, set_rot_ctx}

get_scale_api :: #force_inline proc "c" (api: ^Engine_Hot_API, e: Hot_Entity) -> [3]f32 {
	if api == nil || api.get_local_scale == nil do return {1, 1, 1}
	return api.get_local_scale(e)
}
get_scale_ctx :: #force_inline proc(e: Hot_Entity) -> [3]f32 {
	return get_scale_api(current_api(), e)
}
get_scale :: proc{get_scale_api, get_scale_ctx}

set_scale_api :: #force_inline proc "c" (api: ^Engine_Hot_API, e: Hot_Entity, s: [3]f32) {
	if api != nil && api.set_local_scale != nil {
		api.set_local_scale(e, s)
	}
}
set_scale_ctx :: #force_inline proc(e: Hot_Entity, s: [3]f32) {
	set_scale_api(current_api(), e, s)
}
set_scale :: proc{set_scale_api, set_scale_ctx}

entity_valid_api :: #force_inline proc "c" (api: ^Engine_Hot_API, e: Hot_Entity) -> bool {
	if api == nil || api.entity_valid == nil do return false
	return api.entity_valid(e)
}
entity_valid_ctx :: #force_inline proc(e: Hot_Entity) -> bool {
	return entity_valid_api(current_api(), e)
}
entity_valid :: proc{entity_valid_api, entity_valid_ctx}

get_world_pos_api :: #force_inline proc "c" (api: ^Engine_Hot_API, e: Hot_Entity) -> [3]f32 {
	if api == nil || api.get_world_position == nil do return {}
	return api.get_world_position(e)
}
get_world_pos_ctx :: #force_inline proc(e: Hot_Entity) -> [3]f32 {
	return get_world_pos_api(current_api(), e)
}
get_world_pos :: proc{get_world_pos_api, get_world_pos_ctx}

get_forward_api :: #force_inline proc "c" (api: ^Engine_Hot_API, e: Hot_Entity) -> [3]f32 {
	if api == nil || api.get_forward == nil do return {0, 0, -1}
	return api.get_forward(e)
}
get_forward_ctx :: #force_inline proc(e: Hot_Entity) -> [3]f32 {
	return get_forward_api(current_api(), e)
}
get_forward :: proc{get_forward_api, get_forward_ctx}

get_up_api :: #force_inline proc "c" (api: ^Engine_Hot_API, e: Hot_Entity) -> [3]f32 {
	if api == nil || api.get_up == nil do return {0, 1, 0}
	return api.get_up(e)
}
get_up_ctx :: #force_inline proc(e: Hot_Entity) -> [3]f32 {
	return get_up_api(current_api(), e)
}
get_up :: proc{get_up_api, get_up_ctx}

get_right_api :: #force_inline proc "c" (api: ^Engine_Hot_API, e: Hot_Entity) -> [3]f32 {
	if api == nil || api.get_right == nil do return {1, 0, 0}
	return api.get_right(e)
}
get_right_ctx :: #force_inline proc(e: Hot_Entity) -> [3]f32 {
	return get_right_api(current_api(), e)
}
get_right :: proc{get_right_api, get_right_ctx}

get_local_euler_api :: #force_inline proc "c" (api: ^Engine_Hot_API, e: Hot_Entity) -> [3]f32 {
	if api == nil || api.get_local_euler == nil do return {}
	return api.get_local_euler(e)
}
get_local_euler_ctx :: #force_inline proc(e: Hot_Entity) -> [3]f32 {
	return get_local_euler_api(current_api(), e)
}
get_local_euler :: proc{get_local_euler_api, get_local_euler_ctx}

set_local_euler_api :: #force_inline proc "c" (api: ^Engine_Hot_API, e: Hot_Entity, euler_deg: [3]f32) {
	if api != nil && api.set_local_euler != nil {
		api.set_local_euler(e, euler_deg)
	}
}
set_local_euler_ctx :: #force_inline proc(e: Hot_Entity, euler_deg: [3]f32) {
	set_local_euler_api(current_api(), e, euler_deg)
}
set_local_euler :: proc{set_local_euler_api, set_local_euler_ctx}

set_object_timescale_api :: #force_inline proc "c" (api: ^Engine_Hot_API, e: Hot_Entity, s: f32) {
	if api != nil && api.set_object_time_scale != nil {
		api.set_object_time_scale(e, s)
	}
}
set_object_timescale_ctx :: #force_inline proc(e: Hot_Entity, s: f32) {
	set_object_timescale_api(current_api(), e, s)
}
set_object_timescale :: proc{set_object_timescale_api, set_object_timescale_ctx}

get_time_scale_api :: #force_inline proc "c" (api: ^Engine_Hot_API) -> f32 {
	if api == nil || api.get_time_scale == nil do return 1.0
	return api.get_time_scale()
}
get_time_scale_ctx :: #force_inline proc() -> f32 {
	return get_time_scale_api(current_api())
}
get_time_scale :: proc{get_time_scale_api, get_time_scale_ctx}

set_time_scale_api :: #force_inline proc "c" (api: ^Engine_Hot_API, scale: f32) {
	if api != nil && api.set_time_scale != nil {
		api.set_time_scale(scale)
	}
}
set_time_scale_ctx :: #force_inline proc(scale: f32) {
	set_time_scale_api(current_api(), scale)
}
set_time_scale :: proc{set_time_scale_api, set_time_scale_ctx}

get_unscaled_dt_api :: #force_inline proc "c" (api: ^Engine_Hot_API) -> f32 {
	if api == nil || api.get_unscaled_dt == nil do return 0.0
	return api.get_unscaled_dt()
}
get_unscaled_dt_ctx :: #force_inline proc() -> f32 {
	return get_unscaled_dt_api(current_api())
}
get_unscaled_dt :: proc{get_unscaled_dt_api, get_unscaled_dt_ctx}

get_object_timescale_api :: #force_inline proc "c" (api: ^Engine_Hot_API, e: Hot_Entity) -> f32 {
	if api == nil || api.get_object_time_scale == nil do return 1.0
	return api.get_object_time_scale(e)
}
get_object_timescale_ctx :: #force_inline proc(e: Hot_Entity) -> f32 {
	return get_object_timescale_api(current_api(), e)
}
get_object_timescale :: proc{get_object_timescale_api, get_object_timescale_ctx}

get_object_dt_api :: #force_inline proc "c" (api: ^Engine_Hot_API, e: Hot_Entity, raw_dt: f32) -> f32 {
	if api == nil || api.get_object_dt == nil do return raw_dt
	return api.get_object_dt(e, raw_dt)
}
get_object_dt_ctx :: #force_inline proc(e: Hot_Entity, raw_dt: f32) -> f32 {
	return get_object_dt_api(current_api(), e, raw_dt)
}
get_object_dt :: proc{get_object_dt_api, get_object_dt_ctx}

damp_f32 :: #force_inline proc "c" (current, target, speed, dt: f32) -> f32 {
	return linalg.lerp(current, target, 1.0 - math.exp(-max(speed, 0.0) * max(dt, 0.0)))
}

damp_vec2 :: #force_inline proc "c" (current, target: [2]f32, lambda, dt: f32) -> [2]f32 {
	alpha := 1.0 - math.exp(-max(lambda, 0.0) * max(dt, 0.0))
	return linalg.lerp(current, target, alpha)
}

damp_vec3 :: #force_inline proc "c" (current, target: [3]f32, speed, dt: f32) -> [3]f32 {
	alpha := 1.0 - math.exp(-max(speed, 0.0) * max(dt, 0.0))
	return linalg.lerp(current, target, alpha)
}

damp_quat :: #force_inline proc "c" (current, target: quaternion128, lambda, dt: f32) -> quaternion128 {
	alpha := 1.0 - math.exp(-max(lambda, 0.0) * max(dt, 0.0))
	dot := current.x * target.x + current.y * target.y + current.z * target.z + current.w * target.w
	t := target
	if dot < 0.0 {
		t = -target
	}
	res := quaternion(
		x = math.lerp(current.x, t.x, alpha),
		y = math.lerp(current.y, t.y, alpha),
		z = math.lerp(current.z, t.z, alpha),
		w = math.lerp(current.w, t.w, alpha),
	)
	mag := math.sqrt(res.x * res.x + res.y * res.y + res.z * res.z + res.w * res.w)
	if mag > 1e-8 {
		inv := 1.0 / mag
		return quaternion(x = res.x * inv, y = res.y * inv, z = res.z * inv, w = res.w * inv)
	}
	return quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
}

spring_f32_critically_damped :: #force_inline proc "c" (val: ^f32, vel: ^f32, target: f32, omega: f32, dt: f32) {
	if val == nil || vel == nil || dt <= 0.0 do return
	w := max(omega, f32(0.001))
	x := val^ - target
	v := vel^
	exp_term := math.exp(-w * dt)
	temp := (v + w * x) * dt
	val^ = target + (x + temp) * exp_term
	vel^ = (v - w * temp) * exp_term
}

spring_vec3_critically_damped :: #force_inline proc "c" (val: ^[3]f32, vel: ^[3]f32, target: [3]f32, omega: f32, dt: f32) {
	if val == nil || vel == nil || dt <= 0.0 do return
	w := max(omega, f32(0.001))
	x := val^ - target
	v := vel^
	exp_term := math.exp(-w * dt)
	temp := (v + w * x) * dt
	val^ = target + (x + temp) * exp_term
	vel^ = (v - w * temp) * exp_term
}

// Safely materializes a `By_Reference` scalar slot into a `Copy_Value` slot using `s.pin_type`
// and `s.byte_size` so cross-type reads never perform an out-of-bounds pointer cast.
@(private = "file")
_slot_deref_scalar :: #force_inline proc "c" (s: ^Hot_Slot) -> Hot_Slot {
	if s.pass_mode != .By_Reference || s.ref_ptr == nil do return s^
	out := Hot_Slot{pin_type = s.pin_type, pass_mode = .Copy_Value, flags = s.flags}
	#partial switch s.pin_type {
	case .Float:  out.val_f32  = (cast(^f32)s.ref_ptr)^
	case .F64:    out.val_f64  = (cast(^f64)s.ref_ptr)^
	case .Bool:   out.val_bool = (cast(^bool)s.ref_ptr)^
	case .Int:    out.val_int  = (cast(^i32)s.ref_ptr)^
	case .Int64:  out.val_i64  = (cast(^i64)s.ref_ptr)^
	case .U8:     out.val_u8   = (cast(^u8)s.ref_ptr)^
	case .I8:     out.val_i8   = (cast(^i8)s.ref_ptr)^
	case .U16:    out.val_u16  = (cast(^u16)s.ref_ptr)^
	case .I16:    out.val_i16  = (cast(^i16)s.ref_ptr)^
	case .U32, .Gameplay_Tag:
		out.val_u32 = (cast(^u32)s.ref_ptr)^
	case .U64:    out.val_u64  = (cast(^u64)s.ref_ptr)^
	case .Enum_U8, .BitSet_U8:
		is_signed := s.pin_type == .Enum_U8 && (s.flags & HOT_SLOT_FLAG_SIGNED) != 0
		switch s.byte_size {
		case 2: out.val_u64 = is_signed ? transmute(u64)i64((cast(^i16)s.ref_ptr)^) : u64((cast(^u16)s.ref_ptr)^)
		case 4: out.val_u64 = is_signed ? transmute(u64)i64((cast(^i32)s.ref_ptr)^) : u64((cast(^u32)s.ref_ptr)^)
		case 8: out.val_u64 = (cast(^u64)s.ref_ptr)^
		case:   out.val_u64 = is_signed ? transmute(u64)i64((cast(^i8)s.ref_ptr)^)  : u64((cast(^u8)s.ref_ptr)^)
		}
	case:
		return s^
	}
	return out
}

// Slot readers/writers used by transpiled `.mhgraph` / `.bodin` wrappers to unpack `● Copy` vs `◆ ^Ref` pins cleanly.
slot_read_f32 :: #force_inline proc "c" (s: ^Hot_Slot) -> f32 {
	v := _slot_deref_scalar(s)
	#partial switch v.pin_type {
	case .F64:              return f32(v.val_f64)
	case .Int:              return f32(v.val_int)
	case .Int64:            return f32(v.val_i64)
	case .U8:               return f32(v.val_u8)
	case .Enum_U8:
		return (v.flags & HOT_SLOT_FLAG_SIGNED) != 0 ? f32(transmute(i64)v.val_u64) : f32(v.val_u64)
	case .BitSet_U8:        return f32(v.val_u64)
	case .I8:               return f32(v.val_i8)
	case .U16:              return f32(v.val_u16)
	case .I16:              return f32(v.val_i16)
	case .U32, .Gameplay_Tag: return f32(v.val_u32)
	case .U64:              return f32(v.val_u64)
	case .Bool:             return v.val_bool ? 1.0 : 0.0
	}
	return v.val_f32
}

slot_ref_f32 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^f32 {
	if s == nil do return nil
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && s.pin_type == .Float {
		return cast(^f32)s.ref_ptr
	}
	return &s.val_f32
}

slot_read_f64 :: #force_inline proc "c" (s: ^Hot_Slot) -> f64 {
	v := _slot_deref_scalar(s)
	#partial switch v.pin_type {
	case .F64:              return v.val_f64
	case .Float:            return f64(v.val_f32)
	case .Int:              return f64(v.val_int)
	case .Int64:            return f64(v.val_i64)
	case .U8:               return f64(v.val_u8)
	case .Enum_U8:
		return (v.flags & HOT_SLOT_FLAG_SIGNED) != 0 ? f64(transmute(i64)v.val_u64) : f64(v.val_u64)
	case .BitSet_U8:        return f64(v.val_u64)
	case .I8:               return f64(v.val_i8)
	case .U16:              return f64(v.val_u16)
	case .I16:              return f64(v.val_i16)
	case .U32, .Gameplay_Tag: return f64(v.val_u32)
	case .U64:              return f64(v.val_u64)
	case .Bool:             return v.val_bool ? 1.0 : 0.0
	}
	return v.val_f64
}

slot_ref_f64 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^f64 {
	if s == nil do return nil
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && s.pin_type == .F64 {
		return cast(^f64)s.ref_ptr
	}
	return &s.val_f64
}

slot_read_vec3 :: #force_inline proc "c" (s: ^Hot_Slot) -> [3]f32 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		#partial switch s.pin_type {
		case .Vec3: return (cast(^[3]f32)s.ref_ptr)^
		case .Vec2: v2 := (cast(^[2]f32)s.ref_ptr)^; return {v2.x, v2.y, 0}
		case .Vec4, .Quat: v4 := (cast(^[4]f32)s.ref_ptr)^; return {v4.x, v4.y, v4.z}
		}
		return {}
	}
	if s.pin_type == .Vec2 do return {s.val_vec2.x, s.val_vec2.y, 0}
	if s.pin_type == .Vec4 do return {s.val_vec4.x, s.val_vec4.y, s.val_vec4.z}
	return s.val_vec3
}

slot_ref_vec3 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^[3]f32 {
	if s == nil do return nil
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && s.pin_type == .Vec3 {
		return cast(^[3]f32)s.ref_ptr
	}
	return &s.val_vec3
}

slot_read_bool :: #force_inline proc "c" (s: ^Hot_Slot) -> bool {
	v := _slot_deref_scalar(s)
	#partial switch v.pin_type {
	case .Float:                    return v.val_f32 != 0.0
	case .F64:                      return v.val_f64 != 0.0
	case .Int:                      return v.val_int != 0
	case .Int64:                    return v.val_i64 != 0
	case .U8:                       return v.val_u8 != 0
	case .Enum_U8, .BitSet_U8:      return v.val_u64 != 0
	case .I8:                       return v.val_i8 != 0
	case .U16:                      return v.val_u16 != 0
	case .I16:                      return v.val_i16 != 0
	case .U32, .Gameplay_Tag:       return v.val_u32 != 0
	case .U64:                      return v.val_u64 != 0
	}
	return v.val_bool
}

slot_ref_bool :: #force_inline proc "c" (s: ^Hot_Slot) -> ^bool {
	if s == nil do return nil
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && s.pin_type == .Bool {
		return cast(^bool)s.ref_ptr
	}
	return &s.val_bool
}

slot_read_int :: #force_inline proc "c" (s: ^Hot_Slot) -> i32 {
	v := _slot_deref_scalar(s)
	#partial switch v.pin_type {
	case .U8:               return i32(v.val_u8)
	case .Enum_U8:          return (v.flags & HOT_SLOT_FLAG_SIGNED) != 0 ? i32(transmute(i64)v.val_u64) : i32(v.val_u64)
	case .BitSet_U8:        return i32(v.val_u64)
	case .I8:               return i32(v.val_i8)
	case .U16:              return i32(v.val_u16)
	case .I16:              return i32(v.val_i16)
	case .U32, .Gameplay_Tag: return i32(v.val_u32)
	case .Int64:            return i32(v.val_i64)
	case .U64:              return i32(v.val_u64)
	case .Float:            return i32(v.val_f32)
	case .F64:              return i32(v.val_f64)
	case .Bool:             return v.val_bool ? 1 : 0
	}
	return v.val_int
}

slot_ref_int :: #force_inline proc "c" (s: ^Hot_Slot) -> ^i32 {
	if s == nil do return nil
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && s.pin_type == .Int {
		return cast(^i32)s.ref_ptr
	}
	return &s.val_int
}

slot_read_i32 :: slot_read_int
slot_ref_i32  :: slot_ref_int

slot_read_u8 :: #force_inline proc "c" (s: ^Hot_Slot) -> u8 {
	v := _slot_deref_scalar(s)
	#partial switch v.pin_type {
	case .U8:               return v.val_u8
	case .Enum_U8, .BitSet_U8: return u8(v.val_u64)
	case .I8:   return u8(clamp(i32(v.val_i8), 0, 255))
	case .U16:  return u8(min(u32(v.val_u16), 255))
	case .I16:  return u8(clamp(i32(v.val_i16), 0, 255))
	case .Int:  return u8(clamp(v.val_int, 0, 255))
	case .U32, .Gameplay_Tag: return u8(min(v.val_u32, 255))
	case .Int64:return u8(clamp(v.val_i64, 0, 255))
	case .U64:  return u8(min(v.val_u64, 255))
	case .Float:return u8(clamp(v.val_f32, 0.0, 255.0))
	case .F64:  return u8(clamp(v.val_f64, 0.0, 255.0))
	case .Bool: return v.val_bool ? 1 : 0
	}
	return v.val_u8
}

slot_ref_u8 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^u8 {
	if s == nil do return nil
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && s.pin_type == .U8 {
		return cast(^u8)s.ref_ptr
	}
	return &s.val_u8
}

slot_read_i8 :: #force_inline proc "c" (s: ^Hot_Slot) -> i8 {
	v := _slot_deref_scalar(s)
	#partial switch v.pin_type {
	case .I8:   return v.val_i8
	case .U8:   return i8(min(i32(v.val_u8), 127))
	case .U16:  return i8(min(i32(v.val_u16), 127))
	case .I16:  return i8(clamp(i32(v.val_i16), -128, 127))
	case .U32, .Gameplay_Tag: return i8(min(v.val_u32, 127))
	case .U64:  return i8(min(v.val_u64, 127))
	case .Enum_U8, .BitSet_U8: return i8(v.val_u64)
	case .Int:  return i8(clamp(v.val_int, -128, 127))
	case .Int64:return i8(clamp(v.val_i64, -128, 127))
	case .Float:return i8(clamp(v.val_f32, -128.0, 127.0))
	case .F64:  return i8(clamp(v.val_f64, -128.0, 127.0))
	case .Bool: return v.val_bool ? 1 : 0
	}
	return v.val_i8
}

slot_ref_i8 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^i8 {
	if s == nil do return nil
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && s.pin_type == .I8 {
		return cast(^i8)s.ref_ptr
	}
	return &s.val_i8
}

slot_read_u16 :: #force_inline proc "c" (s: ^Hot_Slot) -> u16 {
	v := _slot_deref_scalar(s)
	#partial switch v.pin_type {
	case .U16:  return v.val_u16
	case .U8:   return u16(v.val_u8)
	case .I8:   return u16(max(i32(v.val_i8), 0))
	case .I16:  return u16(max(i32(v.val_i16), 0))
	case .Enum_U8, .BitSet_U8: return u16(v.val_u64)
	case .Int:  return u16(clamp(v.val_int, 0, 65535))
	case .Int64:return u16(clamp(v.val_i64, 0, 65535))
	case .U32, .Gameplay_Tag: return u16(min(v.val_u32, 65535))
	case .U64:  return u16(min(v.val_u64, 65535))
	case .Float:return u16(clamp(v.val_f32, 0.0, 65535.0))
	case .F64:  return u16(clamp(v.val_f64, 0.0, 65535.0))
	case .Bool: return v.val_bool ? 1 : 0
	}
	return v.val_u16
}

slot_ref_u16 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^u16 {
	if s == nil do return nil
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && s.pin_type == .U16 {
		return cast(^u16)s.ref_ptr
	}
	return &s.val_u16
}

slot_read_i16 :: #force_inline proc "c" (s: ^Hot_Slot) -> i16 {
	v := _slot_deref_scalar(s)
	#partial switch v.pin_type {
	case .I16:  return v.val_i16
	case .I8:   return i16(v.val_i8)
	case .U8:   return i16(v.val_u8)
	case .U16:  return i16(min(u32(v.val_u16), 32767))
	case .U32, .Gameplay_Tag: return i16(min(v.val_u32, 32767))
	case .U64:  return i16(min(v.val_u64, 32767))
	case .Enum_U8, .BitSet_U8: return i16(v.val_u64)
	case .Int:  return i16(clamp(v.val_int, -32768, 32767))
	case .Int64:return i16(clamp(v.val_i64, -32768, 32767))
	case .Float:return i16(clamp(v.val_f32, -32768.0, 32767.0))
	case .F64:  return i16(clamp(v.val_f64, -32768.0, 32767.0))
	case .Bool: return v.val_bool ? 1 : 0
	}
	return v.val_i16
}

slot_ref_i16 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^i16 {
	if s == nil do return nil
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && s.pin_type == .I16 {
		return cast(^i16)s.ref_ptr
	}
	return &s.val_i16
}

slot_read_u32 :: #force_inline proc "c" (s: ^Hot_Slot) -> u32 {
	v := _slot_deref_scalar(s)
	#partial switch v.pin_type {
	case .U32, .Gameplay_Tag: return v.val_u32
	case .U8:   return u32(v.val_u8)
	case .I8:   return u32(max(i32(v.val_i8), 0))
	case .I16:  return u32(max(i32(v.val_i16), 0))
	case .Enum_U8, .BitSet_U8: return u32(v.val_u64)
	case .U16:  return u32(v.val_u16)
	case .Int:  return u32(max(v.val_int, 0))
	case .Int64:return u32(clamp(v.val_i64, 0, i64(max(u32))))
	case .U64:  return u32(min(v.val_u64, u64(max(u32))))
	case .Float:return u32(max(v.val_f32, 0.0))
	case .F64:  return u32(max(v.val_f64, 0.0))
	case .Bool: return v.val_bool ? 1 : 0
	}
	return v.val_u32
}

slot_ref_u32 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^u32 {
	if s == nil do return nil
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && (s.pin_type == .U32 || s.pin_type == .Gameplay_Tag) {
		return cast(^u32)s.ref_ptr
	}
	return &s.val_u32
}

slot_read_u64 :: #force_inline proc "c" (s: ^Hot_Slot) -> u64 {
	v := _slot_deref_scalar(s)
	#partial switch v.pin_type {
	case .U64, .Enum_U8, .BitSet_U8: return v.val_u64
	case .U8:                        return u64(v.val_u8)
	case .I8:   return u64(max(i32(v.val_i8), 0))
	case .U16:  return u64(v.val_u16)
	case .I16:  return u64(max(i32(v.val_i16), 0))
	case .U32, .Gameplay_Tag: return u64(v.val_u32)
	case .Int:  return u64(max(v.val_int, 0))
	case .Int64:return u64(max(v.val_i64, 0))
	case .Float:return u64(max(v.val_f32, 0.0))
	case .F64:  return u64(max(v.val_f64, 0.0))
	case .Bool: return v.val_bool ? 1 : 0
	}
	return v.val_u64
}

slot_ref_u64 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^u64 {
	if s == nil do return nil
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && s.pin_type == .U64 {
		return cast(^u64)s.ref_ptr
	}
	return &s.val_u64
}

slot_read_vec2 :: #force_inline proc "c" (s: ^Hot_Slot) -> [2]f32 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		#partial switch s.pin_type {
		case .Vec2: return (cast(^[2]f32)s.ref_ptr)^
		case .Vec3: v3 := (cast(^[3]f32)s.ref_ptr)^; return {v3.x, v3.y}
		case .Vec4, .Quat: v4 := (cast(^[4]f32)s.ref_ptr)^; return {v4.x, v4.y}
		}
		return {}
	}
	if s.pin_type == .Vec3 do return {s.val_vec3.x, s.val_vec3.y}
	if s.pin_type == .Vec4 do return {s.val_vec4.x, s.val_vec4.y}
	return s.val_vec2
}

slot_ref_vec2 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^[2]f32 {
	if s == nil do return nil
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && s.pin_type == .Vec2 {
		return cast(^[2]f32)s.ref_ptr
	}
	return &s.val_vec2
}

slot_read_delegate :: #force_inline proc "c" (s: ^Hot_Slot) -> Hot_Delegate {
	if s == nil do return {}
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && s.pin_type == .Delegate {
		return (cast(^Hot_Delegate)s.ref_ptr)^
	}
	return s.val_delegate
}

slot_read_vec4 :: #force_inline proc "c" (s: ^Hot_Slot) -> [4]f32 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		#partial switch s.pin_type {
		case .Vec4, .Quat: return (cast(^[4]f32)s.ref_ptr)^
		case .Vec3: v3 := (cast(^[3]f32)s.ref_ptr)^; return {v3.x, v3.y, v3.z, 1.0}
		case .Vec2: v2 := (cast(^[2]f32)s.ref_ptr)^; return {v2.x, v2.y, 0.0, 1.0}
		}
		return {}
	}
	if s.pin_type == .Vec3 do return {s.val_vec3.x, s.val_vec3.y, s.val_vec3.z, 1.0}
	if s.pin_type == .Vec2 do return {s.val_vec2.x, s.val_vec2.y, 0.0, 1.0}
	return s.val_vec4
}

slot_ref_vec4 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^[4]f32 {
	if s == nil do return nil
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && (s.pin_type == .Vec4 || s.pin_type == .Quat) {
		return cast(^[4]f32)s.ref_ptr
	}
	return &s.val_vec4
}

slot_read_i64 :: #force_inline proc "c" (s: ^Hot_Slot) -> i64 {
	v := _slot_deref_scalar(s)
	#partial switch v.pin_type {
	case .Int:  return i64(v.val_int)
	case .U8:   return i64(v.val_u8)
	case .Enum_U8, .BitSet_U8: return transmute(i64)v.val_u64
	case .I8:   return i64(v.val_i8)
	case .U16:  return i64(v.val_u16)
	case .I16:  return i64(v.val_i16)
	case .U32, .Gameplay_Tag: return i64(v.val_u32)
	case .U64:  return i64(v.val_u64)
	case .Float:return i64(v.val_f32)
	case .F64:  return i64(v.val_f64)
	case .Bool: return v.val_bool ? 1 : 0
	}
	return v.val_i64
}

slot_ref_i64 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^i64 {
	if s == nil do return nil
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && s.pin_type == .Int64 {
		return cast(^i64)s.ref_ptr
	}
	return &s.val_i64
}

slot_read_quat :: #force_inline proc "c" (s: ^Hot_Slot) -> [4]f32 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		if s.pin_type == .Quat || s.pin_type == .Vec4 {
			return (cast(^[4]f32)s.ref_ptr)^
		}
		return {0, 0, 0, 1}
	}
	return s.val_quat
}

slot_ref_quat :: #force_inline proc "c" (s: ^Hot_Slot) -> ^[4]f32 {
	if s == nil do return nil
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && (s.pin_type == .Quat || s.pin_type == .Vec4) {
		return cast(^[4]f32)s.ref_ptr
	}
	return &s.val_quat
}

slot_read_entity :: #force_inline proc "c" (s: ^Hot_Slot) -> Hot_Entity {
	if s == nil do return {}
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && s.pin_type == .Entity {
		return (cast(^Hot_Entity)s.ref_ptr)^
	}
	return s.val_ent
}

slot_ref_entity :: #force_inline proc "c" (s: ^Hot_Slot) -> ^Hot_Entity {
	if s == nil do return nil
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && s.pin_type == .Entity {
		return cast(^Hot_Entity)s.ref_ptr
	}
	return &s.val_ent
}

slot_read_cstr :: #force_inline proc "c" (s: ^Hot_Slot) -> cstring {
	if s == nil do return ""
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && (s.pin_type == .String || s.pin_type == .Asset) && s.byte_size != u32(size_of(string)) {
		res := (cast(^cstring)s.ref_ptr)^
		return res != nil ? res : ""
	}
	if s.str_inline {
		return cstring(&s.val_bytes[0])
	}
	return s.val_cstr != nil ? s.val_cstr : ""
}

// Reads a NUL-terminated cstring from any string/asset slot, including by-ref `^string`
// and >63-byte non-NUL-terminated `slot_write_string` slices (NUL-terminating on host temp arena).
slot_read_cstr_temp :: #force_inline proc(api: ^Engine_Hot_API, s: ^Hot_Slot) -> cstring {
	if s == nil do return ""
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && (s.pin_type == .String || s.pin_type == .Asset) {
		if s.byte_size != u32(size_of(string)) {
			res := (cast(^cstring)s.ref_ptr)^
			return res != nil ? res : ""
		}
		sv := (cast(^string)s.ref_ptr)^
		if len(sv) == 0 do return ""
		alloc := context.temp_allocator
		if api != nil && api.host_temp_allocator.procedure != nil {
			alloc = api.host_temp_allocator
		}
		if buf, err := runtime.mem_alloc(len(sv) + 1, 1, alloc); err == .None && len(buf) == len(sv) + 1 {
			copy(buf[:len(sv)], sv)
			buf[len(sv)] = 0
			return cstring(raw_data(buf))
		}
		return ""
	}
	if s.str_inline {
		return cstring(&s.val_bytes[0])
	}
	if s.val_cstr != nil {
		return s.val_cstr
	}
	if s.str_ptr != nil && s.str_len > 0 {
		sv := transmute(string)runtime.Raw_String{data = s.str_ptr, len = int(s.str_len)}
		alloc := context.temp_allocator
		if api != nil && api.host_temp_allocator.procedure != nil {
			alloc = api.host_temp_allocator
		}
		if buf, err := runtime.mem_alloc(len(sv) + 1, 1, alloc); err == .None && len(buf) == len(sv) + 1 {
			copy(buf[:len(sv)], sv)
			buf[len(sv)] = 0
			return cstring(raw_data(buf))
		}
	}
	return ""
}

// Type-checked, size-checked, alignment-checked struct by-ref accessor (returns nil on mismatch).
slot_ref_struct_typed :: #force_inline proc "contextless" (s: ^Hot_Slot, $T: typeid, type_name: string = "") -> ^T {
	if s == nil || s.pass_mode != .By_Reference || s.ref_ptr == nil || s.pin_type != .Struct_Val do return nil
	if s.byte_size != u32(size_of(T)) do return nil
	expected_tag := type_tag_hash(type_name)
	if expected_tag != 0 && s.type_tag != 0 && s.type_tag != expected_tag do return nil
	if valid, _ := validate_raw_ptr(s.ref_ptr, align_of(T)); !valid do return nil
	return cast(^T)s.ref_ptr
}

slot_ref_struct_bytes :: #force_inline proc "c" (s: ^Hot_Slot) -> rawptr {
	if s == nil do return nil
	if s.ref_ptr != nil do return s.ref_ptr
	return &s.val_bytes[0]
}

slot_read_rawptr :: #force_inline proc "c" (s: ^Hot_Slot) -> rawptr {
	if s == nil do return nil
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		if s.pin_type == .Raw_Ptr {
			return (cast(^rawptr)s.ref_ptr)^
		}
		return s.ref_ptr
	}
	return s.val_ptr != nil ? s.val_ptr : s.ref_ptr
}

slot_ref_rawptr :: #force_inline proc "c" (s: ^Hot_Slot) -> ^rawptr {
	if s == nil do return nil
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && s.pin_type == .Raw_Ptr {
		return cast(^rawptr)s.ref_ptr
	}
	return &s.val_ptr
}

slot_read_slice_raw :: #force_inline proc "c" (s: ^Hot_Slot) -> (data: rawptr, length: i32) {
	if s == nil do return nil, 0
	return s.ref_ptr, max(s.slice_len, 0)
}

// Fast sanity check for raw pointers before dereferencing across `.Raw_Ptr` casts.
validate_raw_ptr :: #force_inline proc "c" (p: rawptr, min_align: uintptr = 1) -> (ok: bool, reason: cstring) {
	addr := uintptr(p)
	if p == nil do return false, "nil pointer (address 0x0)"
	if addr < 0x10000 do return false, "null-page guard address (< 0x10000)"
	if addr > 0x00007FFFFFFFFFFF do return false, "non-canonical or kernel-range pointer address (> 0x7FFFFFFFFFFF)"
	if min_align > 1 && (addr & (min_align - 1)) != 0 {
		return false, "misaligned memory address for target type"
	}
	return true, ""
}

// Ergonomic V2 Odin-Style Delegate & Input Binding Helpers
bind_action_api :: #force_inline proc "c" (
	api:         ^Engine_Hot_API,
	self:        Hot_Entity,
	action_name: cstring,
	target_proc: cstring,
	trigger:     Hot_Trigger_Edge = .Pressed,
	priority:    i32              = 10,
	consume:     bool             = false,
) -> u32 {
	if api == nil || api.bind_input_action == nil do return 0
	return api.bind_input_action(self, action_name, trigger, priority, consume, target_proc)
}
bind_action_ctx :: proc(
	self:        Hot_Entity,
	action_name: string,
	target_proc: string,
	trigger:     Hot_Trigger_Edge = .Pressed,
	priority:    i32              = 10,
	consume:     bool             = false,
) -> u32 {
	api := current_api()
	a_buf, t_buf: [128]byte
	return bind_action_api(api, self, _to_cstr(action_name, a_buf[:], api), _to_cstr(target_proc, t_buf[:], api), trigger, priority, consume)
}
bind_action_self :: proc(
	action_name: string,
	target_proc: string,
	trigger:     Hot_Trigger_Edge = .Pressed,
	priority:    i32              = 10,
	consume:     bool             = false,
) -> u32 {
	return bind_action_ctx(self(), action_name, target_proc, trigger, priority, consume)
}
// Bind an input action (bind input, key, button, controller) to a script callback procedure.
bind_action :: proc{bind_action_ctx, bind_action_self, bind_action_api}

unbind_action_api :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, action_name: cstring) {
	if api != nil && api.unbind_input_action != nil {
		api.unbind_input_action(self, action_name)
	}
}
unbind_action_ctx :: proc(self: Hot_Entity, action_name: string) {
	api := current_api()
	a_buf: [128]byte
	unbind_action_api(api, self, _to_cstr(action_name, a_buf[:], api))
}
unbind_action_self :: proc(action_name: string) {
	unbind_action_ctx(self(), action_name)
}
unbind_action :: proc{unbind_action_api, unbind_action_ctx, unbind_action_self}

bind_vector_api :: #force_inline proc "c" (
	api:         ^Engine_Hot_API,
	self:        Hot_Entity,
	is_look:     bool,
	target_proc: cstring,
	priority:    i32  = 10,
	consume:     bool = false,
) -> u32 {
	if api == nil || api.bind_input_vector == nil do return 0
	return api.bind_input_vector(self, is_look, priority, consume, target_proc)
}
bind_vector_ctx :: proc(
	self:        Hot_Entity,
	is_look:     bool,
	target_proc: string,
	priority:    i32  = 10,
	consume:     bool = false,
) -> u32 {
	api := current_api()
	t_buf: [128]byte
	return bind_vector_api(api, self, is_look, _to_cstr(target_proc, t_buf[:], api), priority, consume)
}
bind_vector_self :: proc(
	is_look:     bool,
	target_proc: string,
	priority:    i32  = 10,
	consume:     bool = false,
) -> u32 {
	return bind_vector_ctx(self(), is_look, target_proc, priority, consume)
}
// Bind a 2D input axis vector (move/look input, WASD, thumbstick, mouse) to a script callback.
bind_vector :: proc{bind_vector_api, bind_vector_ctx, bind_vector_self}

unbind_vector_api :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, is_look: bool) {
	if api != nil && api.unbind_input_vector != nil {
		api.unbind_input_vector(self, is_look)
	}
}
unbind_vector_ctx :: #force_inline proc(self: Hot_Entity, is_look: bool) {
	unbind_vector_api(current_api(), self, is_look)
}
unbind_vector_self :: #force_inline proc(is_look: bool) {
	unbind_vector_api(current_api(), self(), is_look)
}
unbind_vector :: proc{unbind_vector_api, unbind_vector_ctx, unbind_vector_self}

bind_debug_key_api :: #force_inline proc "c" (
	api:         ^Engine_Hot_API,
	self:        Hot_Entity,
	key_code:    i32,
	target_proc: cstring,
	trigger:     Hot_Trigger_Edge = .Pressed,
) -> u32 {
	if api == nil || api.bind_debug_key == nil do return 0
	return api.bind_debug_key(self, key_code, trigger, target_proc)
}
bind_debug_key_ctx :: proc(
	self:        Hot_Entity,
	key_code:    i32,
	target_proc: string,
	trigger:     Hot_Trigger_Edge = .Pressed,
) -> u32 {
	api := current_api()
	t_buf: [128]byte
	return bind_debug_key_api(api, self, key_code, _to_cstr(target_proc, t_buf[:], api), trigger)
}
bind_debug_key_self :: proc(
	key_code:    i32,
	target_proc: string,
	trigger:     Hot_Trigger_Edge = .Pressed,
) -> u32 {
	return bind_debug_key_ctx(self(), key_code, target_proc, trigger)
}
// Bind a raw debug keyboard key input directly to a script callback.
bind_debug_key :: proc{bind_debug_key_ctx, bind_debug_key_self, bind_debug_key_api}

unbind_debug_key_api :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, key_code: i32) {
	if api != nil && api.unbind_debug_key != nil {
		api.unbind_debug_key(self, key_code)
	}
}
unbind_debug_key_ctx :: #force_inline proc(self: Hot_Entity, key_code: i32) {
	unbind_debug_key_api(current_api(), self, key_code)
}
unbind_debug_key_self :: #force_inline proc(key_code: i32) {
	unbind_debug_key_api(current_api(), self(), key_code)
}
unbind_debug_key :: proc{unbind_debug_key_api, unbind_debug_key_ctx, unbind_debug_key_self}

unbind_all_api :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity) {
	if api != nil && api.unbind_all_inputs != nil {
		api.unbind_all_inputs(self)
	}
}
unbind_all_ctx :: #force_inline proc(self: Hot_Entity) {
	unbind_all_api(current_api(), self)
}
unbind_all_self :: #force_inline proc() {
	unbind_all_api(current_api(), self())
}
unbind_all :: proc{unbind_all_api, unbind_all_ctx, unbind_all_self}

bind_delegate_api :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, delegate_name: cstring, target_proc: cstring) {
	if api != nil && api.bind_custom_delegate != nil {
		api.bind_custom_delegate(self, delegate_name, target_proc)
	}
}
bind_delegate_ctx :: proc(self: Hot_Entity, delegate_name: string, target_proc: string) {
	api := current_api()
	d_buf, t_buf: [128]byte
	bind_delegate_api(api, self, _to_cstr(delegate_name, d_buf[:], api), _to_cstr(target_proc, t_buf[:], api))
}
bind_delegate_self :: proc(delegate_name: string, target_proc: string) {
	bind_delegate_ctx(self(), delegate_name, target_proc)
}
bind_delegate :: proc{bind_delegate_api, bind_delegate_ctx, bind_delegate_self}

unbind_delegate_api :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, delegate_name: cstring) {
	if api != nil && api.unbind_custom_delegate != nil {
		api.unbind_custom_delegate(self, delegate_name)
	}
}
unbind_delegate_ctx :: proc(self: Hot_Entity, delegate_name: string) {
	api := current_api()
	d_buf: [128]byte
	unbind_delegate_api(api, self, _to_cstr(delegate_name, d_buf[:], api))
}
unbind_delegate_self :: proc(delegate_name: string) {
	unbind_delegate_ctx(self(), delegate_name)
}
unbind_delegate :: proc{unbind_delegate_api, unbind_delegate_ctx, unbind_delegate_self}

broadcast_delegate_api :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, delegate_name: cstring, payload_f32: f32 = 0.0) {
	if api != nil && api.broadcast_custom_delegate != nil {
		api.broadcast_custom_delegate(self, delegate_name, payload_f32)
	}
}
broadcast_delegate_ctx :: proc(self: Hot_Entity, delegate_name: string, payload_f32: f32 = 0.0) {
	api := current_api()
	d_buf: [128]byte
	broadcast_delegate_api(api, self, _to_cstr(delegate_name, d_buf[:], api), payload_f32)
}
broadcast_delegate_self :: proc(delegate_name: string, payload_f32: f32 = 0.0) {
	broadcast_delegate_ctx(self(), delegate_name, payload_f32)
}
broadcast_delegate :: proc{broadcast_delegate_api, broadcast_delegate_ctx, broadcast_delegate_self}

var_ptr :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, var_index: i32) -> rawptr {
	if api == nil || api.get_blueprint_var_ptr == nil do return nil
	return api.get_blueprint_var_ptr(self, var_index)
}

var_blob_ptr :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, var_name: cstring, byte_size: int) -> rawptr {
	if api == nil || api.var_blob_ptr == nil do return nil
	return api.var_blob_ptr(self, var_name, i32(byte_size))
}

var_ptr_raw :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, var_name: cstring, pin_type: Hot_Pin_Type) -> rawptr {
	if api == nil || api.var_ptr_raw == nil do return nil
	return api.var_ptr_raw(self, var_name, pin_type)
}

timer_step :: #force_inline proc "c" (
	api:           ^Engine_Hot_API,
	self:          Hot_Entity,
	node_uid:      u32,
	duration:      f32,
	dt:            f32,
	reset:         bool,
	is_cooldown:   bool,
	out_remaining: ^f32 = nil,
) -> bool {
	if api == nil || api.timer_step == nil do return true
	return api.timer_step(self, node_uid, duration, dt, reset, is_cooldown, out_remaining)
}

timer_arm_async :: #force_inline proc "c" (
	api:       ^Engine_Hot_API,
	self:      Hot_Entity,
	node_uid:  u32,
	done_proc: cstring,
) {
	if api != nil && api.timer_arm_async != nil {
		api.timer_arm_async(self, node_uid, done_proc)
	}
}

// Converts a `[3]f32` RGB vector (either normalized `0..1` or byte-range `0..255`) into `[3]u8`.
vec3_to_rgb_u8 :: #force_inline proc "c" (v: [3]f32) -> [3]u8 {
	if v.x > 1.001 || v.y > 1.001 || v.z > 1.001 {
		return {
			u8(clamp(v.x + 0.5, 0.0, 255.0)),
			u8(clamp(v.y + 0.5, 0.0, 255.0)),
			u8(clamp(v.z + 0.5, 0.0, 255.0)),
		}
	}
	return {
		u8(clamp(v.x, 0.0, 1.0) * 255.0 + 0.5),
		u8(clamp(v.y, 0.0, 1.0) * 255.0 + 0.5),
		u8(clamp(v.z, 0.0, 1.0) * 255.0 + 0.5),
	}
}

delay_api :: #force_inline proc "c" (
	api:         ^Engine_Hot_API,
	self:        Hot_Entity,
	seconds:     f32,
	target_proc: cstring,
	timer_id:    u32 = 0,
) {
	if api != nil && api.delay_schedule != nil {
		api.delay_schedule(self, seconds, target_proc, timer_id)
	}
}
delay_ctx :: proc(self: Hot_Entity, seconds: f32, target_proc: string, timer_id: u32 = 0) {
	api := current_api()
	t_buf: [128]byte
	delay_api(api, self, seconds, _to_cstr(target_proc, t_buf[:], api), timer_id)
}
delay_self :: proc(seconds: f32, target_proc: string, timer_id: u32 = 0) {
	delay_ctx(self(), seconds, target_proc, timer_id)
}
// Schedule an entity-scoped async delay (wait, timer, sleep) that invokes `target_proc` after `seconds`.
delay :: proc{delay_ctx, delay_self, delay_api}

report_loop_fuse :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, node_uid: u32) {
	if api != nil && api.report_loop_fuse != nil {
		api.report_loop_fuse(self, node_uid)
	}
}

spawn_prefab_api :: #force_inline proc "c" (api: ^Engine_Hot_API, prefab_guid_str: cstring, world_pos: [3]f32, world_rot: [4]f32 = {0, 0, 0, 1}) -> Hot_Entity {
	if api == nil || api.spawn_prefab == nil do return {}
	return api.spawn_prefab(prefab_guid_str, world_pos, world_rot)
}
spawn_prefab_ctx :: proc(prefab_guid_or_path: string, world_pos: [3]f32, world_rot: [4]f32 = {0, 0, 0, 1}) -> Hot_Entity {
	api := current_api()
	p_buf: [260]byte
	return spawn_prefab_api(api, _to_cstr(prefab_guid_or_path, p_buf[:], api), world_pos, world_rot)
}
// Spawn a prefab entity (instantiate actor/object) at a world position and rotation.
spawn_prefab :: proc{spawn_prefab_api, spawn_prefab_ctx}

destroy_entity_api :: #force_inline proc "c" (api: ^Engine_Hot_API, target: Hot_Entity) {
	if api != nil && api.destroy_entity != nil {
		api.destroy_entity(target)
	}
}
destroy_entity_ctx :: #force_inline proc(target: Hot_Entity) {
	destroy_entity_api(current_api(), target)
}
// Destroy and despawn an entity (delete actor/object) from the live scene.
destroy_entity :: proc{destroy_entity_api, destroy_entity_ctx}

// (Navigation/EQS wrappers live in `haati:engine/ai`; Animation/IK/Sequencer wrappers live in `haati:engine/anim`.)

var_f32_seq_ptr :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, var_name: cstring, out_len: ^i32, out_cap: ^i32) -> ^f32 {
	if api == nil || api.var_f32_seq_ptr == nil {
		if out_len != nil do out_len^ = 0
		if out_cap != nil do out_cap^ = 0
		return nil
	}
	return api.var_f32_seq_ptr(self, var_name, out_len, out_cap)
}

var_f32_seq_sync :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, var_name: cstring, data: ^f32, length: i32, capacity: i32 = -1) {
	if api != nil && api.var_f32_seq_sync != nil {
		api.var_f32_seq_sync(self, var_name, data, length, capacity)
	}
}

var_seq_ptr :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, var_name: cstring, elem_size: i32, elem_align: i32, out_len: ^i32, out_cap: ^i32) -> rawptr {
	if api == nil || api.var_seq_ptr == nil {
		if out_len != nil do out_len^ = 0
		if out_cap != nil do out_cap^ = 0
		return nil
	}
	return api.var_seq_ptr(self, var_name, elem_size, elem_align, out_len, out_cap)
}

var_seq_sync :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, var_name: cstring, data: rawptr, elem_size: i32, elem_align: i32, length: i32, capacity: i32 = -1) {
	if api != nil && api.var_seq_sync != nil {
		api.var_seq_sync(self, var_name, data, elem_size, elem_align, length, capacity)
	}
}

@(private = "file")
_copy_cstr_buf :: proc "contextless" (dst: []byte, s: string) -> cstring {
	if len(dst) == 0 do return cstring("")
	n := min(len(s), len(dst) - 1)
	if n > 0 do copy(dst[:n], s[:n])
	dst[n] = 0
	return cstring(raw_data(dst))
}

@(private = "file")
_hot_script_assertion_failure_proc :: proc(prefix, message: string, loc: runtime.Source_Code_Location) -> ! {
	api := (^Engine_Hot_API)(context.user_ptr)
	if api != nil && api.report_sandbox_fault != nil {
		msg_buf:  [256]byte
		file_buf: [260]byte
		proc_buf: [128]byte
		formatted := fmt.bprintf(msg_buf[:len(msg_buf) - 1], "%s: %s", prefix, message)
		msg_buf[len(formatted)] = 0
		fc := _copy_cstr_buf(file_buf[:], loc.file_path)
		pc := _copy_cstr_buf(proc_buf[:], loc.procedure)
		api.report_sandbox_fault(cstring(raw_data(msg_buf[:])), fc, pc, loc.line)
	}
	runtime.default_assertion_failure_proc(prefix, message, loc)
}

// Constructs a full Odin Context backed by the host executable's allocators and sandbox
// assertion trap so hot-cartridge / `.bodin` scripts can freely use `defer`, raw allocators,
// `context.temp_allocator`, slices, and dynamic arrays safely.
make_script_context :: proc "c" (api: ^Engine_Hot_API, e: Hot_Entity = {}) -> runtime.Context {
	if e.index != 0 || e.generation != 0 {
		_tls_current_entity = e
	}
	ctx := runtime.default_context()
	if api != nil {
		if api.host_allocator.procedure != nil {
			ctx.allocator = api.host_allocator
		}
		if api.host_temp_allocator.procedure != nil {
			ctx.temp_allocator = api.host_temp_allocator
		}
		ctx.user_ptr = api
		ctx.assertion_failure_proc = _hot_script_assertion_failure_proc
	}
	return ctx
}

// =============================================================================
// Pillar 2 Helpers: Type-Tagged Pointers, Full-Length Strings, Arbitrary POD Structs,
// 32-Bit Gameplay Tags, Sibling Components & Debug Screen Print
// =============================================================================

// Stable 64-bit FNV-1a type signature so `.Raw_Ptr` and `.Struct_Val` slots reject mismatched casts.
type_tag_hash :: #force_inline proc "contextless" (name: string) -> u64 {
	if len(name) == 0 do return 0
	h: u64 = 14695981039346656037
	for i := 0; i < len(name); i += 1 {
		h ~= u64(name[i])
		h *= 1099511628211
	}
	if h == 0 do h = 1
	return h
}

slot_write_string :: #force_inline proc "contextless" (s: ^Hot_Slot, str: string) {
	if s == nil do return
	s.pin_type = .String
	s.str_len  = i32(len(str))
	if len(str) == 0 {
		s.str_inline   = true
		s.val_byte_len = 0
		s.val_bytes[0] = 0
		s.str_ptr      = nil
		s.val_cstr     = ""
		return
	}
	if len(str) < HOT_MAX_STRUCT_BYTES {
		n := len(str)
		if raw_data(str) != &s.val_bytes[0] {
			copy(s.val_bytes[:n], str[:n])
		}
		s.val_bytes[n] = 0
		s.val_byte_len = u8(n)
		s.str_inline   = true
		s.str_ptr      = nil
		s.val_cstr     = nil
		return
	}
	// Long string (> 63 bytes): external slice view (call `slot_write_string_alloc` for owned NUL-terminated copy)
	s.str_inline   = false
	s.val_byte_len = 0
	s.str_ptr      = raw_data(str)
	s.val_cstr     = nil
}

// Variant of `slot_write_string` that NUL-terminates >63B strings on `host_temp_allocator` so legacy `val_cstr` readers also see full text.
slot_write_string_alloc :: #force_inline proc(api: ^Engine_Hot_API, s: ^Hot_Slot, str: string) {
	if s == nil do return
	slot_write_string(s, str)
	if len(str) >= HOT_MAX_STRUCT_BYTES {
		alloc := context.temp_allocator
		if api != nil && api.host_temp_allocator.procedure != nil {
			alloc = api.host_temp_allocator
		}
		if buf, err := runtime.mem_alloc(len(str) + 1, 1, alloc); err == .None && len(buf) == len(str) + 1 {
			copy(buf[:len(str)], str)
			buf[len(str)] = 0
			s.str_inline = false
			s.str_ptr    = raw_data(buf)
			s.str_len    = i32(len(str))
			s.val_cstr   = cstring(raw_data(buf))
		}
	}
}

@(private = "file")
_STR_REF_RING_SLOTS :: 32
@(private = "file")
_STR_REF_RING_BYTES :: 512
@(private = "file")
_str_ref_ring:        [_STR_REF_RING_SLOTS][_STR_REF_RING_BYTES]u8
@(private = "file")
_str_ref_ring_cursor: u32

// Interns `str` as a persistent NUL-terminated cstring backed by host-owned deduplicated storage
// (safe to store inside persistent script `State` across frames without temp-arena UAF).
intern_cstr_api :: #force_inline proc(api: ^Engine_Hot_API, str: string) -> cstring {
	if len(str) == 0 do return ""
	if api != nil && api.intern_persistent_cstr != nil {
		if cs := api.intern_persistent_cstr(raw_data(str), i32(len(str))); cs != nil {
			return cs
		}
	}
	if len(str) < _STR_REF_RING_BYTES {
		idx := intrinsics.atomic_add(&_str_ref_ring_cursor, 1) % _STR_REF_RING_SLOTS
		buf := &_str_ref_ring[idx]
		copy(buf[:len(str)], str)
		buf[len(str)] = 0
		return cstring(&buf[0])
	}
	return ""
}

intern_cstr :: #force_inline proc(str: string) -> cstring {
	return intern_cstr_api(current_api(), str)
}

// Persists a slice's elements into host-owned per-entity `var_blob_ptr` storage (auto-freed on
// entity destroy / shutdown; prevents stack UAF when assigning `[]T{...}` literals into `State`).
persist_slice :: proc(key: cstring, elems: []$T) -> []T {
	if len(elems) == 0 do return nil
	need := len(elems) * size_of(T)
	if need <= 0 do return nil
	api := current_api()
	if api != nil && api.var_blob_ptr != nil {
		al := max(align_of(T), 1)
		if raw := api.var_blob_ptr(self(), key, i32(need + al)); raw != nil {
			addr := uintptr(raw)
			aligned := (addr + uintptr(al - 1)) &~ uintptr(al - 1)
			dst := transmute([]T)runtime.Raw_Slice{data = rawptr(aligned), len = len(elems)}
			copy(dst, elems)
			return dst
		}
	}
	dst, err := make([]T, len(elems))
	if err != .None do return nil
	copy(dst, elems)
	return dst
}

// Writes `str` back through a by-ref `^string` or `^cstring` slot (`ref_ptr != nil`)
// backed by host-owned persistent string interning (never frame-temp arena pointers),
// or directly into `s` when passed by value.
slot_write_string_ref :: #force_inline proc(api: ^Engine_Hot_API, s: ^Hot_Slot, str: string) {
	if s == nil do return
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && s.pin_type != .String && s.pin_type != .Asset {
		return
	}
	was_str_ref := s.pass_mode == .By_Reference && s.ref_ptr != nil && (s.pin_type == .String || s.pin_type == .Asset)
	slot_write_string_alloc(api, s, str)
	if was_str_ref {
		is_odin_str := s.byte_size == u32(size_of(string))
		if len(str) == 0 {
			if is_odin_str {
				(cast(^string)s.ref_ptr)^ = ""
			} else {
				(cast(^cstring)s.ref_ptr)^ = ""
			}
			return
		}
		if cs := intern_cstr_api(api, str); cs != nil {
			if is_odin_str {
				// Derive Odin string length directly from the NUL-terminated interned buffer so
				// a 1-byte `""` fallback (e.g. `api == nil` with len >= 512 or OOM) can never OOB.
				(cast(^string)s.ref_ptr)^ = string(cs)
			} else {
				(cast(^cstring)s.ref_ptr)^ = cs
			}
		}
	}
}

slot_write_cstring :: #force_inline proc "contextless" (s: ^Hot_Slot, cs: cstring) {
	if s == nil do return
	s.pin_type     = .String
	s.str_inline   = false
	s.val_byte_len = 0
	s.val_cstr     = cs
	if cs != nil {
		str := string(cs)
		s.str_ptr = len(str) > 0 ? raw_data(str) : nil
		s.str_len = i32(len(str))
	} else {
		s.str_ptr = nil
		s.str_len = 0
	}
}

slot_read_string :: #force_inline proc "contextless" (s: ^Hot_Slot) -> string {
	if s == nil do return ""
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && (s.pin_type == .String || s.pin_type == .Asset) {
		if s.byte_size == u32(size_of(string)) {
			return (cast(^string)s.ref_ptr)^
		}
		cs := (cast(^cstring)s.ref_ptr)^
		return cs != nil ? string(cs) : ""
	}
	if s.str_inline {
		n := min(int(s.val_byte_len), HOT_MAX_STRUCT_BYTES - 1)
		return transmute(string)runtime.Raw_String{data = &s.val_bytes[0], len = n}
	}
	if s.str_ptr != nil && s.str_len >= 0 {
		return transmute(string)runtime.Raw_String{data = s.str_ptr, len = int(s.str_len)}
	}
	if s.val_cstr != nil {
		return string(s.val_cstr)
	}
	return ""
}

// Safe variant of `slot_read_string` that clones `<64B` inline slot buffers onto
// `api.host_temp_allocator` (or `context.temp_allocator`) so callers returning a
// `string` out of a frame that holds `s` on the stack never return a dangling slice.
slot_read_string_temp :: #force_inline proc(api: ^Engine_Hot_API, s: ^Hot_Slot) -> string {
	sv := slot_read_string(s)
	if s == nil || !s.str_inline || len(sv) == 0 do return sv
	alloc := context.temp_allocator
	if api != nil && api.host_temp_allocator.procedure != nil {
		alloc = api.host_temp_allocator
	}
	if buf, err := runtime.mem_alloc(len(sv), 1, alloc); err == .None && len(buf) == len(sv) {
		copy(buf, sv)
		return string(buf)
	}
	return ""
}

slot_read_tag :: #force_inline proc "c" (s: ^Hot_Slot) -> Hot_Gameplay_Tag {
	if s == nil do return 0
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && (s.pin_type == .Gameplay_Tag || s.pin_type == .U32) {
		return (cast(^Hot_Gameplay_Tag)s.ref_ptr)^
	}
	return Hot_Gameplay_Tag(s.val_u32)
}

slot_ref_tag :: #force_inline proc "c" (s: ^Hot_Slot) -> ^Hot_Gameplay_Tag {
	if s == nil do return nil
	if s.pass_mode == .By_Reference && s.ref_ptr != nil && (s.pin_type == .Gameplay_Tag || s.pin_type == .U32) {
		return cast(^Hot_Gameplay_Tag)s.ref_ptr
	}
	return cast(^Hot_Gameplay_Tag)&s.val_u32
}

slot_write_ptr_typed :: #force_inline proc "contextless" (s: ^Hot_Slot, ptr: rawptr, byte_size: u32 = 0, type_tag: u64 = 0) {
	if s == nil do return
	s.pin_type = .Raw_Ptr
	s.val_ptr = ptr
	s.byte_size = byte_size
	s.type_tag = type_tag
}

slot_read_ptr_typed :: #force_inline proc "contextless" (s: ^Hot_Slot, expected_size: u32 = 0, expected_tag: u64 = 0) -> (rawptr, bool) {
	if s == nil do return nil, false
	p := slot_read_rawptr(s)
	if p == nil do return nil, false
	if expected_tag != 0 && s.type_tag != 0 && s.type_tag != expected_tag do return nil, false
	if expected_size != 0 && s.byte_size != 0 && s.byte_size < expected_size do return nil, false
	return p, true
}

cast_slot_ptr :: #force_inline proc "contextless" (s: ^Hot_Slot, $T: typeid, type_name: string = "") -> (^T, bool) {
	p, ok := slot_read_ptr_typed(s, u32(size_of(T)), type_tag_hash(type_name))
	if !ok do return nil, false
	if valid, _ := validate_raw_ptr(p, align_of(T)); !valid do return nil, false
	return cast(^T)p, true
}

slot_write_struct :: #force_inline proc(api: ^Engine_Hot_API, s: ^Hot_Slot, val: ^$T, type_name: string = "") {
	if s == nil || val == nil do return
	s.pin_type = .Struct_Val
	s.byte_size = u32(size_of(T))
	s.type_tag = type_tag_hash(type_name)
	n :: size_of(T)
	when n == 0 {
		s.ref_ptr = nil
		s.val_byte_len = 0
	} else when n <= HOT_MAX_STRUCT_BYTES {
		s.ref_ptr = nil
		s.val_byte_len = u8(n)
		copy(s.val_bytes[:n], ([^]u8)(val)[:n])
	} else {
		s.val_byte_len = 0
		alloc := context.temp_allocator
		if api != nil && api.host_temp_allocator.procedure != nil {
			alloc = api.host_temp_allocator
		}
		if bytes, err := runtime.mem_alloc(n, max(align_of(T), 8), alloc); err == .None && len(bytes) == n {
			copy(bytes, ([^]u8)(val)[:n])
			s.ref_ptr = raw_data(bytes)
		} else {
			s.ref_ptr = nil
			s.byte_size = 0
		}
	}
}

slot_read_struct :: #force_inline proc "contextless" (s: ^Hot_Slot, $T: typeid, type_name: string = "") -> (val: T, ok: bool) {
	if s == nil || s.pin_type != .Struct_Val do return {}, false
	n :: size_of(T)
	eff_sz := s.byte_size != 0 ? s.byte_size : u32(s.val_byte_len)
	when n > 0 {
		if eff_sz != u32(n) do return {}, false
	} else {
		if eff_sz != 0 do return {}, false
	}
	expected_tag := type_tag_hash(type_name)
	if expected_tag != 0 && s.type_tag != 0 && s.type_tag != expected_tag do return {}, false
	when n == 0 {
		return {}, true
	} else {
		when n > HOT_MAX_STRUCT_BYTES {
			if s.ref_ptr == nil do return {}, false
		}
		src := slot_ref_struct_bytes(s)
		if src == nil do return {}, false
		copy(([^]u8)(&val)[:n], ([^]u8)(src)[:n])
		return val, true
	}
}

slot_read_struct_val :: #force_inline proc "contextless" (s: ^Hot_Slot, $T: typeid, type_name: string = "") -> T {
	v, _ := slot_read_struct(s, T, type_name)
	return v
}

// Direct sibling component lookup by component struct name (e.g. `"Point_Light_Component"`, `"CharacterMotor"`).
// Checks payload byte size against `size_of(T)` before returning the typed pointer.
get_component_api :: #force_inline proc "contextless" (api: ^Engine_Hot_API, self: Hot_Entity, $T: typeid, comp_name: cstring) -> ^T {
	if api == nil || api.get_component_by_name == nil do return nil
	sz: u32 = 0
	raw := api.get_component_by_name(self, comp_name, &sz)
	if raw == nil do return nil
	if sz != 0 && int(sz) < size_of(T) do return nil
	return cast(^T)raw
}
get_component_ctx :: proc(self: Hot_Entity, $T: typeid, comp_name: string) -> ^T {
	api := current_api()
	buf: [128]byte
	return get_component_api(api, self, T, _to_cstr(comp_name, buf[:], api))
}
get_component_typed :: proc(self: Hot_Entity, $T: typeid) -> ^T {
	// Resolve type name locally from DLL RTTI; NEVER passes typeid across C-ABI!
	ti := type_info_of(T)
	if ti == nil do return nil
	comp_name := ""
	if named, is_named := ti.variant.(^runtime.Type_Info_Named); is_named {
		comp_name = named.name
	}
	if comp_name == "" do return nil
	api := current_api()
	buf: [128]byte
	return get_component_api(api, self, T, _to_cstr(comp_name, buf[:], api))
}
get_component :: proc{get_component_api, get_component_ctx, get_component_typed}

// Layout-hash-validated persistent per-entity state blob (survives `F7` DLL hot-swaps).
get_state_blob_api :: #force_inline proc "c" (
	api:           ^Engine_Hot_API,
	self:          Hot_Entity,
	state_key:     cstring,
	byte_size:     i32,
	layout_hash:   u64,
	out_was_reset: ^bool = nil,
) -> rawptr {
	if api == nil || api.get_state_blob == nil do return nil
	return api.get_state_blob(self, state_key, byte_size, layout_hash, out_was_reset)
}
get_state_blob_ctx :: proc(
	self:          Hot_Entity,
	state_key:     string,
	byte_size:     int,
	layout_hash:   u64,
	out_was_reset: ^bool = nil,
) -> rawptr {
	api := current_api()
	buf: [160]byte
	return get_state_blob_api(api, self, _to_cstr(state_key, buf[:], api), i32(byte_size), layout_hash, out_was_reset)
}
get_state_blob :: proc{get_state_blob_api, get_state_blob_ctx}

@(private = "file")
_strip_named_type_info :: proc "contextless" (ti_in: ^runtime.Type_Info) -> (base: ^runtime.Type_Info, first_name: string) {
	ti := ti_in
	for ti != nil {
		if named, is_named := ti.variant.(^runtime.Type_Info_Named); is_named {
			if first_name == "" && named.name != "" {
				first_name = named.name
			}
			ti = named.base
		} else {
			break
		}
	}
	return ti, first_name
}

@(private = "file")
_fnv_mix_u64 :: #force_inline proc "contextless" (h, v: u64) -> u64 {
	return (h ~ v) * 0x100000001b3
}

// Recursive structural RTTI fingerprint (zero-allocation, `contextless`, depth-bounded for cyclic pointers).
// Guarantees distinct tags across pointer targets (`^Foo` vs `^Bar`), container element types
// (`[]f32` vs `[]^Entity`, `[dynamic]i32` vs `[dynamic]^Node`, `map[K]V`, `[N]T`), unions, and
// nested named struct field reorders/mutations!
@(private = "file")
_hash_type_info :: proc "contextless" (ti: ^runtime.Type_Info, depth: int = 0) -> u64 {
	h := u64(0xcbf29ce484222325)
	if ti == nil do return h
	h = _fnv_mix_u64(h, u64(ti.size))
	h = _fnv_mix_u64(h, u64(ti.align))
	if depth >= 6 do return _fnv_mix_u64(h, 0x5EED0006)
	#partial switch v in ti.variant {
	case ^runtime.Type_Info_Named:
		h = _fnv_mix_u64(h, 1)
		h = _fnv_mix_u64(h, type_tag_hash(v.name))
		h = _fnv_mix_u64(h, _hash_type_info(v.base, depth + 1))
	case ^runtime.Type_Info_Integer:
		h = _fnv_mix_u64(h, 2)
		h = _fnv_mix_u64(h, v.signed ? 1 : 0)
	case ^runtime.Type_Info_Rune:
		h = _fnv_mix_u64(h, 3)
	case ^runtime.Type_Info_Float:
		h = _fnv_mix_u64(h, 4)
	case ^runtime.Type_Info_Complex:
		h = _fnv_mix_u64(h, 5)
	case ^runtime.Type_Info_Quaternion:
		h = _fnv_mix_u64(h, 6)
	case ^runtime.Type_Info_String:
		h = _fnv_mix_u64(h, 7)
		h = _fnv_mix_u64(h, v.is_cstring ? 1 : 0)
	case ^runtime.Type_Info_Boolean:
		h = _fnv_mix_u64(h, 8)
	case ^runtime.Type_Info_Any:
		h = _fnv_mix_u64(h, 9)
	case ^runtime.Type_Info_Type_Id:
		h = _fnv_mix_u64(h, 10)
	case ^runtime.Type_Info_Pointer:
		h = _fnv_mix_u64(h, 11)
		h = _fnv_mix_u64(h, _hash_type_info(v.elem, depth + 1))
	case ^runtime.Type_Info_Multi_Pointer:
		h = _fnv_mix_u64(h, 12)
		h = _fnv_mix_u64(h, _hash_type_info(v.elem, depth + 1))
	case ^runtime.Type_Info_Procedure:
		h = _fnv_mix_u64(h, 13)
		h = _fnv_mix_u64(h, _hash_type_info(v.params, depth + 1))
		h = _fnv_mix_u64(h, _hash_type_info(v.results, depth + 1))
	case ^runtime.Type_Info_Array:
		h = _fnv_mix_u64(h, 14)
		h = _fnv_mix_u64(h, u64(v.count))
		h = _fnv_mix_u64(h, _hash_type_info(v.elem, depth + 1))
	case ^runtime.Type_Info_Enumerated_Array:
		h = _fnv_mix_u64(h, 15)
		h = _fnv_mix_u64(h, u64(v.count))
		h = _fnv_mix_u64(h, _hash_type_info(v.index, depth + 1))
		h = _fnv_mix_u64(h, _hash_type_info(v.elem, depth + 1))
	case ^runtime.Type_Info_Dynamic_Array:
		h = _fnv_mix_u64(h, 16)
		h = _fnv_mix_u64(h, _hash_type_info(v.elem, depth + 1))
	case ^runtime.Type_Info_Slice:
		h = _fnv_mix_u64(h, 17)
		h = _fnv_mix_u64(h, _hash_type_info(v.elem, depth + 1))
	case ^runtime.Type_Info_Parameters:
		h = _fnv_mix_u64(h, 18)
		for pt in v.types do h = _fnv_mix_u64(h, _hash_type_info(pt, depth + 1))
	case ^runtime.Type_Info_Struct:
		h = _fnv_mix_u64(h, 19)
		fc := int(v.field_count)
		h = _fnv_mix_u64(h, u64(fc))
		for fi in 0 ..< fc {
			h = _fnv_mix_u64(h, type_tag_hash(v.names[fi]))
			h = _fnv_mix_u64(h, u64(v.offsets[fi]))
			h = _fnv_mix_u64(h, _hash_type_info(v.types[fi], depth + 1))
		}
	case ^runtime.Type_Info_Union:
		h = _fnv_mix_u64(h, 20)
		h = _fnv_mix_u64(h, u64(len(v.variants)))
		h = _fnv_mix_u64(h, u64(v.tag_offset))
		for vt in v.variants do h = _fnv_mix_u64(h, _hash_type_info(vt, depth + 1))
	case ^runtime.Type_Info_Enum:
		h = _fnv_mix_u64(h, 21)
		h = _fnv_mix_u64(h, _hash_type_info(v.base, depth + 1))
		h = _fnv_mix_u64(h, u64(len(v.names)))
		for nm, ni in v.names {
			h = _fnv_mix_u64(h, type_tag_hash(nm))
			if ni < len(v.values) do h = _fnv_mix_u64(h, u64(v.values[ni]))
		}
	case ^runtime.Type_Info_Map:
		h = _fnv_mix_u64(h, 22)
		h = _fnv_mix_u64(h, _hash_type_info(v.key, depth + 1))
		h = _fnv_mix_u64(h, _hash_type_info(v.value, depth + 1))
	case ^runtime.Type_Info_Bit_Set:
		h = _fnv_mix_u64(h, 23)
		h = _fnv_mix_u64(h, _hash_type_info(v.elem, depth + 1))
		h = _fnv_mix_u64(h, _hash_type_info(v.underlying, depth + 1))
	case ^runtime.Type_Info_Simd_Vector:
		h = _fnv_mix_u64(h, 24)
		h = _fnv_mix_u64(h, u64(v.count))
		h = _fnv_mix_u64(h, _hash_type_info(v.elem, depth + 1))
	case ^runtime.Type_Info_Matrix:
		h = _fnv_mix_u64(h, 25)
		h = _fnv_mix_u64(h, u64(v.row_count))
		h = _fnv_mix_u64(h, u64(v.column_count))
		h = _fnv_mix_u64(h, _hash_type_info(v.elem, depth + 1))
	case ^runtime.Type_Info_Bit_Field:
		h = _fnv_mix_u64(h, 26)
		h = _fnv_mix_u64(h, _hash_type_info(v.backing_type, depth + 1))
		for fi in 0 ..< int(v.field_count) {
			h = _fnv_mix_u64(h, type_tag_hash(v.names[fi]))
			h = _fnv_mix_u64(h, u64(v.bit_offsets[fi]))
			h = _fnv_mix_u64(h, u64(v.bit_sizes[fi]))
		}
	case ^runtime.Type_Info_Soa_Pointer:
		h = _fnv_mix_u64(h, 27)
		h = _fnv_mix_u64(h, _hash_type_info(v.elem, depth + 1))
	}
	return h != 0 ? h : 1
}

@(private = "file")
_classify_field_type_info :: proc "contextless" (ti_in: ^runtime.Type_Info) -> (pin: Hot_Pin_Type, tag: u64) {
	if ti_in == nil do return .Struct_Val, 0
	ti, named_str := _strip_named_type_info(ti_in)
	if ti == nil do return .Struct_Val, _hash_type_info(ti_in)

	if named_str == "Hot_Entity" && ti.size == size_of(Hot_Entity) {
		return .Entity, type_tag_hash("Hot_Entity")
	}
	if named_str == "Hot_Delegate" && ti.size == size_of(Hot_Delegate) {
		return .Delegate, type_tag_hash("Hot_Delegate")
	}
	if named_str == "Hot_Gameplay_Tag" && ti.size == size_of(Hot_Gameplay_Tag) {
		return .Gameplay_Tag, type_tag_hash("Hot_Gameplay_Tag")
	}

	#partial switch v in ti.variant {
	case ^runtime.Type_Info_Boolean:
		return .Bool, type_tag_hash("bool")
	case ^runtime.Type_Info_Integer:
		if v.signed {
			switch ti.size {
			case 1: return .I8, type_tag_hash("i8")
			case 2: return .I16, type_tag_hash("i16")
			case 4: return .Int, type_tag_hash("i32")
			case 8: return .Int64, type_tag_hash("i64")
			}
		} else {
			switch ti.size {
			case 1: return .U8, type_tag_hash("u8")
			case 2: return .U16, type_tag_hash("u16")
			case 4: return .U32, type_tag_hash("u32")
			case 8: return .U64, type_tag_hash("u64")
			}
		}
	case ^runtime.Type_Info_Float:
		switch ti.size {
		case 4: return .Float, type_tag_hash("f32")
		case 8: return .F64, type_tag_hash("f64")
		}
	case ^runtime.Type_Info_Quaternion:
		if ti.size == 16 do return .Quat, type_tag_hash("quat128")
	case ^runtime.Type_Info_String:
		if v.is_cstring do return .String, type_tag_hash("cstring")
		return .Struct_Val, type_tag_hash("odin_string")
	case ^runtime.Type_Info_Pointer, ^runtime.Type_Info_Multi_Pointer:
		return .Raw_Ptr, _hash_type_info(ti_in)
	case ^runtime.Type_Info_Enum:
		if ti.size == 1 do return .Enum_U8, _hash_type_info(ti_in)
		if v.base != nil {
			base_pin, _ := _classify_field_type_info(v.base)
			return base_pin, _hash_type_info(ti_in)
		}
	case ^runtime.Type_Info_Bit_Set:
		if ti.size == 1 || ti.size == 2 || ti.size == 4 || ti.size == 8 {
			return .BitSet_U8, _hash_type_info(ti_in)
		}
	case ^runtime.Type_Info_Array:
		if v.elem != nil {
			elem_base, _ := _strip_named_type_info(v.elem)
			if elem_base != nil {
				if _, is_f := elem_base.variant.(^runtime.Type_Info_Float); is_f && v.elem_size == 4 {
					switch v.count {
					case 2: return .Vec2, type_tag_hash("vec2")
					case 3: return .Vec3, type_tag_hash("vec3")
					case 4: return .Vec4, type_tag_hash("vec4")
					}
				}
			}
		}
	}

	return .Struct_Val, _hash_type_info(ti_in)
}

@(private = "file")
_extract_tag_attr :: proc "contextless" (tag_str: string, key_prefix: string) -> (val: string, ok: bool) {
	if len(tag_str) < len(key_prefix) + 1 do return "", false
	max_start := len(tag_str) - len(key_prefix)
	for i := 0; i <= max_start; i += 1 {
		if i > 0 && tag_str[i - 1] != ' ' && tag_str[i - 1] != '\t' do continue
		match := true
		for j := 0; j < len(key_prefix); j += 1 {
			if tag_str[i + j] != key_prefix[j] {
				match = false
				break
			}
		}
		if match {
			start := i + len(key_prefix)
			end := start
			for end < len(tag_str) && tag_str[end] != '"' {
				end += 1
			}
			if end < len(tag_str) {
				return tag_str[start:end], true
			}
		}
	}
	return "", false
}

@(private = "file")
_field_type_is_signed_enum :: proc "contextless" (ti: ^runtime.Type_Info) -> bool {
	base_ti, _ := _strip_named_type_info(ti)
	if base_ti == nil do return false
	if ev, is_ev := base_ti.variant.(^runtime.Type_Info_Enum); is_ev && ev.base != nil {
		b_ti, _ := _strip_named_type_info(ev.base)
		if b_ti != nil {
			if iv, is_iv := b_ti.variant.(^runtime.Type_Info_Integer); is_iv {
				return iv.signed
			}
		}
	}
	return false
}

@(private = "file")
_parse_decimal_f64 :: proc "contextless" (s: string) -> (val: f64, int_acc: u64, neg: bool, ok: bool) {
	s_idx := 0
	e_idx := len(s)
	for s_idx < e_idx && (s[s_idx] == ' ' || s[s_idx] == '\t') do s_idx += 1
	for e_idx > s_idx && (s[e_idx - 1] == ' ' || s[e_idx - 1] == '\t') do e_idx -= 1
	if s_idx >= e_idx do return 0, 0, false, false
	t := s[s_idx:e_idx]
	pos := 0
	if t[pos] == '-' {
		neg = true
		pos += 1
	} else if t[pos] == '+' {
		pos += 1
	}
	if pos >= len(t) do return 0, 0, false, false
	digits := 0
	for pos < len(t) && t[pos] >= '0' && t[pos] <= '9' {
		int_acc = int_acc * 10 + u64(t[pos] - '0')
		pos += 1
		digits += 1
	}
	frac_acc: f64 = 0.0
	frac_div: f64 = 1.0
	if pos < len(t) && t[pos] == '.' {
		pos += 1
		for pos < len(t) && t[pos] >= '0' && t[pos] <= '9' {
			frac_acc = frac_acc * 10.0 + f64(t[pos] - '0')
			frac_div *= 10.0
			pos += 1
			digits += 1
		}
	}
	if digits == 0 || pos != len(t) do return 0, 0, false, false
	fval := f64(int_acc) + (frac_acc / frac_div)
	if neg do fval = -fval
	return fval, int_acc, neg, true
}

@(private = "file")
_parse_tag_default_bytes :: proc "contextless" (
	tag_str:      string,
	pin:          Hot_Pin_Type,
	byte_size:    u32,
	out_bytes:    ^[HOT_FIELD_DEFAULT_MAX]u8,
	allow_signed: bool = false,
	is_f32_array: bool = false,
) -> bool {
	if len(tag_str) == 0 || out_bytes == nil || byte_size == 0 || byte_size > HOT_FIELD_DEFAULT_MAX do return false
	raw, found := _extract_tag_attr(tag_str, "hot_default:\"")
	if !found {
		raw, found = _extract_tag_attr(tag_str, "default:\"")
	}
	if !found do return false

	// Trim ASCII whitespace
	s_idx := 0
	e_idx := len(raw)
	for s_idx < e_idx && (raw[s_idx] == ' ' || raw[s_idx] == '\t') do s_idx += 1
	for e_idx > s_idx && (raw[e_idx - 1] == ' ' || raw[e_idx - 1] == '\t') do e_idx -= 1
	if s_idx >= e_idx do return false
	s := raw[s_idx:e_idx]

	out_bytes^ = {}
	if pin == .Bool {
		if s == "true" || s == "1" {
			out_bytes[0] = 1
			return true
		}
		if s == "false" || s == "0" {
			out_bytes[0] = 0
			return true
		}
		return false
	}

	// Support comma-separated f32 defaults for Vec2/Vec3/Vec4/Quat and fixed `[N]f32` arrays (`N <= 4`).
	if (pin == .Vec2 || pin == .Vec3 || pin == .Vec4 || pin == .Quat || is_f32_array) && (byte_size % 4 == 0) {
		max_elems := int(byte_size / 4)
		parsed := 0
		seg_start := 0
		for i := 0; i <= len(s); i += 1 {
			if i == len(s) || s[i] == ',' {
				if parsed >= max_elems do break
				fv, _, _, fok := _parse_decimal_f64(s[seg_start:i])
				if !fok do return false
				v32 := f32(fv)
				off := parsed * 4
				copy(out_bytes[off : off + 4], ([^]u8)(&v32)[:4])
				parsed += 1
				seg_start = i + 1
			}
		}
		return parsed > 0
	}

	// Parse signed decimal / floating-point literal
	fval, int_acc, neg, dok := _parse_decimal_f64(s)
	if !dok do return false

	#partial switch pin {
	case .Float:
		v := f32(fval)
		copy(out_bytes[:4], ([^]u8)(&v)[:4])
		return true
	case .F64:
		v := fval
		copy(out_bytes[:8], ([^]u8)(&v)[:8])
		return true
	case .I8:
		v := neg ? -i8(int_acc) : i8(int_acc)
		out_bytes[0] = transmute(u8)v
		return true
	case .U8:
		if neg do return false
		out_bytes[0] = u8(int_acc)
		return true
	case .Enum_U8:
		if neg {
			if !allow_signed do return false
			v := -i8(int_acc)
			out_bytes[0] = transmute(u8)v
			return true
		}
		out_bytes[0] = u8(int_acc)
		return true
	case .BitSet_U8:
		if neg do return false
		switch byte_size {
		case 1:
			out_bytes[0] = u8(int_acc)
			return true
		case 2:
			v := u16(int_acc)
			copy(out_bytes[:2], ([^]u8)(&v)[:2])
			return true
		case 4:
			v := u32(int_acc)
			copy(out_bytes[:4], ([^]u8)(&v)[:4])
			return true
		case 8:
			v := int_acc
			copy(out_bytes[:8], ([^]u8)(&v)[:8])
			return true
		}
		return false
	case .I16:
		v := neg ? -i16(int_acc) : i16(int_acc)
		copy(out_bytes[:2], ([^]u8)(&v)[:2])
		return true
	case .U16:
		if neg do return false
		v := u16(int_acc)
		copy(out_bytes[:2], ([^]u8)(&v)[:2])
		return true
	case .Int:
		v := neg ? -i32(int_acc) : i32(int_acc)
		copy(out_bytes[:4], ([^]u8)(&v)[:4])
		return true
	case .U32, .Gameplay_Tag:
		if neg do return false
		v := u32(int_acc)
		copy(out_bytes[:4], ([^]u8)(&v)[:4])
		return true
	case .Int64:
		v := neg ? -i64(int_acc) : i64(int_acc)
		copy(out_bytes[:8], ([^]u8)(&v)[:8])
		return true
	case .U64:
		if neg do return false
		v := int_acc
		copy(out_bytes[:8], ([^]u8)(&v)[:8])
		return true
	}
	return false
}

// Builds a `typeid`-free C-ABI `Hot_State_Schema_Desc` strictly from the calling module's local RTTI.
build_state_schema :: proc(
	$T:              typeid,
	out_fields:      []Hot_State_Field_Desc,
	name_bufs:       [][64]byte = nil,
	schema_name_buf: []byte     = nil,
	default_ptr:     ^T         = nil,
) -> (schema: Hot_State_Schema_Desc, type_name: string) {
	ti := type_info_of(T)
	base_ti, named := _strip_named_type_info(ti)
	type_name = named != "" ? named : "__anon_state"
	if len(schema_name_buf) > 0 {
		schema.schema_name = _copy_cstr_buf(schema_name_buf, type_name)
	} else {
		schema.schema_name = cstring("")
	}
	schema.total_size  = u32(max(size_of(T), 1))
	schema.total_align = u32(max(align_of(T), 1))

	h := type_tag_hash(type_name)
	if h == 0 do h = 0xcbf29ce484222325
	h = (h ~ u64(schema.total_size)) * 0x100000001b3
	h = (h ~ u64(schema.total_align)) * 0x100000001b3

	if base_ti != nil {
		if st, is_struct := base_ti.variant.(^runtime.Type_Info_Struct); is_struct && st.field_count > 0 {
			total_f := int(st.field_count)
			limit_f := min(total_f, len(out_fields))
			f_names   := st.names[:total_f]
			f_types   := st.types[:total_f]
			f_offsets := st.offsets[:total_f]
			f_tags    := st.tags[:total_f]

			for i := 0; i < total_f; i += 1 {
				fname := f_names[i]
				fti   := f_types[i]
				foff  := u32(f_offsets[i])
				fsz   := fti != nil ? u32(max(fti.size, 0)) : 0
				fpin, ftag := _classify_field_type_info(fti)
				nhash := type_tag_hash(fname)

				if i < limit_f {
					fd := Hot_State_Field_Desc{
						name      = i < len(name_bufs) ? _copy_cstr_buf(name_bufs[i][:], fname) : cstring(""),
						name_hash = nhash,
						offset    = foff,
						byte_size = fsz,
						pin_type  = fpin,
						type_tag  = ftag,
					}
					if default_ptr != nil && fsz > 0 && fsz <= HOT_FIELD_DEFAULT_MAX && int(foff + fsz) <= size_of(T) {
						src := ([^]u8)(default_ptr)[foff : foff + fsz]
						copy(fd.default_bytes[:fsz], src)
						fd.has_default = true
					} else if len(f_tags[i]) > 0 {
						is_f32_arr := false
						if fti != nil {
							if bti, _ := _strip_named_type_info(fti); bti != nil {
								if av, is_a := bti.variant.(^runtime.Type_Info_Array); is_a && av.elem != nil && av.elem_size == 4 {
									if eb, _ := _strip_named_type_info(av.elem); eb != nil {
										_, is_f32_arr = eb.variant.(^runtime.Type_Info_Float)
									}
								}
							}
						}
						fd.has_default = _parse_tag_default_bytes(f_tags[i], fpin, fsz, &fd.default_bytes, _field_type_is_signed_enum(fti), is_f32_arr)
					}
					out_fields[i] = fd
				}

				h = (h ~ nhash) * 0x100000001b3
				h = (h ~ u64(foff)) * 0x100000001b3
				h = (h ~ u64(fsz)) * 0x100000001b3
				h = (h ~ u64(fpin)) * 0x100000001b3
				h = (h ~ ftag) * 0x100000001b3
			}
			schema.field_count = i32(limit_f)
			if limit_f > 0 {
				schema.fields = raw_data(out_fields)
			}
		} else {
			fpin, ftag := _classify_field_type_info(base_ti)
			h = (h ~ u64(fpin)) * 0x100000001b3
			h = (h ~ ftag) * 0x100000001b3
		}
	}

	if h == 0 do h = 1
	schema.layout_hash = h
	return schema, type_name
}

// V2 field-migrated persistent per-entity state blob (preserves live field values across struct edits!).
get_migrated_state_blob_api :: #force_inline proc "c" (
	api:              ^Engine_Hot_API,
	self:             Hot_Entity,
	state_key:        cstring,
	schema:           ^Hot_State_Schema_Desc,
	cartridge_gen:    i32   = -1,
	out_was_reset:    ^bool = nil,
	out_was_migrated: ^bool = nil,
	out_gen_advanced: ^bool = nil,
) -> rawptr {
	if api == nil || schema == nil do return nil
	gen := cartridge_gen
	if gen < 0 && api.active_cartridge_gen != nil {
		gen = api.active_cartridge_gen()
	}
	if api.get_migrated_state_blob != nil {
		return api.get_migrated_state_blob(self, state_key, schema, gen, out_was_reset, out_was_migrated, out_gen_advanced)
	}
	if out_was_migrated != nil do out_was_migrated^ = false
	if out_gen_advanced != nil do out_gen_advanced^ = false
	if api.get_state_blob != nil {
		return api.get_state_blob(self, state_key, i32(max(schema.total_size, 1)), schema.layout_hash, out_was_reset)
	}
	return nil
}

get_migrated_state_blob_ctx :: proc(
	self:             Hot_Entity,
	state_key:        string,
	schema:           ^Hot_State_Schema_Desc,
	cartridge_gen:    i32   = -1,
	out_was_reset:    ^bool = nil,
	out_was_migrated: ^bool = nil,
	out_gen_advanced: ^bool = nil,
) -> rawptr {
	api := current_api()
	buf: [160]byte
	return get_migrated_state_blob_api(api, self, _to_cstr(state_key, buf[:], api), schema, cartridge_gen, out_was_reset, out_was_migrated, out_gen_advanced)
}
get_migrated_state_blob :: proc{get_migrated_state_blob_api, get_migrated_state_blob_ctx}

@(private = "file")
_Cached_State_Schema :: struct {
	schema:        Hot_State_Schema_Desc,
	inferred_name: string,
	fields:        [HOT_MAX_SCHEMA_FIELDS]Hot_State_Field_Desc,
	nbufs:         [HOT_MAX_SCHEMA_FIELDS][64]byte,
	sname_buf:     [128]byte,
}

@(private = "file")
_state_schema_cache_mu: sync.Mutex
@(private = "file")
_state_schema_cache: map[typeid]^_Cached_State_Schema

// Returns process-cached schema metadata for type `T` (built once per typeid instead of
// allocating ~7 KB on the stack and re-walking full RTTI on every hot.state / tick call).
@(private = "package")
_get_cached_state_schema :: proc($T: typeid) -> ^_Cached_State_Schema {
	tid := typeid_of(T)
	sync.mutex_lock(&_state_schema_cache_mu)
	defer sync.mutex_unlock(&_state_schema_cache_mu)
	if _state_schema_cache == nil {
		_state_schema_cache = make(map[typeid]^_Cached_State_Schema, 32, runtime.default_allocator())
	}
	if entry, ok := _state_schema_cache[tid]; ok && entry != nil {
		return entry
	}
	entry := new(_Cached_State_Schema, runtime.default_allocator())
	entry.schema, entry.inferred_name = build_state_schema(T, entry.fields[:], entry.nbufs[:], entry.sname_buf[:], nil)
	if entry.schema.field_count > 0 {
		entry.schema.fields = &entry.fields[0]
	}
	_state_schema_cache[tid] = entry
	return entry
}

// V2 typed stateful native script helper with field-by-field hot migration & cartridge generation tracking.
state_v2_api :: proc(
	api:           ^Engine_Hot_API,
	self:          Hot_Entity,
	$T:            typeid,
	key:           string = "",
	cartridge_gen: i32    = -1,
	default_ptr:   ^T     = nil,
) -> (ptr: ^T, res: Hot_State_Result) {
	if api == nil do return nil, {}
	schema_ptr: ^Hot_State_Schema_Desc
	inferred_name: string
	if default_ptr == nil {
		cached := _get_cached_state_schema(T)
		schema_ptr = &cached.schema
		inferred_name = cached.inferred_name
	} else {
		fields:    [HOT_MAX_SCHEMA_FIELDS]Hot_State_Field_Desc
		nbufs:     [HOT_MAX_SCHEMA_FIELDS][64]byte
		sname_buf: [128]byte
		local_schema: Hot_State_Schema_Desc
		local_schema, inferred_name = build_state_schema(T, fields[:], nbufs[:], sname_buf[:], default_ptr)
		effective_key := key != "" ? key : inferred_name
		k_buf: [160]byte
		raw := get_migrated_state_blob_api(
			api, self, _to_cstr(effective_key, k_buf[:], api), &local_schema, cartridge_gen,
			&res.was_reset, &res.was_migrated, &res.gen_advanced,
		)
		if raw != nil && res.was_reset && size_of(T) > 0 {
			(cast(^T)raw)^ = default_ptr^
		}
		return cast(^T)raw, res
	}
	effective_key := key != "" ? key : inferred_name
	k_buf: [160]byte
	raw := get_migrated_state_blob_api(
		api,
		self,
		_to_cstr(effective_key, k_buf[:], api),
		schema_ptr,
		cartridge_gen,
		&res.was_reset,
		&res.was_migrated,
		&res.gen_advanced,
	)
	return cast(^T)raw, res
}

state_v2_ctx :: proc(
	self:          Hot_Entity,
	$T:            typeid,
	key:           string = "",
	cartridge_gen: i32    = -1,
	default_ptr:   ^T     = nil,
) -> (ptr: ^T, res: Hot_State_Result) {
	return state_v2_api(current_api(), self, T, key, cartridge_gen, default_ptr)
}
state_v2 :: proc{state_v2_api, state_v2_ctx}

// Typed persistent per-entity state helper: `st, fresh := hot.state(self, My_State)`.
// Automatically uses V2 field-level migration when `layout_hash == 0` and `get_migrated_state_blob` is wired!
state :: proc(self: Hot_Entity, $T: typeid, key: string = "", layout_hash: u64 = 0) -> (ptr: ^T, is_fresh: bool) {
	api := current_api()
	if layout_hash == 0 && api != nil && api.get_migrated_state_blob != nil {
		p2, res := state_v2_api(api, self, T, key)
		return p2, res.was_reset
	}
	effective_key := key
	if effective_key == "" {
		_, inferred := _strip_named_type_info(type_info_of(T))
		effective_key = inferred != "" ? inferred : "__anon_state"
	}
	sz_u := u64(size_of(T))
	al_u := u64(align_of(T))
	h := layout_hash != 0 ? layout_hash : (type_tag_hash(effective_key) ~ (sz_u * 0x9E3779B97F4A7C15) ~ al_u)
	if h == 0 do h = 1
	k_buf: [160]byte
	fresh := false
	raw := get_state_blob_api(api, self, _to_cstr(effective_key, k_buf[:], api), i32(max(size_of(T), 1)), h, &fresh)
	return cast(^T)raw, fresh
}

// Log a string message to the Haati console / output log.
log_info :: proc(msg: string) {
	api := current_api()
	if api == nil || api.log_info == nil do return
	buf: [512]byte
	api.log_info(_to_cstr(msg, buf[:], api))
}

print_api :: #force_inline proc "c" (
	api:       ^Engine_Hot_API,
	msg:       cstring,
	to_screen: bool  = true,
	to_log:    bool  = true,
	duration:  f32   = 3.0,
	color:     [3]u8 = {51, 219, 255},
	key_id:    u64   = 0,
) {
	if api == nil || msg == nil do return
	if api.print_debug != nil {
		api.print_debug(msg, to_screen, to_log, duration, color, key_id)
		return
	}
	if to_log && api.log_info != nil {
		api.log_info(msg)
	}
}
print_ctx :: proc(
	msg:       string,
	to_screen: bool  = true,
	to_log:    bool  = true,
	duration:  f32   = 3.0,
	color:     [3]u8 = {51, 219, 255},
	key_id:    u64   = 0,
) {
	api := current_api()
	buf: [512]byte
	print_api(api, _to_cstr(msg, buf[:], api), to_screen, to_log, duration, color, key_id)
}
// Print string / debug text on screen space HUD and output console log (`color` is RGB 0..255; alpha fades from `duration`).
print :: proc{print_api, print_ctx}

printf_api :: proc(api: ^Engine_Hot_API, fmt_str: string, args: ..any) {
	if api == nil do return
	buf: [512]byte
	formatted := fmt.bprintf(buf[:len(buf) - 1], fmt_str, ..args)
	buf[len(formatted)] = 0
	print_api(api, cstring(raw_data(buf[:])))
}
printf_ctx :: proc(fmt_str: string, args: ..any) {
	printf_api(current_api(), fmt_str, ..args)
}
printf :: proc{printf_api, printf_ctx}

print_3d_api :: #force_inline proc "c" (
	api:        ^Engine_Hot_API,
	msg:        cstring,
	world_pos:  [3]f32,
	to_screen:  bool  = true,
	to_log:     bool  = true,
	duration:   f32   = 3.0,
	color:      [3]u8 = {255, 235, 89},
	font_scale: f32   = 1.0,
	key_id:     u64   = 0,
) {
	if api == nil || msg == nil do return
	if api.print_world_3d != nil {
		api.print_world_3d(msg, world_pos, to_screen, to_log, duration, color, font_scale, key_id)
		return
	}
	if api.print_debug != nil {
		api.print_debug(msg, to_screen, to_log, duration, color, key_id)
		return
	}
	if to_log && api.log_info != nil {
		api.log_info(msg)
	}
}
print_3d_ctx :: proc(
	msg:        string,
	world_pos:  [3]f32,
	to_screen:  bool  = true,
	to_log:     bool  = true,
	duration:   f32   = 3.0,
	color:      [3]u8 = {255, 235, 89},
	font_scale: f32   = 1.0,
	key_id:     u64   = 0,
) {
	api := current_api()
	buf: [512]byte
	print_3d_api(api, _to_cstr(msg, buf[:], api), world_pos, to_screen, to_log, duration, color, font_scale, key_id)
}
// Print string / debug text at a 3D world space location in the viewport.
print_3d :: proc{print_3d_api, print_3d_ctx}

// (EQS wrappers live in `haati:engine/ai`; GPU VFX procedural wrappers live in `haati:engine/vfx`.)

// =============================================================================
// V15: 16-Byte bit_field Hot-Input Engine & Polymorphic Local-Enum State Masks
// =============================================================================
// Any script can define its OWN private `enum u8` + `bit_set[My_State; u32]` with
// ZERO global enum coupling and ZERO raw-int casts!

// Converts a single enum variant (`My_Mode.Air`) to its `u32` bitmask (`1 << u32(flag)`).
bit_of :: #force_inline proc "contextless" (flag: $E) -> u32 where intrinsics.type_is_enum(E) {
	v := u32(flag)
	return v < 32 ? (u32(1) << v) : u32(0)
}

mask_of_bitset :: #force_inline proc "contextless" (bs: bit_set[$E; u32]) -> u32 {
	return transmute(u32)bs
}
mask_of_enum :: #force_inline proc "contextless" (flag: $E) -> u32 where intrinsics.type_is_enum(E) {
	return bit_of(flag)
}
mask_of_u32 :: #force_inline proc "contextless" (raw: u32) -> u32 {
	return raw
}
// Converts any local `bit_set[$E; u32]`, single enum value `$E`, or `u32` to a 32-bit state mask.
mask_of :: proc{mask_of_bitset, mask_of_enum, mask_of_u32}

// Bind a discrete input action into the 16-byte `Hot_Input_Slot` table (exclusive by default: `passthrough = false`).
// Unlike legacy `bind_action`, multiple masked handlers on the SAME entity & action coexist (e.g. Ground vs Air vs Ledge!).
bind_input_u32 :: proc(
	self:        Hot_Entity,
	action_name: string,
	target_proc: string,
	edge:        Hot_Trigger_Edge = .Pressed,
	priority:    u8               = 1,
	mask:        u32              = 0,
	passthrough: bool             = false,
) -> Hot_Input_Handle {
	api := current_api()
	if api == nil || api.hot_input_bind == nil do return 0
	a_buf, t_buf: [128]byte
	return api.hot_input_bind(self, _to_cstr(action_name, a_buf[:], api), _to_cstr(target_proc, t_buf[:], api), edge, priority, mask, passthrough)
}
bind_input_bitset :: proc(
	self:        Hot_Entity,
	action_name: string,
	target_proc: string,
	mask:        bit_set[$E; u32],
	edge:        Hot_Trigger_Edge = .Pressed,
	priority:    u8               = 1,
	passthrough: bool             = false,
) -> Hot_Input_Handle {
	return bind_input_u32(self, action_name, target_proc, edge, priority, transmute(u32)mask, passthrough)
}
bind_input_enum :: proc(
	self:        Hot_Entity,
	action_name: string,
	target_proc: string,
	flag:        $E,
	edge:        Hot_Trigger_Edge = .Pressed,
	priority:    u8               = 1,
	passthrough: bool             = false,
) -> Hot_Input_Handle where intrinsics.type_is_enum(E) {
	return bind_input_u32(self, action_name, target_proc, edge, priority, bit_of(flag), passthrough)
}
bind_input_self_u32 :: proc(
	action_name: string,
	target_proc: string,
	edge:        Hot_Trigger_Edge = .Pressed,
	priority:    u8               = 1,
	mask:        u32              = 0,
	passthrough: bool             = false,
) -> Hot_Input_Handle {
	return bind_input_u32(self(), action_name, target_proc, edge, priority, mask, passthrough)
}
// Resolve a project action name (`"Jump"`) to its pinned `u8` ID (`1..253`), or `0` if unregistered.
action_id :: proc(action_name: string) -> u8 {
	api := current_api()
	if api == nil || api.hot_input_action_id == nil || action_name == "" do return 0
	a_buf: [128]byte
	return api.hot_input_action_id(_to_cstr(action_name, a_buf[:], api))
}

// Zero-string `u8` / `enum u8` (`import act "project:input_actions"` -> `act.Action.Jump`) overloads for `hot.bind_input`!
bind_input_id_u32 :: proc(
	self:        Hot_Entity,
	action_id:   u8,
	target_proc: string,
	edge:        Hot_Trigger_Edge = .Pressed,
	priority:    u8               = 1,
	mask:        u32              = 0,
	passthrough: bool             = false,
) -> Hot_Input_Handle {
	api := current_api()
	if api == nil || api.hot_input_bind_id == nil || action_id == 0 do return 0
	t_buf: [128]byte
	return api.hot_input_bind_id(self, action_id, _to_cstr(target_proc, t_buf[:], api), edge, priority, mask, passthrough)
}
bind_input_id_bitset :: proc(
	self:        Hot_Entity,
	action_id:   u8,
	target_proc: string,
	mask:        bit_set[$E; u32],
	edge:        Hot_Trigger_Edge = .Pressed,
	priority:    u8               = 1,
	passthrough: bool             = false,
) -> Hot_Input_Handle {
	return bind_input_id_u32(self, action_id, target_proc, edge, priority, transmute(u32)mask, passthrough)
}
bind_input_action_enum_u32 :: proc(
	self:        Hot_Entity,
	action:      $A,
	target_proc: string,
	edge:        Hot_Trigger_Edge = .Pressed,
	priority:    u8               = 1,
	mask:        u32              = 0,
	passthrough: bool             = false,
) -> Hot_Input_Handle where intrinsics.type_is_enum(A) {
	return bind_input_id_u32(self, u8(action), target_proc, edge, priority, mask, passthrough)
}
bind_input_action_enum_bitset :: proc(
	self:        Hot_Entity,
	action:      $A,
	target_proc: string,
	mask:        bit_set[$E; u32],
	edge:        Hot_Trigger_Edge = .Pressed,
	priority:    u8               = 1,
	passthrough: bool             = false,
) -> Hot_Input_Handle where intrinsics.type_is_enum(A) {
	return bind_input_id_u32(self, u8(action), target_proc, edge, priority, transmute(u32)mask, passthrough)
}
bind_input_action_enum_flag :: proc(
	self:        Hot_Entity,
	action:      $A,
	target_proc: string,
	flag:        $E,
	edge:        Hot_Trigger_Edge = .Pressed,
	priority:    u8               = 1,
	passthrough: bool             = false,
) -> Hot_Input_Handle where intrinsics.type_is_enum(A), intrinsics.type_is_enum(E) {
	return bind_input_id_u32(self, u8(action), target_proc, edge, priority, bit_of(flag), passthrough)
}
bind_input :: proc{
	bind_input_u32, bind_input_bitset, bind_input_enum, bind_input_self_u32,
	bind_input_id_u32, bind_input_id_bitset,
	bind_input_action_enum_u32, bind_input_action_enum_bitset, bind_input_action_enum_flag,
}

// Batch-bind a zero-alloc stack slice of `Hot_Input_Desc` rows in a single pass (`Make_Array` target!).
bind_inputs_ctx :: proc(self: Hot_Entity, descs: []Hot_Input_Desc) -> i32 {
	api := current_api()
	if api == nil || api.hot_input_bind_batch == nil || len(descs) == 0 do return 0
	return api.hot_input_bind_batch(self, raw_data(descs), i32(len(descs)))
}
bind_inputs_self :: proc(descs: []Hot_Input_Desc) -> i32 {
	return bind_inputs_ctx(self(), descs)
}
bind_inputs :: proc{bind_inputs_ctx, bind_inputs_self}

// Dedicated 2D Movement (`WASD` / Left Stick) binding with priority (`0..63`), private mask & anti-stuck `{0,0}` cancel.
bind_move_u32 :: proc(
	self:        Hot_Entity,
	target_proc: string,
	priority:    u8   = 1,
	mask:        u32  = 0,
	passthrough: bool = false,
) -> Hot_Input_Handle {
	api := current_api()
	if api == nil || api.hot_input_bind_vector == nil do return 0
	t_buf: [128]byte
	return api.hot_input_bind_vector(self, false, _to_cstr(target_proc, t_buf[:], api), priority, mask, passthrough)
}
bind_move_bitset :: proc(
	self:        Hot_Entity,
	target_proc: string,
	mask:        bit_set[$E; u32],
	priority:    u8   = 1,
	passthrough: bool = false,
) -> Hot_Input_Handle {
	return bind_move_u32(self, target_proc, priority, transmute(u32)mask, passthrough)
}
bind_move :: proc{bind_move_u32, bind_move_bitset}

// Dedicated 2D Look (`Mouse` / Right Stick) binding with priority (`0..63`), private mask & anti-stuck `{0,0}` cancel.
bind_look_u32 :: proc(
	self:        Hot_Entity,
	target_proc: string,
	priority:    u8   = 1,
	mask:        u32  = 0,
	passthrough: bool = false,
) -> Hot_Input_Handle {
	api := current_api()
	if api == nil || api.hot_input_bind_vector == nil do return 0
	t_buf: [128]byte
	return api.hot_input_bind_vector(self, true, _to_cstr(target_proc, t_buf[:], api), priority, mask, passthrough)
}
bind_look_bitset :: proc(
	self:        Hot_Entity,
	target_proc: string,
	mask:        bit_set[$E; u32],
	priority:    u8   = 1,
	passthrough: bool = false,
) -> Hot_Input_Handle {
	return bind_look_u32(self, target_proc, priority, transmute(u32)mask, passthrough)
}
bind_look :: proc{bind_look_u32, bind_look_bitset}

// O(1) hot-swap a binding's callback procedure without unbinding (pass `""` to park the slot at nil!).
swap_input :: proc(handle: Hot_Input_Handle, target_proc: string) -> bool {
	api := current_api()
	if api == nil || api.hot_input_swap == nil do return false
	if target_proc == "" {
		return api.hot_input_swap(handle, nil)
	}
	t_buf: [128]byte
	return api.hot_input_swap(handle, _to_cstr(target_proc, t_buf[:], api))
}

// 1-bit live mute/unmute of a single input binding handle (delivers clean cancel if latched).
set_input_active :: #force_inline proc(handle: Hot_Input_Handle, active: bool) -> bool {
	api := current_api()
	if api == nil || api.hot_input_set_active == nil do return false
	return api.hot_input_set_active(handle, active)
}

// Removes a single binding handle from the 16-byte hot table.
unbind_input :: #force_inline proc(handle: Hot_Input_Handle) -> bool {
	api := current_api()
	if api == nil || api.hot_input_unbind == nil do return false
	return api.hot_input_unbind(handle)
}

// Entity-wide 1-bit mute/unmute (chops all of an entity's input branches in ~1 ns without unbinding).
set_input_enabled :: #force_inline proc(self: Hot_Entity, enabled: bool) {
	api := current_api()
	if api != nil && api.hot_input_set_entity_enabled != nil {
		api.hot_input_set_entity_enabled(self, enabled)
	}
}

set_mask_u32 :: #force_inline proc(self: Hot_Entity, mask: u32) {
	api := current_api()
	if api != nil && api.hot_input_set_mask != nil {
		api.hot_input_set_mask(self, mask)
	}
}
set_mask_bitset :: #force_inline proc(self: Hot_Entity, mask: bit_set[$E; u32]) {
	set_mask_u32(self, transmute(u32)mask)
}
set_mask_enum :: #force_inline proc(self: Hot_Entity, flag: $E) where intrinsics.type_is_enum(E) {
	set_mask_u32(self, bit_of(flag))
}
// Sets an entity's private 32-bit input state mask (`bit_set[My_State; u32]`, single enum, or `u32`).
set_mask :: proc{set_mask_u32, set_mask_bitset, set_mask_enum}

set_flag_enum :: #force_inline proc(self: Hot_Entity, flag: $E) where intrinsics.type_is_enum(E) {
	api := current_api()
	if api != nil && api.hot_input_set_flag_bit != nil {
		api.hot_input_set_flag_bit(self, bit_of(flag))
	}
}
set_flag_u32 :: #force_inline proc(self: Hot_Entity, bit_mask: u32) {
	api := current_api()
	if api != nil && api.hot_input_set_flag_bit != nil {
		api.hot_input_set_flag_bit(self, bit_mask)
	}
}
// Turns ON one or more private state bits on `self` (marks only this entity's bound actions dirty).
set_flag :: proc{set_flag_enum, set_flag_u32}

clear_flag_enum :: #force_inline proc(self: Hot_Entity, flag: $E) where intrinsics.type_is_enum(E) {
	api := current_api()
	if api != nil && api.hot_input_clear_flag_bit != nil {
		api.hot_input_clear_flag_bit(self, bit_of(flag))
	}
}
clear_flag_u32 :: #force_inline proc(self: Hot_Entity, bit_mask: u32) {
	api := current_api()
	if api != nil && api.hot_input_clear_flag_bit != nil {
		api.hot_input_clear_flag_bit(self, bit_mask)
	}
}
// Turns OFF one or more private state bits on `self` (e.g. Stun clearing `.Can_Cast`!).
clear_flag :: proc{clear_flag_enum, clear_flag_u32}

// Returns the entity's current 32-bit private state mask.
get_mask :: #force_inline proc(self: Hot_Entity) -> u32 {
	api := current_api()
	if api == nil || api.hot_input_get_mask == nil do return 0
	return api.hot_input_get_mask(self)
}

// =============================================================================
// V16: Odin-Idiomatic Entity A <-> Entity B Comms, Tags, Hierarchy & Physics Callbacks
// =============================================================================

// Non-allocating probe for another entity's persistent script state (`st, ok := hot.try_state(other, Health)`).
// NEVER allocates state on entities that don't carry `T` (safe to call on walls, static crates, etc.).
try_state_api :: proc(api: ^Engine_Hot_API, target: Hot_Entity, $T: typeid, key: string = "") -> (ptr: ^T, ok: bool) {
	if api == nil || api.try_state_blob == nil do return nil, false
	cached := _get_cached_state_schema(T)
	effective_key := key != "" ? key : cached.inferred_name
	k_buf: [160]byte
	kc := _to_cstr(effective_key, k_buf[:], api)
	sz := i32(max(size_of(T), 1))
	raw := api.try_state_blob(target, kc, cached.schema.layout_hash, sz)
	if raw == nil {
		// Fall back to V1 `hot.state` hash so blobs created before/without V2 migration still resolve.
		sz_u := u64(size_of(T))
		al_u := u64(align_of(T))
		v1_h := type_tag_hash(effective_key) ~ (sz_u * 0x9E3779B97F4A7C15) ~ al_u
		if v1_h == 0 do v1_h = 1
		if v1_h != cached.schema.layout_hash {
			raw = api.try_state_blob(target, kc, v1_h, sz)
		}
	}
	if raw == nil do return nil, false
	return cast(^T)raw, true
}
try_state_ctx :: proc(target: Hot_Entity, $T: typeid, key: string = "") -> (ptr: ^T, ok: bool) {
	return try_state_api(current_api(), target, T, key)
}
try_state :: proc{try_state_api, try_state_ctx}

has_tag_api :: proc(api: ^Engine_Hot_API, target: Hot_Entity, tag_name: string) -> bool {
	if api == nil || api.has_tag == nil || tag_name == "" do return false
	buf: [128]byte
	return api.has_tag(target, _to_cstr(tag_name, buf[:], api))
}
has_tag_ctx :: proc(target: Hot_Entity, tag_name: string) -> bool {
	return has_tag_api(current_api(), target, tag_name)
}
has_tag :: proc{has_tag_api, has_tag_ctx}

add_tag_api :: proc(api: ^Engine_Hot_API, target: Hot_Entity, tag_name: string) -> Hot_Gameplay_Tag {
	if api == nil || api.add_tag == nil || tag_name == "" do return 0
	buf: [128]byte
	return api.add_tag(target, _to_cstr(tag_name, buf[:], api))
}
add_tag_ctx :: proc(target: Hot_Entity, tag_name: string) -> Hot_Gameplay_Tag {
	return add_tag_api(current_api(), target, tag_name)
}
add_tag :: proc{add_tag_api, add_tag_ctx}

remove_tag_api :: proc(api: ^Engine_Hot_API, target: Hot_Entity, tag_name: string) -> bool {
	if api == nil || api.remove_tag == nil || tag_name == "" do return false
	buf: [128]byte
	return api.remove_tag(target, _to_cstr(tag_name, buf[:], api))
}
remove_tag_ctx :: proc(target: Hot_Entity, tag_name: string) -> bool {
	return remove_tag_api(current_api(), target, tag_name)
}
remove_tag :: proc{remove_tag_api, remove_tag_ctx}

find_by_tag_api :: proc(api: ^Engine_Hot_API, tag_name: string, out: []Hot_Entity) -> int {
	if api == nil || api.find_by_tag == nil || tag_name == "" || len(out) == 0 do return 0
	buf: [128]byte
	return int(api.find_by_tag(_to_cstr(tag_name, buf[:], api), raw_data(out), i32(len(out))))
}
find_by_tag_ctx :: proc(tag_name: string, out: []Hot_Entity) -> int {
	return find_by_tag_api(current_api(), tag_name, out)
}
find_by_tag :: proc{find_by_tag_api, find_by_tag_ctx}

get_parent_api :: #force_inline proc "c" (api: ^Engine_Hot_API, e: Hot_Entity) -> Hot_Entity {
	if api == nil || api.get_parent == nil do return {}
	return api.get_parent(e)
}
get_parent_ctx :: #force_inline proc(e: Hot_Entity) -> Hot_Entity {
	return get_parent_api(current_api(), e)
}
get_parent :: proc{get_parent_api, get_parent_ctx}

get_children_api :: #force_inline proc(api: ^Engine_Hot_API, e: Hot_Entity, out: []Hot_Entity) -> int {
	if api == nil || api.get_children == nil || len(out) == 0 do return 0
	return int(api.get_children(e, raw_data(out), i32(len(out))))
}
get_children_ctx :: #force_inline proc(e: Hot_Entity, out: []Hot_Entity) -> int {
	return get_children_api(current_api(), e, out)
}
get_children :: proc{get_children_api, get_children_ctx}

get_name_api :: proc(api: ^Engine_Hot_API, e: Hot_Entity, buf: []u8) -> string {
	if api == nil || api.get_name == nil || len(buf) == 0 do return ""
	n := int(api.get_name(e, raw_data(buf), i32(len(buf))))
	if n <= 0 do return ""
	return string(buf[:min(n, len(buf))])
}
get_name_ctx :: proc(e: Hot_Entity, buf: []u8) -> string {
	return get_name_api(current_api(), e, buf)
}
get_name :: proc{get_name_api, get_name_ctx}

subscribe_delegate_api :: proc(api: ^Engine_Hot_API, emitter: Hot_Entity, delegate_name: string, listener: Hot_Entity, target_proc: string) {
	if api == nil || api.bind_delegate_listener == nil do return
	d_buf, t_buf: [128]byte
	api.bind_delegate_listener(emitter, _to_cstr(delegate_name, d_buf[:], api), listener, _to_cstr(target_proc, t_buf[:], api))
}
subscribe_delegate_ctx :: proc(emitter: Hot_Entity, delegate_name: string, listener: Hot_Entity, target_proc: string) {
	subscribe_delegate_api(current_api(), emitter, delegate_name, listener, target_proc)
}
// Subscribes `listener` entity to a named delegate emitted by `emitter` (resolving `target_proc` by name on dispatch).
subscribe_delegate :: proc{subscribe_delegate_api, subscribe_delegate_ctx}

unsubscribe_delegate_api :: proc(api: ^Engine_Hot_API, emitter: Hot_Entity, delegate_name: string, listener: Hot_Entity) {
	if api == nil || api.unbind_delegate_listener == nil do return
	d_buf: [128]byte
	api.unbind_delegate_listener(emitter, _to_cstr(delegate_name, d_buf[:], api), listener)
}
unsubscribe_delegate_ctx :: proc(emitter: Hot_Entity, delegate_name: string, listener: Hot_Entity) {
	unsubscribe_delegate_api(current_api(), emitter, delegate_name, listener)
}
// Unsubscribes `listener` from `delegate_name` on `emitter`.
unsubscribe_delegate :: proc{unsubscribe_delegate_api, unsubscribe_delegate_ctx}

// =============================================================================
// V17: Tag-Routed POD Gameplay Event Bus (Live RAM-Swappable Blueprint + Native)
// =============================================================================

emit_event_api :: proc(
	api:      ^Engine_Hot_API,
	tag_name: string,
	sender:   Hot_Entity = {},
	target:   Hot_Entity = {},
	vec:      [4]f32     = {},
	flags:    u32        = 0,
) -> Hot_Gameplay_Tag {
	if api == nil || api.emit_gameplay_event == nil || tag_name == "" do return 0
	buf: [128]byte
	return api.emit_gameplay_event(_to_cstr(tag_name, buf[:], api), sender, target, vec, flags)
}
emit_event_ctx :: proc(
	tag_name: string,
	sender:   Hot_Entity = {},
	target:   Hot_Entity = {},
	vec:      [4]f32     = {},
	flags:    u32        = 0,
) -> Hot_Gameplay_Tag {
	return emit_event_api(current_api(), tag_name, sender, target, vec, flags)
}
// Emits a zero-alloc POD `Hot_Gameplay_Event` onto the double-buffered event bus with a hierarchical tag (e.g. `"Combat.Damage"`).
// Pass `target = {}` to broadcast to all matching listeners, or a specific entity for targeted delivery.
emit_event :: proc{emit_event_api, emit_event_ctx}

poll_events_api :: proc(
	api:           ^Engine_Hot_API,
	tag_prefix:    string,
	target_filter: Hot_Entity,
	out:           []Hot_Gameplay_Event,
) -> int {
	if api == nil || api.poll_gameplay_events == nil || len(out) == 0 do return 0
	buf: [128]byte
	tc := tag_prefix != "" ? _to_cstr(tag_prefix, buf[:], api) : cstring("")
	return int(api.poll_gameplay_events(tc, target_filter, raw_data(out), i32(len(out))))
}
poll_events_ctx :: proc(tag_prefix: string, target_filter: Hot_Entity, out: []Hot_Gameplay_Event) -> int {
	return poll_events_api(current_api(), tag_prefix, target_filter, out)
}
// Linearly polls front-buffer `Hot_Gameplay_Event` records matching hierarchical `tag_prefix` and optional `target_filter` into caller-owned `out`.
poll_events :: proc{poll_events_api, poll_events_ctx}

bind_on_event_api :: proc(api: ^Engine_Hot_API, listener: Hot_Entity, tag_prefix: string, target_proc: string) {
	if api == nil || api.bind_on_gameplay_event == nil || target_proc == "" do return
	t_buf, p_buf: [128]byte
	tc := tag_prefix != "" ? _to_cstr(tag_prefix, t_buf[:], api) : cstring("")
	api.bind_on_gameplay_event(listener, tc, _to_cstr(target_proc, p_buf[:], api))
}
bind_on_event_ctx :: proc(listener: Hot_Entity, tag_prefix: string, target_proc: string) {
	bind_on_event_api(current_api(), listener, tag_prefix, target_proc)
}
// Subscribes `listener` entity to gameplay events matching hierarchical `tag_prefix` (empty = all events) by handler proc name (hot-swap & SHM-relaunch safe).
bind_on_event :: proc{bind_on_event_api, bind_on_event_ctx}

unbind_on_event_api :: proc(api: ^Engine_Hot_API, listener: Hot_Entity, tag_prefix: string = "") {
	if api == nil || api.unbind_on_gameplay_event == nil do return
	t_buf: [128]byte
	tc := tag_prefix != "" ? _to_cstr(tag_prefix, t_buf[:], api) : cstring("")
	api.unbind_on_gameplay_event(listener, tc)
}
unbind_on_event_ctx :: proc(listener: Hot_Entity, tag_prefix: string = "") {
	unbind_on_event_api(current_api(), listener, tag_prefix)
}
// Unsubscribes `listener` from `tag_prefix` (or all gameplay event subscriptions when `tag_prefix == ""`).
unbind_on_event :: proc{unbind_on_event_api, unbind_on_event_ctx}

// (Debug draw wrappers live in `haati:engine/dbg`; physics tracing lives in `haati:engine/phys`.)

// =============================================================================
// V19: Open-Ended Surface Tags, Delayed Gameplay Events, Surface VFX & Water Ripples
// =============================================================================

get_surface_tag_api :: #force_inline proc "c" (api: ^Engine_Hot_API, entity: Hot_Entity) -> Hot_Gameplay_Tag {
	if api == nil || api.get_surface_tag == nil do return 0
	return api.get_surface_tag(entity)
}
get_surface_tag_ctx :: #force_inline proc(entity: Hot_Entity) -> Hot_Gameplay_Tag {
	return get_surface_tag_api(current_api(), entity)
}
// Resolves an entity's open-ended physical surface Gameplay Tag (Material, CSGVolume, or Surface.* tag).
get_surface_tag :: proc{get_surface_tag_api, get_surface_tag_ctx}

tag_make_api :: #force_inline proc "c" (api: ^Engine_Hot_API, tag_name: string) -> Hot_Gameplay_Tag {
	if api == nil || api.tag_make == nil || len(tag_name) == 0 do return 0
	buf: [128]byte
	return api.tag_make(_copy_cstr_buf(buf[:], tag_name))
}
tag_make_ctx :: #force_inline proc(tag_name: string) -> Hot_Gameplay_Tag {
	return tag_make_api(current_api(), tag_name)
}
// Interns a hierarchical Gameplay Tag name (e.g. `"VFX.Fire"`, `"Surface.Wood"`) into a 4-byte handle.
tag_make :: proc{tag_make_api, tag_make_ctx}

tag_matches_api :: #force_inline proc "c" (api: ^Engine_Hot_API, tag: Hot_Gameplay_Tag, prefix_name: string) -> bool {
	if api == nil || api.tag_matches == nil || tag == 0 || len(prefix_name) == 0 do return false
	buf: [128]byte
	return api.tag_matches(tag, _copy_cstr_buf(buf[:], prefix_name))
}
tag_matches_ctx :: #force_inline proc(tag: Hot_Gameplay_Tag, prefix_name: string) -> bool {
	return tag_matches_api(current_api(), tag, prefix_name)
}
// Returns true if `tag` equals or is a hierarchical child of `prefix_name` (e.g. `"Surface.Wood.Dry"` matches `"Surface.Wood"`).
tag_matches :: proc{tag_matches_api, tag_matches_ctx}

emit_event_delayed_api :: #force_inline proc "c" (
	api:       ^Engine_Hot_API,
	tag_name:  string,
	sender:    Hot_Entity = {},
	target:    Hot_Entity = {},
	vec:       [4]f32     = {},
	flags:     u32        = 0,
	delay_sec: f32        = 0,
) -> Hot_Gameplay_Tag {
	if api == nil || api.emit_gameplay_event_delayed == nil || len(tag_name) == 0 do return 0
	buf: [128]byte
	return api.emit_gameplay_event_delayed(_copy_cstr_buf(buf[:], tag_name), sender, target, vec, flags, delay_sec)
}
emit_event_delayed_ctx :: #force_inline proc(
	tag_name:  string,
	sender:    Hot_Entity = {},
	target:    Hot_Entity = {},
	vec:       [4]f32     = {},
	flags:     u32        = 0,
	delay_sec: f32        = 0,
) -> Hot_Gameplay_Tag {
	return emit_event_delayed_api(current_api(), tag_name, sender, target, vec, flags, delay_sec)
}
// Emits a tag-routed `Hot_Gameplay_Event` after `delay_sec` seconds (0 = immediate).
emit_event_delayed :: proc{emit_event_delayed_api, emit_event_delayed_ctx}

// (VFX surface/water wrappers live in `haati:engine/vfx`; CSG Mesh Stamp wrappers live in `haati:engine/csg`.)

// =============================================================================
// V21: Safe Script-Facing Async Compute & Generic Raw-Byte File I/O (`hot.async_*`)
// =============================================================================

async_for_api :: #force_inline proc "c" (
	api:         ^Engine_Hot_API,
	count:       i32,
	batch_size:  i32,
	user_data:   rawptr,
	worker_proc: Hot_Async_Range_Fn,
) {
	if api != nil && api.async_for != nil {
		api.async_for(count, batch_size, user_data, worker_proc)
	}
}
async_for_ctx :: #force_inline proc(
	count:       i32,
	batch_size:  i32,
	user_data:   rawptr,
	worker_proc: Hot_Async_Range_Fn,
) {
	async_for_api(current_api(), count, batch_size, user_data, worker_proc)
}
// Runs `worker_proc(start_idx, end_idx, user_data)` across IronLane worker threads (fork/join, POD-safe).
async_for :: proc{async_for_api, async_for_ctx}

async_dispatch_api :: #force_inline proc "c" (
	api:            ^Engine_Hot_API,
	self:           Hot_Entity,
	user_data:      rawptr,
	worker_proc:    Hot_Async_Work_Fn,
	done_event_tag: string = "",
) {
	if api == nil || api.async_dispatch == nil || worker_proc == nil do return
	buf: [128]byte
	api.async_dispatch(self, user_data, worker_proc, _copy_cstr_buf(buf[:], done_event_tag))
}
async_dispatch_ctx :: #force_inline proc(
	self:           Hot_Entity,
	user_data:      rawptr,
	worker_proc:    Hot_Async_Work_Fn,
	done_event_tag: string = "",
) {
	async_dispatch_api(current_api(), self, user_data, worker_proc, done_event_tag)
}
// Dispatches `worker_proc(user_data)` to IronLane `.Background` and emits `done_event_tag` on main thread when done.
async_dispatch :: proc{async_dispatch_api, async_dispatch_ctx}

async_read_file_api :: #force_inline proc "c" (api: ^Engine_Hot_API, path: string) -> Hot_Async_Read_Handle {
	if api == nil || api.async_read_file == nil || len(path) == 0 do return 0
	buf: [512]byte
	if len(path) >= len(buf) do return 0
	return api.async_read_file(_copy_cstr_buf(buf[:], path))
}
async_read_file_ctx :: #force_inline proc(path: string) -> Hot_Async_Read_Handle {
	return async_read_file_api(current_api(), path)
}
// Starts a non-blocking raw-byte VFS read for ANY file type; poll with `hot.async_poll_read` and free with `hot.async_free_read`.
async_read_file :: proc{async_read_file_api, async_read_file_ctx}

async_poll_read_api :: #force_inline proc "c" (api: ^Engine_Hot_API, handle: Hot_Async_Read_Handle) -> (bytes: []u8, done: bool, ok: bool) {
	if api == nil || api.async_poll_read == nil || handle == 0 do return nil, true, false
	ptr: rawptr
	n: i32
	is_done: bool
	res_ok := api.async_poll_read(handle, &ptr, &n, &is_done)
	if !is_done do return nil, false, false
	if !res_ok do return nil, true, false
	if ptr != nil && n > 0 {
		return (cast([^]u8)ptr)[:n], true, true
	}
	return nil, true, true
}
async_poll_read_ctx :: #force_inline proc(handle: Hot_Async_Read_Handle) -> (bytes: []u8, done: bool, ok: bool) {
	return async_poll_read_api(current_api(), handle)
}
// Polls a handle from `hot.async_read_file`; returns raw `[]u8` bytes (valid until `hot.async_free_read`).
async_poll_read :: proc{async_poll_read_api, async_poll_read_ctx}

async_free_read_api :: #force_inline proc "c" (api: ^Engine_Hot_API, handle: Hot_Async_Read_Handle) {
	if api != nil && api.async_free_read != nil && handle != 0 {
		api.async_free_read(handle)
	}
}
async_free_read_ctx :: #force_inline proc(handle: Hot_Async_Read_Handle) {
	async_free_read_api(current_api(), handle)
}
// Releases a completed or pending `Hot_Async_Read_Handle` and frees its raw byte buffer.
async_free_read :: proc{async_free_read_api, async_free_read_ctx}

async_write_file_api :: #force_inline proc "c" (api: ^Engine_Hot_API, path: string, data: []u8) -> bool {
	if api == nil || api.async_write_file == nil || len(path) == 0 do return false
	buf: [512]byte
	if len(path) >= len(buf) || len(data) > int(max(i32)) do return false
	return api.async_write_file(_copy_cstr_buf(buf[:], path), raw_data(data), i32(len(data)))
}
async_write_file_ctx :: #force_inline proc(path: string, data: []u8) -> bool {
	return async_write_file_api(current_api(), path, data)
}
// Enqueues a coalescing atomic background file write for any raw `[]u8` byte slice.
async_write_file :: proc{async_write_file_api, async_write_file_ctx}

// =============================================================================
// V23: Synchronous Input Polling, Runtime Key Remapping & Generic RTTI Components
// =============================================================================

is_action_down_api :: #force_inline proc "c" (api: ^Engine_Hot_API, action_name: cstring) -> bool {
	if api == nil || api.input_is_action_down == nil do return false
	return api.input_is_action_down(action_name)
}
is_action_down_ctx :: proc(action_name: string) -> bool {
	api := current_api()
	buf: [128]byte
	return is_action_down_api(api, _to_cstr(action_name, buf[:], api))
}
// Synchronously checks whether project input action `action_name` is currently held down.
is_action_down :: proc{is_action_down_api, is_action_down_ctx}

is_action_pressed_api :: #force_inline proc "c" (api: ^Engine_Hot_API, action_name: cstring) -> bool {
	if api == nil || api.input_is_action_pressed == nil do return false
	return api.input_is_action_pressed(action_name)
}
is_action_pressed_ctx :: proc(action_name: string) -> bool {
	api := current_api()
	buf: [128]byte
	return is_action_pressed_api(api, _to_cstr(action_name, buf[:], api))
}
// Synchronously checks whether project input action `action_name` was pressed on this tick.
is_action_pressed :: proc{is_action_pressed_api, is_action_pressed_ctx}

is_action_released_api :: #force_inline proc "c" (api: ^Engine_Hot_API, action_name: cstring) -> bool {
	if api == nil || api.input_is_action_released == nil do return false
	return api.input_is_action_released(action_name)
}
is_action_released_ctx :: proc(action_name: string) -> bool {
	api := current_api()
	buf: [128]byte
	return is_action_released_api(api, _to_cstr(action_name, buf[:], api))
}
// Synchronously checks whether project input action `action_name` was released on this tick.
is_action_released :: proc{is_action_released_api, is_action_released_ctx}

get_move_input_api :: #force_inline proc "c" (api: ^Engine_Hot_API) -> [2]f32 {
	if api == nil || api.input_get_move_vector == nil do return {}
	return api.input_get_move_vector()
}
get_move_input_ctx :: #force_inline proc() -> [2]f32 {
	return get_move_input_api(current_api())
}
// Synchronously reads the composite 2D Movement vector (WASD / Left Stick, `[-1..1]`).
get_move_input :: proc{get_move_input_api, get_move_input_ctx}

get_look_input_api :: #force_inline proc "c" (api: ^Engine_Hot_API) -> [2]f32 {
	if api == nil || api.input_get_look_vector == nil do return {}
	return api.input_get_look_vector()
}
get_look_input_ctx :: #force_inline proc() -> [2]f32 {
	return get_look_input_api(current_api())
}
// Synchronously reads the 2D Look delta / Right Stick vector for this frame.
get_look_input :: proc{get_look_input_api, get_look_input_ctx}

rebind_action_key_api :: #force_inline proc "c" (api: ^Engine_Hot_API, action_name: cstring, key_code: i32) -> bool {
	if api == nil || api.input_rebind_action_key == nil do return false
	return api.input_rebind_action_key(action_name, key_code)
}
rebind_action_key_ctx :: proc(action_name: string, key_code: i32) -> bool {
	api := current_api()
	buf: [128]byte
	return rebind_action_key_api(api, _to_cstr(action_name, buf[:], api), key_code)
}
// Remaps `action_name`'s primary keyboard key binding at runtime (`key_code` = SDL scancode).
rebind_action_key :: proc{rebind_action_key_api, rebind_action_key_ctx}

// --- Zero-Hardcoding Generic RTTI Component Queries & Field Access ---
// Works on ANY registered built-in or user `@(component)` struct attached to `target` (or `"Transform"`).

has_component_api :: #force_inline proc "c" (api: ^Engine_Hot_API, target: Hot_Entity, comp_name: cstring) -> bool {
	if api == nil || api.comp_has_by_name == nil do return false
	return api.comp_has_by_name(target, comp_name)
}
has_component_ctx :: proc(target: Hot_Entity, comp_name: string) -> bool {
	api := current_api()
	buf: [128]byte
	return has_component_api(api, target, _to_cstr(comp_name, buf[:], api))
}
// Returns `true` if `target` entity has a component of type `comp_name` (any built-in or user `@(component)`).
has_component :: proc{has_component_api, has_component_ctx}

get_comp_f32_api :: proc(api: ^Engine_Hot_API, target: Hot_Entity, comp_name, field_name: string) -> (val: f32, ok: bool) {
	if api == nil || api.comp_get_field_slot == nil do return 0, false
	cb, fb: [128]byte
	s: Hot_Slot
	if !api.comp_get_field_slot(target, _to_cstr(comp_name, cb[:], api), _to_cstr(field_name, fb[:], api), &s) do return 0, false
	return slot_read_f32(&s), true
}
get_comp_f32_ctx :: proc(target: Hot_Entity, comp_name, field_name: string) -> (val: f32, ok: bool) {
	return get_comp_f32_api(current_api(), target, comp_name, field_name)
}
// Reads any `f32`/`f64`/numeric reflected field from ANY component attached to `target` without hardcoding component types.
get_comp_f32 :: proc{get_comp_f32_api, get_comp_f32_ctx}

set_comp_f32_api :: proc(api: ^Engine_Hot_API, target: Hot_Entity, comp_name, field_name: string, val: f32) -> bool {
	if api == nil || api.comp_set_field_slot == nil do return false
	cb, fb: [128]byte
	s := Hot_Slot{pin_type = .Float, val_f32 = val}
	return api.comp_set_field_slot(target, _to_cstr(comp_name, cb[:], api), _to_cstr(field_name, fb[:], api), &s)
}
set_comp_f32_ctx :: proc(target: Hot_Entity, comp_name, field_name: string, val: f32) -> bool {
	return set_comp_f32_api(current_api(), target, comp_name, field_name, val)
}
// Writes a float value to any reflected numeric field on ANY component attached to `target` (zero hardcoding).
set_comp_f32 :: proc{set_comp_f32_api, set_comp_f32_ctx}

get_comp_bool_api :: proc(api: ^Engine_Hot_API, target: Hot_Entity, comp_name, field_name: string) -> (val: bool, ok: bool) {
	if api == nil || api.comp_get_field_slot == nil do return false, false
	cb, fb: [128]byte
	s: Hot_Slot
	if !api.comp_get_field_slot(target, _to_cstr(comp_name, cb[:], api), _to_cstr(field_name, fb[:], api), &s) do return false, false
	return slot_read_bool(&s), true
}
get_comp_bool_ctx :: proc(target: Hot_Entity, comp_name, field_name: string) -> (val: bool, ok: bool) {
	return get_comp_bool_api(current_api(), target, comp_name, field_name)
}
// Reads any `bool` reflected field from ANY component attached to `target` (e.g. `Rigidbody.use_gravity`, `Light.enabled`).
get_comp_bool :: proc{get_comp_bool_api, get_comp_bool_ctx}

set_comp_bool_api :: proc(api: ^Engine_Hot_API, target: Hot_Entity, comp_name, field_name: string, val: bool) -> bool {
	if api == nil || api.comp_set_field_slot == nil do return false
	cb, fb: [128]byte
	s := Hot_Slot{pin_type = .Bool, val_bool = val}
	return api.comp_set_field_slot(target, _to_cstr(comp_name, cb[:], api), _to_cstr(field_name, fb[:], api), &s)
}
set_comp_bool_ctx :: proc(target: Hot_Entity, comp_name, field_name: string, val: bool) -> bool {
	return set_comp_bool_api(current_api(), target, comp_name, field_name, val)
}
// Writes a `bool` value to any reflected field on ANY component attached to `target`.
set_comp_bool :: proc{set_comp_bool_api, set_comp_bool_ctx}

get_comp_int_api :: proc(api: ^Engine_Hot_API, target: Hot_Entity, comp_name, field_name: string) -> (val: i32, ok: bool) {
	if api == nil || api.comp_get_field_slot == nil do return 0, false
	cb, fb: [128]byte
	s: Hot_Slot
	if !api.comp_get_field_slot(target, _to_cstr(comp_name, cb[:], api), _to_cstr(field_name, fb[:], api), &s) do return 0, false
	return slot_read_int(&s), true
}
get_comp_int_ctx :: proc(target: Hot_Entity, comp_name, field_name: string) -> (val: i32, ok: bool) {
	return get_comp_int_api(current_api(), target, comp_name, field_name)
}
// Reads any integer or enum reflected field from ANY component attached to `target`.
get_comp_int :: proc{get_comp_int_api, get_comp_int_ctx}

set_comp_int_api :: proc(api: ^Engine_Hot_API, target: Hot_Entity, comp_name, field_name: string, val: i32) -> bool {
	if api == nil || api.comp_set_field_slot == nil do return false
	cb, fb: [128]byte
	s := Hot_Slot{pin_type = .Int, val_int = val}
	return api.comp_set_field_slot(target, _to_cstr(comp_name, cb[:], api), _to_cstr(field_name, fb[:], api), &s)
}
set_comp_int_ctx :: proc(target: Hot_Entity, comp_name, field_name: string, val: i32) -> bool {
	return set_comp_int_api(current_api(), target, comp_name, field_name, val)
}
// Writes an integer/enum value to any reflected field on ANY component attached to `target`.
set_comp_int :: proc{set_comp_int_api, set_comp_int_ctx}

get_comp_vec3_api :: proc(api: ^Engine_Hot_API, target: Hot_Entity, comp_name, field_name: string) -> (val: [3]f32, ok: bool) {
	if api == nil || api.comp_get_field_slot == nil do return {}, false
	cb, fb: [128]byte
	s: Hot_Slot
	if !api.comp_get_field_slot(target, _to_cstr(comp_name, cb[:], api), _to_cstr(field_name, fb[:], api), &s) do return {}, false
	return slot_read_vec3(&s), true
}
get_comp_vec3_ctx :: proc(target: Hot_Entity, comp_name, field_name: string) -> (val: [3]f32, ok: bool) {
	return get_comp_vec3_api(current_api(), target, comp_name, field_name)
}
// Reads any `[3]f32` (or RGB color) reflected field from ANY component attached to `target`.
get_comp_vec3 :: proc{get_comp_vec3_api, get_comp_vec3_ctx}

set_comp_vec3_api :: proc(api: ^Engine_Hot_API, target: Hot_Entity, comp_name, field_name: string, val: [3]f32) -> bool {
	if api == nil || api.comp_set_field_slot == nil do return false
	cb, fb: [128]byte
	s := Hot_Slot{pin_type = .Vec3, val_vec3 = val}
	return api.comp_set_field_slot(target, _to_cstr(comp_name, cb[:], api), _to_cstr(field_name, fb[:], api), &s)
}
set_comp_vec3_ctx :: proc(target: Hot_Entity, comp_name, field_name: string, val: [3]f32) -> bool {
	return set_comp_vec3_api(current_api(), target, comp_name, field_name, val)
}
// Writes a `[3]f32` value to any reflected vector/color field on ANY component attached to `target`.
set_comp_vec3 :: proc{set_comp_vec3_api, set_comp_vec3_ctx}

get_comp_vec4_api :: proc(api: ^Engine_Hot_API, target: Hot_Entity, comp_name, field_name: string) -> (val: [4]f32, ok: bool) {
	if api == nil || api.comp_get_field_slot == nil do return {}, false
	cb, fb: [128]byte
	s: Hot_Slot
	if !api.comp_get_field_slot(target, _to_cstr(comp_name, cb[:], api), _to_cstr(field_name, fb[:], api), &s) do return {}, false
	return slot_read_vec4(&s), true
}
get_comp_vec4_ctx :: proc(target: Hot_Entity, comp_name, field_name: string) -> (val: [4]f32, ok: bool) {
	return get_comp_vec4_api(current_api(), target, comp_name, field_name)
}
// Reads any `[4]f32` / RGBA color / quaternion reflected field from ANY component attached to `target`.
get_comp_vec4 :: proc{get_comp_vec4_api, get_comp_vec4_ctx}

set_comp_vec4_api :: proc(api: ^Engine_Hot_API, target: Hot_Entity, comp_name, field_name: string, val: [4]f32) -> bool {
	if api == nil || api.comp_set_field_slot == nil do return false
	cb, fb: [128]byte
	s := Hot_Slot{pin_type = .Vec4, val_vec4 = val}
	return api.comp_set_field_slot(target, _to_cstr(comp_name, cb[:], api), _to_cstr(field_name, fb[:], api), &s)
}
set_comp_vec4_ctx :: proc(target: Hot_Entity, comp_name, field_name: string, val: [4]f32) -> bool {
	return set_comp_vec4_api(current_api(), target, comp_name, field_name, val)
}
// Writes a `[4]f32` / RGBA color / quaternion value to any reflected field on ANY component attached to `target`.
set_comp_vec4 :: proc{set_comp_vec4_api, set_comp_vec4_ctx}

get_comp_string_api :: proc(api: ^Engine_Hot_API, target: Hot_Entity, comp_name, field_name: string) -> (val: string, ok: bool) {
	if api == nil || api.comp_get_field_slot == nil do return "", false
	cb, fb: [128]byte
	s: Hot_Slot
	if !api.comp_get_field_slot(target, _to_cstr(comp_name, cb[:], api), _to_cstr(field_name, fb[:], api), &s) do return "", false
	return slot_read_string_temp(api, &s), true
}
get_comp_string_ctx :: proc(target: Hot_Entity, comp_name, field_name: string) -> (val: string, ok: bool) {
	return get_comp_string_api(current_api(), target, comp_name, field_name)
}
// Reads any `string` reflected field from ANY component attached to `target`.
get_comp_string :: proc{get_comp_string_api, get_comp_string_ctx}

set_comp_string_api :: proc(api: ^Engine_Hot_API, target: Hot_Entity, comp_name, field_name, val: string) -> bool {
	if api == nil || api.comp_set_field_slot == nil do return false
	cb, fb: [128]byte
	s: Hot_Slot
	slot_write_string(&s, val)
	return api.comp_set_field_slot(target, _to_cstr(comp_name, cb[:], api), _to_cstr(field_name, fb[:], api), &s)
}
set_comp_string_ctx :: proc(target: Hot_Entity, comp_name, field_name, val: string) -> bool {
	return set_comp_string_api(current_api(), target, comp_name, field_name, val)
}
// Writes a `string` value to any reflected string field on ANY component attached to `target`.
set_comp_string :: proc{set_comp_string_api, set_comp_string_ctx}
