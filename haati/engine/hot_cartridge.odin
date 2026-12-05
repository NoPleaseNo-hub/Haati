package engine

// =============================================================================
// MOONHUG HOT CARTRIDGE HOST RUNTIME (`hot_cartridge_<N>.dll`)
// =============================================================================
// Owns the host-side `Engine_Hot_API` vtable, the static + hot-swapped `@(hot_proc)`
// dispatch table, non-blocking background DLL compilation, and component schema
// hash verification (so `@(component)` field layout changes cleanly trigger Tier-3
// Shared-Memory Relaunch Handoff instead of corrupting live pools).

import "base:runtime"
import "core:dynlib"
import "core:encoding/uuid"
import "core:fmt"
import "core:math/linalg"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"
import "crash_journal"
import "gfx"
import hot "hot_api"
import "log"

HOT_V2_PROBATION_TICKS :: u8(4)

Hot_Reload_Status :: enum u8 {
	Idle              = 0,
	Compiling         = 1,
	Swapped_OK        = 2,
	Compile_Failed    = 3,
	Schema_Changed    = 4, // Struct layout changed -> offer OS Shared-Memory Relaunch Handoff
	Rolled_Back       = 5, // V2 WolfGuard rolled back faulty swap/probation to last known-good proc
}

Hot_Build_Mode :: enum u8 {
	Full_Prebuild  = 0,
	Fast_Cartridge = 1,
	Micro_Unit     = 2, // V2 single dirty `.odin` script micro-cartridge (`mh_hot_cartridge_partial`)
	Sandbox_RAM    = 3,
}

Hot_Script_Param_Kind :: enum u8 {
	State_Self_Dt     = 0, // `proc(st: ^My_State, self: hot.Hot_Entity, dt: f32)`
	Api_State_Self_Dt = 1, // `proc(api: ^hot.Engine_Hot_API, st: ^My_State, self: hot.Hot_Entity, dt: f32)`
	State_Dt          = 2, // `proc(st: ^My_State, dt: f32)`
	State_Self        = 3, // `proc(st: ^My_State, self: hot.Hot_Entity)`
	State_Only        = 4, // `proc(st: ^My_State)`
}

Hot_Script_Decl :: struct {
	proc_name:                string,
	state_type:               string,
	pkg_alias:                string,
	param_kind:               Hot_Script_Param_Kind,
	reload_proc:              string,
	reload_has_migrated_flag: bool,
}

Hot_Cartridge_V2_Stats :: struct {
	last_build_mode:    Hot_Build_Mode,
	migrated_blobs:     int,
	preflight_checked:  int,
	preflight_rejected: int,
	rollback_count:     int,
	dirty_unit_name:    string,
}

Hot_Proc_Entry :: struct {
	name:            string,
	static_fn:       hot.Hot_Proc_Fn,
	active_fn:       hot.Hot_Proc_Fn,
	prev_good_fn:    hot.Hot_Proc_Fn,
	hot_gen:         int, // 0 = static binary proc, >= 1 = hot-swapped cartridge generation
	prev_good_gen:   int,
	source_file:     string,
	probation_ticks: u8,
	faulted:         bool,
	rolled_back:     bool,
}

Hot_Sandbox_Fault_Report :: struct {
	has_fault: bool,
	proc_name: string,
	reason:    string,
	file:      string,
	line:      i32,
	entity:    Transform_Handle,
	code:      u32,
}

Sandbox_File_Override :: struct {
	rel_hot_name: string, // Filename inside `hot_scripts/` (e.g. `my_script_mhgraph_generated.odin`)
	content:      string,
}

// Optional callback invoked immediately before swapping a newly compiled DLL into memory
// (e.g. editor synchronous Wolf Guard Vault flush before F7 hot-swap).
g_hot_cartridge_pre_load_hook: proc()

@(private = "file")
_Loaded_Cartridge_Lib :: struct {
	lib:      dynlib.Library,
	gen:      int,
	dll_path: string,
}

@(private = "file")
_Hot_Registry :: struct {
	initialized:             bool,
	entries:                 [dynamic]Hot_Proc_Entry,
	by_name:                 map[string]int,
	loaded_libs:             [dynamic]_Loaded_Cartridge_Lib,
	pending_unload_libs:     [dynamic]_Loaded_Cartridge_Lib,
	active_call_depth:       int,
	sig_metas:               [dynamic]hot.Hot_Proc_Sig_Meta,
	sig_by_name:             map[string]int,
	sig_defaults_seeded:     bool,
	generation:              int,
	boot_schema_hash:        u64,
	bp_node_sig_hash_seeded: bool,
	last_bp_node_sig_hash:   u64,
	status:                  Hot_Reload_Status,
	last_swap_ms:            f32,
	last_message:            string,
	last_stderr:             string,
	last_fault:              Hot_Sandbox_Fault_Report,
	sandbox_active_mode:     bool,
	quarantined:             bool, // Armed after Wolf Guard crash recovery until explicit user Re-Arm or F7

	// Single-flight async `mh hot` compiler child process (hidden on Windows via `CREATE_NO_WINDOW`)
	build_pending:            bool,
	rebuild_queued:           bool,
	rebuild_queued_full:      bool,
	build_proc:               BG_Process,
	build_target_gen:         int,
	build_target_dll:         string,
	build_err_file:           string,
	build_started_at:         time.Tick,

	// V2 Micro-Unit Dirty Tracking, Pre-Flight Sandbox & WolfGuard Probation Rollback
	file_hashes:              map[string]u64,
	pending_file_hashes:      map[string]u64,
	file_hashes_seeded:       bool,
	force_package_build_once: bool,
	preflight_initialized:    bool,
	preflight_enabled:        bool,
	build_mode:               Hot_Build_Mode,
	last_build_mode:          Hot_Build_Mode,
	dirty_unit_name:          string,
	preflight_checked_count:  int,
	preflight_rejected_count: int,
	rollback_count:           int,
	preflight_timeout_ms:     i32,
	live_timeout_ms:          i32,
}

@(private = "file")
_hot_reg: _Hot_Registry

@(private = "file")
@(thread_local)
_hot_active_user_ctx: rawptr

@(private = "file")
@(thread_local)
_hot_active_allocator: runtime.Allocator

@(private = "file")
_hot_api_table: hot.Engine_Hot_API

// Converts a MoonHug `Transform_Handle` to an ABI-stable 8-byte `Hot_Entity`.
transform_to_hot_entity :: #force_inline proc(tH: Transform_Handle) -> hot.Hot_Entity {
	h := Handle(tH)
	return hot.Hot_Entity{index = h.index, generation = h.generation}
}

// Converts an ABI-stable `Hot_Entity` back to a validated `Transform_Handle`.
hot_entity_to_transform :: #force_inline proc(e: hot.Hot_Entity) -> Transform_Handle {
	return Transform_Handle(Handle{index = e.index, generation = e.generation, type_key = .Transform})
}

@(private = "file")
_hot_restore_ctx :: #force_inline proc "contextless" () -> runtime.Context {
	c := runtime.default_context()
	c.user_ptr = _hot_active_user_ctx
	if _hot_active_allocator.procedure != nil {
		c.allocator = _hot_active_allocator
	}
	return c
}

// =============================================================================
// Host `proc "c"` VTable Implementations (Zero `typeid` Across Boundary)
// =============================================================================

@(private = "file")
_cb_entity_valid :: proc "c" (self: hot.Hot_Entity) -> bool {
	context = _hot_restore_ctx()
	w := ctx_world()
	if w == nil do return false
	return pool_valid(&w.transforms, Handle(hot_entity_to_transform(self)))
}

@(private = "file")
_cb_get_local_position :: proc "c" (self: hot.Hot_Entity) -> [3]f32 {
	context = _hot_restore_ctx()
	w := ctx_world()
	if w == nil do return {}
	t := pool_get(&w.transforms, Handle(hot_entity_to_transform(self)))
	return t != nil ? t.position : [3]f32{}
}

@(private = "file")
_cb_set_local_position :: proc "c" (self: hot.Hot_Entity, pos: [3]f32) {
	context = _hot_restore_ctx()
	if !_vec3_is_finite(pos) do return
	w := ctx_world()
	if w == nil do return
	if t := pool_get(&w.transforms, Handle(hot_entity_to_transform(self))); t != nil {
		t.position = pos
	}
}

@(private = "file")
_cb_ptr_local_position :: proc "c" (self: hot.Hot_Entity) -> ^[3]f32 {
	context = _hot_restore_ctx()
	w := ctx_world()
	if w == nil do return nil
	t := pool_get(&w.transforms, Handle(hot_entity_to_transform(self)))
	return t != nil ? &t.position : nil
}

@(private = "file")
_cb_get_local_rotation :: proc "c" (self: hot.Hot_Entity) -> [4]f32 {
	context = _hot_restore_ctx()
	w := ctx_world()
	if w == nil do return QUAT_IDENTITY
	t := pool_get(&w.transforms, Handle(hot_entity_to_transform(self)))
	return t != nil ? t.rotation : QUAT_IDENTITY
}

@(private = "file")
_cb_set_local_rotation :: proc "c" (self: hot.Hot_Entity, rot: [4]f32) {
	context = _hot_restore_ctx()
	if !_vec4_is_finite(rot) do return
	w := ctx_world()
	if w == nil do return
	if t := pool_get(&w.transforms, Handle(hot_entity_to_transform(self))); t != nil {
		t.rotation = rot
	}
}

@(private = "file")
_cb_ptr_local_rotation :: proc "c" (self: hot.Hot_Entity) -> ^[4]f32 {
	context = _hot_restore_ctx()
	w := ctx_world()
	if w == nil do return nil
	t := pool_get(&w.transforms, Handle(hot_entity_to_transform(self)))
	return t != nil ? &t.rotation : nil
}

@(private = "file")
_cb_get_local_scale :: proc "c" (self: hot.Hot_Entity) -> [3]f32 {
	context = _hot_restore_ctx()
	w := ctx_world()
	if w == nil do return {1, 1, 1}
	t := pool_get(&w.transforms, Handle(hot_entity_to_transform(self)))
	return t != nil ? t.scale : [3]f32{1, 1, 1}
}

@(private = "file")
_cb_set_local_scale :: proc "c" (self: hot.Hot_Entity, scl: [3]f32) {
	context = _hot_restore_ctx()
	w := ctx_world()
	if w == nil do return
	if t := pool_get(&w.transforms, Handle(hot_entity_to_transform(self))); t != nil {
		t.scale = scl
	}
}

@(private = "file")
_cb_ptr_local_scale :: proc "c" (self: hot.Hot_Entity) -> ^[3]f32 {
	context = _hot_restore_ctx()
	w := ctx_world()
	if w == nil do return nil
	t := pool_get(&w.transforms, Handle(hot_entity_to_transform(self)))
	return t != nil ? &t.scale : nil
}

@(private = "file")
_cb_get_world_position :: proc "c" (self: hot.Hot_Entity) -> [3]f32 {
	context = _hot_restore_ctx()
	tH := hot_entity_to_transform(self)
	w := ctx_world()
	if w == nil || !pool_valid(&w.transforms, Handle(tH)) do return {}
	return transform_world_position(tH)
}

@(private = "file")
_cb_get_forward :: proc "c" (self: hot.Hot_Entity) -> [3]f32 {
	context = _hot_restore_ctx()
	tH := hot_entity_to_transform(self)
	w := ctx_world()
	if w == nil || !pool_valid(&w.transforms, Handle(tH)) do return {0, 0, -1}
	q := quat_to_native(transform_world(tH).rotation)
	return linalg.quaternion128_mul_vector3(q, [3]f32{0, 0, -1})
}

@(private = "file")
_cb_get_up :: proc "c" (self: hot.Hot_Entity) -> [3]f32 {
	context = _hot_restore_ctx()
	tH := hot_entity_to_transform(self)
	w := ctx_world()
	if w == nil || !pool_valid(&w.transforms, Handle(tH)) do return {0, 1, 0}
	q := quat_to_native(transform_world(tH).rotation)
	return linalg.quaternion128_mul_vector3(q, [3]f32{0, 1, 0})
}

@(private = "file")
_cb_get_right :: proc "c" (self: hot.Hot_Entity) -> [3]f32 {
	context = _hot_restore_ctx()
	tH := hot_entity_to_transform(self)
	w := ctx_world()
	if w == nil || !pool_valid(&w.transforms, Handle(tH)) do return {1, 0, 0}
	q := quat_to_native(transform_world(tH).rotation)
	return linalg.quaternion128_mul_vector3(q, [3]f32{1, 0, 0})
}

@(private = "file")
_cb_get_local_euler :: proc "c" (self: hot.Hot_Entity) -> [3]f32 {
	context = _hot_restore_ctx()
	tH := hot_entity_to_transform(self)
	w := ctx_world()
	if w == nil do return {}
	t := pool_get(&w.transforms, Handle(tH))
	return t != nil ? quat_to_euler_xyz(t.rotation) : {}
}

@(private = "file")
_cb_set_local_euler :: proc "c" (self: hot.Hot_Entity, euler_deg: [3]f32) {
	context = _hot_restore_ctx()
	if !_vec3_is_finite(euler_deg) do return
	tH := hot_entity_to_transform(self)
	w := ctx_world()
	if w == nil do return
	if t := pool_get(&w.transforms, Handle(tH)); t != nil {
		t.rotation = quat_from_euler_xyz(euler_deg.x, euler_deg.y, euler_deg.z)
	}
}

@(private = "file")
_cb_get_time_scale :: proc "c" () -> f32 {
	context = _hot_restore_ctx()
	return time_scale()
}

@(private = "file")
_cb_set_time_scale :: proc "c" (scale: f32) {
	context = _hot_restore_ctx()
	set_time_scale(scale)
}

@(private = "file")
_cb_get_unscaled_dt :: proc "c" () -> f32 {
	context = _hot_restore_ctx()
	return gfx.delta_time()
}

@(private = "file")
_cb_get_object_dt :: proc "c" (self: hot.Hot_Entity, raw_dt: f32) -> f32 {
	context = _hot_restore_ctx()
	return transform_dt(hot_entity_to_transform(self), raw_dt)
}

@(private = "file")
_cb_get_object_time_scale :: proc "c" (self: hot.Hot_Entity) -> f32 {
	context = _hot_restore_ctx()
	return transform_hierarchy_time_scale(hot_entity_to_transform(self))
}

@(private = "file")
_cb_set_object_time_scale :: proc "c" (self: hot.Hot_Entity, scale: f32) {
	context = _hot_restore_ctx()
	transform_set_custom_time_scale(hot_entity_to_transform(self), scale)
}

@(private = "file")
_cb_get_component_by_guid :: proc "c" (self: hot.Hot_Entity, guid: [16]u8) -> rawptr {
	context = _hot_restore_ctx()
	w := ctx_world()
	if w == nil do return nil
	t := pool_get(&w.transforms, Handle(hot_entity_to_transform(self)))
	if t == nil do return nil
	id := uuid.Identifier(guid)
	key, has := _component_registry_by_guid[id]
	if !has do return nil
	for c in t.components {
		if c.handle.type_key == key {
			return world_pool_get(w, c.handle)
		}
	}
	return nil
}

@(private = "file")
_cb_get_component_by_name :: proc "c" (self: hot.Hot_Entity, comp_name: cstring, out_byte_size: ^u32) -> rawptr {
	context = _hot_restore_ctx()
	if out_byte_size != nil do out_byte_size^ = 0
	if comp_name == nil do return nil
	raw, sz := get_component_by_name_raw(hot_entity_to_transform(self), string(comp_name))
	if out_byte_size != nil do out_byte_size^ = sz
	return raw
}

@(private = "file")
_cb_log_info :: proc "c" (msg: cstring) {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	if msg != nil {
		log.infof("[HotScript] %s", string(msg))
	}
}

@(private = "file")
_cb_print_debug :: proc "c" (msg: cstring, to_screen: bool, to_log: bool, duration: f32, color: [4]f32, key_id: u64) {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	if msg == nil do return
	txt := string(msg)
	if to_screen {
		print_screen(txt, duration, color, key_id, to_log)
	} else if to_log {
		log.infof("[Print] %s", txt)
	}
}

@(private = "file")
_cb_print_world_3d :: proc "c" (msg: cstring, world_pos: [3]f32, to_screen: bool, to_log: bool, duration: f32, color: [4]f32, font_scale: f32, key_id: u64) {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	if msg == nil do return
	txt := string(msg)
	if to_screen {
		print_world_3d(txt, world_pos, duration, color, font_scale, key_id, to_log)
	} else if to_log {
		log.infof("[Print3D @(%.2f, %.2f, %.2f)] %s", world_pos.x, world_pos.y, world_pos.z, txt)
	}
}

