package hot_api

// =============================================================================
// MOONHUG TYPEID-SAFE C-ABI HOT CARTRIDGE INTERFACE (`Engine_Hot_API`)
// =============================================================================
// Zero-dependency leaf package shared between `MoonHug.exe` / standalone `app.exe`
// and hot-reloaded `builds/hot_cartridge_<N>.dll` cartridges.
//
// CRITICAL INVARIANT (docs/Plugins.md):
// Odin generates an independent RTTI `_type_table` per DLL, so `typeid` and `any`
// MUST NEVER cross this boundary. Everything here uses plain C-ABI value structs,
// explicit typed pointers (`^f32`, `^[3]f32`, `rawptr` resolved by 16-byte `Type_GUID`),
// and `proc "c"` function pointers owned by the host executable.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"

ENGINE_HOT_API_VERSION :: u32(5)
HOT_MAX_ARGS           :: 16
HOT_MAX_STRUCT_BYTES   :: 64
HOT_MAX_SCHEMA_FIELDS  :: 64
HOT_FIELD_DEFAULT_MAX  :: 16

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

// Input action / debug key trigger edge for `Bind Input Action` & `Bind Debug Key`.
Hot_Trigger_Edge :: enum u8 {
	Pressed  = 0,
	Released = 1,
	Both     = 2,
}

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
// Note: `val_cstr` stays outside the `#raw_union` because `slot_write_string` stores short text in
// `val_bytes` AND sets `val_cstr = cstring(&val_bytes[0])` simultaneously.
Hot_Slot :: struct {
	pin_type:     Hot_Pin_Type,
	pass_mode:    Hot_Pass_Mode,
	val_byte_len: u8,
	_pad0:        u8,
	slice_len:    i32,                      // Element count when slot carries a zero-copy `[]T` or `[dynamic]T` view
	slice_cap:    i32,                      // Capacity (`< 0` for read/write slice views)
	str_len:      i32,                      // Byte length of `str_ptr` (`string` / `cstring`)
	byte_size:    u32,                      // Struct / pointed-to payload size in bytes (`Struct_Val` / `Raw_Ptr`)
	_pad1:        u32,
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
	hit:      bool,
	channel:  u8,
	_pad:     [2]u8,
	entity:   Hot_Entity,
	position: [3]f32,
	normal:   [3]f32,
	distance: f32,
	fraction: f32,
}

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
	print_debug: proc "c" (msg: cstring, to_screen: bool, to_log: bool, duration: f32, color: [4]f32, key_id: u64),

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
	ai_find_path_move:     proc "c" (self: Hot_Entity, goal_pos: [3]f32) -> bool,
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
	print_world_3d:        proc "c" (msg: cstring, world_pos: [3]f32, to_screen: bool, to_log: bool, duration: f32, color: [4]f32, font_scale: f32, key_id: u64),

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

	// V12: Atomic Transform Euler/Axes + CharacterController3D Building Blocks
	get_local_euler:     proc "c" (self: Hot_Entity) -> [3]f32,
	set_local_euler:     proc "c" (self: Hot_Entity, euler_deg: [3]f32),
	character_move:      proc "c" (target: Hot_Entity, horizontal_vel: [3]f32),
	character_jump:      proc "c" (target: Hot_Entity, jump_speed: f32) -> bool,
	character_get_state: proc "c" (target: Hot_Entity, out_vel: ^[3]f32, out_ground_normal: ^[3]f32) -> bool,

	// V13: GPU-Only AAA SDF Particle Engine
	vfx_emit_burst:    proc "c" (target: Hot_Entity, count: i32, pos_override: [3]f32, has_pos_override: bool),
	vfx_set_rate:      proc "c" (target: Hot_Entity, spawn_rate: f32),
	vfx_set_color:     proc "c" (target: Hot_Entity, color_start: [4]f32, color_end: [4]f32),
	vfx_set_attractor: proc "c" (target: Hot_Entity, attractor_pos: [3]f32, strength: f32),
	vfx_set_wind:      proc "c" (wind: [3]f32),
	vfx_bind_contact:  proc "c" (target: Hot_Entity, proc_name: cstring),
}

// Canonical C-ABI entry signature for every hot-swappable procedure & transpiled `.mhgraph`.
Hot_Proc_Fn :: #type proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, dt: f32, frame: ^Hot_Call_Frame)

// Exported query proc inside `builds/hot_cartridge_<N>.dll`.
Hot_Cartridge_Query_Fn :: #type proc "c" (index: i32, out_name: ^cstring, out_fn: ^Hot_Proc_Fn) -> bool

// Optional exported query inside V2 micro-unit partial cartridges (`mh_hot_cartridge_partial() -> true`).
Hot_Cartridge_Partial_Fn :: #type proc "c" () -> bool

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

// Slot readers/writers used by transpiled `.mhgraph` / `.bodin` wrappers to unpack `● Copy` vs `◆ ^Ref` pins cleanly.
slot_read_f32 :: #force_inline proc "c" (s: ^Hot_Slot) -> f32 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return (cast(^f32)s.ref_ptr)^
	}
	#partial switch s.pin_type {
	case .F64:              return f32(s.val_f64)
	case .Int:              return f32(s.val_int)
	case .Int64:            return f32(s.val_i64)
	case .U8, .Enum_U8, .BitSet_U8: return f32(s.val_u8)
	case .I8:               return f32(s.val_i8)
	case .U16:              return f32(s.val_u16)
	case .I16:              return f32(s.val_i16)
	case .U32:              return f32(s.val_u32)
	case .U64:              return f32(s.val_u64)
	case .Bool:             return s.val_bool ? 1.0 : 0.0
	}
	return s.val_f32
}

slot_ref_f32 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^f32 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return cast(^f32)s.ref_ptr
	}
	return &s.val_f32
}

