package engine

// =============================================================================
// HAATI STATIC NATIVE HOT-PROC RUNTIME & WOLFGUARD SANDBOX (ZERO DLLs)
// =============================================================================
// Owns the host-side `Engine_Hot_API` bridge, static `@(hot_proc)` / `@(bp_node)`
// dispatch table, and WolfGuard sandbox/probation fault isolation.
// All user Odin code and libraries compile natively into the binary with full
// LLVM/Odin inlining (via `haati build` / SHM Zero-Disk Relaunch) — zero DLLs.

import "base:runtime"
import "core:encoding/uuid"
import "core:fmt"
import "core:math/linalg"
import "core:strings"
import "core:sync"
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
	Schema_Changed    = 4, // Struct layout changed -> trigger SHM Zero-Disk Relaunch
	Rolled_Back       = 5, // WolfGuard rolled back faulty proc during probation
}

Hot_Cartridge_V2_Stats :: struct {
	migrated_blobs:     int,
	preflight_checked:  int,
	preflight_rejected: int,
	rollback_count:     int,
	dirty_unit_name:    string,
}

Hot_Proc_Entry :: struct {
	name:                 string,
	static_fn:            hot.Hot_Proc_Fn,
	active_fn:            hot.Hot_Proc_Fn,
	prev_good_fn:         hot.Hot_Proc_Fn,
	hot_gen:              int, // 0 = static binary proc, >= 1 = hot-swapped cartridge generation
	prev_good_gen:        int,
	source_file:          string,
	probation_ticks:      u8,
	last_probation_frame: u64,
	faulted:              bool,
	rolled_back:          bool,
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

@(private = "file")
_Hot_Registry :: struct {
	initialized:             bool,
	entries:                 [dynamic]Hot_Proc_Entry,
	by_name:                 map[string]int,
	active_call_depth:       int,
	sig_metas:               [dynamic]hot.Hot_Proc_Sig_Meta,
	sig_by_name:             map[string]int,
	sig_defaults_seeded:     bool,
	generation:              int,
	boot_schema_hash:        u64,
	status:                  Hot_Reload_Status,
	last_swap_ms:            f32,
	last_message:            string,
	last_stderr:             string,
	last_fault:              Hot_Sandbox_Fault_Report,
	quarantined:             bool, // Armed after Wolf Guard crash recovery until explicit user Re-Arm or Rebuild

	// WolfGuard Sandbox Pre-Flight & Probation Rollback Telemetry
	preflight_initialized:    bool,
	preflight_enabled:        bool,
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
	if e.generation == 0 do return {}
	return Transform_Handle(Handle{index = e.index, generation = e.generation, type_key = .Transform})
}

@(private = "package")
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
	if !_vec3_is_finite(scl) do return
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
_cb_print_debug :: proc "c" (msg: cstring, to_screen: bool, to_log: bool, duration: f32, color: [3]u8, key_id: u64) {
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
_cb_print_world_3d :: proc "c" (msg: cstring, world_pos: [3]f32, to_screen: bool, to_log: bool, duration: f32, color: [3]u8, font_scale: f32, key_id: u64) {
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
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	if desc == nil do return 0
	return eqs_submit_query(desc^)
}

@(private = "file")
_cb_eqs_get_result :: proc "c" (query_id: u64, out_res: ^hot.Hot_EQS_Result) -> bool {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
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
_cb_try_state_blob :: proc "c" (self: hot.Hot_Entity, state_key: cstring, layout_hash: u64, byte_size: i32) -> rawptr {
	context = _hot_restore_ctx()
	if state_key == nil do return nil
	return visual_script_try_entity_state_blob(hot_entity_to_transform(self), string(state_key), layout_hash, int(byte_size))
}

@(private = "file")
_cb_has_tag :: proc "c" (self: hot.Hot_Entity, tag_name: cstring) -> bool {
	context = _hot_restore_ctx()
	if tag_name == nil do return false
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	return transform_has_tag_name(hot_entity_to_transform(self), string(tag_name))
}

@(private = "file")
_cb_add_tag :: proc "c" (self: hot.Hot_Entity, tag_name: cstring) -> hot.Hot_Gameplay_Tag {
	context = _hot_restore_ctx()
	if tag_name == nil do return 0
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	return transform_add_tag_name(hot_entity_to_transform(self), string(tag_name))
}

@(private = "file")
_cb_remove_tag :: proc "c" (self: hot.Hot_Entity, tag_name: cstring) -> bool {
	context = _hot_restore_ctx()
	if tag_name == nil do return false
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	return transform_remove_tag_name(hot_entity_to_transform(self), string(tag_name))
}

@(private = "file")
_cb_find_by_tag :: proc "c" (tag_name: cstring, out_buf: [^]hot.Hot_Entity, max_count: i32) -> i32 {
	context = _hot_restore_ctx()
	if tag_name == nil || out_buf == nil || max_count <= 0 do return 0
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	req := min(int(max_count), 4096)
	stack_tmp: [128]Transform_Handle
	buf: []Transform_Handle = stack_tmp[:req] if req <= len(stack_tmp) else make([]Transform_Handle, req, context.temp_allocator)
	n := world_find_entities_by_tag_name(string(tag_name), buf)
	for i in 0 ..< n {
		out_buf[i] = transform_to_hot_entity(buf[i])
	}
	return i32(n)
}

@(private = "file")
_cb_get_parent :: proc "c" (self: hot.Hot_Entity) -> hot.Hot_Entity {
	context = _hot_restore_ctx()
	w := ctx_world()
	if w == nil do return {}
	tH := hot_entity_to_transform(self)
	t := pool_get(&w.transforms, Handle(tH))
	if t == nil || !pool_valid(&w.transforms, t.parent.handle) do return {}
	pH := Transform_Handle(t.parent.handle)
	pH.type_key = .Transform
	return transform_to_hot_entity(pH)
}

@(private = "file")
_cb_get_children :: proc "c" (self: hot.Hot_Entity, out_buf: [^]hot.Hot_Entity, max_count: i32) -> i32 {
	context = _hot_restore_ctx()
	w := ctx_world()
	if w == nil || out_buf == nil || max_count <= 0 do return 0
	t := pool_get(&w.transforms, Handle(hot_entity_to_transform(self)))
	if t == nil do return 0
	n := 0
	lim := int(max_count)
	for ch in t.children {
		if !pool_valid(&w.transforms, ch.handle) do continue
		cH := Transform_Handle(ch.handle)
		cH.type_key = .Transform
		out_buf[n] = transform_to_hot_entity(cH)
		n += 1
		if n >= lim do break
	}
	return i32(n)
}

@(private = "file")
_cb_get_name :: proc "c" (self: hot.Hot_Entity, out_buf: [^]u8, buf_len: i32) -> i32 {
	context = _hot_restore_ctx()
	w := ctx_world()
	if w == nil || out_buf == nil || buf_len <= 0 do return 0
	t := pool_get(&w.transforms, Handle(hot_entity_to_transform(self)))
	if t == nil || len(t.name) == 0 do return 0
	n := min(len(t.name), int(buf_len))
	copy(out_buf[:n], t.name[:n])
	return i32(n)
}

@(private = "file")
_cb_physics_overlap_sphere_all :: proc "c" (
	ignore_self:  hot.Hot_Entity,
	center:       [3]f32,
	radius:       f32,
	channel_mask: u32,
	out_buf:      [^]hot.Hot_Entity,
	max_count:    i32,
) -> i32 {
	context = _hot_restore_ctx()
	if out_buf == nil || max_count <= 0 || radius <= 0 do return 0
	req := min(int(max_count), 4096)
	stack_tmp: [128]Transform_Handle
	buf: []Transform_Handle = stack_tmp[:req] if req <= len(stack_tmp) else make([]Transform_Handle, req, context.temp_allocator)
	n := visual_script_physics_overlap_sphere_all(hot_entity_to_transform(ignore_self), center, radius, channel_mask, buf)
	for i in 0 ..< n {
		out_buf[i] = transform_to_hot_entity(buf[i])
	}
	return i32(n)
}

@(private = "file")
_cb_bind_delegate_listener :: proc "c" (emitter: hot.Hot_Entity, delegate_name: cstring, listener: hot.Hot_Entity, target_proc: cstring) {
	context = _hot_restore_ctx()
	if delegate_name == nil || target_proc == nil do return
	visual_script_bind_custom_delegate_runtime(
		hot_entity_to_transform(emitter),
		string(delegate_name),
		string(target_proc),
		0,
		hot_entity_to_transform(listener),
	)
}

@(private = "file")
_cb_unbind_delegate_listener :: proc "c" (emitter: hot.Hot_Entity, delegate_name: cstring, listener: hot.Hot_Entity) {
	context = _hot_restore_ctx()
	if delegate_name == nil do return
	visual_script_unbind_custom_delegate_runtime(
		hot_entity_to_transform(emitter),
		string(delegate_name),
		hot_entity_to_transform(listener),
	)
}

@(private = "file")
_cb_bind_on_hit :: proc "c" (self: hot.Hot_Entity, target_proc: cstring) {
	context = _hot_restore_ctx()
	if target_proc == nil do return
	visual_script_bind_on_hit(hot_entity_to_transform(self), string(target_proc))
}

@(private = "file")
_cb_unbind_on_hit :: proc "c" (self: hot.Hot_Entity) {
	context = _hot_restore_ctx()
	visual_script_unbind_on_hit(hot_entity_to_transform(self))
}

@(private = "file")
_cb_bind_on_overlap :: proc "c" (self: hot.Hot_Entity, target_proc: cstring) {
	context = _hot_restore_ctx()
	if target_proc == nil do return
	visual_script_bind_on_overlap(hot_entity_to_transform(self), string(target_proc))
}

@(private = "file")
_cb_unbind_on_overlap :: proc "c" (self: hot.Hot_Entity) {
	context = _hot_restore_ctx()
	visual_script_unbind_on_overlap(hot_entity_to_transform(self))
}

@(private = "file")
_cb_emit_gameplay_event :: proc "c" (tag_name: cstring, sender, target: hot.Hot_Entity, vec: [4]f32, flags: u32) -> hot.Hot_Gameplay_Tag {
	context = _hot_restore_ctx()
	if tag_name == nil do return 0
	return gameplay_event_emit(
		string(tag_name),
		sender.generation != 0 ? hot_entity_to_transform(sender) : Transform_Handle{},
		target.generation != 0 ? hot_entity_to_transform(target) : Transform_Handle{},
		vec,
		flags,
	)
}

@(private = "file")
_cb_poll_gameplay_events :: proc "c" (tag_prefix: cstring, target_filter: hot.Hot_Entity, out_buf: [^]hot.Hot_Gameplay_Event, max_count: i32) -> i32 {
	context = _hot_restore_ctx()
	if out_buf == nil || max_count <= 0 do return 0
	tp := tag_prefix != nil ? string(tag_prefix) : ""
	tf := target_filter.generation != 0 ? hot_entity_to_transform(target_filter) : Transform_Handle{}
	return i32(gameplay_event_poll(tp, tf, out_buf[:int(max_count)]))
}

@(private = "file")
_cb_bind_on_gameplay_event :: proc "c" (listener: hot.Hot_Entity, tag_prefix: cstring, target_proc: cstring) {
	context = _hot_restore_ctx()
	if listener.generation == 0 || target_proc == nil do return
	tp := tag_prefix != nil ? string(tag_prefix) : ""
	gameplay_event_bind(hot_entity_to_transform(listener), tp, string(target_proc))
}

@(private = "file")
_cb_unbind_on_gameplay_event :: proc "c" (listener: hot.Hot_Entity, tag_prefix: cstring) {
	context = _hot_restore_ctx()
	if listener.generation == 0 do return
	tp := tag_prefix != nil ? string(tag_prefix) : ""
	gameplay_event_unbind(hot_entity_to_transform(listener), tp)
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
_cb_delay_schedule :: proc "c" (self: hot.Hot_Entity, seconds: f32, target_proc: cstring, timer_id: u32) {
	context = _hot_restore_ctx()
	visual_script_delay_runtime(hot_entity_to_transform(self), seconds, target_proc != nil ? string(target_proc) : "", timer_id)
}

// V15 16-Byte bit_field Hot-Input Table callbacks
@(private = "file")
_cb_hot_input_bind :: proc "c" (self: hot.Hot_Entity, action_name: cstring, target_proc: cstring, edge: hot.Hot_Trigger_Edge, priority: u8, state_mask: u32, passthrough: bool) -> hot.Hot_Input_Handle {
	context = _hot_restore_ctx()
	if action_name == nil do return 0
	return hot_input_bind(hot_entity_to_transform(self), string(action_name), target_proc != nil ? string(target_proc) : "", edge, int(priority), state_mask, passthrough)
}

@(private = "file")
_cb_hot_input_bind_id :: proc "c" (self: hot.Hot_Entity, action_id: u8, target_proc: cstring, edge: hot.Hot_Trigger_Edge, priority: u8, state_mask: u32, passthrough: bool) -> hot.Hot_Input_Handle {
	context = _hot_restore_ctx()
	if action_id == 0 do return 0
	return hot_input_bind_id(hot_entity_to_transform(self), action_id, target_proc != nil ? string(target_proc) : "", edge, int(priority), state_mask, passthrough)
}

@(private = "file")
_cb_hot_input_action_id :: proc "c" (action_name: cstring) -> u8 {
	context = _hot_restore_ctx()
	if action_name == nil do return 0
	return hot_input_intern_action(string(action_name))
}

@(private = "file")
_cb_hot_input_bind_vector :: proc "c" (self: hot.Hot_Entity, is_look: bool, target_proc: cstring, priority: u8, state_mask: u32, passthrough: bool) -> hot.Hot_Input_Handle {
	context = _hot_restore_ctx()
	return hot_input_bind_vector(hot_entity_to_transform(self), is_look, target_proc != nil ? string(target_proc) : "", int(priority), state_mask, passthrough)
}

@(private = "file")
_cb_hot_input_bind_batch :: proc "c" (self: hot.Hot_Entity, descs: [^]hot.Hot_Input_Desc, count: i32) -> i32 {
	context = _hot_restore_ctx()
	if descs == nil || count <= 0 do return 0
	return i32(hot_input_bind_batch(hot_entity_to_transform(self), descs[:count]))
}

@(private = "file")
_cb_hot_input_swap :: proc "c" (handle: hot.Hot_Input_Handle, target_proc: cstring) -> bool {
	context = _hot_restore_ctx()
	return hot_input_swap(handle, target_proc != nil ? string(target_proc) : "")
}

@(private = "file")
_cb_hot_input_set_active :: proc "c" (handle: hot.Hot_Input_Handle, active: bool) -> bool {
	context = _hot_restore_ctx()
	return hot_input_set_active(handle, active)
}

@(private = "file")
_cb_hot_input_unbind :: proc "c" (handle: hot.Hot_Input_Handle) -> bool {
	context = _hot_restore_ctx()
	return hot_input_unbind(handle)
}

@(private = "file")
_cb_hot_input_set_mask :: proc "c" (self: hot.Hot_Entity, mask: u32) {
	context = _hot_restore_ctx()
	hot_input_set_mask(hot_entity_to_transform(self), mask)
}

@(private = "file")
_cb_hot_input_set_flag_bit :: proc "c" (self: hot.Hot_Entity, bit_mask: u32) {
	context = _hot_restore_ctx()
	hot_input_set_flag_bit(hot_entity_to_transform(self), bit_mask)
}

@(private = "file")
_cb_hot_input_clear_flag_bit :: proc "c" (self: hot.Hot_Entity, bit_mask: u32) {
	context = _hot_restore_ctx()
	hot_input_clear_flag_bit(hot_entity_to_transform(self), bit_mask)
}

@(private = "file")
_cb_hot_input_get_mask :: proc "c" (self: hot.Hot_Entity) -> u32 {
	context = _hot_restore_ctx()
	return hot_input_get_mask(hot_entity_to_transform(self))
}

@(private = "file")
_cb_hot_input_set_entity_enabled :: proc "c" (self: hot.Hot_Entity, enabled: bool) {
	context = _hot_restore_ctx()
	hot_input_set_entity_enabled(hot_entity_to_transform(self), enabled)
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
_cb_ai_find_path_move :: proc "c" (self: hot.Hot_Entity, goal_pos: [3]f32, speed: f32) -> bool {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	return visual_script_ai_move_runtime(hot_entity_to_transform(self), goal_pos, speed)
}

@(private = "file")
_cb_ai_check_arrival :: proc "c" (self: hot.Hot_Entity, goal_pos: [3]f32, accept_radius: f32) -> bool {
	context = _hot_restore_ctx()
	return visual_script_ai_arrived_runtime(hot_entity_to_transform(self), accept_radius, goal_pos)
}

@(private = "file")
_cb_physics_raycast :: proc "c" (ignore_self: hot.Hot_Entity, origin: [3]f32, dir: [3]f32, max_dist: f32, channel_mask: u32, out_hit: ^hot.Hot_Raycast_Hit) -> bool {
	context = _hot_restore_ctx()
	hit := visual_script_physics_raycast_runtime(hot_entity_to_transform(ignore_self), origin, dir, max_dist, channel_mask)
	if hit.hit && hit.entity.generation != 0 && hit.surface_tag == 0 {
		hit.surface_tag = entity_resolve_surface_tag(hot_entity_to_transform(hit.entity))
	}
	if out_hit != nil do out_hit^ = hit
	return hit.hit
}

@(private = "file")
_cb_physics_line_of_sight :: proc "c" (ignore_self: hot.Hot_Entity, from, to: [3]f32, channel_mask: u32) -> bool {
	context = _hot_restore_ctx()
	return visual_script_physics_line_of_sight_runtime(hot_entity_to_transform(ignore_self), from, to, channel_mask)
}

@(private = "file")
_cb_physics_raycast_all :: proc "c" (ignore_self: hot.Hot_Entity, origin, dir: [3]f32, max_dist: f32, channel_mask: u32, out_buf: [^]hot.Hot_Raycast_Hit, max_count: i32) -> i32 {
	context = _hot_restore_ctx()
	if out_buf == nil || max_count <= 0 do return 0
	hits := out_buf[:int(max_count)]
	n := visual_script_physics_raycast_all_runtime(hot_entity_to_transform(ignore_self), origin, dir, max_dist, channel_mask, hits)
	for i in 0 ..< n {
		if hits[i].hit && hits[i].entity.generation != 0 && hits[i].surface_tag == 0 {
			hits[i].surface_tag = entity_resolve_surface_tag(hot_entity_to_transform(hits[i].entity))
		}
	}
	return i32(n)
}

@(private = "file")
_cb_physics_sphere_cast :: proc "c" (ignore_self: hot.Hot_Entity, origin, dir: [3]f32, radius, max_dist: f32, channel_mask: u32, out_hit: ^hot.Hot_Raycast_Hit) -> bool {
	context = _hot_restore_ctx()
	hit := visual_script_physics_sphere_cast_runtime(hot_entity_to_transform(ignore_self), origin, dir, radius, max_dist, channel_mask)
	if hit.hit && hit.entity.generation != 0 && hit.surface_tag == 0 {
		hit.surface_tag = entity_resolve_surface_tag(hot_entity_to_transform(hit.entity))
	}
	if out_hit != nil do out_hit^ = hit
	return hit.hit
}

@(private = "file")
_cb_physics_capsule_cast :: proc "c" (ignore_self: hot.Hot_Entity, p0, p1: [3]f32, radius: f32, dir: [3]f32, max_dist: f32, channel_mask: u32, out_hit: ^hot.Hot_Raycast_Hit) -> bool {
	context = _hot_restore_ctx()
	hit := visual_script_physics_capsule_cast_runtime(hot_entity_to_transform(ignore_self), p0, p1, radius, dir, max_dist, channel_mask)
	if hit.hit && hit.entity.generation != 0 && hit.surface_tag == 0 {
		hit.surface_tag = entity_resolve_surface_tag(hot_entity_to_transform(hit.entity))
	}
	if out_hit != nil do out_hit^ = hit
	return hit.hit
}

@(private = "file")
_cb_get_surface_tag :: proc "c" (entity: hot.Hot_Entity) -> hot.Hot_Gameplay_Tag {
	context = _hot_restore_ctx()
	if entity.generation == 0 do return 0
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	return entity_resolve_surface_tag(hot_entity_to_transform(entity))
}

@(private = "file")
_cb_tag_make :: proc "c" (tag_name: cstring) -> hot.Hot_Gameplay_Tag {
	context = _hot_restore_ctx()
	if tag_name == nil do return 0
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	return gameplay_tag_make(string(tag_name))
}

@(private = "file")
_cb_tag_matches :: proc "c" (tag: hot.Hot_Gameplay_Tag, prefix_name: cstring) -> bool {
	context = _hot_restore_ctx()
	if tag == 0 || prefix_name == nil do return false
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	pref, ok := gameplay_tag_find(string(prefix_name))
	if !ok do return false
	return gameplay_tag_matches(tag, pref)
}

@(private = "file")
_cb_emit_gameplay_event_delayed :: proc "c" (tag_name: cstring, sender, target: hot.Hot_Entity, vec: [4]f32, flags: u32, delay_sec: f32) -> hot.Hot_Gameplay_Tag {
	context = _hot_restore_ctx()
	if tag_name == nil do return 0
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	return gameplay_event_emit_delayed(
		string(tag_name),
		sender.generation != 0 ? hot_entity_to_transform(sender) : Transform_Handle{},
		target.generation != 0 ? hot_entity_to_transform(target) : Transform_Handle{},
		vec,
		flags,
		delay_sec,
	)
}

@(private = "file")
_cb_vfx_spawn_on_entity_surface :: proc "c" (target: hot.Hot_Entity, origin_world: [3]f32, preset_u8: u8, spread_radius: f32) -> hot.Hot_Entity {
	context = _hot_restore_ctx()
	if target.generation == 0 do return {}
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	p_idx := clamp(int(preset_u8), 0, int(GPU_VFX_Preset.Liquid_Gel))
	h := gpu_vfx_spawn_on_entity_surface(hot_entity_to_transform(target), origin_world, GPU_VFX_Preset(p_idx), spread_radius)
	return transform_to_hot_entity(h)
}

@(private = "file")
_cb_water_add_ripple :: proc "c" (water_entity: hot.Hot_Entity, world_pos: [3]f32, strength: f32) -> bool {
	context = _hot_restore_ctx()
	if water_entity.generation == 0 do return false
	return water_surface_add_ripple(hot_entity_to_transform(water_entity), world_pos, strength)
}

@(private = "file")
_cb_physics_sample_sdf :: proc "c" (world_pos: [3]f32, out_normal: ^[3]f32) -> f32 {
	context = _hot_restore_ctx()
	d, g := world_sdf_query_distance_and_grad(world_pos)
	if out_normal != nil do out_normal^ = g
	return d
}

@(private = "file")
_cb_debug_draw_line :: proc "c" (a, b: [3]f32, color: [4]f32, duration: f32) {
	context = _hot_restore_ctx()
	visual_script_debug_draw_line_runtime(a, b, color, duration)
}

@(private = "file")
_cb_debug_draw_ray :: proc "c" (origin, dir: [3]f32, length: f32, color: [4]f32, duration: f32) {
	context = _hot_restore_ctx()
	visual_script_debug_draw_ray_runtime(origin, dir, length, color, duration)
}

@(private = "file")
_cb_debug_draw_sphere :: proc "c" (center: [3]f32, radius: f32, color: [4]f32, duration: f32) {
	context = _hot_restore_ctx()
	visual_script_debug_draw_sphere_runtime(center, radius, color, duration)
}

@(private = "file")
_cb_debug_draw_box :: proc "c" (center, size: [3]f32, color: [4]f32, duration: f32) {
	context = _hot_restore_ctx()
	visual_script_debug_draw_box_runtime(center, size, color, duration)
}

@(private = "file")
_cb_debug_draw_capsule :: proc "c" (a, b: [3]f32, radius: f32, color: [4]f32, duration: f32) {
	context = _hot_restore_ctx()
	visual_script_debug_draw_capsule_runtime(a, b, radius, color, duration)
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
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	if !_vec3_is_finite(world_pos) || !_f32_is_finite(radius) || !_f32_is_finite(impulse) do return 0
	return visual_script_csg_stamp_runtime(world_pos, radius, impulse, cut_mat_str != nil ? string(cut_mat_str) : "")
}

@(private = "file")
_cb_destruct_bend :: proc "c" (world_pos: [3]f32, hit_dir: [3]f32, beam_axis: [3]f32, radius: f32, angle_rad: f32, auto_fracture_rad: f32, out_fractured: ^bool) -> i32 {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	if !_vec3_is_finite(world_pos) || !_vec3_is_finite(hit_dir) || !_vec3_is_finite(beam_axis) || !_f32_is_finite(radius) || !_f32_is_finite(angle_rad) || !_f32_is_finite(auto_fracture_rad) {
		if out_fractured != nil do out_fractured^ = false
		return 0
	}
	aff, frac := visual_script_csg_bend_runtime(world_pos, hit_dir, beam_axis, radius, angle_rad, auto_fracture_rad)
	if out_fractured != nil do out_fractured^ = frac
	return aff
}

@(private = "file")
_cb_destruct_dent :: proc "c" (world_pos: [3]f32, normal: [3]f32, radius: f32, depth: f32) -> i32 {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	if !_vec3_is_finite(world_pos) || !_vec3_is_finite(normal) || !_f32_is_finite(radius) || !_f32_is_finite(depth) do return 0
	return visual_script_csg_dent_runtime(world_pos, normal, radius, depth)
}

@(private = "file")
_cb_destruct_slice :: proc "c" (world_pos: [3]f32, plane_normal: [3]f32, split_gap: f32, cut_mat_str: cstring) -> i32 {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	if !_vec3_is_finite(world_pos) || !_vec3_is_finite(plane_normal) || !_f32_is_finite(split_gap) do return 0
	return visual_script_csg_slice_runtime(world_pos, plane_normal, split_gap, cut_mat_str != nil ? string(cut_mat_str) : "")
}

@(private = "file")
_cb_destruct_paint_damage_material :: proc "c" (target: hot.Hot_Entity, mat_str: cstring, strain_threshold: f32) -> bool {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	if !_f32_is_finite(strain_threshold) do return false
	return visual_script_csg_paint_damage_mat_runtime(hot_entity_to_transform(target), mat_str != nil ? string(mat_str) : "", strain_threshold)
}

@(private = "file")
_cb_csg_mesh_stamp :: proc "c" (target: hot.Hot_Entity, shape: hot.Hot_CSG_Stamp_Shape, world_pos: [3]f32, world_rot: [4]f32, size: [3]f32, quality: u8, cut_mat_str: cstring) -> i32 {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	if !_vec3_is_finite(world_pos) || !_vec3_is_finite(size) do return 0
	return visual_script_csg_mesh_stamp_runtime(hot_entity_to_transform(target), u8(shape), world_pos, world_rot, size, quality, cut_mat_str != nil ? string(cut_mat_str) : "")
}

@(private = "file")
_cb_csg_mesh_stamp_impact :: proc "c" (target: hot.Hot_Entity, hit_pos: [3]f32, hit_normal: [3]f32, impulse: f32, radius: f32, quality: u8, cut_mat_str: cstring) -> i32 {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	if !_vec3_is_finite(hit_pos) || !_vec3_is_finite(hit_normal) || !_f32_is_finite(impulse) || !_f32_is_finite(radius) do return 0
	return visual_script_csg_mesh_stamp_impact_runtime(hot_entity_to_transform(target), hit_pos, hit_normal, impulse, radius, quality, cut_mat_str != nil ? string(cut_mat_str) : "")
}

@(private = "file")
_cb_csg_stamp_entity :: proc "c" (target: hot.Hot_Entity, world_pos: [3]f32, radius: f32, impulse: f32, cut_mat_str: cstring) -> i32 {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	if !_vec3_is_finite(world_pos) || !_f32_is_finite(radius) || !_f32_is_finite(impulse) do return 0
	return visual_script_csg_stamp_entity_runtime(hot_entity_to_transform(target), world_pos, radius, impulse, cut_mat_str != nil ? string(cut_mat_str) : "")
}

@(private = "file")
_cb_csg_slice_entity :: proc "c" (target: hot.Hot_Entity, world_pos: [3]f32, plane_normal: [3]f32, split_gap: f32, cut_mat_str: cstring) -> i32 {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	if !_vec3_is_finite(world_pos) || !_vec3_is_finite(plane_normal) || !_f32_is_finite(split_gap) do return 0
	return visual_script_csg_slice_entity_runtime(hot_entity_to_transform(target), world_pos, plane_normal, split_gap, cut_mat_str != nil ? string(cut_mat_str) : "")
}

@(private = "file")
_cb_async_for :: proc "c" (count: i32, batch_size: i32, user_data: rawptr, worker_proc: hot.Hot_Async_Range_Fn) {
	context = _hot_restore_ctx()
	// Do NOT hold `enter_unrecoverable_zone()` across `hot_async_for`: IronLane's fork-join
	// work-stealing executes user slices synchronously on the calling thread too, and each
	// slice runs inside its own WolfGuard `sandbox_exec` inside `_hot_async_for_thunk`.
	hot_async_for(count, batch_size, user_data, worker_proc)
}

@(private = "file")
_cb_async_dispatch :: proc "c" (self: hot.Hot_Entity, user_data: rawptr, worker_proc: hot.Hot_Async_Work_Fn, done_event_tag: cstring) {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	hot_async_dispatch(hot_entity_to_transform(self), user_data, worker_proc, done_event_tag != nil ? string(done_event_tag) : "")
}

@(private = "file")
_cb_async_read_file :: proc "c" (path: cstring) -> hot.Hot_Async_Read_Handle {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	return hot_async_read_file(path != nil ? string(path) : "")
}

@(private = "file")
_cb_async_poll_read :: proc "c" (handle: hot.Hot_Async_Read_Handle, out_ptr: ^rawptr, out_len: ^i32, out_done: ^bool) -> bool {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	bytes, done, ok := hot_async_poll_read(handle)
	if out_done != nil do out_done^ = done
	if ok && len(bytes) > int(max(i32)) {
		if out_ptr != nil do out_ptr^ = nil
		if out_len != nil do out_len^ = 0
		return false
	}
	if out_ptr != nil  do out_ptr^  = raw_data(bytes) if len(bytes) > 0 else nil
	if out_len != nil  do out_len^  = i32(len(bytes))
	return ok
}

@(private = "file")
_cb_async_free_read :: proc "c" (handle: hot.Hot_Async_Read_Handle) {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	hot_async_free_read(handle)
}

@(private = "file")
_cb_async_write_file :: proc "c" (path: cstring, data_ptr: rawptr, data_len: i32) -> bool {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	if path == nil || data_len < 0 do return false
	data: []u8 = nil
	if data_ptr != nil && data_len > 0 {
		data = (cast([^]u8)data_ptr)[:data_len]
	}
	return hot_async_write_file(string(path), data)
}

@(private = "file")
_cb_move_depenetrate :: proc "c" (self: hot.Hot_Entity, pos: [3]f32, shape: hot.Move_Shape, channel_mask: u32, iters: i32, out_pos: ^[3]f32) -> bool {
	context = _hot_restore_ctx()
	safe_pos := _vec3_is_finite(pos) ? pos : [3]f32{}
	rp, pen := visual_script_move_depenetrate_runtime(hot_entity_to_transform(self), safe_pos, shape, channel_mask, iters)
	if out_pos != nil do out_pos^ = rp
	return pen
}

@(private = "file")
_cb_move_probe_surface :: proc "c" (self: hot.Hot_Entity, pos: [3]f32, shape: hot.Move_Shape, dir: [3]f32, max_dist, max_slope_deg: f32, channel_mask: u32, out_contact: ^hot.Surface_Contact) -> bool {
	context = _hot_restore_ctx()
	if !_vec3_is_finite(pos) || !_vec3_is_finite(dir) || !_f32_is_finite(max_dist) {
		if out_contact != nil do out_contact^ = {}
		return false
	}
	c := visual_script_move_probe_surface_runtime(hot_entity_to_transform(self), pos, shape, dir, max_dist, max_slope_deg, channel_mask)
	if out_contact != nil do out_contact^ = c
	return c.hit
}

@(private = "file")
_cb_move_collide_and_slide :: proc "c" (self: hot.Hot_Entity, pos, vel: [3]f32, shape: hot.Move_Shape, cfg: hot.Slide_Config, dt: f32, out_res: ^hot.Slide_Result) -> bool {
	context = _hot_restore_ctx()
	safe_pos := _vec3_is_finite(pos) ? pos : [3]f32{}
	safe_vel := _vec3_is_finite(vel) ? vel : [3]f32{}
	safe_dt := _f32_is_finite(dt) ? max(dt, f32(0.0)) : f32(0.0)
	res := visual_script_move_collide_slide_runtime(hot_entity_to_transform(self), safe_pos, safe_vel, shape, cfg, safe_dt)
	if out_res != nil do out_res^ = res
	return res.hit_count > 0
}

@(private = "file")
_cb_move_try_step_up :: proc "c" (self: hot.Hot_Entity, pos, delta: [3]f32, shape: hot.Move_Shape, max_step, max_slope_deg: f32, channel_mask: u32, out_pos: ^[3]f32) -> bool {
	context = _hot_restore_ctx()
	if !_vec3_is_finite(pos) || !_vec3_is_finite(delta) || !_f32_is_finite(max_step) {
		if out_pos != nil do out_pos^ = pos
		return false
	}
	np, stepped := visual_script_move_try_step_up_runtime(hot_entity_to_transform(self), pos, delta, shape, max_step, max_slope_deg, channel_mask)
	if out_pos != nil do out_pos^ = np
	return stepped
}

@(private = "file")
_cb_move_stick_to_surface :: proc "c" (self: hot.Hot_Entity, pos: [3]f32, shape: hot.Move_Shape, snap_dist, max_slope_deg: f32, channel_mask: u32, out_pos: ^[3]f32, out_contact: ^hot.Surface_Contact) -> bool {
	context = _hot_restore_ctx()
	if !_vec3_is_finite(pos) || !_f32_is_finite(snap_dist) {
		if out_pos != nil do out_pos^ = pos
		if out_contact != nil do out_contact^ = {}
		return false
	}
	np, c := visual_script_move_stick_surface_runtime(hot_entity_to_transform(self), pos, shape, snap_dist, max_slope_deg, channel_mask)
	if out_pos != nil do out_pos^ = np
	if out_contact != nil do out_contact^ = c
	return c.hit
}

@(private = "file")
_cb_physics_get_velocity :: proc "c" (target: hot.Hot_Entity, out_lin_vel, out_ang_vel: ^[3]f32) -> bool {
	context = _hot_restore_ctx()
	lv, av, ok := visual_script_physics_get_velocity_runtime(hot_entity_to_transform(target))
	if out_lin_vel != nil do out_lin_vel^ = lv
	if out_ang_vel != nil do out_ang_vel^ = av
	return ok
}

@(private = "file")
_cb_physics_set_velocity :: proc "c" (target: hot.Hot_Entity, lin_vel, ang_vel: [3]f32) {
	context = _hot_restore_ctx()
	lv := _vec3_is_finite(lin_vel) ? lin_vel : [3]f32{}
	av := _vec3_is_finite(ang_vel) ? ang_vel : [3]f32{}
	visual_script_physics_set_velocity_runtime(hot_entity_to_transform(target), lv, av)
}

@(private = "file")
_cb_physics_add_force_at_point :: proc "c" (target: hot.Hot_Entity, force, world_point: [3]f32, dt: f32) {
	context = _hot_restore_ctx()
	if !_vec3_is_finite(force) || !_vec3_is_finite(world_point) || !_f32_is_finite(dt) || dt <= 0.0 do return
	visual_script_physics_add_force_at_point_runtime(hot_entity_to_transform(target), force, world_point, dt)
}

@(private = "file")
_cb_physics_add_torque :: proc "c" (target: hot.Hot_Entity, torque: [3]f32, dt: f32) {
	context = _hot_restore_ctx()
	if !_vec3_is_finite(torque) || !_f32_is_finite(dt) || dt <= 0.0 do return
	visual_script_physics_add_torque_runtime(hot_entity_to_transform(target), torque, dt)
}

@(private = "file")
_cb_physics_sample_gravity :: proc "c" (world_pos: [3]f32, out_gravity: ^[3]f32) -> bool {
	context = _hot_restore_ctx()
	safe_pos := _vec3_is_finite(world_pos) ? world_pos : [3]f32{}
	g, ov := visual_script_physics_sample_gravity_runtime(safe_pos)
	if out_gravity != nil do out_gravity^ = g
	return ov
}

@(private = "file")
_cb_ai_get_desired_velocity :: proc "c" (self: hot.Hot_Entity, out_vel: ^[3]f32) -> bool {
	context = _hot_restore_ctx()
	vel, ok := nav_agent_get_desired_velocity(ctx_world(), hot_entity_to_transform(self))
	if out_vel != nil do out_vel^ = vel
	return ok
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

@(private = "file")
_hot_alloc :: #force_inline proc() -> runtime.Allocator {
	return runtime.default_allocator()
}

@(private = "file")
_ensure_hot_init :: proc() {
	if _hot_reg.initialized do return
	alloc := _hot_alloc()
	_hot_reg.initialized = true
	if _hot_reg.entries == nil     do _hot_reg.entries     = make([dynamic]Hot_Proc_Entry, 0, 32, alloc)
	if _hot_reg.by_name == nil     do _hot_reg.by_name     = make(map[string]int, 32, alloc)
	if _hot_reg.sig_metas == nil   do _hot_reg.sig_metas   = make([dynamic]hot.Hot_Proc_Sig_Meta, 0, 16, alloc)
	if _hot_reg.sig_by_name == nil do _hot_reg.sig_by_name = make(map[string]int, 16, alloc)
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
		vfx_emit_burst                  = _cb_vfx_emit_burst,
		vfx_set_rate                    = _cb_vfx_set_rate,
		delay_schedule                  = _cb_delay_schedule,
		hot_input_bind                  = _cb_hot_input_bind,
		hot_input_bind_vector           = _cb_hot_input_bind_vector,
		hot_input_bind_batch            = _cb_hot_input_bind_batch,
		hot_input_swap                  = _cb_hot_input_swap,
		hot_input_set_active            = _cb_hot_input_set_active,
		hot_input_unbind                = _cb_hot_input_unbind,
		hot_input_set_mask              = _cb_hot_input_set_mask,
		hot_input_set_flag_bit          = _cb_hot_input_set_flag_bit,
		hot_input_clear_flag_bit        = _cb_hot_input_clear_flag_bit,
		hot_input_get_mask              = _cb_hot_input_get_mask,
		hot_input_set_entity_enabled    = _cb_hot_input_set_entity_enabled,
		hot_input_bind_id               = _cb_hot_input_bind_id,
		hot_input_action_id             = _cb_hot_input_action_id,
		vfx_set_color                   = _cb_vfx_set_color,
		vfx_set_attractor               = _cb_vfx_set_attractor,
		vfx_set_wind                    = _cb_vfx_set_wind,
		vfx_bind_contact                = _cb_vfx_bind_contact,
		try_state_blob                  = _cb_try_state_blob,
		has_tag                         = _cb_has_tag,
		add_tag                         = _cb_add_tag,
		remove_tag                      = _cb_remove_tag,
		find_by_tag                     = _cb_find_by_tag,
		get_parent                      = _cb_get_parent,
		get_children                    = _cb_get_children,
		get_name                        = _cb_get_name,
		physics_overlap_sphere_all      = _cb_physics_overlap_sphere_all,
		bind_delegate_listener          = _cb_bind_delegate_listener,
		unbind_delegate_listener        = _cb_unbind_delegate_listener,
		bind_on_hit                     = _cb_bind_on_hit,
		unbind_on_hit                   = _cb_unbind_on_hit,
		bind_on_overlap                 = _cb_bind_on_overlap,
		unbind_on_overlap               = _cb_unbind_on_overlap,
		emit_gameplay_event             = _cb_emit_gameplay_event,
		poll_gameplay_events            = _cb_poll_gameplay_events,
		bind_on_gameplay_event          = _cb_bind_on_gameplay_event,
		unbind_on_gameplay_event        = _cb_unbind_on_gameplay_event,
		physics_line_of_sight           = _cb_physics_line_of_sight,
		physics_raycast_all             = _cb_physics_raycast_all,
		physics_sphere_cast             = _cb_physics_sphere_cast,
		physics_capsule_cast            = _cb_physics_capsule_cast,
		physics_sample_sdf              = _cb_physics_sample_sdf,
		debug_draw_line                 = _cb_debug_draw_line,
		debug_draw_ray                  = _cb_debug_draw_ray,
		debug_draw_sphere               = _cb_debug_draw_sphere,
		debug_draw_box                  = _cb_debug_draw_box,
		debug_draw_capsule              = _cb_debug_draw_capsule,
		get_surface_tag                 = _cb_get_surface_tag,
		tag_make                        = _cb_tag_make,
		tag_matches                     = _cb_tag_matches,
		emit_gameplay_event_delayed     = _cb_emit_gameplay_event_delayed,
		vfx_spawn_on_entity_surface     = _cb_vfx_spawn_on_entity_surface,
		water_add_ripple                = _cb_water_add_ripple,
		csg_mesh_stamp                  = _cb_csg_mesh_stamp,
		csg_mesh_stamp_impact           = _cb_csg_mesh_stamp_impact,
		csg_stamp_entity                = _cb_csg_stamp_entity,
		csg_slice_entity                = _cb_csg_slice_entity,
		async_for                       = _cb_async_for,
		async_dispatch                  = _cb_async_dispatch,
		async_read_file                 = _cb_async_read_file,
		async_poll_read                 = _cb_async_poll_read,
		async_free_read                 = _cb_async_free_read,
		async_write_file                = _cb_async_write_file,
		move_depenetrate                = _cb_move_depenetrate,
		move_probe_surface              = _cb_move_probe_surface,
		move_collide_and_slide          = _cb_move_collide_and_slide,
		move_try_step_up                = _cb_move_try_step_up,
		move_stick_to_surface           = _cb_move_stick_to_surface,
		physics_get_velocity            = _cb_physics_get_velocity,
		physics_set_velocity            = _cb_physics_set_velocity,
		physics_add_force_at_point      = _cb_physics_add_force_at_point,
		physics_add_torque              = _cb_physics_add_torque,
		physics_sample_gravity          = _cb_physics_sample_gravity,
		ai_get_desired_velocity         = _cb_ai_get_desired_velocity,
		intern_persistent_cstr          = _cb_intern_persistent_cstr,
	}
	_hot_cartridge_fill_v23_api(&_hot_api_table)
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
	alloc := _hot_alloc()

	cloned_pins: []hot.Hot_Proc_Pin_Meta
	if len(sig.pins) > 0 {
		cloned_pins = make([]hot.Hot_Proc_Pin_Meta, len(sig.pins), alloc)
		for p, i in sig.pins {
			cloned_pins[i] = p
			cloned_pins[i].name        = strings.clone(p.name, alloc)
			cloned_pins[i].custom_type = p.custom_type != "" ? strings.clone(p.custom_type, alloc) : ""
		}
	}
	entry := hot.Hot_Proc_Sig_Meta{
		proc_name        = strings.clone(sig.proc_name, alloc),
		display_title    = strings.clone(sig.display_title != "" ? sig.display_title : sig.proc_name, alloc),
		namespace_name   = strings.clone(sig.namespace_name != "" ? sig.namespace_name : "Odin_Hot", alloc),
		doc_comment      = sig.doc_comment != "" ? strings.clone(sig.doc_comment, alloc) : "",
		source_proc_name = sig.source_proc_name != "" ? strings.clone(sig.source_proc_name, alloc) : "",
		is_pure          = sig.is_pure,
		pins             = cloned_pins,
	}

	if idx, exists := _hot_reg.sig_by_name[sig.proc_name]; exists {
		old := _hot_reg.sig_metas[idx]
		if old.source_proc_name != "" {
			delete_key(&_hot_reg.sig_by_name, old.source_proc_name)
		}
		delete(old.display_title, alloc)
		delete(old.namespace_name, alloc)
		if old.doc_comment != "" do delete(old.doc_comment, alloc)
		if old.source_proc_name != "" do delete(old.source_proc_name, alloc)
		for p in old.pins {
			delete(p.name, alloc)
			if p.custom_type != "" do delete(p.custom_type, alloc)
		}
		delete(old.pins, alloc)
		// Keep existing map key string alive for `entry.proc_name`
		delete(entry.proc_name, alloc)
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
	alloc := _hot_alloc()
	if idx, exists := _hot_reg.by_name[name]; exists {
		_hot_reg.entries[idx].static_fn = fn
		if _hot_reg.entries[idx].hot_gen == 0 {
			_hot_reg.entries[idx].active_fn = fn
		}
		if source_file != "" {
			if _hot_reg.entries[idx].source_file != "" do delete(_hot_reg.entries[idx].source_file, alloc)
			_hot_reg.entries[idx].source_file = strings.clone(source_file, alloc)
		}
		return
	}
	cname := strings.clone(name, alloc)
	csrc  := source_file != "" ? strings.clone(source_file, alloc) : ""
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
	idx, ok := _hot_reg.by_name[name]
	return ok && idx >= 0 && idx < len(_hot_reg.entries) && _hot_reg.entries[idx].active_fn != nil
}

hot_proc_slot_has_fn :: proc(slot: i32) -> bool {
	if !_hot_reg.initialized || slot < 0 || int(slot) >= len(_hot_reg.entries) do return false
	return _hot_reg.entries[slot].active_fn != nil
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
	cname := strings.clone(name, _hot_alloc())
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
	prev_world := _hot_api_table.host_world
	prev_host_alloc := _hot_api_table.host_allocator
	prev_host_temp := _hot_api_table.host_temp_allocator
	_hot_active_user_ctx               = context.user_ptr
	_hot_active_allocator              = context.allocator
	_hot_api_table.host_world          = ctx_world()
	_hot_api_table.host_allocator      = context.allocator
	_hot_api_table.host_temp_allocator = context.temp_allocator
	defer {
		_hot_active_user_ctx               = prev_ctx
		_hot_active_allocator              = prev_alloc
		_hot_api_table.host_world          = prev_world
		_hot_api_table.host_allocator      = prev_host_alloc
		_hot_api_table.host_temp_allocator = prev_host_temp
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
		prev_ent := hot.set_current_entity(thunk.self)
		fault, exec_ok := crash_journal.sandbox_exec_with_timeout(_hot_call_thunk_proc, &thunk, _hot_reg.preflight_timeout_ms)
		_ = hot.set_current_entity(prev_ent)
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

			alloc := _hot_alloc()
			_free_last_sandbox_fault()
			_hot_reg.last_fault = Hot_Sandbox_Fault_Report{
				has_fault = true,
				proc_name = strings.clone(proc_name, alloc),
				reason    = strings.clone(reason, alloc),
				file      = strings.clone(ffile, alloc),
				line      = fline,
				entity    = tH,
				code      = fcode,
			}
			return false, _hot_reg.last_fault.reason
		}
	}
	return true, ""
}

@(private = "file")
_rollback_probation_entry :: proc(entry: ^Hot_Proc_Entry, self_tH: Transform_Handle, reason: string, ffile: string, fline: i32, fcode: u32) {
	alloc := _hot_alloc()
	_free_last_sandbox_fault()
	_hot_reg.last_fault = Hot_Sandbox_Fault_Report{
		has_fault = true,
		proc_name = strings.clone(entry.name, alloc),
		reason    = strings.clone(reason, alloc),
		file      = strings.clone(ffile, alloc),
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

	prev_ctx       := _hot_active_user_ctx
	prev_alloc     := _hot_active_allocator
	prev_host_w    := _hot_api_table.host_world
	prev_host_a    := _hot_api_table.host_allocator
	prev_host_temp := _hot_api_table.host_temp_allocator
	_hot_active_user_ctx = context.user_ptr
	_hot_active_allocator = context.allocator
	_hot_api_table.host_world          = ctx_world()
	_hot_api_table.host_allocator      = context.allocator
	_hot_api_table.host_temp_allocator = context.temp_allocator
	defer {
		_hot_active_user_ctx               = prev_ctx
		_hot_active_allocator              = prev_alloc
		_hot_api_table.host_world          = prev_host_w
		_hot_api_table.host_allocator      = prev_host_a
		_hot_api_table.host_temp_allocator = prev_host_temp
	}

	in_probation := entry.probation_ticks > 0
	prob_cp: VG_Entity_Swap_Checkpoint
	if in_probation && Handle(self_tH).generation != 0 {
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
	prev_ent := hot.set_current_entity(thunk.self)
	defer _ = hot.set_current_entity(prev_ent)
	fault, ok := crash_journal.sandbox_exec_with_timeout(_hot_call_thunk_proc, &thunk, _hot_reg.live_timeout_ms)
	// Re-index `entry` after script execution: callbacks may have appended to `_hot_reg.entries` and reallocated it.
	if idx < 0 || idx >= len(_hot_reg.entries) do return ok
	entry = &_hot_reg.entries[idx]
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
		// In live rendering (`gfx.frame_index > 0`), decrement probation at most once per
		// frame so N entities invoking the same proc in Frame 1 cannot exhaust probation early.
		cur_frame := u64(gfx.frame_index)
		if cur_frame == 0 || entry.last_probation_frame != cur_frame {
			entry.probation_ticks -= 1
			entry.last_probation_frame = cur_frame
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
		migrated_blobs     = visual_script_migrated_blob_count(),
		preflight_checked  = _hot_reg.preflight_checked_count,
		preflight_rejected = _hot_reg.preflight_rejected_count,
		rollback_count     = _hot_reg.rollback_count,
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
	// Only promote a proven (non-faulted, post-probation) implementation into `prev_good_fn`
	// so rapid double-swaps never overwrite a known-good fallback with an unproven candidate.
	if !e.faulted && e.probation_ticks == 0 && e.active_fn != nil {
		e.prev_good_fn  = e.active_fn
		e.prev_good_gen = e.hot_gen
	}
	e.active_fn            = new_fn
	e.hot_gen              = cand_gen
	e.probation_ticks      = e.prev_good_fn != nil ? HOT_V2_PROBATION_TICKS : 0
	e.last_probation_frame = 0
	e.faulted              = false
	e.rolled_back          = false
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
	alloc := _hot_alloc()
	if _hot_reg.last_fault.proc_name != "" do delete(_hot_reg.last_fault.proc_name, alloc)
	if _hot_reg.last_fault.reason    != "" do delete(_hot_reg.last_fault.reason, alloc)
	if _hot_reg.last_fault.file      != "" do delete(_hot_reg.last_fault.file, alloc)
	_hot_reg.last_fault = {}
}

hot_cartridge_clear_faults :: proc() {
	subsystem_rearm_all()
	if !_hot_reg.initialized do return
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

// Invokes a registered static `@(hot_proc)` or `@(bp_node)` procedure under WolfGuard sandbox.
hot_proc_invoke :: proc(name: string, self_tH: Transform_Handle, dt: f32, frame: ^hot.Hot_Call_Frame) -> bool {
	_ensure_hot_init()
	idx, ok := _hot_reg.by_name[name]
	if !ok do return false
	return _invoke_entry_sandboxed(idx, self_tH, dt, frame)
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

// Pure in-process merge helper for sandbox/probation unit tests (zero DLLs).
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

	// Stage all entries first so cross-calling procs in the same patch preflight against
	// the new dispatch table, rolling back atomically if any candidate fails preflight.
	_Patch_Backup :: struct {
		idx:        int,
		existed:    bool,
		prev_entry: Hot_Proc_Entry,
	}
	backups := make([dynamic]_Patch_Backup, 0, n, context.temp_allocator)
	alloc := _hot_alloc()
	prev_entries_len := len(_hot_reg.entries)
	swapped_indices := make(map[int]bool, max(n, 4), context.temp_allocator)
	for i := 0; i < n; i += 1 {
		s_name := exported_names[i]
		fn_ptr := exported_fns[i]
		if s_name == "" || fn_ptr == nil do continue
		if idx, exists := _hot_reg.by_name[s_name]; exists {
			e := &_hot_reg.entries[idx]
			append(&backups, _Patch_Backup{idx = idx, existed = true, prev_entry = e^})
			if !e.faulted && e.probation_ticks == 0 && e.active_fn != nil {
				e.prev_good_fn  = e.active_fn
				e.prev_good_gen = e.hot_gen
			}
			e.active_fn            = fn_ptr
			e.hot_gen              = cand_gen
			e.probation_ticks      = e.prev_good_fn != nil ? HOT_V2_PROBATION_TICKS : 0
			e.last_probation_frame = 0
			e.faulted              = false
			e.rolled_back          = false
			swapped_indices[idx] = true
		} else {
			cname := strings.clone(s_name, alloc)
			nidx  := len(_hot_reg.entries)
			append(&_hot_reg.entries, Hot_Proc_Entry{
				name      = cname,
				static_fn = nil,
				active_fn = fn_ptr,
				hot_gen   = cand_gen,
			})
			_hot_reg.by_name[cname] = nidx
			append(&backups, _Patch_Backup{idx = nidx, existed = false})
			swapped_indices[nidx] = true
		}
		swapped_count += 1
	}

	for i := 0; i < n; i += 1 {
		if exported_names[i] == "" || exported_fns[i] == nil do continue
		src_file := ""
		if e_idx, ex := _hot_reg.by_name[exported_names[i]]; ex {
			src_file = _hot_reg.entries[e_idx].source_file
		}
		pf_ok, pf_reason := _preflight_validate_candidate(exported_names[i], src_file, exported_fns[i])
		if !pf_ok {
			for bi := len(backups) - 1; bi >= 0; bi -= 1 {
				b := backups[bi]
				if b.existed && b.idx < prev_entries_len {
					_hot_reg.entries[b.idx] = b.prev_entry
				}
			}
			// Truncate ALL newly appended entries (including any dynamically resolved during preflight)
			// so `by_name` indices stay contiguous and no freed name string dangles.
			for len(_hot_reg.entries) > prev_entries_len {
				tail := pop(&_hot_reg.entries)
				delete_key(&_hot_reg.by_name, tail.name)
				delete(tail.name, alloc)
			}
			_hot_reg.generation = prev_gen
			_set_hot_status(.Rolled_Back, fmt.tprintf("Pre-Flight blocked '%s'", exported_names[i]), pf_reason)
			return 0, false
		}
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

// Resets all in-process test overrides back to their statically compiled native procs.
hot_cartridge_unload_all :: proc() {
	if !_hot_reg.initialized do return
	visual_script_scrub_external_cstrings()
	for &e in _hot_reg.entries {
		e.active_fn       = e.static_fn
		e.prev_good_fn    = e.static_fn
		e.hot_gen         = 0
		e.prev_good_gen   = 0
		e.probation_ticks = 0
		e.rolled_back     = false
	}
}

// Frees all static hot-proc registry allocations at shutdown.
@(private = "file")
_hot_str_intern_mu:   sync.Mutex
@(private = "file")
_hot_str_intern_map:  map[string]cstring
@(private = "file")
_hot_str_intern_bufs: [dynamic][]u8

@(private = "file")
_cb_intern_persistent_cstr :: proc "c" (data: rawptr, length: i32) -> cstring {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	if data == nil || length <= 0 do return ""
	sv := transmute(string)runtime.Raw_String{data = cast([^]u8)data, len = int(length)}
	sync.mutex_lock(&_hot_str_intern_mu)
	defer sync.mutex_unlock(&_hot_str_intern_mu)
	if existing, ok := _hot_str_intern_map[sv]; ok {
		return existing
	}
	alloc := _hot_alloc()
	buf, err := make([]u8, int(length) + 1, alloc)
	if err != .None || len(buf) != int(length) + 1 do return ""
	copy(buf[:int(length)], sv)
	buf[int(length)] = 0
	key := string(buf[:int(length)])
	cs  := cstring(raw_data(buf))
	if _hot_str_intern_map == nil {
		_hot_str_intern_map = make(map[string]cstring, 32, alloc)
	}
	if _hot_str_intern_bufs == nil {
		_hot_str_intern_bufs = make([dynamic][]u8, 0, 32, alloc)
	}
	_hot_str_intern_map[key] = cs
	append(&_hot_str_intern_bufs, buf)
	return cs
}

hot_cartridge_shutdown :: proc() {
	if !_hot_reg.initialized do return
	hot_cartridge_unload_all()
	alloc := _hot_alloc()

	sync.mutex_lock(&_hot_str_intern_mu)
	for buf in _hot_str_intern_bufs {
		delete(buf, alloc)
	}
	delete(_hot_str_intern_bufs)
	delete(_hot_str_intern_map)
	_hot_str_intern_bufs = nil
	_hot_str_intern_map  = nil
	sync.mutex_unlock(&_hot_str_intern_mu)

	for e in _hot_reg.entries {
		if e.name != "" do delete(e.name, alloc)
		if e.source_file != "" do delete(e.source_file, alloc)
	}
	delete(_hot_reg.entries)
	delete(_hot_reg.by_name)

	for m in _hot_reg.sig_metas {
		if m.proc_name != "" do delete(m.proc_name, alloc)
		if m.display_title != "" do delete(m.display_title, alloc)
		if m.namespace_name != "" do delete(m.namespace_name, alloc)
		if m.doc_comment != "" do delete(m.doc_comment, alloc)
		if m.source_proc_name != "" do delete(m.source_proc_name, alloc)
		for p in m.pins {
			if p.name != "" do delete(p.name, alloc)
			if p.custom_type != "" do delete(p.custom_type, alloc)
		}
		if len(m.pins) > 0 do delete(m.pins, alloc)
	}
	delete(_hot_reg.sig_metas)
	delete(_hot_reg.sig_by_name)

	if _hot_reg.last_message != "" do delete(_hot_reg.last_message, alloc)
	if _hot_reg.last_stderr != "" do delete(_hot_reg.last_stderr, alloc)
	_free_last_sandbox_fault()
	_hot_reg = {}
}

@(private = "file")
_set_hot_status :: proc(st: Hot_Reload_Status, msg: string, err_detail: string) {
	alloc := _hot_alloc()
	_hot_reg.status = st
	if _hot_reg.last_message != "" do delete(_hot_reg.last_message, alloc)
	if _hot_reg.last_stderr  != "" do delete(_hot_reg.last_stderr, alloc)
	_hot_reg.last_message = msg != "" ? strings.clone(msg, alloc) : ""
	_hot_reg.last_stderr  = err_detail != "" ? strings.clone(err_detail, alloc) : ""
}

hot_cartridge_clear_status :: proc() {
	_set_hot_status(.Idle, "", "")
}

hot_cartridge_status :: proc() -> (status: Hot_Reload_Status, generation: int, last_ms: f32, msg: string, stderr_text: string) {
	return _hot_reg.status, _hot_reg.generation, _hot_reg.last_swap_ms, _hot_reg.last_message, _hot_reg.last_stderr
}

hot_cartridge_generation :: proc() -> int {
	return _hot_reg.generation
}

// Resolves Odin compiler binary: bundled `<repo>/tools/odin/` first for standalone portability,
// then `ODIN_ROOT`, then `PATH`.
resolve_odin_binary :: proc(allocator := context.temp_allocator) -> string {
	path, _ := resolve_host_tool("odin", "tools/odin", "", true, allocator)
	return path
}