@(private = "file")
_cb_eqs_run_query :: proc "c" (desc: ^hot.Hot_EQS_Query_Desc) -> u64 {
	context = _hot_restore_ctx()
	if desc == nil do return 0
	return eqs_submit_query(desc^)
}

@(private = "file")
_cb_eqs_get_result :: proc "c" (query_id: u64, out_res: ^hot.Hot_EQS_Result) -> bool {
	context = _hot_restore_ctx()
	if out_res == nil do return false
	res, ok := eqs_get_result(query_id)
	if !ok do return false
	out_res^ = res
	return true
}

@(private = "file")
_cb_get_state_blob :: proc "c" (self: hot.Hot_Entity, state_key: cstring, byte_size: i32, layout_hash: u64, out_was_reset: ^bool) -> rawptr {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	if state_key == nil {
		if out_was_reset != nil do out_was_reset^ = false
		return nil
	}
	ptr, was_reset := visual_script_get_entity_state_blob(hot_entity_to_transform(self), string(state_key), int(byte_size), layout_hash)
	if out_was_reset != nil do out_was_reset^ = was_reset
	return ptr
}

@(private = "file")
_cb_get_migrated_state_blob :: proc "c" (
	self:             hot.Hot_Entity,
	state_key:        cstring,
	schema:           ^hot.Hot_State_Schema_Desc,
	cartridge_gen:    i32,
	out_was_reset:    ^bool,
	out_was_migrated: ^bool,
	out_gen_advanced: ^bool,
) -> rawptr {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	if state_key == nil || schema == nil {
		if out_was_reset    != nil do out_was_reset^    = false
		if out_was_migrated != nil do out_was_migrated^ = false
		if out_gen_advanced != nil do out_gen_advanced^ = false
		return nil
	}
	eff_gen := cartridge_gen >= 0 ? int(cartridge_gen) : _hot_reg.generation
	ptr, was_reset, was_migrated, gen_adv := visual_script_get_migrated_entity_state_blob(
		hot_entity_to_transform(self),
		string(state_key),
		schema,
		eff_gen,
	)
	if out_was_reset    != nil do out_was_reset^    = was_reset
	if out_was_migrated != nil do out_was_migrated^ = was_migrated
	if out_gen_advanced != nil do out_gen_advanced^ = gen_adv
	return ptr
}

@(private = "file")
_cb_active_cartridge_gen :: proc "c" () -> i32 {
	return i32(_hot_reg.generation)
}

@(private = "file")
_cb_resolve_proc_slot :: proc "c" (proc_name: cstring) -> i32 {
	context = _hot_restore_ctx()
	if proc_name == nil do return -1
	return hot_proc_slot_index(string(proc_name))
}

@(private = "file")
_cb_bind_input_action :: proc "c" (self: hot.Hot_Entity, action_name: cstring, trigger: hot.Hot_Trigger_Edge, priority: i32, consume: bool, target_proc: cstring) -> u32 {
	context = _hot_restore_ctx()
	if action_name == nil || target_proc == nil do return 0
	return visual_script_bind_action_runtime(hot_entity_to_transform(self), string(action_name), trigger, int(priority), consume, string(target_proc), 0)
}

@(private = "file")
_cb_unbind_input_action :: proc "c" (self: hot.Hot_Entity, action_name: cstring) {
	context = _hot_restore_ctx()
	if action_name == nil do return
	visual_script_unbind_action_runtime(hot_entity_to_transform(self), string(action_name))
}

@(private = "file")
_cb_bind_input_vector :: proc "c" (self: hot.Hot_Entity, is_look: bool, priority: i32, consume: bool, target_proc: cstring) -> u32 {
	context = _hot_restore_ctx()
	if target_proc == nil do return 0
	return visual_script_bind_vector_runtime(hot_entity_to_transform(self), is_look, int(priority), consume, string(target_proc), 0)
}

@(private = "file")
_cb_unbind_input_vector :: proc "c" (self: hot.Hot_Entity, is_look: bool) {
	context = _hot_restore_ctx()
	visual_script_unbind_vector_runtime(hot_entity_to_transform(self), is_look)
}

@(private = "file")
_cb_bind_debug_key :: proc "c" (self: hot.Hot_Entity, key_code: i32, trigger: hot.Hot_Trigger_Edge, target_proc: cstring) -> u32 {
	context = _hot_restore_ctx()
	if target_proc == nil do return 0
	return visual_script_bind_debug_key_runtime(hot_entity_to_transform(self), int(key_code), trigger, string(target_proc), 0)
}

@(private = "file")
_cb_unbind_debug_key :: proc "c" (self: hot.Hot_Entity, key_code: i32) {
	context = _hot_restore_ctx()
	visual_script_unbind_debug_key_runtime(hot_entity_to_transform(self), int(key_code))
}

@(private = "file")
_cb_unbind_all_inputs :: proc "c" (self: hot.Hot_Entity) {
	context = _hot_restore_ctx()
	visual_script_unbind_all_for_entity(hot_entity_to_transform(self))
}

@(private = "file")
_cb_bind_custom_delegate :: proc "c" (self: hot.Hot_Entity, delegate_name: cstring, target_proc: cstring) {
	context = _hot_restore_ctx()
	if delegate_name == nil || target_proc == nil do return
	visual_script_bind_custom_delegate_runtime(hot_entity_to_transform(self), string(delegate_name), string(target_proc), 0)
}

@(private = "file")
_cb_unbind_custom_delegate :: proc "c" (self: hot.Hot_Entity, delegate_name: cstring) {
	context = _hot_restore_ctx()
	if delegate_name == nil do return
	visual_script_unbind_custom_delegate_runtime(hot_entity_to_transform(self), string(delegate_name))
}

@(private = "file")
_cb_broadcast_custom_delegate :: proc "c" (self: hot.Hot_Entity, delegate_name: cstring, payload_f32: f32) {
	context = _hot_restore_ctx()
	if delegate_name == nil do return
	visual_script_broadcast_custom_delegate_runtime(hot_entity_to_transform(self), string(delegate_name), payload_f32)
}

@(private = "file")
_cb_get_blueprint_var_ptr :: proc "c" (self: hot.Hot_Entity, var_index: i32) -> rawptr {
	context = _hot_restore_ctx()
	return visual_script_get_entity_var_ptr(hot_entity_to_transform(self), int(var_index))
}

@(private = "file")
_cb_var_blob_ptr :: proc "c" (self: hot.Hot_Entity, var_name: cstring, byte_size: i32) -> rawptr {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	if var_name == nil do return nil
	return visual_script_get_entity_var_blob_ptr(hot_entity_to_transform(self), string(var_name), int(byte_size))
}

@(private = "file")
_cb_var_ptr_raw :: proc "c" (self: hot.Hot_Entity, var_name: cstring, pin_type: hot.Hot_Pin_Type) -> rawptr {
	context = _hot_restore_ctx()
	if var_name == nil do return nil
	return visual_script_get_entity_var_ptr_raw(hot_entity_to_transform(self), string(var_name), pin_type)
}

@(private = "file")
_cb_timer_step :: proc "c" (self: hot.Hot_Entity, node_uid: u32, duration: f32, dt: f32, reset: bool, is_cooldown: bool, out_remaining: ^f32) -> bool {
	context = _hot_restore_ctx()
	ready, rem := visual_script_timer_step_runtime(hot_entity_to_transform(self), node_uid, duration, dt, reset, is_cooldown)
	if out_remaining != nil do out_remaining^ = rem
	return ready
}

@(private = "file")
_cb_timer_arm_async :: proc "c" (self: hot.Hot_Entity, node_uid: u32, done_proc: cstring) {
	context = _hot_restore_ctx()
	visual_script_timer_arm_async_runtime(hot_entity_to_transform(self), node_uid, done_proc != nil ? string(done_proc) : "")
}

@(private = "file")
_cb_report_loop_fuse :: proc "c" (self: hot.Hot_Entity, node_uid: u32) {
	context = _hot_restore_ctx()
	visual_script_report_loop_fuse(hot_entity_to_transform(self), node_uid)
}

@(private = "file")
_cb_spawn_prefab :: proc "c" (prefab_guid_str: cstring, world_pos: [3]f32, world_rot: [4]f32) -> hot.Hot_Entity {
	context = _hot_restore_ctx()
	if prefab_guid_str == nil do return {}
	tH := visual_script_spawn_prefab_runtime(string(prefab_guid_str), world_pos, world_rot)
	return transform_to_hot_entity(tH)
}

@(private = "file")
_cb_destroy_entity :: proc "c" (target: hot.Hot_Entity) {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	visual_script_destroy_entity_runtime(hot_entity_to_transform(target))
}

@(private = "file")
_cb_ai_find_path_move :: proc "c" (self: hot.Hot_Entity, goal_pos: [3]f32) -> bool {
	context = _hot_restore_ctx()
	return visual_script_ai_move_runtime(hot_entity_to_transform(self), goal_pos, -1.0)
}

@(private = "file")
_cb_ai_check_arrival :: proc "c" (self: hot.Hot_Entity, goal_pos: [3]f32, accept_radius: f32) -> bool {
	context = _hot_restore_ctx()
	_ = goal_pos
	return visual_script_ai_arrived_runtime(hot_entity_to_transform(self), accept_radius)
}

@(private = "file")
_cb_physics_raycast :: proc "c" (ignore_self: hot.Hot_Entity, origin: [3]f32, dir: [3]f32, max_dist: f32, channel_mask: u32, out_hit: ^hot.Hot_Raycast_Hit) -> bool {
	context = _hot_restore_ctx()
	hit := visual_script_physics_raycast_runtime(hot_entity_to_transform(ignore_self), origin, dir, max_dist, channel_mask)
	if out_hit != nil do out_hit^ = hit
	return hit.hit
}

@(private = "file")
_cb_physics_overlap_sphere :: proc "c" (ignore_self: hot.Hot_Entity, center: [3]f32, radius: f32, channel_mask: u32, out_closest: ^hot.Hot_Entity) -> i32 {
	context = _hot_restore_ctx()
	cnt, closest := visual_script_physics_overlap_sphere_runtime(hot_entity_to_transform(ignore_self), center, radius, channel_mask)
	if out_closest != nil do out_closest^ = transform_to_hot_entity(closest)
	return cnt
}

@(private = "file")
_cb_physics_add_impulse :: proc "c" (target: hot.Hot_Entity, impulse: [3]f32, is_vel_change: bool) {
	context = _hot_restore_ctx()
	if !_vec3_is_finite(impulse) do return
	visual_script_physics_add_impulse_runtime(hot_entity_to_transform(target), impulse, is_vel_change)
}

@(private = "file")
_cb_audio_play_spatial_3d :: proc "c" (self: hot.Hot_Entity, cue_str: cstring, world_pos: [3]f32, volume: f32, pitch: f32) {
	context = _hot_restore_ctx()
	visual_script_audio_play_3d_runtime(hot_entity_to_transform(self), cue_str != nil ? string(cue_str) : "", world_pos, volume, pitch)
}

@(private = "file")
_cb_audio_set_bus_send :: proc "c" (bus_name: cstring, send_level: f32, lowpass_hz: f32) {
	context = _hot_restore_ctx()
	visual_script_audio_bus_send_runtime(bus_name != nil ? string(bus_name) : "Master", send_level, lowpass_hz)
}

@(private = "file")
_cb_vfx_emitter_spawn :: proc "c" (self: hot.Hot_Entity, vfx_str: cstring, spawn_rate: f32, burst_count: i32) {
	context = _hot_restore_ctx()
	visual_script_vfx_spawn_runtime(hot_entity_to_transform(self), vfx_str != nil ? string(vfx_str) : "", spawn_rate, burst_count)
}

@(private = "file")
_cb_vfx_emit_burst :: proc "c" (target: hot.Hot_Entity, count: i32, pos_override: [3]f32, has_pos_override: bool) {
	context = _hot_restore_ctx()
	gpu_vfx_emit_burst(hot_entity_to_transform(target), count, pos_override, has_pos_override)
}

@(private = "file")
_cb_vfx_set_rate :: proc "c" (target: hot.Hot_Entity, spawn_rate: f32) {
	context = _hot_restore_ctx()
	gpu_vfx_set_rate(hot_entity_to_transform(target), spawn_rate)
}

@(private = "file")
_cb_vfx_set_color :: proc "c" (target: hot.Hot_Entity, color_start, color_end: [4]f32) {
	context = _hot_restore_ctx()
	gpu_vfx_set_color(hot_entity_to_transform(target), color_start, color_end)
}

@(private = "file")
_cb_vfx_set_attractor :: proc "c" (target: hot.Hot_Entity, attractor_pos: [3]f32, strength: f32) {
	context = _hot_restore_ctx()
	gpu_vfx_set_attractor(hot_entity_to_transform(target), attractor_pos, strength)
}

@(private = "file")
_cb_vfx_set_wind :: proc "c" (wind: [3]f32) {
	context = _hot_restore_ctx()
	gpu_vfx_set_wind(wind)
}

@(private = "file")
_cb_vfx_bind_contact :: proc "c" (target: hot.Hot_Entity, proc_name: cstring) {
	context = _hot_restore_ctx()
	gpu_vfx_bind_contact(hot_entity_to_transform(target), proc_name != nil ? string(proc_name) : "")
}

@(private = "file")
_cb_anim_set_ik_target :: proc "c" (self: hot.Hot_Entity, effector_name: cstring, world_target: [3]f32, weight: f32) {
	context = _hot_restore_ctx()
	visual_script_anim_ik_target_runtime(hot_entity_to_transform(self), effector_name != nil ? string(effector_name) : "Right_Hand", world_target, weight)
}

@(private = "file")
_cb_csg_stamp_brush :: proc "c" (world_pos: [3]f32, radius: f32, impulse: f32, cut_mat_str: cstring) -> i32 {
	context = _hot_restore_ctx()
	return visual_script_csg_stamp_runtime(world_pos, radius, impulse, cut_mat_str != nil ? string(cut_mat_str) : "")
}

@(private = "file")
_cb_destruct_bend :: proc "c" (world_pos: [3]f32, hit_dir: [3]f32, beam_axis: [3]f32, radius: f32, angle_rad: f32, auto_fracture_rad: f32, out_fractured: ^bool) -> i32 {
	context = _hot_restore_ctx()
	aff, frac := visual_script_csg_bend_runtime(world_pos, hit_dir, beam_axis, radius, angle_rad, auto_fracture_rad)
	if out_fractured != nil do out_fractured^ = frac
	return aff
}

@(private = "file")
_cb_destruct_dent :: proc "c" (world_pos: [3]f32, normal: [3]f32, radius: f32, depth: f32) -> i32 {
	context = _hot_restore_ctx()
	return visual_script_csg_dent_runtime(world_pos, normal, radius, depth)
}

@(private = "file")
_cb_destruct_slice :: proc "c" (world_pos: [3]f32, plane_normal: [3]f32, split_gap: f32, cut_mat_str: cstring) -> i32 {
	context = _hot_restore_ctx()
	return visual_script_csg_slice_runtime(world_pos, plane_normal, split_gap, cut_mat_str != nil ? string(cut_mat_str) : "")
}

@(private = "file")
_cb_destruct_paint_damage_material :: proc "c" (target: hot.Hot_Entity, mat_str: cstring, strain_threshold: f32) -> bool {
	context = _hot_restore_ctx()
	return visual_script_csg_paint_damage_mat_runtime(hot_entity_to_transform(target), mat_str != nil ? string(mat_str) : "", strain_threshold)
}

@(private = "file")
_cb_character_move :: proc "c" (target: hot.Hot_Entity, horizontal_vel: [3]f32) {
	context = _hot_restore_ctx()
	safe_vel := _vec3_is_finite(horizontal_vel) ? horizontal_vel : [3]f32{}
	visual_script_character_move_runtime(hot_entity_to_transform(target), safe_vel)
}

@(private = "file")
_cb_character_jump :: proc "c" (target: hot.Hot_Entity, jump_speed: f32) -> bool {
	context = _hot_restore_ctx()
	if !_f32_is_finite(jump_speed) do return false
	return visual_script_character_jump_runtime(hot_entity_to_transform(target), jump_speed)
}

@(private = "file")
_cb_character_get_state :: proc "c" (target: hot.Hot_Entity, out_vel: ^[3]f32, out_ground_normal: ^[3]f32) -> bool {
	context = _hot_restore_ctx()
	grounded, vel, gn := visual_script_character_get_state_runtime(hot_entity_to_transform(target))
	if out_vel != nil do out_vel^ = vel
	if out_ground_normal != nil do out_ground_normal^ = gn
	return grounded
}

@(private = "file")
_cb_report_sandbox_fault :: proc "c" (msg, file, proc_name: cstring, line: i32) {
	crash_journal.sandbox_record_assertion_fault(msg, file, proc_name, line)
}