slot_read_f64 :: #force_inline proc "c" (s: ^Hot_Slot) -> f64 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return (cast(^f64)s.ref_ptr)^
	}
	#partial switch s.pin_type {
	case .F64:              return s.val_f64
	case .Float:            return f64(s.val_f32)
	case .Int:              return f64(s.val_int)
	case .Int64:            return f64(s.val_i64)
	case .U8, .Enum_U8, .BitSet_U8: return f64(s.val_u8)
	case .I8:               return f64(s.val_i8)
	case .U16:              return f64(s.val_u16)
	case .I16:              return f64(s.val_i16)
	case .U32:              return f64(s.val_u32)
	case .U64:              return f64(s.val_u64)
	case .Bool:             return s.val_bool ? 1.0 : 0.0
	}
	return s.val_f64
}

slot_ref_f64 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^f64 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return cast(^f64)s.ref_ptr
	}
	return &s.val_f64
}

slot_read_vec3 :: #force_inline proc "c" (s: ^Hot_Slot) -> [3]f32 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return (cast(^[3]f32)s.ref_ptr)^
	}
	if s.pin_type == .Vec2 do return {s.val_vec2.x, s.val_vec2.y, 0}
	if s.pin_type == .Vec4 do return {s.val_vec4.x, s.val_vec4.y, s.val_vec4.z}
	return s.val_vec3
}

slot_ref_vec3 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^[3]f32 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return cast(^[3]f32)s.ref_ptr
	}
	return &s.val_vec3
}

slot_read_bool :: #force_inline proc "c" (s: ^Hot_Slot) -> bool {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return (cast(^bool)s.ref_ptr)^
	}
	#partial switch s.pin_type {
	case .Float:                    return s.val_f32 != 0.0
	case .F64:                      return s.val_f64 != 0.0
	case .Int:                      return s.val_int != 0
	case .Int64:                    return s.val_i64 != 0
	case .U8, .Enum_U8, .BitSet_U8: return s.val_u8 != 0
	case .I8:                       return s.val_i8 != 0
	case .U16:                      return s.val_u16 != 0
	case .I16:                      return s.val_i16 != 0
	case .U32:                      return s.val_u32 != 0
	case .U64:                      return s.val_u64 != 0
	}
	return s.val_bool
}

slot_ref_bool :: #force_inline proc "c" (s: ^Hot_Slot) -> ^bool {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return cast(^bool)s.ref_ptr
	}
	return &s.val_bool
}

slot_read_int :: #force_inline proc "c" (s: ^Hot_Slot) -> i32 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return (cast(^i32)s.ref_ptr)^
	}
	#partial switch s.pin_type {
	case .U8, .Enum_U8, .BitSet_U8: return i32(s.val_u8)
	case .I8:               return i32(s.val_i8)
	case .U16:              return i32(s.val_u16)
	case .I16:              return i32(s.val_i16)
	case .U32:              return i32(s.val_u32)
	case .Int64:            return i32(s.val_i64)
	case .U64:              return i32(s.val_u64)
	case .Float:            return i32(s.val_f32)
	case .F64:              return i32(s.val_f64)
	case .Bool:             return s.val_bool ? 1 : 0
	}
	return s.val_int
}

slot_ref_int :: #force_inline proc "c" (s: ^Hot_Slot) -> ^i32 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return cast(^i32)s.ref_ptr
	}
	return &s.val_int
}

slot_read_i32 :: slot_read_int
slot_ref_i32  :: slot_ref_int

slot_read_u8 :: #force_inline proc "c" (s: ^Hot_Slot) -> u8 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return (cast(^u8)s.ref_ptr)^
	}
	#partial switch s.pin_type {
	case .U8, .Enum_U8, .BitSet_U8: return s.val_u8
	case .I8:   return u8(clamp(i32(s.val_i8), 0, 255))
	case .U16:  return u8(min(u32(s.val_u16), 255))
	case .I16:  return u8(clamp(i32(s.val_i16), 0, 255))
	case .Int:  return u8(clamp(s.val_int, 0, 255))
	case .U32:  return u8(min(s.val_u32, 255))
	case .Int64:return u8(clamp(s.val_i64, 0, 255))
	case .U64:  return u8(min(s.val_u64, 255))
	case .Float:return u8(clamp(s.val_f32, 0.0, 255.0))
	case .F64:  return u8(clamp(s.val_f64, 0.0, 255.0))
	case .Bool: return s.val_bool ? 1 : 0
	}
	return s.val_u8
}

slot_ref_u8 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^u8 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return cast(^u8)s.ref_ptr
	}
	return &s.val_u8
}

slot_read_i8 :: #force_inline proc "c" (s: ^Hot_Slot) -> i8 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return (cast(^i8)s.ref_ptr)^
	}
	#partial switch s.pin_type {
	case .I8:   return s.val_i8
	case .U8, .Enum_U8, .BitSet_U8: return i8(min(i32(s.val_u8), 127))
	case .Int:  return i8(clamp(s.val_int, -128, 127))
	case .Int64:return i8(clamp(s.val_i64, -128, 127))
	case .Float:return i8(clamp(s.val_f32, -128.0, 127.0))
	case .F64:  return i8(clamp(s.val_f64, -128.0, 127.0))
	}
	return s.val_i8
}

slot_ref_i8 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^i8 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return cast(^i8)s.ref_ptr
	}
	return &s.val_i8
}

slot_read_u16 :: #force_inline proc "c" (s: ^Hot_Slot) -> u16 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return (cast(^u16)s.ref_ptr)^
	}
	#partial switch s.pin_type {
	case .U16:  return s.val_u16
	case .U8, .Enum_U8, .BitSet_U8: return u16(s.val_u8)
	case .Int:  return u16(clamp(s.val_int, 0, 65535))
	case .Int64:return u16(clamp(s.val_i64, 0, 65535))
	case .U32:  return u16(min(s.val_u32, 65535))
	case .U64:  return u16(min(s.val_u64, 65535))
	case .Float:return u16(clamp(s.val_f32, 0.0, 65535.0))
	case .F64:  return u16(clamp(s.val_f64, 0.0, 65535.0))
	}
	return s.val_u16
}

slot_ref_u16 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^u16 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return cast(^u16)s.ref_ptr
	}
	return &s.val_u16
}

slot_read_i16 :: #force_inline proc "c" (s: ^Hot_Slot) -> i16 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return (cast(^i16)s.ref_ptr)^
	}
	#partial switch s.pin_type {
	case .I16:  return s.val_i16
	case .I8:   return i16(s.val_i8)
	case .U8, .Enum_U8, .BitSet_U8: return i16(s.val_u8)
	case .Int:  return i16(clamp(s.val_int, -32768, 32767))
	case .Int64:return i16(clamp(s.val_i64, -32768, 32767))
	case .Float:return i16(clamp(s.val_f32, -32768.0, 32767.0))
	case .F64:  return i16(clamp(s.val_f64, -32768.0, 32767.0))
	}
	return s.val_i16
}

slot_ref_i16 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^i16 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return cast(^i16)s.ref_ptr
	}
	return &s.val_i16
}

slot_read_u32 :: #force_inline proc "c" (s: ^Hot_Slot) -> u32 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return (cast(^u32)s.ref_ptr)^
	}
	#partial switch s.pin_type {
	case .U32:  return s.val_u32
	case .U8, .Enum_U8, .BitSet_U8: return u32(s.val_u8)
	case .U16:  return u32(s.val_u16)
	case .Int:  return u32(max(s.val_int, 0))
	case .Int64:return u32(clamp(s.val_i64, 0, i64(max(u32))))
	case .U64:  return u32(min(s.val_u64, u64(max(u32))))
	case .Float:return u32(max(s.val_f32, 0.0))
	case .F64:  return u32(max(s.val_f64, 0.0))
	}
	return s.val_u32
}

slot_ref_u32 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^u32 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return cast(^u32)s.ref_ptr
	}
	return &s.val_u32
}

slot_read_u64 :: #force_inline proc "c" (s: ^Hot_Slot) -> u64 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return (cast(^u64)s.ref_ptr)^
	}
	#partial switch s.pin_type {
	case .U64:  return s.val_u64
	case .U8, .Enum_U8, .BitSet_U8: return u64(s.val_u8)
	case .U16:  return u64(s.val_u16)
	case .U32:  return u64(s.val_u32)
	case .Int:  return u64(max(s.val_int, 0))
	case .Int64:return u64(max(s.val_i64, 0))
	case .Float:return u64(max(s.val_f32, 0.0))
	case .F64:  return u64(max(s.val_f64, 0.0))
	}
	return s.val_u64
}

slot_ref_u64 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^u64 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return cast(^u64)s.ref_ptr
	}
	return &s.val_u64
}

slot_read_vec2 :: #force_inline proc "c" (s: ^Hot_Slot) -> [2]f32 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return (cast(^[2]f32)s.ref_ptr)^
	}
	if s.pin_type == .Vec3 do return {s.val_vec3.x, s.val_vec3.y}
	if s.pin_type == .Vec4 do return {s.val_vec4.x, s.val_vec4.y}
	return s.val_vec2
}

slot_ref_vec2 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^[2]f32 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return cast(^[2]f32)s.ref_ptr
	}
	return &s.val_vec2
}

slot_read_delegate :: #force_inline proc "c" (s: ^Hot_Slot) -> Hot_Delegate {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return (cast(^Hot_Delegate)s.ref_ptr)^
	}
	return s.val_delegate
}

slot_read_vec4 :: #force_inline proc "c" (s: ^Hot_Slot) -> [4]f32 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return (cast(^[4]f32)s.ref_ptr)^
	}
	if s.pin_type == .Vec3 do return {s.val_vec3.x, s.val_vec3.y, s.val_vec3.z, 1.0}
	if s.pin_type == .Vec2 do return {s.val_vec2.x, s.val_vec2.y, 0.0, 1.0}
	return s.val_vec4
}

slot_ref_vec4 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^[4]f32 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return cast(^[4]f32)s.ref_ptr
	}
	return &s.val_vec4
}

slot_read_i64 :: #force_inline proc "c" (s: ^Hot_Slot) -> i64 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return (cast(^i64)s.ref_ptr)^
	}
	#partial switch s.pin_type {
	case .Int:  return i64(s.val_int)
	case .U8, .Enum_U8, .BitSet_U8: return i64(s.val_u8)
	case .I8:   return i64(s.val_i8)
	case .U16:  return i64(s.val_u16)
	case .I16:  return i64(s.val_i16)
	case .U32:  return i64(s.val_u32)
	case .U64:  return i64(s.val_u64)
	case .Float:return i64(s.val_f32)
	case .F64:  return i64(s.val_f64)
	case .Bool: return s.val_bool ? 1 : 0
	}
	return s.val_i64
}

slot_ref_i64 :: #force_inline proc "c" (s: ^Hot_Slot) -> ^i64 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return cast(^i64)s.ref_ptr
	}
	return &s.val_i64
}

slot_read_quat :: #force_inline proc "c" (s: ^Hot_Slot) -> [4]f32 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return (cast(^[4]f32)s.ref_ptr)^
	}
	return s.val_quat
}

slot_ref_quat :: #force_inline proc "c" (s: ^Hot_Slot) -> ^[4]f32 {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return cast(^[4]f32)s.ref_ptr
	}
	return &s.val_quat
}

slot_read_entity :: #force_inline proc "c" (s: ^Hot_Slot) -> Hot_Entity {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return (cast(^Hot_Entity)s.ref_ptr)^
	}
	return s.val_ent
}

slot_ref_entity :: #force_inline proc "c" (s: ^Hot_Slot) -> ^Hot_Entity {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return cast(^Hot_Entity)s.ref_ptr
	}
	return &s.val_ent
}

slot_read_cstr :: #force_inline proc "c" (s: ^Hot_Slot) -> cstring {
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		res := (cast(^cstring)s.ref_ptr)^
		return res != nil ? res : ""
	}
	return s.val_cstr != nil ? s.val_cstr : ""
}

slot_ref_struct_bytes :: #force_inline proc "c" (s: ^Hot_Slot) -> rawptr {
	if s == nil do return nil
	if s.ref_ptr != nil && (s.pass_mode == .By_Reference || s.byte_size > HOT_MAX_STRUCT_BYTES) {
		return s.ref_ptr
	}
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
bind_action :: bind_action_ctx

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
unbind_action :: proc{unbind_action_api, unbind_action_ctx}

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
bind_vector :: proc{bind_vector_api, bind_vector_ctx}