@(private = "file")
_cb_var_f32_seq_ptr :: proc "c" (self: hot.Hot_Entity, var_name: cstring, out_len: ^i32, out_cap: ^i32) -> ^f32 {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	name := var_name != nil ? string(var_name) : ""
	p, l, c := visual_script_get_entity_var_f32_seq_ptr(hot_entity_to_transform(self), name)
	if out_len != nil do out_len^ = l
	if out_cap != nil do out_cap^ = c
	return p
}

@(private = "file")
_cb_var_f32_seq_sync :: proc "c" (self: hot.Hot_Entity, var_name: cstring, data: ^f32, length: i32, capacity: i32) {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	name := var_name != nil ? string(var_name) : ""
	visual_script_sync_entity_var_f32_seq(hot_entity_to_transform(self), name, data, length, capacity)
}

@(private = "file")
_cb_var_seq_ptr :: proc "c" (self: hot.Hot_Entity, var_name: cstring, elem_size, elem_align: i32, out_len, out_cap: ^i32) -> rawptr {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	name := var_name != nil ? string(var_name) : ""
	p, l, c := visual_script_get_entity_var_seq_ptr(hot_entity_to_transform(self), name, elem_size, elem_align)
	if out_len != nil do out_len^ = l
	if out_cap != nil do out_cap^ = c
	return p
}

@(private = "file")
_cb_var_seq_sync :: proc "c" (self: hot.Hot_Entity, var_name: cstring, data: rawptr, elem_size, elem_align, length, capacity: i32) {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	name := var_name != nil ? string(var_name) : ""
	visual_script_sync_entity_var_seq(hot_entity_to_transform(self), name, data, elem_size, elem_align, length, capacity)
}

// Best-effort sweep of stale `hot_cartridge_<N>.*` files from previous crashed/closed runs.
// Leaves `hot_cartridge_latest.*` untouched and ignores locked DLLs in active sessions.
@(private = "file")
_sweep_stale_hot_cartridge_files :: proc() {
	repo_root := resolve_repo_root(context.temp_allocator)
	if repo_root == "" do return
	builds_dir, _ := filepath.join({repo_root, "builds"}, context.temp_allocator)
	if !os.is_dir(builds_dir) do return

	dh, derr := os.open(builds_dir)
	if derr != nil do return
	entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
	os.close(dh)
	if rerr != nil do return

	prefix :: "hot_cartridge_"
	sweep_exts := [?]string{".dll", ".pdb", ".exp", ".lib", ".rdi", ".err", ".dylib", ".so"}
	for e in entries {
		if e.type == .Directory do continue
		lower := strings.to_lower(e.name, context.temp_allocator)
		if !strings.has_prefix(lower, prefix) || len(lower) <= len(prefix) do continue
		first := lower[len(prefix)]
		if first < '0' || first > '9' do continue

		match_ext := false
		for ext in sweep_exts {
			if strings.has_suffix(lower, ext) {
				match_ext = true
				break
			}
		}
		if !match_ext do continue
		if full, jerr := filepath.join({builds_dir, e.name}, context.temp_allocator); jerr == nil {
			_ = os.remove(full)
		}
	}
}

@(private = "file")
_ensure_hot_init :: proc() {
	if _hot_reg.initialized do return
	context.allocator = runtime.default_allocator()
	_hot_reg.initialized = true
	_sweep_stale_hot_cartridge_files()
	_hot_api_table = hot.Engine_Hot_API{
		version                   = hot.ENGINE_HOT_API_VERSION,
		entity_valid              = _cb_entity_valid,
		get_local_position        = _cb_get_local_position,
		set_local_position        = _cb_set_local_position,
		ptr_local_position        = _cb_ptr_local_position,
		get_local_rotation        = _cb_get_local_rotation,
		set_local_rotation        = _cb_set_local_rotation,
		ptr_local_rotation        = _cb_ptr_local_rotation,
		get_local_scale           = _cb_get_local_scale,
		set_local_scale           = _cb_set_local_scale,
		ptr_local_scale           = _cb_ptr_local_scale,
		get_world_position        = _cb_get_world_position,
		get_forward               = _cb_get_forward,
		get_up                    = _cb_get_up,
		get_right                 = _cb_get_right,
		get_time_scale            = _cb_get_time_scale,
		set_time_scale            = _cb_set_time_scale,
		get_object_dt             = _cb_get_object_dt,
		get_object_time_scale     = _cb_get_object_time_scale,
		set_object_time_scale     = _cb_set_object_time_scale,
		get_component_by_guid     = _cb_get_component_by_guid,
		get_component_by_name     = _cb_get_component_by_name,
		log_info                  = _cb_log_info,
		print_debug               = _cb_print_debug,
		resolve_proc_slot         = _cb_resolve_proc_slot,
		bind_input_action         = _cb_bind_input_action,
		unbind_input_action       = _cb_unbind_input_action,
		bind_input_vector         = _cb_bind_input_vector,
		unbind_input_vector       = _cb_unbind_input_vector,
		bind_debug_key            = _cb_bind_debug_key,
		unbind_debug_key          = _cb_unbind_debug_key,
		unbind_all_inputs         = _cb_unbind_all_inputs,
		bind_custom_delegate      = _cb_bind_custom_delegate,
		unbind_custom_delegate    = _cb_unbind_custom_delegate,
		broadcast_custom_delegate = _cb_broadcast_custom_delegate,
		get_blueprint_var_ptr     = _cb_get_blueprint_var_ptr,
		var_blob_ptr              = _cb_var_blob_ptr,
		var_ptr_raw               = _cb_var_ptr_raw,
		timer_step                = _cb_timer_step,
		report_loop_fuse          = _cb_report_loop_fuse,
		spawn_prefab              = _cb_spawn_prefab,
		destroy_entity            = _cb_destroy_entity,
		ai_find_path_move         = _cb_ai_find_path_move,
		ai_check_arrival          = _cb_ai_check_arrival,
		physics_raycast           = _cb_physics_raycast,
		physics_overlap_sphere    = _cb_physics_overlap_sphere,
		physics_add_impulse       = _cb_physics_add_impulse,
		audio_play_spatial_3d     = _cb_audio_play_spatial_3d,
		audio_set_bus_send        = _cb_audio_set_bus_send,
		vfx_emitter_spawn         = _cb_vfx_emitter_spawn,
		anim_set_ik_target        = _cb_anim_set_ik_target,
		csg_stamp_brush           = _cb_csg_stamp_brush,
		get_unscaled_dt           = _cb_get_unscaled_dt,
		host_allocator            = runtime.default_allocator(),
		host_temp_allocator       = context.temp_allocator,
		report_sandbox_fault      = _cb_report_sandbox_fault,
		var_f32_seq_ptr           = _cb_var_f32_seq_ptr,
		var_f32_seq_sync          = _cb_var_f32_seq_sync,
		var_seq_ptr               = _cb_var_seq_ptr,
		var_seq_sync              = _cb_var_seq_sync,
		timer_arm_async           = _cb_timer_arm_async,
		print_world_3d            = _cb_print_world_3d,
		eqs_run_query             = _cb_eqs_run_query,
		eqs_get_result            = _cb_eqs_get_result,
		get_state_blob                  = _cb_get_state_blob,
		destruct_bend                   = _cb_destruct_bend,
		destruct_dent                   = _cb_destruct_dent,
		destruct_slice                  = _cb_destruct_slice,
		destruct_paint_damage_material  = _cb_destruct_paint_damage_material,
		get_migrated_state_blob         = _cb_get_migrated_state_blob,
		active_cartridge_gen            = _cb_active_cartridge_gen,
		get_local_euler                 = _cb_get_local_euler,
		set_local_euler                 = _cb_set_local_euler,
		character_move                  = _cb_character_move,
		character_jump                  = _cb_character_jump,
		character_get_state             = _cb_character_get_state,
		vfx_emit_burst                  = _cb_vfx_emit_burst,
		vfx_set_rate                    = _cb_vfx_set_rate,
		vfx_set_color                   = _cb_vfx_set_color,
		vfx_set_attractor               = _cb_vfx_set_attractor,
		vfx_set_wind                    = _cb_vfx_set_wind,
		vfx_bind_contact                = _cb_vfx_bind_contact,
	}
	if !_hot_reg.preflight_initialized {
		_hot_reg.preflight_initialized = true
		_hot_reg.preflight_enabled     = true
		_hot_reg.preflight_timeout_ms  = 250
		_hot_reg.live_timeout_ms       = 1200
	}
	if !_hot_reg.sig_defaults_seeded {
		_hot_reg.sig_defaults_seeded = true
		_seed_builtin_hot_sig_metas()
	}
}

@(private = "file")
_seed_builtin_hot_sig_metas :: proc() {
	hot_proc_register_sig_meta(hot.Hot_Proc_Sig_Meta{
		proc_name      = "hot_harmonic_hover",
		display_title  = "Harmonic Hover",
		namespace_name = "Odin_Hot",
		doc_comment    = "Smooth harmonic vertical oscillation mutating Phase Ref in-place.",
		pins = []hot.Hot_Proc_Pin_Meta{
			{name = "Amp",       pin_type = .Float, is_output = false, by_ref = false, default_f32 = 0.25},
			{name = "Freq",      pin_type = .Float, is_output = false, by_ref = false, default_f32 = 2.00},
			{name = "Phase Ref", pin_type = .Float, is_output = false, by_ref = true,  default_f32 = 0.00},
			{name = "Out",       pin_type = .Float, is_output = true},
		},
	})
	hot_proc_register_sig_meta(hot.Hot_Proc_Sig_Meta{
		proc_name      = "hot_spring_vec3_ref",
		display_title  = "Spring Vec3 Ref",
		namespace_name = "Odin_Hot",
		doc_comment    = "Damped spring mutating a ^[3]f32 vector in-place toward Target.",
		pins = []hot.Hot_Proc_Pin_Meta{
			{name = "Vec Ref", pin_type = .Vec3,  is_output = false, by_ref = true},
			{name = "Target",  pin_type = .Vec3,  is_output = false, by_ref = false},
			{name = "Speed",   pin_type = .Float, is_output = false, by_ref = false, default_f32 = 8.0},
			{name = "Out",     pin_type = .Vec3,  is_output = true},
		},
	})
	hot_proc_register_sig_meta(hot.Hot_Proc_Sig_Meta{
		proc_name      = "hot_apply_timescale_zone",
		display_title  = "Apply TimeScale Zone",
		namespace_name = "Odin_Hot",
		doc_comment    = "Sets custom per-object time scale on self.",
		pins = []hot.Hot_Proc_Pin_Meta{
			{name = "Scale", pin_type = .Float, is_output = false, by_ref = false, default_f32 = 0.5},
		},
	})
}

// Registers self-describing pin signature metadata for `@(bp_node)` / `@(hot_proc)` nodes.
hot_proc_register_sig_meta :: proc(sig: hot.Hot_Proc_Sig_Meta) {
	_ensure_hot_init()
	if sig.proc_name == "" do return
	context.allocator = runtime.default_allocator()

	cloned_pins: []hot.Hot_Proc_Pin_Meta
	if len(sig.pins) > 0 {
		cloned_pins = make([]hot.Hot_Proc_Pin_Meta, len(sig.pins))
		for p, i in sig.pins {
			cloned_pins[i] = p
			cloned_pins[i].name        = strings.clone(p.name)
			cloned_pins[i].custom_type = p.custom_type != "" ? strings.clone(p.custom_type) : ""
		}
	}
	entry := hot.Hot_Proc_Sig_Meta{
		proc_name        = strings.clone(sig.proc_name),
		display_title    = strings.clone(sig.display_title != "" ? sig.display_title : sig.proc_name),
		namespace_name   = strings.clone(sig.namespace_name != "" ? sig.namespace_name : "Odin_Hot"),
		doc_comment      = sig.doc_comment != "" ? strings.clone(sig.doc_comment) : "",
		source_proc_name = sig.source_proc_name != "" ? strings.clone(sig.source_proc_name) : "",
		is_pure          = sig.is_pure,
		pins             = cloned_pins,
	}

	if idx, exists := _hot_reg.sig_by_name[sig.proc_name]; exists {
		old := _hot_reg.sig_metas[idx]
		if old.source_proc_name != "" {
			delete_key(&_hot_reg.sig_by_name, old.source_proc_name)
		}
		delete(old.display_title)
		delete(old.namespace_name)
		if old.doc_comment != "" do delete(old.doc_comment)
		if old.source_proc_name != "" do delete(old.source_proc_name)
		for p in old.pins {
			delete(p.name)
			if p.custom_type != "" do delete(p.custom_type)
		}
		delete(old.pins)
		// Keep existing map key string alive for `entry.proc_name`
		delete(entry.proc_name)
		entry.proc_name = old.proc_name
		_hot_reg.sig_metas[idx] = entry
		if entry.source_proc_name != "" {
			_hot_reg.sig_by_name[entry.source_proc_name] = idx
		}
		return
	}

	idx := len(_hot_reg.sig_metas)
	append(&_hot_reg.sig_metas, entry)
	_hot_reg.sig_by_name[entry.proc_name] = idx
	if entry.source_proc_name != "" {
		_hot_reg.sig_by_name[entry.source_proc_name] = idx
	}
}

hot_proc_find_sig_meta :: proc(name: string) -> (meta: hot.Hot_Proc_Sig_Meta, ok: bool) {
	_ensure_hot_init()
	if name == "" do return {}, false
	idx, found := _hot_reg.sig_by_name[name]
	if !found || idx < 0 || idx >= len(_hot_reg.sig_metas) do return {}, false
	return _hot_reg.sig_metas[idx], true
}

hot_proc_all_sig_metas :: proc() -> []hot.Hot_Proc_Sig_Meta {
	_ensure_hot_init()
	return _hot_reg.sig_metas[:]
}

// =============================================================================
// Static Registration, Dynamic DLL Swap & Invocation
// =============================================================================

hot_cartridge_set_boot_schema_hash :: proc(hash: u64) {
	_ensure_hot_init()
	_hot_reg.boot_schema_hash = hash
}

hot_cartridge_boot_schema_hash :: proc() -> u64 {
	return _hot_reg.boot_schema_hash
}

// Registers a compiled-in `@(hot_proc)` at startup (pinned to default allocator).
hot_proc_register_static :: proc(name: string, fn: hot.Hot_Proc_Fn, source_file: string = "") {
	_ensure_hot_init()
	context.allocator = runtime.default_allocator()
	if idx, exists := _hot_reg.by_name[name]; exists {
		_hot_reg.entries[idx].static_fn = fn
		if _hot_reg.entries[idx].hot_gen == 0 {
			_hot_reg.entries[idx].active_fn = fn
		}
		if source_file != "" {
			if _hot_reg.entries[idx].source_file != "" do delete(_hot_reg.entries[idx].source_file)
			_hot_reg.entries[idx].source_file = strings.clone(source_file)
		}
		return
	}
	cname := strings.clone(name)
	csrc  := source_file != "" ? strings.clone(source_file) : ""
	idx   := len(_hot_reg.entries)
	append(&_hot_reg.entries, Hot_Proc_Entry{
		name        = cname,
		static_fn   = fn,
		active_fn   = fn,
		hot_gen     = 0,
		source_file = csrc,
	})
	_hot_reg.by_name[cname] = idx
}

hot_proc_entries :: proc() -> []Hot_Proc_Entry {
	_ensure_hot_init()
	return _hot_reg.entries[:]
}

hot_proc_exists :: proc(name: string) -> bool {
	_ensure_hot_init()
	_, ok := _hot_reg.by_name[name]
	return ok
}

// Resolves (or reserves) a hot-swap-immortal slot index in `_hot_reg.entries` (`O(1)` dispatch).
// Even if `name` hasn't been compiled into a DLL yet, reserving its slot now means when `F7`
// hot-swaps `hot_cartridge_<N>.dll`, `active_fn` is populated at this exact same `slot_idx`!
hot_proc_slot_index :: proc(name: string, reserve_if_missing: bool = true) -> i32 {
	_ensure_hot_init()
	if name == "" do return -1
	if idx, ok := _hot_reg.by_name[name]; ok {
		return i32(idx)
	}
	if !reserve_if_missing do return -1
	context.allocator = runtime.default_allocator()
	cname := strings.clone(name)
	idx := len(_hot_reg.entries)
	append(&_hot_reg.entries, Hot_Proc_Entry{
		name = cname,
	})
	_hot_reg.by_name[cname] = idx
	return i32(idx)
}

@(private = "file")
_Hot_Call_Thunk :: struct {
	fn:    hot.Hot_Proc_Fn,
	api:   ^hot.Engine_Hot_API,
	self:  hot.Hot_Entity,
	dt:    f32,
	frame: ^hot.Hot_Call_Frame,
}