unbind_vector_api :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, is_look: bool) {
	if api != nil && api.unbind_input_vector != nil {
		api.unbind_input_vector(self, is_look)
	}
}
unbind_vector_ctx :: #force_inline proc(self: Hot_Entity, is_look: bool) {
	unbind_vector_api(current_api(), self, is_look)
}
unbind_vector :: proc{unbind_vector_api, unbind_vector_ctx}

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
bind_debug_key :: bind_debug_key_ctx

unbind_debug_key_api :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, key_code: i32) {
	if api != nil && api.unbind_debug_key != nil {
		api.unbind_debug_key(self, key_code)
	}
}
unbind_debug_key_ctx :: #force_inline proc(self: Hot_Entity, key_code: i32) {
	unbind_debug_key_api(current_api(), self, key_code)
}
unbind_debug_key :: proc{unbind_debug_key_api, unbind_debug_key_ctx}

unbind_all_api :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity) {
	if api != nil && api.unbind_all_inputs != nil {
		api.unbind_all_inputs(self)
	}
}
unbind_all_ctx :: #force_inline proc(self: Hot_Entity) {
	unbind_all_api(current_api(), self)
}
unbind_all :: proc{unbind_all_api, unbind_all_ctx}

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
bind_delegate :: proc{bind_delegate_api, bind_delegate_ctx}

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
unbind_delegate :: proc{unbind_delegate_api, unbind_delegate_ctx}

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
broadcast_delegate :: proc{broadcast_delegate_api, broadcast_delegate_ctx}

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
spawn_prefab :: proc{spawn_prefab_api, spawn_prefab_ctx}

destroy_entity_api :: #force_inline proc "c" (api: ^Engine_Hot_API, target: Hot_Entity) {
	if api != nil && api.destroy_entity != nil {
		api.destroy_entity(target)
	}
}
destroy_entity_ctx :: #force_inline proc(target: Hot_Entity) {
	destroy_entity_api(current_api(), target)
}
destroy_entity :: proc{destroy_entity_api, destroy_entity_ctx}

ai_find_path_move_api :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, goal_pos: [3]f32) -> bool {
	if api == nil || api.ai_find_path_move == nil do return false
	return api.ai_find_path_move(self, goal_pos)
}
ai_find_path_move_ctx :: #force_inline proc(self: Hot_Entity, goal_pos: [3]f32) -> bool {
	return ai_find_path_move_api(current_api(), self, goal_pos)
}
ai_find_path_move :: proc{ai_find_path_move_api, ai_find_path_move_ctx}

ai_check_arrival_api :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, goal_pos: [3]f32, accept_radius: f32) -> bool {
	if api == nil || api.ai_check_arrival == nil do return false
	return api.ai_check_arrival(self, goal_pos, accept_radius)
}
ai_check_arrival_ctx :: #force_inline proc(self: Hot_Entity, goal_pos: [3]f32, accept_radius: f32) -> bool {
	return ai_check_arrival_api(current_api(), self, goal_pos, accept_radius)
}
ai_check_arrival :: proc{ai_check_arrival_api, ai_check_arrival_ctx}

physics_raycast_api :: #force_inline proc "c" (
	api:          ^Engine_Hot_API,
	ignore_self:  Hot_Entity,
	origin:       [3]f32,
	dir:          [3]f32,
	max_dist:     f32,
	channel_mask: u32 = 0,
	out_hit:      ^Hot_Raycast_Hit = nil,
) -> bool {
	if api == nil || api.physics_raycast == nil do return false
	return api.physics_raycast(ignore_self, origin, dir, max_dist, channel_mask, out_hit)
}
physics_raycast_ctx :: #force_inline proc(
	ignore_self:  Hot_Entity,
	origin:       [3]f32,
	dir:          [3]f32,
	max_dist:     f32,
	channel_mask: u32 = 0,
) -> (hit: Hot_Raycast_Hit, ok: bool) {
	ok = physics_raycast_api(current_api(), ignore_self, origin, dir, max_dist, channel_mask, &hit)
	return hit, ok
}
physics_raycast :: proc{physics_raycast_api, physics_raycast_ctx}

physics_overlap_sphere_api :: #force_inline proc "c" (
	api:          ^Engine_Hot_API,
	ignore_self:  Hot_Entity,
	center:       [3]f32,
	radius:       f32,
	channel_mask: u32 = 0,
	out_closest:  ^Hot_Entity = nil,
) -> i32 {
	if api == nil || api.physics_overlap_sphere == nil do return 0
	return api.physics_overlap_sphere(ignore_self, center, radius, channel_mask, out_closest)
}
physics_overlap_sphere_ctx :: #force_inline proc(
	ignore_self:  Hot_Entity,
	center:       [3]f32,
	radius:       f32,
	channel_mask: u32 = 0,
) -> (count: i32, closest: Hot_Entity) {
	count = physics_overlap_sphere_api(current_api(), ignore_self, center, radius, channel_mask, &closest)
	return count, closest
}
physics_overlap_sphere :: proc{physics_overlap_sphere_api, physics_overlap_sphere_ctx}

physics_add_impulse_api :: #force_inline proc "c" (api: ^Engine_Hot_API, target: Hot_Entity, impulse: [3]f32, is_vel_change: bool = false) {
	if api != nil && api.physics_add_impulse != nil {
		api.physics_add_impulse(target, impulse, is_vel_change)
	}
}
physics_add_impulse_ctx :: #force_inline proc(target: Hot_Entity, impulse: [3]f32, is_vel_change: bool = false) {
	physics_add_impulse_api(current_api(), target, impulse, is_vel_change)
}
physics_add_impulse :: proc{physics_add_impulse_api, physics_add_impulse_ctx}

character_move_api :: #force_inline proc "c" (api: ^Engine_Hot_API, target: Hot_Entity, horizontal_vel: [3]f32) {
	if api != nil && api.character_move != nil {
		api.character_move(target, horizontal_vel)
	}
}
character_move_ctx :: #force_inline proc(target: Hot_Entity, horizontal_vel: [3]f32) {
	character_move_api(current_api(), target, horizontal_vel)
}
character_move :: proc{character_move_api, character_move_ctx}

character_jump_api :: #force_inline proc "c" (api: ^Engine_Hot_API, target: Hot_Entity, jump_speed: f32) -> bool {
	if api == nil || api.character_jump == nil do return false
	return api.character_jump(target, jump_speed)
}
character_jump_ctx :: #force_inline proc(target: Hot_Entity, jump_speed: f32) -> bool {
	return character_jump_api(current_api(), target, jump_speed)
}
character_jump :: proc{character_jump_api, character_jump_ctx}

character_get_state_api :: #force_inline proc "c" (api: ^Engine_Hot_API, target: Hot_Entity, out_vel: ^[3]f32, out_ground_normal: ^[3]f32) -> bool {
	if api == nil || api.character_get_state == nil {
		if out_vel != nil do out_vel^ = {}
		if out_ground_normal != nil do out_ground_normal^ = {0, 1, 0}
		return false
	}
	return api.character_get_state(target, out_vel, out_ground_normal)
}
character_get_state_ctx :: #force_inline proc(target: Hot_Entity) -> (is_grounded: bool, velocity: [3]f32, ground_normal: [3]f32) {
	is_grounded = character_get_state_api(current_api(), target, &velocity, &ground_normal)
	return
}
character_get_state :: proc{character_get_state_api, character_get_state_ctx}

audio_play_spatial_3d_api :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, cue_str: cstring, world_pos: [3]f32, volume: f32 = 1.0, pitch: f32 = 1.0) {
	if api != nil && api.audio_play_spatial_3d != nil {
		api.audio_play_spatial_3d(self, cue_str, world_pos, volume, pitch)
	}
}
audio_play_spatial_3d_ctx :: proc(self: Hot_Entity, cue_str: string, world_pos: [3]f32, volume: f32 = 1.0, pitch: f32 = 1.0) {
	api := current_api()
	buf: [260]byte
	audio_play_spatial_3d_api(api, self, _to_cstr(cue_str, buf[:], api), world_pos, volume, pitch)
}
audio_play_spatial_3d :: proc{audio_play_spatial_3d_api, audio_play_spatial_3d_ctx}

audio_set_bus_send_api :: #force_inline proc "c" (api: ^Engine_Hot_API, bus_name: cstring, send_level: f32, lowpass_hz: f32 = 0.0) {
	if api != nil && api.audio_set_bus_send != nil {
		api.audio_set_bus_send(bus_name, send_level, lowpass_hz)
	}
}
audio_set_bus_send_ctx :: proc(bus_name: string, send_level: f32, lowpass_hz: f32 = 0.0) {
	api := current_api()
	buf: [128]byte
	audio_set_bus_send_api(api, _to_cstr(bus_name, buf[:], api), send_level, lowpass_hz)
}
audio_set_bus_send :: proc{audio_set_bus_send_api, audio_set_bus_send_ctx}

vfx_emitter_spawn_api :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, vfx_str: cstring, spawn_rate: f32, burst_count: i32 = 0) {
	if api != nil && api.vfx_emitter_spawn != nil {
		api.vfx_emitter_spawn(self, vfx_str, spawn_rate, burst_count)
	}
}
vfx_emitter_spawn_ctx :: proc(self: Hot_Entity, vfx_str: string, spawn_rate: f32, burst_count: i32 = 0) {
	api := current_api()
	buf: [260]byte
	vfx_emitter_spawn_api(api, self, _to_cstr(vfx_str, buf[:], api), spawn_rate, burst_count)
}
vfx_emitter_spawn :: proc{vfx_emitter_spawn_api, vfx_emitter_spawn_ctx}

anim_set_ik_target_api :: #force_inline proc "c" (api: ^Engine_Hot_API, self: Hot_Entity, effector_name: cstring, world_target: [3]f32, weight: f32 = 1.0) {
	if api != nil && api.anim_set_ik_target != nil {
		api.anim_set_ik_target(self, effector_name, world_target, weight)
	}
}
anim_set_ik_target_ctx :: proc(self: Hot_Entity, effector_name: string, world_target: [3]f32, weight: f32 = 1.0) {
	api := current_api()
	buf: [128]byte
	anim_set_ik_target_api(api, self, _to_cstr(effector_name, buf[:], api), world_target, weight)
}
anim_set_ik_target :: proc{anim_set_ik_target_api, anim_set_ik_target_ctx}

csg_stamp_brush_api :: #force_inline proc "c" (api: ^Engine_Hot_API, world_pos: [3]f32, radius: f32, impulse: f32 = 12.0, cut_mat_str: cstring = "") -> i32 {
	if api == nil || api.csg_stamp_brush == nil do return 0
	return api.csg_stamp_brush(world_pos, radius, impulse, cut_mat_str)
}
csg_stamp_brush_ctx :: proc(world_pos: [3]f32, radius: f32, impulse: f32 = 12.0, cut_mat_str: string = "") -> i32 {
	api := current_api()
	buf: [260]byte
	return csg_stamp_brush_api(api, world_pos, radius, impulse, _to_cstr(cut_mat_str, buf[:], api))
}
csg_stamp_brush :: proc{csg_stamp_brush_api, csg_stamp_brush_ctx}

destruct_stamp :: proc{csg_stamp_brush_api, csg_stamp_brush_ctx}

destruct_bend_api :: #force_inline proc "c" (
	api:               ^Engine_Hot_API,
	world_pos:         [3]f32,
	hit_dir:           [3]f32,
	beam_axis:         [3]f32 = {0, 1, 0},
	radius:            f32 = 1.2,
	angle_rad:         f32 = 0.45,
	auto_fracture_rad: f32 = 1.05,
	out_fractured:     ^bool = nil,
) -> i32 {
	if api == nil || api.destruct_bend == nil {
		if out_fractured != nil do out_fractured^ = false
		return 0
	}
	return api.destruct_bend(world_pos, hit_dir, beam_axis, radius, angle_rad, auto_fracture_rad, out_fractured)
}
destruct_bend_ctx :: proc(
	world_pos:         [3]f32,
	hit_dir:           [3]f32,
	beam_axis:         [3]f32 = {0, 1, 0},
	radius:            f32 = 1.2,
	angle_rad:         f32 = 0.45,
	auto_fracture_rad: f32 = 1.05,
	out_fractured:     ^bool = nil,
) -> i32 {
	return destruct_bend_api(current_api(), world_pos, hit_dir, beam_axis, radius, angle_rad, auto_fracture_rad, out_fractured)
}
destruct_bend :: proc{destruct_bend_api, destruct_bend_ctx}