@(private = "file")
_hot_call_thunk_proc :: proc "c" (arg: rawptr) {
	t := (^_Hot_Call_Thunk)(arg)
	t.fn(t.api, t.self, t.dt, t.frame)
}

@(private = "file")
_reclaim_superseded_libs :: proc() {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	for li := len(_hot_reg.loaded_libs) - 1; li >= 0; li -= 1 {
		old := _hot_reg.loaded_libs[li]
		still_used := false
		for e in _hot_reg.entries {
			if e.hot_gen == old.gen || (e.probation_ticks > 0 && e.prev_good_gen == old.gen) {
				still_used = true
				break
			}
		}
		if !still_used {
			append(&_hot_reg.pending_unload_libs, old)
			ordered_remove(&_hot_reg.loaded_libs, li)
		}
	}
}

@(private = "file")
_preflight_validate_candidate :: proc(proc_name: string, source_file: string, fn: hot.Hot_Proc_Fn) -> (ok: bool, err_reason: string) {
	if !_hot_reg.preflight_enabled || fn == nil || ctx_world() == nil {
		return true, ""
	}
	entities := visual_script_entities_using_proc(proc_name, context.temp_allocator)
	if len(entities) == 0 do return true, ""

	_hot_reg.active_call_depth += 1
	defer _hot_reg.active_call_depth -= 1

	prev_ctx := _hot_active_user_ctx
	prev_alloc := _hot_active_allocator
	_hot_active_user_ctx               = context.user_ptr
	_hot_active_allocator              = context.allocator
	_hot_api_table.host_world          = ctx_world()
	_hot_api_table.host_allocator      = context.allocator
	_hot_api_table.host_temp_allocator = context.temp_allocator
	defer {
		_hot_active_user_ctx  = prev_ctx
		_hot_active_allocator = prev_alloc
	}

	limit := min(len(entities), 4)
	for ei := 0; ei < limit; ei += 1 {
		tH := entities[ei]
		cp := visual_script_capture_entity_checkpoint(tH)
		_hot_reg.preflight_checked_count += 1

		local_frame: hot.Hot_Call_Frame
		if cp.has_runner {
			if _, r := transform_get_comp(tH, VisualScriptRunner); r != nil {
				local_frame.inputs[0] = {pin_type = .Float, pass_mode = .Copy_Value,   val_f32 = r.param_a}
				local_frame.inputs[1] = {pin_type = .Float, pass_mode = .Copy_Value,   val_f32 = r.param_b}
				local_frame.inputs[2] = {pin_type = .Float, pass_mode = .By_Reference, ref_ptr = &r.state_accum}
				local_frame.inputs[3] = {pin_type = .Vec3,  pass_mode = .By_Reference, ref_ptr = &r.state_vec}
				local_frame.input_count = 4
			}
		}
		thunk := _Hot_Call_Thunk{
			fn    = fn,
			api   = &_hot_api_table,
			self  = transform_to_hot_entity(tH),
			dt    = 0.0,
			frame = &local_frame,
		}
		fault, exec_ok := crash_journal.sandbox_exec_with_timeout(_hot_call_thunk_proc, &thunk, _hot_reg.preflight_timeout_ms)
		corrupted_var := ""
		if exec_ok {
			corrupted_var, _ = visual_script_verify_and_repair_entity(tH, cp.pre_pos, cp.pre_rot, cp.pre_scale)
		}

		// Always restore live entity state so the dry-run leaves zero side effects!
		visual_script_restore_entity_checkpoint(&cp)
		visual_script_free_entity_checkpoint(&cp)

		if !exec_ok || corrupted_var != "" {
			_hot_reg.preflight_rejected_count += 1
			_hot_reg.rollback_count           += 1
			reason := ""
			ffile  := source_file
			fline  := i32(1)
			fcode  := u32(0xC0000374)
			if !exec_ok {
				reason = crash_journal.sandbox_fault_reason(&fault)
				if rf := crash_journal.sandbox_fault_file(&fault); rf != "" do ffile = rf
				fline = fault.line
				fcode = fault.code
				if reason == "" do reason = "Unhandled runtime exception during Shadow Pre-Flight"
			} else {
				reason = fmt.tprintf("Shadow Pre-Flight caught heap canary overflow on '%s'", corrupted_var)
			}

			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			_free_last_sandbox_fault()
			_hot_reg.last_fault = Hot_Sandbox_Fault_Report{
				has_fault = true,
				proc_name = strings.clone(proc_name),
				reason    = strings.clone(reason),
				file      = strings.clone(ffile),
				line      = fline,
				entity    = tH,
				code      = fcode,
			}
			context.allocator = prev_alloc
			return false, _hot_reg.last_fault.reason
		}
	}
	return true, ""
}

@(private = "file")
_rollback_probation_entry :: proc(entry: ^Hot_Proc_Entry, self_tH: Transform_Handle, reason: string, ffile: string, fline: i32, fcode: u32) {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	_free_last_sandbox_fault()
	_hot_reg.last_fault = Hot_Sandbox_Fault_Report{
		has_fault = true,
		proc_name = strings.clone(entry.name),
		reason    = strings.clone(reason),
		file      = strings.clone(ffile),
		line      = fline,
		entity    = self_tH,
		code      = fcode,
	}

	if entry.probation_ticks > 0 && entry.prev_good_fn != nil {
		entry.active_fn       = entry.prev_good_fn
		entry.hot_gen         = entry.prev_good_gen
		entry.probation_ticks = 0
		entry.faulted         = false
		entry.rolled_back     = true
		_hot_reg.rollback_count += 1
		_reclaim_superseded_libs()
		_set_hot_status(
			.Rolled_Back,
			fmt.tprintf("WolfGuard rolled back '%s' to Gen #%d after probation fault!", entry.name, entry.hot_gen),
			reason,
		)
		log.warning(fmt.tprintf("[Wolf Guard V2] Rolled back '%s' to known-good Gen #%d after fault (%s)", entry.name, entry.hot_gen, reason))
		return
	}

	entry.faulted         = true
	entry.probation_ticks = 0
	log.error(fmt.tprintf("[Sandbox] Caught runtime crash in '%s' (%s:%d): %s — procedure disarmed safely without crashing editor",
		entry.name, ffile, fline, reason))
}

@(private = "file")
_invoke_entry_sandboxed :: proc(idx: int, self_tH: Transform_Handle, dt: f32, frame: ^hot.Hot_Call_Frame) -> bool {
	if _hot_reg.quarantined do return false
	if idx < 0 || idx >= len(_hot_reg.entries) do return false
	entry := &_hot_reg.entries[idx]
	if entry.faulted || entry.active_fn == nil do return false

	_hot_reg.active_call_depth += 1
	defer _hot_reg.active_call_depth -= 1

	prev_ctx := _hot_active_user_ctx
	prev_alloc := _hot_active_allocator
	_hot_active_user_ctx = context.user_ptr
	_hot_active_allocator = context.allocator
	_hot_api_table.host_world          = ctx_world()
	_hot_api_table.host_allocator      = context.allocator
	_hot_api_table.host_temp_allocator = context.temp_allocator
	defer {
		_hot_active_user_ctx  = prev_ctx
		_hot_active_allocator = prev_alloc
	}

	in_probation := entry.probation_ticks > 0
	prob_cp: VG_Entity_Swap_Checkpoint
	if in_probation && Handle(self_tH).index != 0 {
		prob_cp = visual_script_capture_entity_checkpoint(self_tH)
	}
	defer if prob_cp.valid {
		visual_script_free_entity_checkpoint(&prob_cp)
	}

	// Snapshot finite Transform state before invoking native script so NaN/Inf explosions repair cleanly.
	pre_pos   := [3]f32{}
	pre_rot   := QUAT_IDENTITY
	pre_scale := [3]f32{1, 1, 1}
	if w := ctx_world(); w != nil && pool_valid(&w.transforms, Handle(self_tH)) {
		if t := pool_get(&w.transforms, Handle(self_tH)); t != nil {
			pre_pos   = t.position
			pre_rot   = t.rotation
			pre_scale = t.scale
		}
	}

	local_frame: hot.Hot_Call_Frame
	f_ptr := frame != nil ? frame : &local_frame
	thunk := _Hot_Call_Thunk{
		fn    = entry.active_fn,
		api   = &_hot_api_table,
		self  = transform_to_hot_entity(self_tH),
		dt    = dt,
		frame = f_ptr,
	}
	fault, ok := crash_journal.sandbox_exec_with_timeout(_hot_call_thunk_proc, &thunk, _hot_reg.live_timeout_ms)
	if !ok {
		if prob_cp.valid {
			visual_script_restore_entity_checkpoint(&prob_cp)
		}
		reason := crash_journal.sandbox_fault_reason(&fault)
		ffile  := crash_journal.sandbox_fault_file(&fault)
		if reason == "" do reason = "Unhandled runtime exception inside hot cartridge"
		if ffile == ""  do ffile  = entry.source_file
		_rollback_probation_entry(entry, self_tH, reason, ffile, fault.line, fault.code)
		return false
	}

	// Post-call runtime integrity scrubber: verify heap canaries and sanitize NaN/Inf Transforms.
	corrupted_var, nan_repaired := visual_script_verify_and_repair_entity(self_tH, pre_pos, pre_rot, pre_scale)
	if nan_repaired {
		log.warning(fmt.tprintf("[Wolf Guard] Repaired NaN/Inf Transform written by '%s' before Physics/GPU corruption", entry.name))
	}
	if corrupted_var != "" {
		if prob_cp.valid {
			visual_script_restore_entity_checkpoint(&prob_cp)
		}
		msg := fmt.tprintf("Heap buffer overflow detected (canary smashed on variable '%s')", corrupted_var)
		_rollback_probation_entry(entry, self_tH, msg, entry.source_file, 1, 0xC0000374)
		return false
	}

	if entry.probation_ticks > 0 {
		entry.probation_ticks -= 1
		if entry.probation_ticks == 0 && _hot_reg.active_call_depth <= 1 {
			_reclaim_superseded_libs()
		}
	}
	return true
}

hot_cartridge_set_preflight_enabled :: proc(enabled: bool) {
	_ensure_hot_init()
	_hot_reg.preflight_enabled = enabled
}

hot_cartridge_is_preflight_enabled :: proc() -> bool {
	_ensure_hot_init()
	return _hot_reg.preflight_enabled
}

hot_cartridge_set_sandbox_timeouts :: proc(preflight_ms, live_ms: i32) {
	_ensure_hot_init()
	_hot_reg.preflight_initialized = true
	_hot_reg.preflight_timeout_ms  = max(preflight_ms, i32(0))
	_hot_reg.live_timeout_ms       = max(live_ms, i32(0))
}

hot_cartridge_v2_stats :: proc() -> Hot_Cartridge_V2_Stats {
	return Hot_Cartridge_V2_Stats{
		last_build_mode    = _hot_reg.last_build_mode,
		migrated_blobs     = visual_script_migrated_blob_count(),
		preflight_checked  = _hot_reg.preflight_checked_count,
		preflight_rejected = _hot_reg.preflight_rejected_count,
		rollback_count     = _hot_reg.rollback_count,
		dirty_unit_name    = _hot_reg.dirty_unit_name,
	}
}

// Swaps a single registered hot procedure in-memory with full Shadow Pre-Flight & WolfGuard Probation Rollback.
hot_proc_swap_fn :: proc(name: string, new_fn: hot.Hot_Proc_Fn, new_gen: int = -1) -> bool {
	_ensure_hot_init()
	if name == "" || new_fn == nil do return false
	slot := hot_proc_slot_index(name, true)
	if slot < 0 do return false
	idx := int(slot)

	prev_gen := _hot_reg.generation
	cand_gen := new_gen >= 0 ? new_gen : (prev_gen + 1)
	_hot_reg.generation = cand_gen
	pf_ok, pf_reason := _preflight_validate_candidate(name, _hot_reg.entries[idx].source_file, new_fn)
	if !pf_ok {
		_hot_reg.generation = prev_gen
		_set_hot_status(.Rolled_Back, fmt.tprintf("Pre-Flight blocked faulty swap for '%s' — kept Gen #%d!", name, prev_gen), pf_reason)
		return false
	}

	e := &_hot_reg.entries[idx]
	if !e.faulted && e.active_fn != nil {
		e.prev_good_fn  = e.active_fn
		e.prev_good_gen = e.hot_gen
	}
	e.active_fn       = new_fn
	e.hot_gen         = cand_gen
	e.probation_ticks = e.prev_good_fn != nil ? HOT_V2_PROBATION_TICKS : 0
	e.faulted         = false
	e.rolled_back     = false
	_set_hot_status(.Swapped_OK, fmt.tprintf("Hot-Swapped '%s' (Gen #%d)", name, cand_gen), "")
	return true
}

hot_cartridge_set_quarantined :: proc(q: bool) {
	_ensure_hot_init()
	_hot_reg.quarantined = q
}

hot_cartridge_is_quarantined :: proc() -> bool {
	return _hot_reg.quarantined
}

@(private = "file")
_free_last_sandbox_fault :: proc() {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	if _hot_reg.last_fault.proc_name != "" do delete(_hot_reg.last_fault.proc_name)
	if _hot_reg.last_fault.reason    != "" do delete(_hot_reg.last_fault.reason)
	if _hot_reg.last_fault.file      != "" do delete(_hot_reg.last_fault.file)
	_hot_reg.last_fault = {}
}

hot_cartridge_clear_faults :: proc() {
	subsystem_rearm_all()
	if !_hot_reg.initialized do return
	context.allocator = runtime.default_allocator()
	for &e in _hot_reg.entries {
		e.faulted     = false
		e.rolled_back = false
	}
	_hot_reg.quarantined = false
	_free_last_sandbox_fault()
}

hot_cartridge_last_sandbox_fault :: proc() -> Hot_Sandbox_Fault_Report {
	return _hot_reg.last_fault
}

// Direct O(1) (`~1.5 ns`) invocation by immortal `slot_idx` — survives `F7` DLL hot-swaps!
hot_proc_invoke_slot :: proc(slot_idx: i32, self_tH: Transform_Handle, dt: f32, frame: ^hot.Hot_Call_Frame) -> bool {
	_ensure_hot_init()
	return _invoke_entry_sandboxed(int(slot_idx), self_tH, dt, frame)
}

// Invokes a registered `@(hot_proc)` or transpiled `.mhgraph` procedure.
hot_proc_invoke :: proc(name: string, self_tH: Transform_Handle, dt: f32, frame: ^hot.Hot_Call_Frame) -> bool {
	_ensure_hot_init()
	idx, ok := _hot_reg.by_name[name]
	if !ok do return false
	return _invoke_entry_sandboxed(idx, self_tH, dt, frame)
}

hot_cartridge_loaded_lib_count :: proc() -> int {
	if !_hot_reg.initialized do return 0
	return len(_hot_reg.loaded_libs)
}

// Synchronizes and returns the host Engine_Hot_API vtable for direct script/test contexts.
hot_cartridge_api :: proc() -> ^hot.Engine_Hot_API {
	_ensure_hot_init()
	_hot_active_user_ctx               = context.user_ptr
	_hot_active_allocator              = context.allocator
	_hot_api_table.host_world          = ctx_world()
	_hot_api_table.host_allocator      = context.allocator
	_hot_api_table.host_temp_allocator = context.temp_allocator
	return &_hot_api_table
}

@(private = "file")
_is_auto_numbered_cartridge_path :: proc(path: string) -> bool {
	if path == "" do return false
	base := strings.to_lower(filepath.base(path), context.temp_allocator)
	prefix :: "hot_cartridge_"
	if !strings.has_prefix(base, prefix) || len(base) <= len(prefix) do return false
	c := base[len(prefix)]
	return c >= '0' && c <= '9'
}

@(private = "file")
_unload_and_cleanup_lib :: proc(entry: _Loaded_Cartridge_Lib) {
	if entry.lib != nil {
		_ = dynlib.unload_library(entry.lib)
	}
	if entry.dll_path != "" && _is_auto_numbered_cartridge_path(entry.dll_path) {
		_ = os.remove(entry.dll_path)
		stem := entry.dll_path
		for ext in ([?]string{".dll", ".dylib", ".so"}) {
			if strings.has_suffix(strings.to_lower(stem, context.temp_allocator), ext) {
				stem = stem[:len(stem) - len(ext)]
				break
			}
		}
		for sidecar in ([?]string{".pdb", ".lib", ".exp", ".rdi"}) {
			_ = os.remove(fmt.tprintf("%s%s", stem, sidecar))
		}
	}
}

@(private = "file")
_flush_pending_dll_unloads :: proc() {
	if _hot_reg.active_call_depth > 0 || len(_hot_reg.pending_unload_libs) == 0 do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	for u in _hot_reg.pending_unload_libs {
		_unload_and_cleanup_lib(u)
		if u.dll_path != "" do delete(u.dll_path)
	}
	clear(&_hot_reg.pending_unload_libs)
}

@(private = "file")
_clear_file_hash_map :: proc(m: ^map[string]u64) {
	if m == nil || m^ == nil do return
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	for k, _ in m^ {
		delete(k)
	}
	clear(m)
}

// Loads a compiled `hot_cartridge_<N>.dll` and atomically swaps every exported
// `@(hot_proc)` / `@(hot_script)` / `.mhgraph` procedure pointer in `< 1 ms` without touching World or VRAM!
hot_cartridge_load_dll :: proc(dll_path: string) -> (swapped_count: int, ok: bool) {
	_ensure_hot_init()
	if g_hot_cartridge_pre_load_hook != nil {
		g_hot_cartridge_pre_load_hook()
	}
	lib, loaded := dynlib.load_library(dll_path)
	if !loaded {
		_set_hot_status(.Compile_Failed, fmt.tprintf("Failed to load cartridge DLL: %s", dll_path), "")
		return 0, false
	}

	// Optional schema-hash guard exported by the cartridge (`mh_hot_cartridge_schema_hash`).
	if sym_hash, has_hash := dynlib.symbol_address(lib, "mh_hot_cartridge_schema_hash"); has_hash && sym_hash != nil {
		hash_fn := cast(proc "c" () -> u64)sym_hash
		dll_hash := hash_fn()
		if _hot_reg.boot_schema_hash != 0 && dll_hash != 0 && dll_hash != _hot_reg.boot_schema_hash {
			_ = dynlib.unload_library(lib)
			_set_hot_status(.Schema_Changed, "Component struct layout changed — click Relaunch (RAM Handoff) to apply!", "")
			return 0, false
		}
	}

	sym_query, found := dynlib.symbol_address(lib, "mh_hot_cartridge_query")
	if !found || sym_query == nil {
		_ = dynlib.unload_library(lib)
		_set_hot_status(.Compile_Failed, "Cartridge DLL missing `mh_hot_cartridge_query` export", "")
		return 0, false
	}

	is_partial := false
	if sym_part, has_part := dynlib.symbol_address(lib, "mh_hot_cartridge_partial"); has_part && sym_part != nil {
		part_fn := cast(hot.Hot_Cartridge_Partial_Fn)sym_part
		is_partial = part_fn()
	}

	_Exported_Pair :: struct {
		name: string,
		fn:   hot.Hot_Proc_Fn,
	}
	exported := make([dynamic]_Exported_Pair, 0, 32, context.temp_allocator)
	query_fn := cast(hot.Hot_Cartridge_Query_Fn)sym_query
	for q_i: i32 = 0; ; q_i += 1 {
		c_name: cstring = nil
		fn_ptr: hot.Hot_Proc_Fn = nil
		if !query_fn(q_i, &c_name, &fn_ptr) do break
		if c_name == nil || fn_ptr == nil do continue
		append(&exported, _Exported_Pair{name = strings.clone(string(c_name), context.temp_allocator), fn = fn_ptr})
	}

	// V2 Shadow Sandbox Pre-Flight: dry-run validate against live entity checkpoints before committing swap!
	prev_gen := _hot_reg.generation
	cand_gen := prev_gen + 1
	_hot_reg.generation = cand_gen
	for exp in exported {
		src_file := ""
		if e_idx, ex := _hot_reg.by_name[exp.name]; ex {
			src_file = _hot_reg.entries[e_idx].source_file
		}
		pf_ok, pf_reason := _preflight_validate_candidate(exp.name, src_file, exp.fn)
		if !pf_ok {
			_hot_reg.generation = prev_gen
			_unload_and_cleanup_lib(_Loaded_Cartridge_Lib{lib = lib, gen = cand_gen, dll_path = dll_path})
			_set_hot_status(
				.Rolled_Back,
				fmt.tprintf("Pre-Flight blocked crash in '%s' — kept Gen #%d live!", exp.name, prev_gen),
				pf_reason,
			)
			log.warningf("[Wolf Guard V2] Shadow Pre-Flight rejected %s ('%s': %s) — previous cartridge kept active", dll_path, exp.name, pf_reason)
			return 0, false
		}
	}

	// Copy any .rodata cstrings held in blackboards to host buffers before superseding old DLLs.
	visual_script_scrub_external_cstrings()

	{
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		defer context.allocator = prev_alloc

		gen := cand_gen
		append(&_hot_reg.loaded_libs, _Loaded_Cartridge_Lib{
			lib      = lib,
			gen      = gen,
			dll_path = strings.clone(dll_path),
		})

		swapped_indices := make(map[int]bool, max(len(exported), 8), context.temp_allocator)
		for exp in exported {
			if idx, exists := _hot_reg.by_name[exp.name]; exists {
				e := &_hot_reg.entries[idx]
				if !e.faulted && e.active_fn != nil {
					e.prev_good_fn  = e.active_fn
					e.prev_good_gen = e.hot_gen
				}
				e.active_fn       = exp.fn
				e.hot_gen         = gen
				e.probation_ticks = e.prev_good_fn != nil ? HOT_V2_PROBATION_TICKS : 0
				e.faulted         = false
				e.rolled_back     = false
				swapped_indices[idx] = true
			} else {
				cname := strings.clone(exp.name)
				nidx  := len(_hot_reg.entries)
				append(&_hot_reg.entries, Hot_Proc_Entry{
					name      = cname,
					static_fn = nil,
					active_fn = exp.fn,
					hot_gen   = gen,
				})
				_hot_reg.by_name[cname] = nidx
				swapped_indices[nidx] = true
			}
			swapped_count += 1
		}

		// For full/package cartridges ONLY (never V2 partial micro-cartridges!), revert deleted procs to static_fn.
		if !is_partial {
			for &e, ei in _hot_reg.entries {
				if e.hot_gen > 0 && !(ei in swapped_indices) {
					e.active_fn       = e.static_fn
					e.hot_gen         = 0
					e.probation_ticks = 0
					e.faulted         = false
					e.rolled_back     = false
				}
			}
		}

		_reclaim_superseded_libs()
	}

	_flush_pending_dll_unloads()
	crash_journal.refresh_symbols()
	_hot_reg.quarantined = false
	subsystem_rearm_on_hot_swap()
	_free_last_sandbox_fault()
	return swapped_count, true
}

// Pure merge helper for V2 partial micro-cartridges vs full cartridges (exposed for headless unit tests).
hot_cartridge_apply_proc_patch :: proc(
	exported_names: []string,
	exported_fns:   []hot.Hot_Proc_Fn,
	is_partial:     bool,
	new_gen:        int = -1,
) -> (swapped_count: int, ok: bool) {
	_ensure_hot_init()
	n := min(len(exported_names), len(exported_fns))
	prev_gen := _hot_reg.generation
	cand_gen := new_gen >= 0 ? new_gen : (prev_gen + 1)
	_hot_reg.generation = cand_gen

	for i := 0; i < n; i += 1 {
		if exported_names[i] == "" || exported_fns[i] == nil do continue
		src_file := ""
		if e_idx, ex := _hot_reg.by_name[exported_names[i]]; ex {
			src_file = _hot_reg.entries[e_idx].source_file
		}
		pf_ok, pf_reason := _preflight_validate_candidate(exported_names[i], src_file, exported_fns[i])
		if !pf_ok {
			_hot_reg.generation = prev_gen
			_set_hot_status(.Rolled_Back, fmt.tprintf("Pre-Flight blocked '%s'", exported_names[i]), pf_reason)
			return 0, false
		}
	}

	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	swapped_indices := make(map[int]bool, max(n, 4), context.temp_allocator)
	for i := 0; i < n; i += 1 {
		s_name := exported_names[i]
		fn_ptr := exported_fns[i]
		if s_name == "" || fn_ptr == nil do continue
		if idx, exists := _hot_reg.by_name[s_name]; exists {
			e := &_hot_reg.entries[idx]
			if !e.faulted && e.active_fn != nil {
				e.prev_good_fn  = e.active_fn
				e.prev_good_gen = e.hot_gen
			}
			e.active_fn       = fn_ptr
			e.hot_gen         = cand_gen
			e.probation_ticks = e.prev_good_fn != nil ? HOT_V2_PROBATION_TICKS : 0
			e.faulted         = false
			e.rolled_back     = false
			swapped_indices[idx] = true
		} else {
			cname := strings.clone(s_name)
			nidx  := len(_hot_reg.entries)
			append(&_hot_reg.entries, Hot_Proc_Entry{
				name      = cname,
				static_fn = nil,
				active_fn = fn_ptr,
				hot_gen   = cand_gen,
			})
			_hot_reg.by_name[cname] = nidx
			swapped_indices[nidx] = true
		}
		swapped_count += 1
	}

	if !is_partial {
		for &e, ei in _hot_reg.entries {
			if e.hot_gen > 0 && !(ei in swapped_indices) {
				e.active_fn       = e.static_fn
				e.hot_gen         = 0
				e.probation_ticks = 0
				e.faulted         = false
				e.rolled_back     = false
			}
		}
	}
	return swapped_count, true
}

// Unloads all dynamically loaded cartridge DLLs and reverts active pointers to static procs.
hot_cartridge_unload_all :: proc() {
	if !_hot_reg.initialized do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	if _hot_reg.build_pending {
		bg_process_kill(&_hot_reg.build_proc)
		_hot_reg.build_pending = false
	}
	_hot_reg.rebuild_queued      = false
	_hot_reg.rebuild_queued_full = false
	visual_script_scrub_external_cstrings()
	for &e in _hot_reg.entries {
		e.active_fn       = e.static_fn
		e.prev_good_fn    = e.static_fn
		e.hot_gen         = 0
		e.prev_good_gen   = 0
		e.probation_ticks = 0
		e.rolled_back     = false
	}
	for entry in _hot_reg.pending_unload_libs {
		_unload_and_cleanup_lib(entry)
		if entry.dll_path != "" do delete(entry.dll_path)
	}
	clear(&_hot_reg.pending_unload_libs)
	for entry in _hot_reg.loaded_libs {
		_unload_and_cleanup_lib(entry)
		if entry.dll_path != "" do delete(entry.dll_path)
	}
	clear(&_hot_reg.loaded_libs)
}

// Frees all hot-cartridge registry allocations and unloads loaded cartridge DLLs at shutdown.
hot_cartridge_shutdown :: proc() {
	if !_hot_reg.initialized do return
	hot_cartridge_unload_all()
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	for e in _hot_reg.entries {
		if e.name != "" do delete(e.name)
		if e.source_file != "" do delete(e.source_file)
	}
	delete(_hot_reg.entries)
	delete(_hot_reg.by_name)
	delete(_hot_reg.loaded_libs)
	delete(_hot_reg.pending_unload_libs)

	for m in _hot_reg.sig_metas {
		if m.proc_name != "" do delete(m.proc_name)
		if m.display_title != "" do delete(m.display_title)
		if m.namespace_name != "" do delete(m.namespace_name)
		if m.doc_comment != "" do delete(m.doc_comment)
		if m.source_proc_name != "" do delete(m.source_proc_name)
		for p in m.pins {
			if p.name != "" do delete(p.name)
			if p.custom_type != "" do delete(p.custom_type)
		}
		if len(m.pins) > 0 do delete(m.pins)
	}
	delete(_hot_reg.sig_metas)
	delete(_hot_reg.sig_by_name)

	_clear_file_hash_map(&_hot_reg.file_hashes)
	delete(_hot_reg.file_hashes)
	_clear_file_hash_map(&_hot_reg.pending_file_hashes)
	delete(_hot_reg.pending_file_hashes)

	if _hot_reg.last_message != "" do delete(_hot_reg.last_message)
	if _hot_reg.last_stderr != "" do delete(_hot_reg.last_stderr)
	if _hot_reg.build_target_dll != "" do delete(_hot_reg.build_target_dll)
	if _hot_reg.build_err_file != "" do delete(_hot_reg.build_err_file)
	if _hot_reg.dirty_unit_name != "" do delete(_hot_reg.dirty_unit_name)
	_free_last_sandbox_fault()
	_hot_reg = {}
}

@(private = "file")
_set_hot_status :: proc(st: Hot_Reload_Status, msg: string, err_detail: string) {
	context.allocator = runtime.default_allocator()
	_hot_reg.status = st
	if _hot_reg.last_message != "" do delete(_hot_reg.last_message)
	if _hot_reg.last_stderr  != "" do delete(_hot_reg.last_stderr)
	_hot_reg.last_message = msg != "" ? strings.clone(msg) : ""
	_hot_reg.last_stderr  = err_detail != "" ? strings.clone(err_detail) : ""
}

hot_cartridge_clear_status :: proc() {
	_set_hot_status(.Idle, "", "")
}

hot_cartridge_status :: proc() -> (status: Hot_Reload_Status, generation: int, last_ms: f32, msg: string, stderr_text: string) {
	return _hot_reg.status, _hot_reg.generation, _hot_reg.last_swap_ms, _hot_reg.last_message, _hot_reg.last_stderr
}

hot_cartridge_is_compiling :: proc() -> bool {
	return _hot_reg.build_pending
}

hot_cartridge_has_queued_rebuild :: proc() -> bool {
	return _hot_reg.rebuild_queued
}

hot_cartridge_decide_trigger :: proc(build_pending, prev_queued, prev_full, req_full: bool) -> (start_now, next_queued, next_full: bool) {
	if build_pending {
		return false, true, prev_full || req_full
	}
	return true, prev_queued, prev_full
}

hot_cartridge_next_generation :: proc() -> int {
	_ensure_hot_init()
	return _hot_reg.generation + 1
}

// Resolves Odin compiler binary: bundled `<repo>/tools/odin/` first for standalone portability,
// then `ODIN_ROOT`, then `PATH`.
resolve_odin_binary :: proc(allocator := context.temp_allocator) -> string {
	path, _ := resolve_host_tool("odin", "tools/odin", "", true, allocator)
	return path
}

@(private = "file")
_fnv1a_str :: #force_inline proc "contextless" (h_in: u64, s: string) -> u64 {
	h := h_in
	for i := 0; i < len(s); i += 1 {
		h ~= u64(s[i])
		h *= 0x100000001b3
	}
	h ~= 0xff
	h *= 0x100000001b3
	return h
}

@(private = "file")
_Hot_Reload_Hook :: struct {
	proc_name:         string,
	state_type:        string,
	has_migrated_flag: bool,
}

@(private = "file")
_Scanned_Script_File :: struct {
	rel_key:        string,
	abs_path:       string,
	file_name:      string,
	pkg_alias:      string,
	content_hash:   u64,
	hot_procs:      []string,
	scripts:        []Hot_Script_Decl,
	reloads:        []_Hot_Reload_Hook,
	bp_sig_hash:    u64,
	has_bp_node:    bool,
	is_generated:   bool,
	self_contained: bool,
}

@(private = "file")
_parse_proc_param_types :: proc(param_src: string, allocator := context.temp_allocator) -> []string {
	trimmed := strings.trim_space(param_src)
	if trimmed == "" do return nil

	raw_segs := make([dynamic]string, 0, 4, context.temp_allocator)
	depth := 0
	seg_start := 0
	for i := 0; i < len(trimmed); i += 1 {
		c := trimmed[i]
		if c == '(' || c == '[' || c == '{' do depth += 1
		else if (c == ')' || c == ']' || c == '}') && depth > 0 do depth -= 1
		else if c == ',' && depth == 0 {
			s := strings.trim_space(trimmed[seg_start:i])
			if s != "" do append(&raw_segs, s)
			seg_start = i + 1
		}
	}
	if seg_start < len(trimmed) {
		last_s := strings.trim_space(trimmed[seg_start:])
		if last_s != "" do append(&raw_segs, last_s)
	}
	if len(raw_segs) == 0 do return nil

	types := make([]string, len(raw_segs), allocator)
	pending_type := ""
	for i := len(raw_segs) - 1; i >= 0; i -= 1 {
		seg := raw_segs[i]
		if eq_i := strings.index_byte(seg, '='); eq_i > 0 {
			seg = strings.trim_space(seg[:eq_i])
		}
		if col_i := strings.index_byte(seg, ':'); col_i >= 0 {
			t_part := strings.trim_space(seg[col_i + 1:])
			if t_part != "" {
				pending_type = strings.clone(t_part, allocator)
			}
		}
		types[i] = pending_type
	}
	return types
}