destruct_dent_api :: #force_inline proc "c" (api: ^Engine_Hot_API, world_pos: [3]f32, normal: [3]f32 = {0, 1, 0}, radius: f32 = 1.2, depth: f32 = 0.35) -> i32 {
	if api == nil || api.destruct_dent == nil do return 0
	return api.destruct_dent(world_pos, normal, radius, depth)
}
destruct_dent_ctx :: proc(world_pos: [3]f32, normal: [3]f32 = {0, 1, 0}, radius: f32 = 1.2, depth: f32 = 0.35) -> i32 {
	return destruct_dent_api(current_api(), world_pos, normal, radius, depth)
}
destruct_dent :: proc{destruct_dent_api, destruct_dent_ctx}

destruct_slice_api :: #force_inline proc "c" (api: ^Engine_Hot_API, world_pos: [3]f32, plane_normal: [3]f32 = {0, 1, 0}, split_gap: f32 = 0.0, cut_mat_str: cstring = "") -> i32 {
	if api == nil || api.destruct_slice == nil do return 0
	return api.destruct_slice(world_pos, plane_normal, split_gap, cut_mat_str)
}
destruct_slice_ctx :: proc(world_pos: [3]f32, plane_normal: [3]f32 = {0, 1, 0}, split_gap: f32 = 0.0, cut_mat_str: string = "") -> i32 {
	api := current_api()
	buf: [260]byte
	return destruct_slice_api(api, world_pos, plane_normal, split_gap, _to_cstr(cut_mat_str, buf[:], api))
}
destruct_slice :: proc{destruct_slice_api, destruct_slice_ctx}

destruct_paint_damage_material_api :: #force_inline proc "c" (api: ^Engine_Hot_API, target: Hot_Entity, mat_str: cstring, strain_threshold: f32 = 0.35) -> bool {
	if api == nil || api.destruct_paint_damage_material == nil do return false
	return api.destruct_paint_damage_material(target, mat_str, strain_threshold)
}
destruct_paint_damage_material_ctx :: proc(target: Hot_Entity, mat_str: string, strain_threshold: f32 = 0.35) -> bool {
	api := current_api()
	buf: [260]byte
	return destruct_paint_damage_material_api(api, target, _to_cstr(mat_str, buf[:], api), strain_threshold)
}
destruct_paint_damage_material :: proc{destruct_paint_damage_material_api, destruct_paint_damage_material_ctx}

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
make_script_context :: proc "c" (api: ^Engine_Hot_API) -> runtime.Context {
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
	s.str_ptr = len(str) > 0 ? raw_data(str) : nil
	s.str_len = i32(len(str))
	if len(str) == 0 {
		s.val_bytes[0] = 0
		s.val_cstr = ""
		return
	}
	n := min(len(str), HOT_MAX_STRUCT_BYTES - 1)
	if n > 0 && raw_data(str) != &s.val_bytes[0] {
		copy(s.val_bytes[:n], str[:n])
	}
	s.val_bytes[n] = 0
	s.val_cstr = cstring(&s.val_bytes[0])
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
			s.str_ptr = raw_data(buf)
			s.str_len = i32(len(str))
			s.val_cstr = cstring(raw_data(buf))
		}
	}
}

slot_write_cstring :: #force_inline proc "contextless" (s: ^Hot_Slot, cs: cstring) {
	if s == nil do return
	s.pin_type = .String
	s.val_cstr = cs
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
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		cs := (cast(^cstring)s.ref_ptr)^
		return cs != nil ? string(cs) : ""
	}
	if s.str_ptr != nil && s.str_len >= 0 {
		return transmute(string)runtime.Raw_String{data = s.str_ptr, len = int(s.str_len)}
	}
	if s.val_cstr != nil {
		return string(s.val_cstr)
	}
	return ""
}

slot_read_tag :: #force_inline proc "c" (s: ^Hot_Slot) -> Hot_Gameplay_Tag {
	if s == nil do return 0
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
		return (cast(^Hot_Gameplay_Tag)s.ref_ptr)^
	}
	return Hot_Gameplay_Tag(s.val_u32)
}

slot_ref_tag :: #force_inline proc "c" (s: ^Hot_Slot) -> ^Hot_Gameplay_Tag {
	if s == nil do return nil
	if s.pass_mode == .By_Reference && s.ref_ptr != nil {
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
	} else when n <= HOT_MAX_STRUCT_BYTES {
		s.ref_ptr = nil
		copy(s.val_bytes[:n], ([^]u8)(val)[:n])
	} else {
		alloc := context.temp_allocator
		if api != nil && api.host_temp_allocator.procedure != nil {
			alloc = api.host_temp_allocator
		}
		if bytes, err := runtime.mem_alloc(n, max(align_of(T), 8), alloc); err == .None && len(bytes) == n {
			copy(bytes, ([^]u8)(val)[:n])
			s.ref_ptr = raw_data(bytes)
		} else {
			s.ref_ptr = nil
		}
	}
}