@(private = "file")
_extract_state_ptr_type :: proc(type_str: string) -> (state_name: string, is_api: bool, ok: bool) {
	t := strings.trim_space(type_str)
	if !strings.has_prefix(t, "^") do return "", false, false
	inner := strings.trim_space(t[1:])
	if inner == "" do return "", false, false
	if inner == "Engine_Hot_API" || strings.has_suffix(inner, ".Engine_Hot_API") {
		return "", true, true
	}
	if dot := strings.last_index_byte(inner, '.'); dot >= 0 {
		inner = strings.trim_space(inner[dot + 1:])
	}
	return inner, false, inner != ""
}

// Scans a single Odin source buffer for `@(hot_proc)`, V2 `@(hot_script)`, `@(hot_reload)`, local `struct` declarations, and `@(bp_node)` hashes.
hot_cartridge_scan_v2_source :: proc(
	src:       string,
	fname:     string,
	pkg_alias: string,
	allocator := context.temp_allocator,
) -> (
	hot_procs:      []string,
	scripts:        []Hot_Script_Decl,
	bp_sig_hash:    u64,
	self_contained: bool,
) {
	procs_d, scripts_d, _, bp_h, _, sc := _scan_v2_source_internal(src, fname, pkg_alias, allocator)
	return procs_d, scripts_d, bp_h, sc
}

@(private = "file")
_scan_v2_source_internal :: proc(
	src:       string,
	fname:     string,
	pkg_alias: string,
	allocator := context.temp_allocator,
) -> (
	hot_procs:      []string,
	scripts:        []Hot_Script_Decl,
	reloads:        []_Hot_Reload_Hook,
	bp_sig_hash:    u64,
	has_bp_node:    bool,
	self_contained: bool,
) {
	syms       := make([dynamic]string, 0, 8, allocator)
	seen_syms  := make(map[string]bool, 8, context.temp_allocator)
	script_out := make([dynamic]Hot_Script_Decl, 0, 4, allocator)
	reload_out := make([dynamic]_Hot_Reload_Hook, 0, 4, allocator)
	local_structs := make(map[string]bool, 8, context.temp_allocator)

	bp_h: u64 = 0xcbf29ce484222325
	is_generated_bp := (fname == "bp_nodes_wrappers_generated.odin")

	saw_hot        := false
	saw_script     := false
	saw_reload     := false
	in_bp_attr     := false
	bp_attr_paren  := 0
	expect_bp_sig  := false
	bp_sig_paren   := 0

	capturing_sig  := false
	cap_is_reload  := false
	cap_proc_name  := ""
	cap_paren      := 0
	cap_started    := false
	cap_sb         := strings.builder_make(context.temp_allocator)

	for ln in strings.split_lines(src, context.temp_allocator) {
		tl := strings.trim_space(strings.trim_suffix(ln, "\r"))
		if code_end := strings.index(tl, "//"); code_end >= 0 {
			tl = strings.trim_space(tl[:code_end])
		}

		// Record local `My_State :: struct` declarations for V2 self-contained micro-unit detection
		if cc_i := strings.index(tl, "::"); cc_i > 0 {
			rhs := strings.trim_space(tl[cc_i + 2:])
			if strings.has_prefix(rhs, "struct") {
				lhs_name := strings.trim_space(tl[:cc_i])
				if lhs_name != "" {
					local_structs[lhs_name] = true
				}
			}
		}

		if capturing_sig {
			for ch_i := 0; ch_i < len(tl); ch_i += 1 {
				c := tl[ch_i]
				if c == '(' {
					if cap_started {
						strings.write_byte(&cap_sb, c)
					}
					cap_started = true
					cap_paren += 1
				} else if c == ')' && cap_started {
					cap_paren -= 1
					if cap_paren == 0 {
						p_types := _parse_proc_param_types(strings.to_string(cap_sb), context.temp_allocator)
						if cap_is_reload {
							if len(p_types) >= 1 {
								if st_t, is_api, ok := _extract_state_ptr_type(p_types[0]); ok && !is_api {
									has_mig := len(p_types) >= 2 && strings.contains(p_types[1], "bool")
									append(&reload_out, _Hot_Reload_Hook{
										proc_name         = strings.clone(cap_proc_name, allocator),
										state_type        = strings.clone(st_t, allocator),
										has_migrated_flag = has_mig,
									})
								}
							}
						} else if len(p_types) >= 1 {
							st_t, is_api, ok := _extract_state_ptr_type(p_types[0])
							if ok && is_api && len(p_types) >= 2 {
								if st2, is_api2, ok2 := _extract_state_ptr_type(p_types[1]); ok2 && !is_api2 {
									append(&script_out, Hot_Script_Decl{
										proc_name  = strings.clone(cap_proc_name, allocator),
										state_type = strings.clone(st2, allocator),
										pkg_alias  = strings.clone(pkg_alias, allocator),
										param_kind = .Api_State_Self_Dt,
									})
								}
							} else if ok && !is_api {
								pkind := Hot_Script_Param_Kind.State_Self_Dt
								if len(p_types) == 1 {
									pkind = .State_Only
								} else if len(p_types) == 2 {
									pkind = strings.contains(p_types[1], "Hot_Entity") ? .State_Self : .State_Dt
								}
								append(&script_out, Hot_Script_Decl{
									proc_name  = strings.clone(cap_proc_name, allocator),
									state_type = strings.clone(st_t, allocator),
									pkg_alias  = strings.clone(pkg_alias, allocator),
									param_kind = pkind,
								})
							}
						}
						capturing_sig = false
						strings.builder_reset(&cap_sb)
						break
					} else {
						strings.write_byte(&cap_sb, c)
					}
				} else if cap_started {
					strings.write_byte(&cap_sb, c)
				}
			}
			if capturing_sig {
				strings.write_byte(&cap_sb, ' ')
				continue
			}
		}

		if !is_generated_bp {
			if !in_bp_attr && !expect_bp_sig && strings.has_prefix(tl, "@(") && strings.contains(tl, "bp_node") {
				has_bp_node = true
				in_bp_attr = true
				bp_attr_paren = 0
				bp_h = _fnv1a_str(bp_h, fname)
			}
			if in_bp_attr {
				bp_h = _fnv1a_str(bp_h, tl)
				for ch_i := 0; ch_i < len(tl); ch_i += 1 {
					if tl[ch_i] == '(' do bp_attr_paren += 1
					else if tl[ch_i] == ')' && bp_attr_paren > 0 do bp_attr_paren -= 1
				}
				if bp_attr_paren == 0 {
					in_bp_attr = false
					expect_bp_sig = true
					bp_sig_paren = 0
				}
			} else if expect_bp_sig {
				if tl == "" {
					// wait for proc header or another attribute
				} else if strings.has_prefix(tl, "@(") {
					bp_h = _fnv1a_str(bp_h, tl)
				} else {
					sig_slice := tl
					body_opened := false
					for ch_i := 0; ch_i < len(tl); ch_i += 1 {
						c := tl[ch_i]
						if c == '(' do bp_sig_paren += 1
						else if c == ')' && bp_sig_paren > 0 do bp_sig_paren -= 1
						else if c == '{' && bp_sig_paren == 0 {
							sig_slice = strings.trim_right_space(tl[:ch_i])
							body_opened = true
							break
						}
					}
					bp_h = _fnv1a_str(bp_h, sig_slice)
					if body_opened {
						expect_bp_sig = false
					}
				}
			}
		}

		if strings.has_prefix(tl, "@(") {
			if strings.contains(tl, "hot_proc") {
				saw_hot = true
				if rest_i := strings.index(tl, "::"); rest_i > 0 {
					toks := strings.fields(tl[:rest_i], context.temp_allocator)
					if len(toks) > 0 {
						sym := toks[len(toks) - 1]
						if !(sym in seen_syms) {
							seen_syms[sym] = true
							append(&syms, strings.clone(sym, allocator))
						}
					}
					saw_hot = false
				}
				continue
			}
			if strings.contains(tl, "hot_script") {
				saw_script = true
				continue
			}
			if strings.contains(tl, "hot_reload") {
				saw_reload = true
				continue
			}
			if strings.contains(tl, "hot_state") {
				continue
			}
		}

		if saw_hot {
			if tl == "" do continue
			if rest_i := strings.index(tl, "::"); rest_i > 0 {
				sym := strings.trim_space(tl[:rest_i])
				if sym != "" && !(sym in seen_syms) {
					seen_syms[sym] = true
					append(&syms, strings.clone(sym, allocator))
				}
			}
			saw_hot = false
			continue
		}

		if saw_script || saw_reload {
			if tl == "" do continue
			is_rel := saw_reload
			saw_script = false
			saw_reload = false
			if rest_i := strings.index(tl, "::"); rest_i > 0 {
				pname := strings.trim_space(tl[:rest_i])
				after_cc := strings.trim_space(tl[rest_i + 2:])
				if pname != "" && strings.has_prefix(after_cc, "proc") {
					strings.builder_reset(&cap_sb)
					cap_proc_name = pname
					cap_is_reload = is_rel
					cap_paren     = 0
					cap_started   = false
					capturing_sig = true
					for ch_i := 4; ch_i < len(after_cc); ch_i += 1 {
						c := after_cc[ch_i]
						if c == '(' {
							if cap_started {
								strings.write_byte(&cap_sb, c)
							}
							cap_started = true
							cap_paren += 1
						} else if c == ')' && cap_started {
							cap_paren -= 1
							if cap_paren == 0 {
								p_types := _parse_proc_param_types(strings.to_string(cap_sb), context.temp_allocator)
								if cap_is_reload {
									if len(p_types) >= 1 {
										if st_t, is_api, ok := _extract_state_ptr_type(p_types[0]); ok && !is_api {
											has_mig := len(p_types) >= 2 && strings.contains(p_types[1], "bool")
											append(&reload_out, _Hot_Reload_Hook{
												proc_name         = strings.clone(cap_proc_name, allocator),
												state_type        = strings.clone(st_t, allocator),
												has_migrated_flag = has_mig,
											})
										}
									}
								} else if len(p_types) >= 1 {
									st_t, is_api, ok := _extract_state_ptr_type(p_types[0])
									if ok && is_api && len(p_types) >= 2 {
										if st2, is_api2, ok2 := _extract_state_ptr_type(p_types[1]); ok2 && !is_api2 {
											append(&script_out, Hot_Script_Decl{
												proc_name  = strings.clone(cap_proc_name, allocator),
												state_type = strings.clone(st2, allocator),
												pkg_alias  = strings.clone(pkg_alias, allocator),
												param_kind = .Api_State_Self_Dt,
											})
										}
									} else if ok && !is_api {
										pkind := Hot_Script_Param_Kind.State_Self_Dt
										if len(p_types) == 1 {
											pkind = .State_Only
										} else if len(p_types) == 2 {
											pkind = strings.contains(p_types[1], "Hot_Entity") ? .State_Self : .State_Dt
										}
										append(&script_out, Hot_Script_Decl{
											proc_name  = strings.clone(cap_proc_name, allocator),
											state_type = strings.clone(st_t, allocator),
											pkg_alias  = strings.clone(pkg_alias, allocator),
											param_kind = pkind,
										})
									}
								}
								capturing_sig = false
								strings.builder_reset(&cap_sb)
								break
							} else {
								strings.write_byte(&cap_sb, c)
							}
						} else if cap_started {
							strings.write_byte(&cap_sb, c)
						}
					}
				}
			}
		}
	}

	// Bind local `@(hot_reload)` hooks to matching `@(hot_script)` state types
	self_contained = true
	for &sc in script_out {
		if !(sc.state_type in local_structs) {
			self_contained = false
		}
		for rel in reload_out {
			if rel.state_type == sc.state_type {
				sc.reload_proc              = rel.proc_name
				sc.reload_has_migrated_flag = rel.has_migrated_flag
				break
			}
		}
	}

	slice.sort(syms[:])
	return syms[:], script_out[:], reload_out[:], (has_bp_node ? (bp_h != 0 ? bp_h : u64(1)) : u64(0)), has_bp_node, self_contained
}

@(private = "file")
_bind_package_reload_hooks :: proc(scripts: []Hot_Script_Decl, reloads: []_Hot_Reload_Hook) {
	for &sc in scripts {
		if sc.reload_proc != "" do continue
		for rel in reloads {
			if rel.state_type == sc.state_type {
				sc.reload_proc              = rel.proc_name
				sc.reload_has_migrated_flag = rel.has_migrated_flag
				break
			}
		}
	}
}

@(private = "file")
_scan_hot_dir_files :: proc(
	dir:        string,
	rel_prefix: string,
	pkg_alias:  string,
	allocator := context.temp_allocator,
) -> (
	hot_syms:    []string,
	scripts:     []Hot_Script_Decl,
	bp_sig_hash: u64,
	files:       []_Scanned_Script_File,
) {
	if dir == "" || !os.is_dir(dir) do return nil, nil, 0, nil
	dh, derr := os.open(dir)
	if derr != nil do return nil, nil, 0, nil
	entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
	os.close(dh)
	if rerr != nil do return nil, nil, 0, nil

	file_names := make([dynamic]string, 0, len(entries), context.temp_allocator)
	for ce in entries {
		if ce.type == .Directory || !strings.has_suffix(ce.name, ".odin") do continue
		append(&file_names, ce.name)
	}
	slice.sort(file_names[:])

	all_syms    := make([dynamic]string, 0, 16, allocator)
	seen_syms   := make(map[string]bool, 16, context.temp_allocator)
	all_scripts := make([dynamic]Hot_Script_Decl, 0, 8, allocator)
	all_reloads := make([dynamic]_Hot_Reload_Hook, 0, 4, context.temp_allocator)
	file_out    := make([dynamic]_Scanned_Script_File, 0, len(file_names), allocator)

	bp_h: u64 = 0xcbf29ce484222325
	any_bp := false

	for fname in file_names {
		fp, _ := filepath.join({dir, fname}, allocator)
		raw, rerr2 := os.read_entire_file(fp, context.temp_allocator)
		if rerr2 != nil do continue

		src_str := string(raw)
		content_h := _fnv1a_str(0xcbf29ce484222325, src_str)
		if content_h == 0 do content_h = 1

		f_procs, f_scripts, f_reloads, f_bp_h, f_has_bp, f_sc := _scan_v2_source_internal(src_str, fname, pkg_alias, allocator)
		if f_has_bp {
			any_bp = true
			bp_h = _fnv1a_str(bp_h, fmt.tprintf("%s:%016x", fname, f_bp_h))
		}
		for p in f_procs {
			if !(p in seen_syms) {
				seen_syms[p] = true
				append(&all_syms, p)
			}
		}
		for sc in f_scripts {
			append(&all_scripts, sc)
		}
		for rl in f_reloads {
			append(&all_reloads, rl)
		}
		append(&file_out, _Scanned_Script_File{
			rel_key        = fmt.aprintf("%s/%s", rel_prefix, fname, allocator = allocator),
			abs_path       = fp,
			file_name      = strings.clone(fname, allocator),
			pkg_alias      = strings.clone(pkg_alias, allocator),
			content_hash   = content_h,
			hot_procs      = f_procs,
			scripts        = f_scripts,
			reloads        = f_reloads,
			bp_sig_hash    = f_bp_h,
			has_bp_node    = f_has_bp,
			is_generated   = (fname == "bp_nodes_wrappers_generated.odin" || strings.has_suffix(fname, "_generated.odin")),
			self_contained = f_sc,
		})
	}

	_bind_package_reload_hooks(all_scripts[:], all_reloads[:])
	slice.sort(all_syms[:])
	return all_syms[:], all_scripts[:], (any_bp ? (bp_h != 0 ? bp_h : u64(1)) : u64(0)), file_out[:]
}

// Scans a `hot_scripts` directory for sorted `@(hot_proc)` symbol names and a deterministic
// signature hash of any non-generated `@(bp_node)` declarations (used for auto-`--fast` detection).
hot_cartridge_scan_dir_symbols :: proc(dir: string, allocator := context.temp_allocator) -> (hot_syms: []string, bp_sig_hash: u64) {
	syms, _, bp_h, _ := _scan_hot_dir_files(dir, "hot_scripts", "hot_scripts", allocator)
	return syms, bp_h
}

// Pure V2 dirty-file detector comparing previous content hashes against current content hashes.
hot_cartridge_detect_dirty_files :: proc(
	prev_hashes: map[string]u64,
	cur_hashes:  map[string]u64,
	allocator := context.temp_allocator,
) -> (dirty_keys: []string, deleted_count: int) {
	if len(prev_hashes) == 0 do return nil, 0
	dirty := make([dynamic]string, 0, 4, allocator)
	for k, h in cur_hashes {
		if old_h, exists := prev_hashes[k]; !exists || old_h != h {
			append(&dirty, strings.clone(k, allocator))
		}
	}
	for k, _ in prev_hashes {
		if !(k in cur_hashes) {
			deleted_count += 1
		}
	}
	slice.sort(dirty[:])
	return dirty[:], deleted_count
}

Hot_Cartridge_Import :: struct {
	alias:       string,
	import_path: string,
}

Hot_Cartridge_Sym :: struct {
	name:      string,
	pkg_alias: string,
}

@(private = "file")
_Fast_Cartridge_Import :: Hot_Cartridge_Import

@(private = "file")
_Fast_Cartridge_Sym :: Hot_Cartridge_Sym

// Emits the complete Odin source for `cartridge_generated.odin` including V2 `@(hot_script)` shims & `mh_hot_cartridge_partial`.
hot_cartridge_build_wrapper_source :: proc(
	pkg_name:    string,
	imports:     []Hot_Cartridge_Import,
	syms:        []Hot_Cartridge_Sym,
	scripts:     []Hot_Script_Decl,
	schema_hash: u64,
	target_gen:  int,
	is_partial:  bool,
	allocator := context.temp_allocator,
) -> string {
	used_aliases := make(map[string]bool, len(imports) + 2, context.temp_allocator)
	for s in syms {
		used_aliases[s.pkg_alias] = true
	}
	for sc in scripts {
		used_aliases[sc.pkg_alias] = true
	}

	sb := strings.builder_make(allocator)
	fmt.sbprintf(&sb, "package %s\n\n", pkg_name)
	strings.write_string(&sb, "// Code generated by hot_cartridge V2 builder. Do not edit.\n\n")
	strings.write_string(&sb, "import hot \"haati:engine/hot_api\"\n")
	for imp in imports {
		if used_aliases[imp.alias] {
			fmt.sbprintf(&sb, "import %s %q\n", imp.alias, imp.import_path)
		}
	}
	strings.write_string(&sb, "\n")

	for sc in scripts {
		fmt.sbprintf(&sb, "_hotscript_shim_%s :: proc \"c\" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, _frame: ^hot.Hot_Call_Frame) {{\n", sc.proc_name)
		strings.write_string(&sb, "\t_ = _frame\n")
		strings.write_string(&sb, "\tcontext = hot.make_script_context(api)\n")
		fmt.sbprintf(&sb, "\tst, sres := hot.state_v2_api(api, self, %s.%s, %q, %d)\n", sc.pkg_alias, sc.state_type, sc.state_type, max(target_gen, 1))
		strings.write_string(&sb, "\tif st == nil do return\n")
		if sc.reload_proc != "" {
			strings.write_string(&sb, "\tif sres.gen_advanced {\n")
			if sc.reload_has_migrated_flag {
				fmt.sbprintf(&sb, "\t\t%s.%s(st, sres.was_migrated)\n", sc.pkg_alias, sc.reload_proc)
			} else {
				fmt.sbprintf(&sb, "\t\t%s.%s(st)\n", sc.pkg_alias, sc.reload_proc)
			}
			strings.write_string(&sb, "\t}\n")
		} else {
			strings.write_string(&sb, "\t_ = sres\n")
		}
		switch sc.param_kind {
		case .State_Self_Dt:
			fmt.sbprintf(&sb, "\t%s.%s(st, self, dt)\n", sc.pkg_alias, sc.proc_name)
		case .Api_State_Self_Dt:
			fmt.sbprintf(&sb, "\t%s.%s(api, st, self, dt)\n", sc.pkg_alias, sc.proc_name)
		case .State_Dt:
			strings.write_string(&sb, "\t_ = self\n")
			fmt.sbprintf(&sb, "\t%s.%s(st, dt)\n", sc.pkg_alias, sc.proc_name)
		case .State_Self:
			strings.write_string(&sb, "\t_ = dt\n")
			fmt.sbprintf(&sb, "\t%s.%s(st, self)\n", sc.pkg_alias, sc.proc_name)
		case .State_Only:
			strings.write_string(&sb, "\t_ = self\n\t_ = dt\n")
			fmt.sbprintf(&sb, "\t%s.%s(st)\n", sc.pkg_alias, sc.proc_name)
		}
		strings.write_string(&sb, "}\n\n")
	}

	_Out_Entry :: struct {
		name: string,
		expr: string,
	}
	out_entries := make([dynamic]_Out_Entry, 0, len(syms) + len(scripts), context.temp_allocator)
	seen_export := make(map[string]bool, len(syms) + len(scripts), context.temp_allocator)
	for s in syms {
		if !(s.name in seen_export) {
			seen_export[s.name] = true
			append(&out_entries, _Out_Entry{name = s.name, expr = fmt.tprintf("%s.%s", s.pkg_alias, s.name)})
		}
	}
	for sc in scripts {
		if !(sc.proc_name in seen_export) {
			seen_export[sc.proc_name] = true
			append(&out_entries, _Out_Entry{name = sc.proc_name, expr = fmt.tprintf("_hotscript_shim_%s", sc.proc_name)})
		}
	}

	strings.write_string(&sb, "_Entry :: struct {\n\tname: cstring,\n\tfn:   hot.Hot_Proc_Fn,\n}\n\n")
	fmt.sbprintf(&sb, "@(rodata)\n_ENTRIES := [%d]_Entry{{\n", len(out_entries))
	for oe in out_entries {
		fmt.sbprintf(&sb, "\t{{%q, %s}},\n", oe.name, oe.expr)
	}
	strings.write_string(&sb, "}\n\n")
	fmt.sbprintf(&sb, "@(export)\nmh_hot_cartridge_partial :: proc \"c\" () -> bool {{\n\treturn %s\n}}\n\n", is_partial ? "true" : "false")
	fmt.sbprintf(&sb, "@(export)\nmh_hot_cartridge_schema_hash :: proc \"c\" () -> u64 {{\n\treturn 0x%016x\n}}\n\n", schema_hash)
	strings.write_string(&sb, "@(export)\nmh_hot_cartridge_query :: proc \"c\" (index: i32, out_name: ^cstring, out_fn: ^hot.Hot_Proc_Fn) -> bool {\n\tif index < 0 || int(index) >= len(_ENTRIES) do return false\n\tif out_name != nil do out_name^ = _ENTRIES[index].name\n\tif out_fn   != nil do out_fn^   = _ENTRIES[index].fn\n\treturn true\n}\n")

	return strings.to_string(sb)
}

@(private = "file")
_hot_cartridge_write_wrapper_file :: proc(
	wrapper_path: string,
	pkg_name:     string,
	imports:      []_Fast_Cartridge_Import,
	syms:         []_Fast_Cartridge_Sym,
	scripts:      []Hot_Script_Decl,
	schema_hash:  u64,
	target_gen:   int,
	is_partial:   bool,
) -> bool {
	{
		prev_alloc := context.allocator
		context.allocator = context.temp_allocator
		parent_dir := filepath.dir(wrapper_path)
		context.allocator = prev_alloc
		if parent_dir != "" do _ = os.make_directory_all(parent_dir)
	}
	content := hot_cartridge_build_wrapper_source(
		pkg_name,
		imports,
		syms,
		scripts,
		schema_hash,
		target_gen,
		is_partial,
		context.temp_allocator,
	)
	if old, rerr := os.read_entire_file(wrapper_path, context.temp_allocator); rerr == nil {
		if string(old) == content {
			return true
		}
	}
	return os.write_entire_file(wrapper_path, transmute([]u8)content) == nil
}

@(private = "file")
_collect_all_hot_script_targets :: proc(repo_root: string, proj_dir: string) -> (
	imports:          []_Fast_Cartridge_Import,
	syms:             []_Fast_Cartridge_Sym,
	scripts:          []Hot_Script_Decl,
	scanned_files:    []_Scanned_Script_File,
	combined_bp_hash: u64,
	need_full:        bool,
) {
	imp_list    := make([dynamic]_Fast_Cartridge_Import, 0, 4, context.temp_allocator)
	sym_list    := make([dynamic]_Fast_Cartridge_Sym, 0, 32, context.temp_allocator)
	script_list := make([dynamic]Hot_Script_Decl, 0, 16, context.temp_allocator)
	file_list   := make([dynamic]_Scanned_Script_File, 0, 32, context.temp_allocator)
	bp_h: u64 = 0xcbf29ce484222325
	has_bp := false

	// 1. Core `haati/hot_scripts`
	core_hot_dir, _ := filepath.join({repo_root, "haati", "hot_scripts"}, context.temp_allocator)
	core_syms, core_scripts, core_bp_h, core_files := _scan_hot_dir_files(core_hot_dir, "core:hot_scripts", "hot_scripts", context.temp_allocator)
	for cf in core_files {
		append(&file_list, cf)
	}
	if core_bp_h != 0 {
		has_bp = true
		bp_h = _fnv1a_str(bp_h, fmt.tprintf("core:%016x", core_bp_h))
		bp_wrap, _ := filepath.join({core_hot_dir, "bp_nodes_wrappers_generated.odin"}, context.temp_allocator)
		if !os.exists(bp_wrap) {
			need_full = true
		}
	}
	if len(core_syms) > 0 || len(core_scripts) > 0 {
		append(&imp_list, _Fast_Cartridge_Import{alias = "hot_scripts", import_path = "haati:hot_scripts"})
		for s in core_syms {
			append(&sym_list, _Fast_Cartridge_Sym{name = s, pkg_alias = "hot_scripts"})
		}
		for sc in core_scripts {
			append(&script_list, sc)
		}
	}

	// 2. Active project `hot_scripts` (when mounted into `haati/packages/<slug>`)
	if proj_dir != "" {
		proj_hot_dir, _ := filepath.join({proj_dir, "hot_scripts"}, context.temp_allocator)
		if os.is_dir(proj_hot_dir) {
			slug := active_project_slug(context.temp_allocator)
			if slug == "" {
				need_full = true
			} else {
				pkg_link, _ := filepath.join({repo_root, "haati", "packages", slug}, context.temp_allocator)
				pkg_hot, _  := filepath.join({pkg_link, "hot_scripts"}, context.temp_allocator)
				if !os.is_dir(pkg_hot) {
					need_full = true
				}
			}
		}
	}

	// 3. Any package `haati/packages/<pkg>/hot_scripts`
	pkgs_dir, _ := filepath.join({repo_root, "haati", "packages"}, context.temp_allocator)
	if dh, derr := os.open(pkgs_dir); derr == nil {
		if pkg_entries, rerr := os.read_dir(dh, -1, context.temp_allocator); rerr == nil {
			pkg_names := make([dynamic]string, 0, len(pkg_entries), context.temp_allocator)
			for pe in pkg_entries {
				if pe.type != .Directory && pe.type != .Symlink do continue
				if strings.has_prefix(pe.name, ".") do continue
				append(&pkg_names, pe.name)
			}
			slice.sort(pkg_names[:])
			for pn in pkg_names {
				ph_dir, _ := filepath.join({pkgs_dir, pn, "hot_scripts"}, context.temp_allocator)
				if !os.is_dir(ph_dir) do continue
				alias := fmt.tprintf("packages_%s_hot_scripts", pn)
				ps, p_scripts, p_bp_h, p_files := _scan_hot_dir_files(ph_dir, fmt.tprintf("pkg:%s", pn), alias, context.temp_allocator)
				for pf in p_files {
					append(&file_list, pf)
				}
				if p_bp_h != 0 {
					has_bp = true
					bp_h = _fnv1a_str(bp_h, fmt.tprintf("%s:%016x", pn, p_bp_h))
					p_wrap, _ := filepath.join({ph_dir, "bp_nodes_wrappers_generated.odin"}, context.temp_allocator)
					if !os.exists(p_wrap) {
						need_full = true
					}
				}
				if len(ps) > 0 || len(p_scripts) > 0 {
					append(&imp_list, _Fast_Cartridge_Import{
						alias       = alias,
						import_path = fmt.tprintf("haati:packages/%s/hot_scripts", pn),
					})
					for s in ps {
						append(&sym_list, _Fast_Cartridge_Sym{name = s, pkg_alias = alias})
					}
					for sc in p_scripts {
						append(&script_list, sc)
					}
				}
			}
		}
		os.close(dh)
	}

	slice.sort_by(sym_list[:], proc(a, b: _Fast_Cartridge_Sym) -> bool {
		if a.name != b.name do return a.name < b.name
		return a.pkg_alias < b.pkg_alias
	})
	slice.sort_by(script_list[:], proc(a, b: Hot_Script_Decl) -> bool {
		if a.proc_name != b.proc_name do return a.proc_name < b.proc_name
		return a.pkg_alias < b.pkg_alias
	})
	return imp_list[:], sym_list[:], script_list[:], file_list[:], (has_bp ? (bp_h != 0 ? bp_h : u64(1)) : u64(0)), need_full
}

@(private = "file")
_sanitize_unit_slug :: proc(s: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' {
			strings.write_byte(&sb, c)
		} else {
			strings.write_byte(&sb, '_')
		}
	}
	return strings.to_string(sb)
}

@(private = "file")
_stage_dirty_micro_unit :: proc(
	repo_root:   string,
	df:          _Scanned_Script_File,
	schema_hash: u64,
	target_gen:  int,
) -> (unit_src_rel: string, ok: bool) {
	raw, rerr := os.read_entire_file(df.abs_path, context.temp_allocator)
	if rerr != nil do return "", false

	unit_slug := _sanitize_unit_slug(strings.trim_suffix(df.rel_key, ".odin"), context.temp_allocator)
	unit_rel  := fmt.tprintf("builds/hot_units/%s", unit_slug)
	unit_abs, _ := filepath.join({repo_root, unit_rel}, context.temp_allocator)
	pkg_dir, _  := filepath.join({unit_abs, "unit_pkg"}, context.temp_allocator)
	src_dir, _  := filepath.join({unit_abs, "src"}, context.temp_allocator)
	_ = os.make_directory_all(pkg_dir)
	_ = os.make_directory_all(src_dir)

	// Clear stale `.odin` files inside `unit_pkg` so ONLY this single dirty script compiles!
	if dh, derr := os.open(pkg_dir); derr == nil {
		if old_e, re := os.read_dir(dh, -1, context.temp_allocator); re == nil {
			for oe in old_e {
				if oe.type == .Directory do continue
				if fp, je := filepath.join({pkg_dir, oe.name}, context.temp_allocator); je == nil {
					_ = os.remove(fp)
				}
			}
		}
		os.close(dh)
	}

	staged_file, _ := filepath.join({pkg_dir, df.file_name}, context.temp_allocator)
	if os.write_entire_file(staged_file, raw) != nil {
		return "", false
	}

	u_imps := [1]_Fast_Cartridge_Import{{alias = "unit_pkg", import_path = "../unit_pkg"}}
	u_syms := make([]_Fast_Cartridge_Sym, len(df.hot_procs), context.temp_allocator)
	for p, pi in df.hot_procs {
		u_syms[pi] = _Fast_Cartridge_Sym{name = p, pkg_alias = "unit_pkg"}
	}
	u_scripts := make([]Hot_Script_Decl, len(df.scripts), context.temp_allocator)
	for sc, si in df.scripts {
		u_scripts[si]           = sc
		u_scripts[si].pkg_alias = "unit_pkg"
	}

	wrapper_path, _ := filepath.join({src_dir, "cartridge_generated.odin"}, context.temp_allocator)
	if !_hot_cartridge_write_wrapper_file(wrapper_path, "hot_unit_dll", u_imps[:], u_syms, u_scripts, schema_hash, target_gen, true) {
		return "", false
	}
	return fmt.tprintf("%s/src", unit_rel), true
}

@(private = "file")
_store_pending_file_hashes :: proc(files: []_Scanned_Script_File) {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	_clear_file_hash_map(&_hot_reg.pending_file_hashes)
	if _hot_reg.pending_file_hashes == nil {
		_hot_reg.pending_file_hashes = make(map[string]u64, max(len(files), 8))
	}
	for sf in files {
		_hot_reg.pending_file_hashes[strings.clone(sf.rel_key)] = sf.content_hash
	}
}

@(private = "file")
_commit_pending_file_hashes :: proc() {
	if len(_hot_reg.pending_file_hashes) == 0 do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	_clear_file_hash_map(&_hot_reg.file_hashes)
	if _hot_reg.file_hashes == nil {
		_hot_reg.file_hashes = make(map[string]u64, len(_hot_reg.pending_file_hashes))
	}
	for k, h in _hot_reg.pending_file_hashes {
		_hot_reg.file_hashes[strings.clone(k)] = h
	}
	_hot_reg.file_hashes_seeded = true
}