slot_read_struct :: #force_inline proc "contextless" (s: ^Hot_Slot, $T: typeid, type_name: string = "") -> (val: T, ok: bool) {
	if s == nil do return {}, false
	n :: size_of(T)
	if s.byte_size != 0 && s.byte_size != u32(n) do return {}, false
	expected_tag := type_tag_hash(type_name)
	if expected_tag != 0 && s.type_tag != 0 && s.type_tag != expected_tag do return {}, false
	when n == 0 {
		return {}, true
	} else {
		src := slot_ref_struct_bytes(s)
		if src == nil do return {}, false
		copy(([^]u8)(&val)[:n], ([^]u8)(src)[:n])
		return val, true
	}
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
	if named, is_named := ti.variant.(runtime.Type_Info_Named); is_named {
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
		if named, is_named := ti.variant.(runtime.Type_Info_Named); is_named {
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
_classify_field_type_info :: proc "contextless" (ti_in: ^runtime.Type_Info) -> (pin: Hot_Pin_Type, tag: u64) {
	if ti_in == nil do return .Struct_Val, 0
	ti, named_str := _strip_named_type_info(ti_in)
	if ti == nil do return .Struct_Val, type_tag_hash(named_str)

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
	case runtime.Type_Info_Boolean:
		return .Bool, type_tag_hash("bool")
	case runtime.Type_Info_Integer:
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
	case runtime.Type_Info_Float:
		switch ti.size {
		case 4: return .Float, type_tag_hash("f32")
		case 8: return .F64, type_tag_hash("f64")
		}
	case runtime.Type_Info_Quaternion:
		if ti.size == 16 do return .Quat, type_tag_hash("quat128")
	case runtime.Type_Info_String:
		if v.is_cstring do return .String, type_tag_hash("cstring")
		return .Struct_Val, type_tag_hash("odin_string")
	case runtime.Type_Info_Pointer:
		return .Raw_Ptr, type_tag_hash(named_str != "" ? named_str : "ptr")
	case runtime.Type_Info_Enum:
		if ti.size == 1 do return .Enum_U8, type_tag_hash(named_str != "" ? named_str : "enum_u8")
		if v.base != nil {
			base_pin, _ := _classify_field_type_info(v.base)
			return base_pin, type_tag_hash(named_str != "" ? named_str : "enum")
		}
	case runtime.Type_Info_Bit_Set:
		if ti.size == 1 do return .BitSet_U8, type_tag_hash(named_str != "" ? named_str : "bitset_u8")
	case runtime.Type_Info_Array:
		if v.elem != nil {
			elem_base, _ := _strip_named_type_info(v.elem)
			if elem_base != nil {
				if _, is_f := elem_base.variant.(runtime.Type_Info_Float); is_f && v.elem_size == 4 {
					switch v.count {
					case 2: return .Vec2, type_tag_hash("vec2")
					case 3: return .Vec3, type_tag_hash("vec3")
					case 4: return .Vec4, type_tag_hash("vec4")
					}
				}
			}
		}
	}

	fallback_tag := named_str != "" ? type_tag_hash(named_str) : ((u64(ti.size) * 0x9E3779B97F4A7C15) ~ u64(ti.align))
	return .Struct_Val, fallback_tag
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
_parse_tag_default_bytes :: proc "contextless" (
	tag_str:   string,
	pin:       Hot_Pin_Type,
	byte_size: u32,
	out_bytes: ^[HOT_FIELD_DEFAULT_MAX]u8,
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

	// Parse signed decimal / floating-point literal
	neg := false
	pos := 0
	if s[pos] == '-' {
		neg = true
		pos += 1
	} else if s[pos] == '+' {
		pos += 1
	}
	if pos >= len(s) do return false

	int_acc: u64 = 0
	digits := 0
	for pos < len(s) && s[pos] >= '0' && s[pos] <= '9' {
		int_acc = int_acc * 10 + u64(s[pos] - '0')
		pos += 1
		digits += 1
	}
	frac_acc: f64 = 0.0
	frac_div: f64 = 1.0
	if pos < len(s) && s[pos] == '.' {
		pos += 1
		for pos < len(s) && s[pos] >= '0' && s[pos] <= '9' {
			frac_acc = frac_acc * 10.0 + f64(s[pos] - '0')
			frac_div *= 10.0
			pos += 1
			digits += 1
		}
	}
	if digits == 0 || pos != len(s) do return false

	fval := f64(int_acc) + (frac_acc / frac_div)
	if neg do fval = -fval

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
	case .U8, .Enum_U8, .BitSet_U8:
		if neg do return false
		out_bytes[0] = u8(int_acc)
		return true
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
		if st, is_struct := base_ti.variant.(runtime.Type_Info_Struct); is_struct && st.field_count > 0 {
			total_f := int(st.field_count)
			limit_f := min(total_f, len(out_fields))
			f_names   := st.names[:total_f]
			f_types   := st.types[:total_f]
			f_offsets := st.offsets[:total_f]
			f_tags    := st.tags[:total_f]

			for i := 0; i < limit_f; i += 1 {
				fname := f_names[i]
				fti   := f_types[i]
				foff  := u32(f_offsets[i])
				fsz   := fti != nil ? u32(max(fti.size, 0)) : 0
				fpin, ftag := _classify_field_type_info(fti)
				nhash := type_tag_hash(fname)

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
					fd.has_default = _parse_tag_default_bytes(f_tags[i], fpin, fsz, &fd.default_bytes)
				}
				out_fields[i] = fd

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
	fields:    [HOT_MAX_SCHEMA_FIELDS]Hot_State_Field_Desc
	nbufs:     [HOT_MAX_SCHEMA_FIELDS][64]byte
	sname_buf: [128]byte
	schema, inferred_name := build_state_schema(T, fields[:], nbufs[:], sname_buf[:], default_ptr)
	effective_key := key != "" ? key : inferred_name
	k_buf: [160]byte
	raw := get_migrated_state_blob_api(
		api,
		self,
		_to_cstr(effective_key, k_buf[:], api),
		&schema,
		cartridge_gen,
		&res.was_reset,
		&res.was_migrated,
		&res.gen_advanced,
	)
	if raw != nil && res.was_reset && default_ptr != nil && size_of(T) > 0 {
		(cast(^T)raw)^ = default_ptr^
	}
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

log_info :: proc(msg: string) {
	api := current_api()
	if api == nil || api.log_info == nil do return
	buf: [512]byte
	api.log_info(_to_cstr(msg, buf[:], api))
}

print_api :: #force_inline proc "c" (
	api:       ^Engine_Hot_API,
	msg:       cstring,
	to_screen: bool   = true,
	to_log:    bool   = true,
	duration:  f32    = 3.0,
	color:     [4]f32 = {0.20, 0.86, 1.0, 1.0},
	key_id:    u64    = 0,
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
	to_screen: bool   = true,
	to_log:    bool   = true,
	duration:  f32    = 3.0,
	color:     [4]f32 = {0.20, 0.86, 1.0, 1.0},
	key_id:    u64    = 0,
) {
	api := current_api()
	buf: [512]byte
	print_api(api, _to_cstr(msg, buf[:], api), to_screen, to_log, duration, color, key_id)
}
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
	to_screen:  bool   = true,
	to_log:     bool   = true,
	duration:   f32    = 3.0,
	color:      [4]f32 = {1.0, 0.92, 0.35, 1.0},
	font_scale: f32    = 1.0,
	key_id:     u64    = 0,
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
	to_screen:  bool   = true,
	to_log:     bool   = true,
	duration:   f32    = 3.0,
	color:      [4]f32 = {1.0, 0.92, 0.35, 1.0},
	font_scale: f32    = 1.0,
	key_id:     u64    = 0,
) {
	api := current_api()
	buf: [512]byte
	print_3d_api(api, _to_cstr(msg, buf[:], api), world_pos, to_screen, to_log, duration, color, font_scale, key_id)
}
print_3d :: proc{print_3d_api, print_3d_ctx}

eqs_run_query :: #force_inline proc "c" (api: ^Engine_Hot_API, desc: ^Hot_EQS_Query_Desc) -> u64 {
	if api == nil || api.eqs_run_query == nil || desc == nil do return 0
	return api.eqs_run_query(desc)
}

eqs_get_result :: #force_inline proc "c" (api: ^Engine_Hot_API, query_id: u64, out_res: ^Hot_EQS_Result) -> bool {
	if api == nil || api.eqs_get_result == nil || out_res == nil do return false
	return api.eqs_get_result(query_id, out_res)
}