// Triggers an asynchronous, single-flight V2 hot cartridge build:
//   - Tier A (`Micro_Unit`): compiles ONLY the single dirty `.odin` script (`builds/hot_units/<slug>`)!
//   - Tier B (`Fast_Cartridge`): direct `odin build builds/hot_cartridge_src -build-mode:dll`.
//   - Tier C (`Full_Prebuild`): `odin run tools/mh -- hot` when `@(bp_node)` signatures or mounts changed.
hot_cartridge_trigger_async_build :: proc(full_regen: bool = false) -> bool {
	_ensure_hot_init()
	start_now, nq, nf := hot_cartridge_decide_trigger(_hot_reg.build_pending, _hot_reg.rebuild_queued, _hot_reg.rebuild_queued_full, full_regen)
	_hot_reg.rebuild_queued      = nq
	_hot_reg.rebuild_queued_full = nf
	if !start_now do return true

	repo_root := resolve_repo_root(context.temp_allocator)
	odin_exe  := resolve_odin_binary(context.temp_allocator)
	next_gen  := _hot_reg.generation + 1
	dll_ext   :: ".dll" when ODIN_OS == .Windows else (".dylib" when ODIN_OS == .Darwin else ".so")

	builds_dir, _ := filepath.join({repo_root, "builds"}, context.temp_allocator)
	_ = os.make_directory_all(builds_dir)

	dll_rel := fmt.tprintf("builds/hot_cartridge_%d%s", next_gen, dll_ext)
	dll_abs, _ := filepath.join({repo_root, dll_rel}, context.temp_allocator)
	err_abs, _ := filepath.join({repo_root, fmt.tprintf("builds/hot_cartridge_%d.err", next_gen)}, context.temp_allocator)
	src_abs, _ := filepath.join({repo_root, "builds/hot_cartridge_src"}, context.temp_allocator)
	wrapper_abs, _ := filepath.join({src_abs, "cartridge_generated.odin"}, context.temp_allocator)

	proj_dir := active_project_root()
	fast_imps, fast_syms, fast_scripts, scanned_files, bp_hash, dir_needs_full := _collect_all_hot_script_targets(repo_root, proj_dir)
	bp_changed := _hot_reg.bp_node_sig_hash_seeded && (bp_hash != _hot_reg.last_bp_node_sig_hash)
	_hot_reg.last_bp_node_sig_hash   = bp_hash
	_hot_reg.bp_node_sig_hash_seeded = true

	// Build current file-hash table for V2 dirty micro-unit selection
	cur_hashes := make(map[string]u64, max(len(scanned_files), 8), context.temp_allocator)
	for sf in scanned_files {
		cur_hashes[sf.rel_key] = sf.content_hash
	}
	_store_pending_file_hashes(scanned_files)
	if !_hot_reg.file_hashes_seeded && _hot_reg.generation == 0 && os.exists(wrapper_abs) {
		// Seed baseline hashes from initial boot state so the VERY FIRST single-file F7 edit gets Micro_Unit speed!
		_commit_pending_file_hashes()
	}

	schema_h := hot_cartridge_boot_schema_hash()
	force_pkg := _hot_reg.force_package_build_once
	_hot_reg.force_package_build_once = false

	need_mh_hot := full_regen || dir_needs_full || bp_changed || schema_h == 0 || !os.exists(wrapper_abs)
	chosen_mode := Hot_Build_Mode.Fast_Cartridge
	build_src_rel := "builds/hot_cartridge_src"
	dirty_label := ""

	if need_mh_hot {
		chosen_mode = .Full_Prebuild
	} else {
		// Attempt V2 Single-Script Dirty Micro-Unit when exactly 1 self-contained `.odin` file changed!
		if !force_pkg && _hot_reg.file_hashes_seeded {
			dirty_keys, deleted_cnt := hot_cartridge_detect_dirty_files(_hot_reg.file_hashes, cur_hashes, context.temp_allocator)
			if deleted_cnt == 0 && len(dirty_keys) == 1 {
				dkey := dirty_keys[0]
				for sf in scanned_files {
					if sf.rel_key == dkey {
						if !sf.is_generated && !sf.has_bp_node && sf.self_contained && (len(sf.hot_procs) + len(sf.scripts)) > 0 {
							if u_rel, u_ok := _stage_dirty_micro_unit(repo_root, sf, schema_h, next_gen); u_ok {
								chosen_mode   = .Micro_Unit
								build_src_rel = u_rel
								dirty_label   = sf.file_name
							}
						}
						break
					}
				}
			}
		}

		if chosen_mode != .Micro_Unit {
			if !_hot_cartridge_write_wrapper_file(wrapper_abs, "hot_cartridge_dll", fast_imps, fast_syms, fast_scripts, schema_h, next_gen, false) {
				chosen_mode = .Full_Prebuild
			}
		}
	}

	cmd := make([dynamic]string, context.temp_allocator)
	if chosen_mode == .Full_Prebuild {
		append(&cmd, odin_exe, "run", "tools/mh", "--", "hot", fmt.tprintf("--out=%s", dll_rel))
		if proj_dir != "" {
			append(&cmd, fmt.tprintf("--project=%s", proj_dir))
		}
	} else {
		append(
			&cmd,
			odin_exe,
			"build",
			build_src_rel,
			"-build-mode:dll",
			"-collection:haati=haati",
			"-collection:moonhug=haati",
			"-ignore-unknown-attributes",
		)
		if proj_dir != "" {
			append(&cmd, fmt.tprintf("-collection:project=%s", proj_dir))
			slug := active_project_slug(context.temp_allocator)
			if slug != "" && slug != "project" && slug != "haati" && slug != "moonhug" {
				append(&cmd, fmt.tprintf("-collection:%s=%s", slug, proj_dir))
			}
		}
		append(&cmd, fmt.tprintf("-out:%s", dll_rel))
	}

	proc_handle, started := bg_process_start_to_file(repo_root, cmd[:], nil, err_abs)
	if !started {
		_set_hot_status(.Compile_Failed, "Failed to start hidden Odin compiler for hot cartridge", "")
		return false
	}

	context.allocator = runtime.default_allocator()
	_hot_reg.build_pending       = true
	_hot_reg.build_proc          = proc_handle
	_hot_reg.build_target_gen    = next_gen
	_hot_reg.build_mode          = chosen_mode
	_hot_reg.sandbox_active_mode = false
	if _hot_reg.dirty_unit_name != "" do delete(_hot_reg.dirty_unit_name)
	_hot_reg.dirty_unit_name     = dirty_label != "" ? strings.clone(dirty_label) : ""
	if _hot_reg.build_target_dll != "" do delete(_hot_reg.build_target_dll)
	if _hot_reg.build_err_file   != "" do delete(_hot_reg.build_err_file)
	_hot_reg.build_target_dll = strings.clone(dll_abs)
	_hot_reg.build_err_file   = strings.clone(err_abs)
	_hot_reg.build_started_at = time.tick_now()

	mode_str := "fast"
	if chosen_mode == .Full_Prebuild {
		mode_str = "full"
	} else if chosen_mode == .Micro_Unit {
		mode_str = fmt.tprintf("micro: %s", dirty_label)
	}
	_set_hot_status(.Compiling, fmt.tprintf("Compiling hot_cartridge_%d (%s)...", next_gen, mode_str), "")
	return true
}

// Builds `hot_cartridge_<N>.dll` inside `builds/sandbox_cartridge/` by mirroring `haati/hot_scripts`
// and overlaying unsaved RAM edits without modifying project files on disk.
hot_cartridge_trigger_sandbox_build :: proc(overrides: []Sandbox_File_Override) -> bool {
	_ensure_hot_init()
	if _hot_reg.build_pending do return false

	repo_root := resolve_repo_root(context.temp_allocator)
	odin_exe  := resolve_odin_binary(context.temp_allocator)
	next_gen  := _hot_reg.generation + 1
	dll_ext   :: ".dll" when ODIN_OS == .Windows else (".dylib" when ODIN_OS == .Darwin else ".so")

	builds_dir, _      := filepath.join({repo_root, "builds"}, context.temp_allocator)
	sb_root, _         := filepath.join({builds_dir, "sandbox_cartridge"}, context.temp_allocator)
	sb_hot_dir, _      := filepath.join({sb_root, "hot_scripts"}, context.temp_allocator)
	sb_src_dir, _      := filepath.join({sb_root, "src"}, context.temp_allocator)
	_ = os.make_directory_all(sb_hot_dir)
	_ = os.make_directory_all(sb_src_dir)

	// Clear old sandbox hot_scripts files before seeding mirror.
	if dh, derr := os.open(sb_hot_dir); derr == nil {
		if old_entries, rerr := os.read_dir(dh, -1, context.temp_allocator); rerr == nil {
			for oe in old_entries {
				if oe.type == .Directory do continue
				if fp, jerr := filepath.join({sb_hot_dir, oe.name}, context.temp_allocator); jerr == nil {
					_ = os.remove(fp)
				}
			}
		}
		os.close(dh)
	}

	// Copy committed `haati/hot_scripts/*.odin` files first.
	orig_hot_dir, _ := filepath.join({repo_root, "haati", "hot_scripts"}, context.temp_allocator)
	if dh, derr := os.open(orig_hot_dir); derr == nil {
		if cur_entries, rerr := os.read_dir(dh, -1, context.temp_allocator); rerr == nil {
			for ce in cur_entries {
				if ce.type == .Directory || !strings.has_suffix(ce.name, ".odin") do continue
				src_f, _ := filepath.join({orig_hot_dir, ce.name}, context.temp_allocator)
				dst_f, _ := filepath.join({sb_hot_dir, ce.name}, context.temp_allocator)
				if raw, rerr2 := os.read_entire_file(src_f, context.temp_allocator); rerr2 == nil {
					_ = os.write_entire_file(dst_f, raw)
				}
			}
		}
		os.close(dh)
	}

	// Apply in-RAM sandbox overrides (unsaved script buffers / Zone 1+2 .bodin outputs).
	for ov in overrides {
		if ov.rel_hot_name == "" do continue
		dst_f, _ := filepath.join({sb_hot_dir, filepath.base(ov.rel_hot_name)}, context.temp_allocator)
		_ = os.write_entire_file(dst_f, transmute([]u8)ov.content)
	}

	// Collect all `@(hot_proc)` and V2 `@(hot_script)` procedure symbols from `sb_hot_dir/*.odin`.
	hot_syms, sb_scripts, _, _ := _scan_hot_dir_files(sb_hot_dir, "sandbox:hot_scripts", "hot_scripts", context.temp_allocator)
	sb_imps := [1]_Fast_Cartridge_Import{{alias = "hot_scripts", import_path = "../hot_scripts"}}
	sb_syms := make([]_Fast_Cartridge_Sym, len(hot_syms), context.temp_allocator)
	for sym, si in hot_syms {
		sb_syms[si] = _Fast_Cartridge_Sym{name = sym, pkg_alias = "hot_scripts"}
	}

	cart_src_path, _ := filepath.join({sb_src_dir, "cartridge_generated.odin"}, context.temp_allocator)
	if !_hot_cartridge_write_wrapper_file(cart_src_path, "hot_cartridge_sandbox_dll", sb_imps[:], sb_syms, sb_scripts, hot_cartridge_boot_schema_hash(), next_gen, false) {
		return false
	}

	dll_rel := fmt.tprintf("builds/hot_cartridge_%d%s", next_gen, dll_ext)
	dll_abs, _ := filepath.join({repo_root, dll_rel}, context.temp_allocator)
	err_abs, _ := filepath.join({repo_root, fmt.tprintf("builds/hot_cartridge_%d.err", next_gen)}, context.temp_allocator)

	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, odin_exe, "build", "builds/sandbox_cartridge/src", "-build-mode:dll", "-collection:haati=haati", "-collection:moonhug=haati", "-ignore-unknown-attributes")
	if proj_dir := active_project_root(); proj_dir != "" {
		append(&cmd, fmt.tprintf("-collection:project=%s", proj_dir))
		slug := active_project_slug(context.temp_allocator)
		if slug != "" && slug != "project" && slug != "haati" && slug != "moonhug" {
			append(&cmd, fmt.tprintf("-collection:%s=%s", slug, proj_dir))
		}
	}
	append(&cmd, fmt.tprintf("-out:%s", dll_rel))

	proc_handle, started := bg_process_start_to_file(repo_root, cmd[:], nil, err_abs)
	if !started {
		_set_hot_status(.Compile_Failed, "Failed to start sandbox Odin compiler", "")
		return false
	}

	context.allocator = runtime.default_allocator()
	_hot_reg.build_pending       = true
	_hot_reg.build_proc          = proc_handle
	_hot_reg.build_target_gen    = next_gen
	_hot_reg.build_mode          = .Sandbox_RAM
	_hot_reg.sandbox_active_mode = true
	if _hot_reg.build_target_dll != "" do delete(_hot_reg.build_target_dll)
	if _hot_reg.build_err_file   != "" do delete(_hot_reg.build_err_file)
	_hot_reg.build_target_dll = strings.clone(dll_abs)
	_hot_reg.build_err_file   = strings.clone(err_abs)
	_hot_reg.build_started_at = time.tick_now()
	_set_hot_status(.Compiling, fmt.tprintf("Sandbox compiling hot_cartridge_%d (RAM heap)...", next_gen), "")
	return true
}

@(private = "file")
_drain_queued_hot_rebuild :: proc() {
	if !_hot_reg.rebuild_queued do return
	q_full := _hot_reg.rebuild_queued_full
	_hot_reg.rebuild_queued      = false
	_hot_reg.rebuild_queued_full = false
	_ = hot_cartridge_trigger_async_build(q_full)
}

// Polls the background cartridge build once per frame (`timeout = 0`, non-blocking)
// and swaps the new DLL at a quiesced frame epoch boundary (`active_call_depth == 0`).
hot_cartridge_poll :: proc() -> (just_swapped: bool) {
	if _hot_reg.active_call_depth > 0 do return false
	_flush_pending_dll_unloads()
	if !_hot_reg.build_pending {
		_drain_queued_hot_rebuild()
		return false
	}

	exited, exit_code := bg_process_poll(&_hot_reg.build_proc)
	if !exited {
		if time.duration_seconds(time.tick_since(_hot_reg.build_started_at)) > 30.0 {
			bg_process_kill(&_hot_reg.build_proc)
			_hot_reg.build_pending = false
			if _hot_reg.build_err_file != "" {
				_ = os.remove(_hot_reg.build_err_file)
			}
			_set_hot_status(.Compile_Failed, "Hot-Swap compile timed out (>30s)", "")
			log.error("[HotReload] Compile timed out (>30s); killed child process")
			_drain_queued_hot_rebuild()
		}
		return false
	}

	_hot_reg.build_pending = false
	elapsed_ms := f32(time.duration_milliseconds(time.tick_since(_hot_reg.build_started_at)))
	_hot_reg.last_swap_ms = elapsed_ms

	err_bytes, _ := os.read_entire_file(_hot_reg.build_err_file, context.temp_allocator)
	err_txt := strings.trim_space(string(err_bytes))
	_ = os.remove(_hot_reg.build_err_file)

	if exit_code != 0 {
		// If a V2 single-file Micro-Unit referenced a sibling file's symbol, transparently retry as Fast_Cartridge!
		if _hot_reg.build_mode == .Micro_Unit {
			log.infof("[HotReload V2] Micro-unit '%s' needs package-wide symbols — retrying fast package build", _hot_reg.dirty_unit_name)
			_hot_reg.force_package_build_once = true
			_ = hot_cartridge_trigger_async_build(false)
			return false
		}
		_set_hot_status(.Compile_Failed, fmt.tprintf("Hot-Swap compile failed (exit %d)", exit_code), err_txt)
		log.errorf("[HotReload] Compile failed:\n%s", err_txt)
		_drain_queued_hot_rebuild()
		return false
	}

	cnt, ok := hot_cartridge_load_dll(_hot_reg.build_target_dll)
	if !ok {
		_drain_queued_hot_rebuild()
		return false
	}

	_hot_reg.last_build_mode = _hot_reg.build_mode
	if !_hot_reg.sandbox_active_mode {
		_commit_pending_file_hashes()
	}

	mode_badge := ""
	switch _hot_reg.build_mode {
	case .Micro_Unit:
		mode_badge = _hot_reg.dirty_unit_name != "" ? fmt.tprintf(" [micro: %s]", _hot_reg.dirty_unit_name) : " [micro]"
	case .Fast_Cartridge:
		mode_badge = " [fast]"
	case .Full_Prebuild:
		mode_badge = " [full]"
	case .Sandbox_RAM:
		mode_badge = " [sandbox]"
	}
	_set_hot_status(
		.Swapped_OK,
		fmt.tprintf("Hot-Swapped %d proc(s) in %.0f ms (Gen #%d)%s", cnt, elapsed_ms, _hot_reg.generation, mode_badge),
		"",
	)
	log.infof("[HotReload V2] Swapped %d proc(s) from %s in %.1f ms (Gen #%d)%s", cnt, _hot_reg.build_target_dll, elapsed_ms, _hot_reg.generation, mode_badge)
	_drain_queued_hot_rebuild()
	return true
}