eqs_result_points :: #force_inline proc "contextless" (r: ^Hot_EQS_Result) -> [][3]f32 {
	if r == nil || r.items_ptr == nil || r.count <= 0 || r.kind != .Point_Vec3 do return nil
	return ([^][3]f32)(r.items_ptr)[:int(r.count)]
}

eqs_result_scores :: #force_inline proc "contextless" (r: ^Hot_EQS_Result) -> []f32 {
	if r == nil || r.scores_ptr == nil || r.count <= 0 do return nil
	return ([^]f32)(r.scores_ptr)[:int(r.count)]
}

eqs_result_cast_slice :: #force_inline proc "contextless" (r: ^Hot_EQS_Result, $T: typeid, type_name: string = "") -> ([]T, bool) {
	if r == nil || r.items_ptr == nil || r.count <= 0 do return nil, false
	if r.elem_size != 0 && r.elem_size != u32(size_of(T)) do return nil, false
	expected_tag := type_tag_hash(type_name)
	if expected_tag != 0 && r.type_tag != 0 && r.type_tag != expected_tag do return nil, false
	return ([^]T)(r.items_ptr)[:int(r.count)], true
}

// =============================================================================
// V13 GPU VFX Procedural API
// =============================================================================

vfx_emit_burst_api :: #force_inline proc "c" (
	api:              ^Engine_Hot_API,
	target:           Hot_Entity,
	count:            i32,
	pos_override:     [3]f32 = {},
	has_pos_override: bool = false,
) {
	if api != nil && api.vfx_emit_burst != nil {
		api.vfx_emit_burst(target, count, pos_override, has_pos_override)
	}
}
vfx_emit_burst_ctx :: #force_inline proc(
	target:           Hot_Entity,
	count:            i32,
	pos_override:     [3]f32 = {},
	has_pos_override: bool = false,
) {
	vfx_emit_burst_api(current_api(), target, count, pos_override, has_pos_override)
}
vfx_emit_burst :: proc{vfx_emit_burst_api, vfx_emit_burst_ctx}

vfx_set_rate_api :: #force_inline proc "c" (api: ^Engine_Hot_API, target: Hot_Entity, spawn_rate: f32) {
	if api != nil && api.vfx_set_rate != nil do api.vfx_set_rate(target, spawn_rate)
}
vfx_set_rate_ctx :: #force_inline proc(target: Hot_Entity, spawn_rate: f32) {
	vfx_set_rate_api(current_api(), target, spawn_rate)
}
vfx_set_rate :: proc{vfx_set_rate_api, vfx_set_rate_ctx}

vfx_set_color_api :: #force_inline proc "c" (api: ^Engine_Hot_API, target: Hot_Entity, color_start, color_end: [4]f32) {
	if api != nil && api.vfx_set_color != nil do api.vfx_set_color(target, color_start, color_end)
}
vfx_set_color_ctx :: #force_inline proc(target: Hot_Entity, color_start, color_end: [4]f32) {
	vfx_set_color_api(current_api(), target, color_start, color_end)
}
vfx_set_color :: proc{vfx_set_color_api, vfx_set_color_ctx}

vfx_set_attractor_api :: #force_inline proc "c" (api: ^Engine_Hot_API, target: Hot_Entity, attractor_pos: [3]f32, strength: f32) {
	if api != nil && api.vfx_set_attractor != nil do api.vfx_set_attractor(target, attractor_pos, strength)
}
vfx_set_attractor_ctx :: #force_inline proc(target: Hot_Entity, attractor_pos: [3]f32, strength: f32) {
	vfx_set_attractor_api(current_api(), target, attractor_pos, strength)
}
vfx_set_attractor :: proc{vfx_set_attractor_api, vfx_set_attractor_ctx}

vfx_set_wind_api :: #force_inline proc "c" (api: ^Engine_Hot_API, wind: [3]f32) {
	if api != nil && api.vfx_set_wind != nil do api.vfx_set_wind(wind)
}
vfx_set_wind_ctx :: #force_inline proc(wind: [3]f32) {
	vfx_set_wind_api(current_api(), wind)
}
vfx_set_wind :: proc{vfx_set_wind_api, vfx_set_wind_ctx}

vfx_bind_contact_api :: #force_inline proc "c" (api: ^Engine_Hot_API, target: Hot_Entity, proc_name: cstring) {
	if api != nil && api.vfx_bind_contact != nil do api.vfx_bind_contact(target, proc_name)
}
vfx_bind_contact_ctx :: proc(target: Hot_Entity, proc_name: string) {
	api := current_api()
	buf: [192]byte
	vfx_bind_contact_api(api, target, _to_cstr(proc_name, buf[:], api))
}
vfx_bind_contact :: proc{vfx_bind_contact_api, vfx_bind_contact_ctx}
