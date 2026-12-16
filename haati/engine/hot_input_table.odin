package engine

// =============================================================================
// 16-BYTE BIT_FIELD HOT-INPUT TABLE & LAZY BRANCH-TRIMMER (`hot_input_table.odin`)
// =============================================================================
// Cache-packed, zero-allocation-on-dispatch input routing engine:
//   - `Input_Header` (`bit_field u16`, 2 bytes): 6-bit priority (`0..63`), 2-bit edge
//     (`Pressed`/`Released`/`Both`/`Held`), 1-bit `passthrough` (false = exclusive by default),
//     1-bit `active` live mute, and 1-bit `was_pressed` anti-stuck-key latch.
//   - `Hot_Input_Slot` (16 bytes, naturally aligned, 4 slots per 64-byte cache line):
//     stores per-entity `state_mask: u32`, generational `Transform_Handle`, O(1) `proc_slot: u16`
//     (`0` = nil/parked), `Input_Header`, and 16-bit `handle_tag` (survives lazy-trim reorders!).
//   - Dedicated analog vector channels (`HOT_ACTION_MOVE = 254`, `HOT_ACTION_LOOK = 255`) kept
//     distinct from discrete interned actions (`1..253`).
//   - Lazy Branch-Trimming: mutations ONLY set 1 bit in `dirty_actions: [4]u64` (~1 ns); trimming
//     partitions live+active+matching slots to `0 ..< active_count` sorted descending by priority
//     only when that action actually fires or flushes stolen latches.
//   - Anti-Stuck-Key / Stolen-Release Guarantee: whenever a latched (`was_pressed == true`) slot
//     is shadowed by a higher priority, muted (`active = false`), masked out (Stun/State change),
//     or physically released while shadowed, it receives ONE clean cancel signal (`pressed = false`
//     or `{0, 0}` for Move/Look) and clears its latch (never double-fires!).

import "base:runtime"
import "core:math/linalg"
import "core:strings"
import hot "hot_api"

HOT_INPUT_MAX_ACTIONS   :: 256
HOT_ACTION_NONE         :: u8(0)
HOT_ACTION_MAX_DISCRETE :: u8(253) // 1..253 interned discrete actions
HOT_ACTION_MOVE         :: u8(254) // Dedicated WASD / Left Stick 2D movement vector
HOT_ACTION_LOOK         :: u8(255) // Dedicated Mouse / Right Stick 2D look vector

HOT_INPUT_MAX_PRIORITY :: 63

// Exact 2-byte bit_field header (zero heap, zero bit-masking boilerplate).
Input_Header :: bit_field u16 {
	priority:    u8   | 6, // 0..63 (default 1 = locomotion; 5 = channeling; 15 = UI; supports legacy 20/30)
	edge:        u8   | 2, // 0=Pressed, 1=Released, 2=Both, 3=Held (matches hot.Hot_Trigger_Edge)
	passthrough: bool | 1, // false (default) = exclusive top-priority; true = observer/passthrough
	active:      bool | 1, // 1-bit live mute/unmute
	was_pressed: bool | 1, // 1-bit anti-stuck-key / stolen-release latch
	is_native:   bool | 1, // 1-bit native Odin callback slot (never collides with entity Transform generation!)
	_reserved:   u8   | 4, // Reserved for future device/tap/hold/chord flags
}
#assert(size_of(Input_Header) == 2)

// Exact 16-byte naturally-aligned hot dispatch slot (4 slots per 64-byte CPU cache line!).
Hot_Input_Slot :: struct {
	state_mask: u32,          // 4 B — entity private bit_set[$E; u32] (0 = Always active)
	entity_idx: u32,          // 4 B — Transform_Handle.index
	entity_gen: u16,          // 2 B — Transform_Handle.generation (dead-entity guard)
	proc_slot:  u16,          // 2 B — index into cold target table (0 = nil/parked!)
	hdr:        Input_Header, // 2 B — bit_field u16
	handle_tag: u16,          // 2 B — 1..65535 per-bucket handle tag (survives trim reorder!)
}
#assert(size_of(Hot_Input_Slot) == 16)

Hot_Input_Telemetry :: struct {
	total_slots:        int,
	active_slots:       int,
	interned_actions:   int,
	trim_passes:        u64,
	dispatch_calls:     u64,
	stolen_cancels:     u64,
	dead_slots_pruned:  u64,
}

Hot_Input_Native_Action_Cb :: #type proc(action_id: u8, is_pressed: bool, owner: rawptr) -> bool
Hot_Input_Native_Vector_Cb :: #type proc(vec: [2]f32, owner: rawptr) -> bool

Hot_Input_Bucket_Info :: struct {
	total_slots:     int,
	active_slots:    int,
	top_priority:    u8,
	top_passthrough: bool,
	top_target:      string,
	is_latched:      bool,
}

@(private = "file")
_Hot_Input_Target :: struct {
	target_proc:      string,
	hot_slot:         i32,
	node_uid:         int,
	is_native:        bool,
	native_action_cb: Hot_Input_Native_Action_Cb,
	native_vector_cb: Hot_Input_Native_Vector_Cb,
	native_owner:     rawptr,
}

@(private = "file")
_Hot_Input_Bucket :: struct {
	slots:        [dynamic]Hot_Input_Slot,
	active_count: int, // Trimmed hot prefix `slots[:active_count]` sorted descending by priority
	next_tag:     u16,
}

@(private = "file")
_Hot_Input_Entity_State :: struct {
	state_mask:    u32,      // Entity-private 32-bit state flags (default 0)
	disabled:      bool,     // Entity-wide 1-bit mute (`hot.set_input_enabled(self, false)`)
	bound_actions: [4]u64,   // 256-bit mask of buckets this entity has bound slots in
}

@(private = "file")
_Hot_Input_Table :: struct {
	initialized:      bool,
	reset_epoch:      u8,
	has_relocated:    bool,
	next_global_tag:  u16,
	allocator:        runtime.Allocator,

	// Action name <-> 1-byte `u8` interner (`1..253`; `254`=Move, `255`=Look)
	action_to_id:     map[string]u8,
	id_to_action:     [HOT_INPUT_MAX_ACTIONS]string,
	next_action_id:   u8,
	interned_count:   int,

	// `[256]` cache-packed buckets + 256-bit dirty & latched bitsets
	buckets:          [HOT_INPUT_MAX_ACTIONS]_Hot_Input_Bucket,
	dirty_actions:       [4]u64,
	latched_actions:     [4]u64,
	pending_latch_check: [4]u64,
	bound_buckets:    [4]u64, // Non-empty buckets (`0 ns` skip when empty)

	// Per-entity state masks (`_entity_key(tH) -> _Hot_Input_Entity_State`)
	entities:         map[u64]_Hot_Input_Entity_State,

	// Cold deduplicated dispatch target table (`targets[0]` reserved as nil/parked!)
	targets:          [dynamic]_Hot_Input_Target,
	free_targets:     [dynamic]u16,
	target_key_to_id: map[string]u16,

	// Diagnostic telemetry
	trim_passes:       u64,
	dispatch_calls:    u64,
	stolen_cancels:    u64,
	dead_slots_pruned: u64,
}

@(private = "package")
_hot_in: _Hot_Input_Table

@(private = "package")
_hot_in_ensure_init :: proc() {
	if _hot_in.initialized do return
	alloc := runtime.default_allocator()
	_hot_in.initialized      = true
	_hot_in.allocator        = alloc
	_hot_in.reset_epoch      = _hot_in.reset_epoch == 0 ? 1 : _hot_in.reset_epoch
	_hot_in.next_action_id   = 1
	_hot_in.action_to_id     = make(map[string]u8, 32, alloc)
	_hot_in.entities         = make(map[u64]_Hot_Input_Entity_State, 32, alloc)
	_hot_in.targets          = make([dynamic]_Hot_Input_Target, 1, 32, alloc) // slot 0 = nil/parked
	_hot_in.targets[0]       = {hot_slot = -1}
	_hot_in.free_targets     = make([dynamic]u16, 0, 16, alloc)
	_hot_in.target_key_to_id = make(map[string]u16, 32, alloc)
	_hot_in.id_to_action[HOT_ACTION_MOVE] = "Move"
	_hot_in.id_to_action[HOT_ACTION_LOOK] = "Look"
}

@(private = "file")
_bit256_set :: #force_inline proc "contextless" (bits: ^[4]u64, idx: u8) {
	bits[idx >> 6] |= u64(1) << u64(idx & 63)
}

@(private = "file")
_bit256_clear :: #force_inline proc "contextless" (bits: ^[4]u64, idx: u8) {
	bits[idx >> 6] &= ~(u64(1) << u64(idx & 63))
}

@(private = "file")
_bit256_test :: #force_inline proc "contextless" (bits: [4]u64, idx: u8) -> bool {
	return (bits[idx >> 6] & (u64(1) << u64(idx & 63))) != 0
}

@(private = "file")
_bit256_any :: #force_inline proc "contextless" (bits: [4]u64) -> bool {
	return (bits[0] | bits[1] | bits[2] | bits[3]) != 0
}

@(private = "file")
_pack_input_handle :: #force_inline proc "contextless" (action_id: u8, tag: u16, epoch: u8) -> hot.Hot_Input_Handle {
	return hot.Hot_Input_Handle(u32(action_id) | (u32(tag) << 8) | (u32(epoch) << 24))
}

@(private = "file")
_unpack_input_handle :: #force_inline proc "contextless" (h: hot.Hot_Input_Handle) -> (action_id: u8, tag: u16, epoch: u8) {
	v := u32(h)
	return u8(v & 0xFF), u16((v >> 8) & 0xFFFF), u8((v >> 24) & 0xFF)
}

@(private = "file")
_slot_to_transform :: #force_inline proc "contextless" (s: Hot_Input_Slot) -> Transform_Handle {
	if s.entity_idx == 0 && s.entity_gen == 0 do return {}
	return Transform_Handle(Handle{index = s.entity_idx, generation = s.entity_gen, type_key = .Transform})
}

@(private = "file")
_hot_in_intern_action :: proc(action_name: string, create: bool) -> u8 {
	if action_name == "" do return HOT_ACTION_NONE
	_hot_in_ensure_init()
	if id, ok := _hot_in.action_to_id[action_name]; ok {
		return id
	}
	for k, v in _hot_in.action_to_id {
		if strings.equal_fold(k, action_name) {
			return v
		}
	}
	if !create do return HOT_ACTION_NONE
	if _hot_in.interned_count >= int(HOT_ACTION_MAX_DISCRETE) {
		return HOT_ACTION_NONE // Hard cap 253 discrete actions (+ Move/Look = 255) — safe reject, never OOB!
	}

	// Prefer pinned Action_ID from L2 pure-Odin registry if initialized and that slot is free!
	id := HOT_ACTION_NONE
	if _act_reg.initialized {
		if pinned, ok_p := input_action_find_by_name(action_name); ok_p && pinned >= 1 && pinned <= ACTION_ID_MAX_DISCRETE {
			if _hot_in.id_to_action[pinned] == "" {
				id = u8(pinned)
			}
		}
	}
	if id == HOT_ACTION_NONE {
		start := _hot_in.next_action_id
		if start < 1 || start > HOT_ACTION_MAX_DISCRETE do start = 1
		for step in 0 ..< int(HOT_ACTION_MAX_DISCRETE) {
			cand := u8(((int(start) - 1 + step) % int(HOT_ACTION_MAX_DISCRETE)) + 1)
			if _hot_in.id_to_action[cand] == "" {
				id = cand
				_hot_in.next_action_id = cand < HOT_ACTION_MAX_DISCRETE ? cand + 1 : 1
				break
			}
		}
	}
	if id == HOT_ACTION_NONE do return HOT_ACTION_NONE

	cloned := strings.clone(action_name, _hot_in.allocator)
	_hot_in.action_to_id[cloned] = id
	_hot_in.id_to_action[id]     = cloned
	_hot_in.interned_count      += 1
	return id
}

@(private = "file")
_hot_in_move_bucket_slots :: proc(src_id, dst_id: u8) {
	if src_id == dst_id do return
	alloc := _hot_in.allocator
	src_b := &_hot_in.buckets[src_id]
	if len(src_b.slots) == 0 do return
	dst_b := &_hot_in.buckets[dst_id]
	if dst_b.slots == nil do dst_b.slots = make([dynamic]Hot_Input_Slot, 0, len(src_b.slots), alloc)
	for s in src_b.slots {
		append(&dst_b.slots, s)
		if !s.hdr.is_native && s.entity_gen != 0 {
			ek := _entity_key(_slot_to_transform(s))
			if es, ok_e := _hot_in.entities[ek]; ok_e {
				_bit256_clear(&es.bound_actions, src_id)
				_bit256_set(&es.bound_actions, dst_id)
				_hot_in.entities[ek] = es
			}
		}
	}
	if src_b.next_tag > dst_b.next_tag do dst_b.next_tag = src_b.next_tag
	clear(&src_b.slots)
	src_b.active_count = 0
	_bit256_clear(&_hot_in.bound_buckets, src_id)
	_bit256_clear(&_hot_in.dirty_actions, src_id)
	_bit256_clear(&_hot_in.latched_actions, src_id)
	_bit256_clear(&_hot_in.pending_latch_check, src_id)
	_bit256_set(&_hot_in.dirty_actions, dst_id)
	_hot_in.has_relocated = true
	_hot_in_recompute_bucket_bits(dst_id)
}

// Pins a known L2 registry `Action_ID` (`1..253`) into `Hot_Input_Table` so `Action_ID` and bucket ID match 1:1.
hot_input_pin_action_id :: proc(aid: u8, name: string) {
	if aid < 1 || aid > HOT_ACTION_MAX_DISCRETE || name == "" do return
	_hot_in_ensure_init()
	alloc := _hot_in.allocator

	if cur := _hot_in.id_to_action[aid]; cur != "" {
		if cur == name do return
		if strings.equal_fold(cur, name) {
			delete_key(&_hot_in.action_to_id, cur)
			delete(cur, alloc)
			cloned := strings.clone(name, alloc)
			_hot_in.action_to_id[cloned] = aid
			_hot_in.id_to_action[aid]    = cloned
			return
		}
		// Relocate the displaced action `cur` (and its live slots) into an unused high slot
		// so pinning low IDs 1..N never drops actions that were bound prior to registry sync.
		reloc_id := HOT_ACTION_NONE
		for cand := int(HOT_ACTION_MAX_DISCRETE); cand >= 1; cand -= 1 {
			if u8(cand) != aid && _hot_in.id_to_action[cand] == "" && len(_hot_in.buckets[cand].slots) == 0 {
				reloc_id = u8(cand)
				break
			}
		}
		delete_key(&_hot_in.action_to_id, cur)
		_hot_in.id_to_action[aid] = ""
		if reloc_id != HOT_ACTION_NONE {
			_hot_in.action_to_id[cur]      = reloc_id
			_hot_in.id_to_action[reloc_id] = cur
			_hot_in_move_bucket_slots(aid, reloc_id)
		} else {
			delete(cur, alloc)
			if _hot_in.interned_count > 0 do _hot_in.interned_count -= 1
		}
	}

	// Match existing action name case-insensitively (same lookup semantics as `_hot_in_intern_action`)
	// and migrate any already-bound live slots from `existing_id` into `aid` so they are never orphaned!
	existing_id := HOT_ACTION_NONE
	if eid, ok_ex := _hot_in.action_to_id[name]; ok_ex {
		existing_id = eid
	} else {
		for k, v in _hot_in.action_to_id {
			if strings.equal_fold(k, name) {
				existing_id = v
				break
			}
		}
	}
	if existing_id != HOT_ACTION_NONE && existing_id != aid {
		old_s := _hot_in.id_to_action[existing_id]
		if old_s != "" {
			delete_key(&_hot_in.action_to_id, old_s)
			delete(old_s, alloc)
			_hot_in.id_to_action[existing_id] = ""
			if _hot_in.interned_count > 0 do _hot_in.interned_count -= 1
		}
		_hot_in_move_bucket_slots(existing_id, aid)
	}
	cloned := strings.clone(name, alloc)
	_hot_in.action_to_id[cloned] = aid
	_hot_in.id_to_action[aid]    = cloned
	_hot_in.interned_count      += 1
}

// Updates the interned display/lookup name for a pinned `Action_ID` in-place without moving any live slots or handles!
hot_input_rename_action_id :: proc(aid: u8, old_name, new_name: string) {
	_ = old_name
	if aid < 1 || aid > HOT_ACTION_MAX_DISCRETE || new_name == "" do return
	_hot_in_ensure_init()
	alloc := _hot_in.allocator

	if cur := _hot_in.id_to_action[aid]; cur != "" {
		if cur == new_name do return
		delete_key(&_hot_in.action_to_id, cur)
		delete(cur, alloc)
		_hot_in.id_to_action[aid] = ""
		if _hot_in.interned_count > 0 do _hot_in.interned_count -= 1
	}
	// If `new_name` was previously bound on another dynamic ID, merge its slots into `aid`.
	existing_id := HOT_ACTION_NONE
	if eid, ok_ex := _hot_in.action_to_id[new_name]; ok_ex {
		existing_id = eid
	} else {
		for k, v in _hot_in.action_to_id {
			if strings.equal_fold(k, new_name) {
				existing_id = v
				break
			}
		}
	}
	if existing_id != HOT_ACTION_NONE && existing_id != aid {
		if old_s := _hot_in.id_to_action[existing_id]; old_s != "" {
			delete_key(&_hot_in.action_to_id, old_s)
			delete(old_s, alloc)
			_hot_in.id_to_action[existing_id] = ""
			if _hot_in.interned_count > 0 do _hot_in.interned_count -= 1
		}
		_hot_in_move_bucket_slots(existing_id, aid)
	}
	cloned := strings.clone(new_name, alloc)
	_hot_in.action_to_id[cloned] = aid
	_hot_in.id_to_action[aid]    = cloned
	_hot_in.interned_count      += 1
}

// Clears all bound slots & intern entry for a deleted `Action_ID` without shifting any other ID.
hot_input_clear_action_bucket :: proc(aid: u8, old_name: string) {
	_ = old_name
	if !_hot_in.initialized || aid < 1 || aid > HOT_ACTION_MAX_DISCRETE do return

	clear(&_hot_in.buckets[aid].slots)
	_hot_in.buckets[aid].active_count = 0
	_bit256_clear(&_hot_in.bound_buckets, aid)
	_bit256_clear(&_hot_in.dirty_actions, aid)
	_bit256_clear(&_hot_in.latched_actions, aid)
	_bit256_clear(&_hot_in.pending_latch_check, aid)

	if cur := _hot_in.id_to_action[aid]; cur != "" {
		delete_key(&_hot_in.action_to_id, cur)
		delete(cur, _hot_in.allocator)
		_hot_in.id_to_action[aid] = ""
		if _hot_in.interned_count > 0 do _hot_in.interned_count -= 1
	}
}

// Public lookup/intern helper (returns `0` if full or empty).
hot_input_intern_action :: proc(action_name: string) -> u8 {
	return _hot_in_intern_action(action_name, true)
}

@(private = "file")
_hot_in_intern_target :: proc(target_proc: string, node_uid: int) -> u16 {
	if target_proc == "" && node_uid <= 0 do return 0 // Parked / nil!
	_hot_in_ensure_init()

	// Deduplicate by `<target_proc>#<node_uid>` so repeated hot-swaps reuse existing `u16` slots with 0 growth!
	key_buf: [256]u8
	key_len := 0
	if len(target_proc) > 0 {
		n := min(len(target_proc), 220)
		copy(key_buf[:n], target_proc[:n])
		key_len = n
	}
	key_buf[key_len] = '#'
	key_len += 1
	// Append node_uid digits without alloc
	uid_v := node_uid
	if uid_v == 0 {
		key_buf[key_len] = '0'
		key_len += 1
	} else {
		digs: [20]u8
		dn := 0
		if uid_v < 0 {
			key_buf[key_len] = '-'
			key_len += 1
			uid_v = -uid_v
		}
		for uid_v > 0 && dn < len(digs) {
			digs[dn] = u8('0' + (uid_v % 10))
			dn += 1
			uid_v /= 10
		}
		for k := dn - 1; k >= 0 && key_len < len(key_buf); k -= 1 {
			key_buf[key_len] = digs[k]
			key_len += 1
		}
	}
	key_str := string(key_buf[:key_len])
	if existing_id, ok := _hot_in.target_key_to_id[key_str]; ok {
		// Refresh hot_slot in case a static hot_proc was registered after initial bind
		if target_proc != "" && _hot_in.targets[existing_id].hot_slot < 0 {
			_hot_in.targets[existing_id].hot_slot = hot_proc_slot_index(target_proc, true)
		}
		return existing_id
	}
	if len(_hot_in.targets) >= 65535 do return 0
	new_id := u16(len(_hot_in.targets))
	append(&_hot_in.targets, _Hot_Input_Target{
		target_proc = target_proc != "" ? strings.clone(target_proc, _hot_in.allocator) : "",
		hot_slot    = target_proc != "" ? hot_proc_slot_index(target_proc, true) : -1,
		node_uid    = node_uid,
	})
	_hot_in.target_key_to_id[strings.clone(key_str, _hot_in.allocator)] = new_id
	return new_id
}

@(private = "file")
_hot_in_mint_tag :: proc(b: ^_Hot_Input_Bucket) -> u16 {
	_ = b
	for _ in 0 ..< 65535 {
		_hot_in.next_global_tag += 1
		if _hot_in.next_global_tag == 0 do _hot_in.next_global_tag = 1
		cand := _hot_in.next_global_tag
		used := false
		for aid_i in 1 ..< HOT_INPUT_MAX_ACTIONS {
			if !_bit256_test(_hot_in.bound_buckets, u8(aid_i)) do continue
			for s in _hot_in.buckets[aid_i].slots {
				if s.handle_tag == cand {
					used = true
					break
				}
			}
			if used do break
		}
		if !used do return cand
	}
	return 1
}

@(private = "file")
_hot_in_locate_handle :: proc(handle: hot.Hot_Input_Handle) -> (aid: u8, slot_idx: int, ok: bool) {
	if !_hot_in.initialized || handle == 0 do return 0, -1, false
	orig_aid, tag, ep := _unpack_input_handle(handle)
	if orig_aid == HOT_ACTION_NONE || tag == 0 || ep != _hot_in.reset_epoch do return 0, -1, false

	// Fast O(1) path: look in the handle's originally packed bucket.
	b := &_hot_in.buckets[orig_aid]
	for i := 0; i < len(b.slots); i += 1 {
		if b.slots[i].handle_tag == tag {
			return orig_aid, i, true
		}
	}
	// Relocation fallback: if `hot_input_pin_action_id` moved buckets, scan bound buckets for the globally unique tag.
	if _hot_in.has_relocated {
		for aid_i := 1; aid_i < HOT_INPUT_MAX_ACTIONS; aid_i += 1 {
			cand_aid := u8(aid_i)
			if cand_aid == orig_aid || !_bit256_test(_hot_in.bound_buckets, cand_aid) do continue
			cb := &_hot_in.buckets[cand_aid]
			for i := 0; i < len(cb.slots); i += 1 {
				if cb.slots[i].handle_tag == tag {
					return cand_aid, i, true
				}
			}
		}
	}
	return 0, -1, false
}

@(private = "file")
_hot_in_edge_receives_cancel :: proc(aid: u8, edge_u8: u8) -> bool {
	if aid == HOT_ACTION_MOVE || aid == HOT_ACTION_LOOK do return true
	e := hot.Hot_Trigger_Edge(edge_u8)
	return e == .Released || e == .Both || e == .Held
}

@(private = "file")
_hot_in_entity_matches :: proc(s: Hot_Input_Slot, w: ^World) -> (alive: bool, eligible: bool) {
	if s.hdr.is_native {
		return true, s.hdr.active && s.proc_slot != 0
	}
	if s.entity_gen == 0 do return false, false
	tH := _slot_to_transform(s)
	if w != nil && !pool_valid(&w.transforms, Handle(tH)) {
		return false, false
	}
	if !s.hdr.active || s.proc_slot == 0 {
		return true, false
	}
	ek := _entity_key(tH)
	if es, ok := _hot_in.entities[ek]; ok {
		if es.disabled do return true, false
		if s.state_mask != 0 && (es.state_mask & s.state_mask) == 0 {
			return true, false
		}
	} else if s.state_mask != 0 {
		// Entity has default mask `0`, but slot requires specific non-zero state bits!
		return true, false
	}
	return true, true
}

@(private = "file")
_hot_in_recompute_bucket_bits :: proc(aid: u8) {
	b := &_hot_in.buckets[aid]
	if len(b.slots) > 0 {
		_bit256_set(&_hot_in.bound_buckets, aid)
	} else {
		_bit256_clear(&_hot_in.bound_buckets, aid)
	}
	any_latch := false
	for s in b.slots {
		if s.hdr.was_pressed {
			any_latch = true
			break
		}
	}
	if any_latch {
		_bit256_set(&_hot_in.latched_actions, aid)
	} else {
		_bit256_clear(&_hot_in.latched_actions, aid)
	}
}

// Lazy Branch-Trimmer: partitions live+eligible slots into `slots[:active_count]` sorted descending
// by 6-bit `priority` (dead entities auto-pruned; inactive/masked/parked slots chopped off the hot slice!).
@(private = "file")
_hot_in_trim_bucket :: proc(aid: u8) {
	if !_bit256_test(_hot_in.dirty_actions, aid) do return
	// Preserve stolen-latch inspection when read-only queries (`has_move_listeners`,
	// `has_look_listeners`, `bucket_inspect`) trim a dirty bucket before flush runs!
	if _bit256_test(_hot_in.latched_actions, aid) {
		_bit256_set(&_hot_in.pending_latch_check, aid)
	}
	_bit256_clear(&_hot_in.dirty_actions, aid)
	_hot_in.trim_passes += 1

	b := &_hot_in.buckets[aid]
	if len(b.slots) == 0 {
		b.active_count = 0
		_hot_in_recompute_bucket_bits(aid)
		return
	}

	w := ctx_world()
	// 1. Prune dead entities in-place (preserving relative order of surviving slots)
	write_i := 0
	for read_i := 0; read_i < len(b.slots); read_i += 1 {
		s := b.slots[read_i]
		alive, _ := _hot_in_entity_matches(s, w)
		if !alive {
			_hot_in.dead_slots_pruned += 1
			continue
		}
		if write_i != read_i {
			b.slots[write_i] = s
		}
		write_i += 1
	}
	resize(&b.slots, write_i)

	// 2. Partition eligible slots to `0 ..< active_count` and trimmed slots to `active_count ..< len`
	active_cnt := 0
	for i := 0; i < len(b.slots); i += 1 {
		_, elig := _hot_in_entity_matches(b.slots[i], w)
		if elig {
			if i != active_cnt {
				b.slots[active_cnt], b.slots[i] = b.slots[i], b.slots[active_cnt]
			}
			active_cnt += 1
		}
	}
	b.active_count = active_cnt

	// 3. Insertion-sort ONLY the trimmed hot prefix `0 ..< active_count` descending by priority
	for i := 1; i < active_cnt; i += 1 {
		cur := b.slots[i]
		j := i - 1
		for j >= 0 && b.slots[j].hdr.priority < cur.hdr.priority {
			b.slots[j + 1] = b.slots[j]
			j -= 1
		}
		b.slots[j + 1] = cur
	}

	_hot_in_recompute_bucket_bits(aid)
}

@(private = "file")
_hot_in_dispatch_slot_target :: proc(s: Hot_Input_Slot, aid: u8, val_f32: f32, vec: [2]f32, pressed: bool) -> (consumed: bool) {
	if s.proc_slot == 0 || int(s.proc_slot) >= len(_hot_in.targets) do return false
	tgt := _hot_in.targets[s.proc_slot]
	if tgt.is_native {
		if aid == HOT_ACTION_MOVE || aid == HOT_ACTION_LOOK {
			if tgt.native_vector_cb != nil {
				return tgt.native_vector_cb(vec, tgt.native_owner)
			}
			return false
		}
		if tgt.native_action_cb != nil {
			return tgt.native_action_cb(aid, pressed, tgt.native_owner)
		}
		return false
	}
	tp := tgt.target_proc != "" ? strings.clone(tgt.target_proc, context.temp_allocator) : ""
	_dispatch_bound_target(_slot_to_transform(s), tp, tgt.hot_slot, tgt.node_uid, val_f32, vec, pressed)
	return false
}

// =============================================================================
// Public Engine API — Bind (u8 ID / Name / Native), Batch Bind, Swap, Mute, Mask, Unbind
// =============================================================================

hot_input_bind_id :: proc(
	tH:               Transform_Handle,
	aid:              u8,
	target_proc:      string,
	edge:             hot.Hot_Trigger_Edge = .Pressed,
	priority:         int  = 1,
	state_mask:       u32  = 0,
	passthrough:      bool = false,
	node_uid:         int  = 0,
	replace_existing: bool = false,
) -> hot.Hot_Input_Handle {
	if aid == HOT_ACTION_NONE do return 0
	return _hot_in_bind_channel(tH, aid, target_proc, edge, priority, state_mask, passthrough, node_uid, replace_existing)
}

hot_input_bind :: proc(
	tH:               Transform_Handle,
	action_name:      string,
	target_proc:      string,
	edge:             hot.Hot_Trigger_Edge = .Pressed,
	priority:         int  = 1,
	state_mask:       u32  = 0,
	passthrough:      bool = false,
	node_uid:         int  = 0,
	replace_existing: bool = false,
) -> hot.Hot_Input_Handle {
	aid := _hot_in_intern_action(action_name, true)
	if aid == HOT_ACTION_NONE do return 0
	return _hot_in_bind_channel(tH, aid, target_proc, edge, priority, state_mask, passthrough, node_uid, replace_existing)
}

@(private = "file")
_hot_in_alloc_native_target :: proc(t: _Hot_Input_Target) -> (u16, bool) {
	if len(_hot_in.free_targets) > 0 {
		pslot := pop(&_hot_in.free_targets)
		if pslot > 0 && int(pslot) < len(_hot_in.targets) {
			_hot_in.targets[pslot] = t
			return pslot, true
		}
	}
	if len(_hot_in.targets) >= 65535 do return 0, false
	pslot := u16(len(_hot_in.targets))
	append(&_hot_in.targets, t)
	return pslot, true
}

@(private = "file")
_hot_in_free_native_target :: proc(pslot: u16) {
	if pslot == 0 || int(pslot) >= len(_hot_in.targets) do return
	if !_hot_in.targets[pslot].is_native do return
	_hot_in.targets[pslot] = {hot_slot = -1}
	append(&_hot_in.free_targets, pslot)
}

// Binds a native Odin action callback directly into the unified 16-byte `Hot_Input_Slot` table
// so native systems (UI, camera, gameplay) share the exact same `0..63` priority ladder with scripts & Blueprints!
hot_input_bind_native_action :: proc(
	aid:         u8,
	priority:    int,
	cb:          Hot_Input_Native_Action_Cb,
	owner:       rawptr = nil,
	passthrough: bool   = true,
) -> hot.Hot_Input_Handle {
	if aid < 1 || aid > HOT_ACTION_MAX_DISCRETE || cb == nil do return 0
	_hot_in_ensure_init()

	b := &_hot_in.buckets[aid]
	if b.slots == nil do b.slots = make([dynamic]Hot_Input_Slot, 0, 8, _hot_in.allocator)
	for i := len(b.slots) - 1; i >= 0; i -= 1 {
		s := b.slots[i]
		if !s.hdr.is_native || s.proc_slot == 0 || int(s.proc_slot) >= len(_hot_in.targets) do continue
		t := _hot_in.targets[s.proc_slot]
		if t.is_native && ((owner != nil && t.native_owner == owner) || (owner == nil && t.native_action_cb == cb)) {
			_hot_in_free_native_target(s.proc_slot)
			ordered_remove(&b.slots, i)
			if i < b.active_count && b.active_count > 0 do b.active_count -= 1
		}
	}

	pslot, alloc_ok := _hot_in_alloc_native_target(_Hot_Input_Target{
		hot_slot         = -1,
		is_native        = true,
		native_action_cb = cb,
		native_owner     = owner,
	})
	if !alloc_ok do return 0
	tag  := _hot_in_mint_tag(b)
	prio := u8(clamp(priority, 0, HOT_INPUT_MAX_PRIORITY))
	append(&b.slots, Hot_Input_Slot{
		entity_idx = 0,
		entity_gen = 0,
		proc_slot  = pslot,
		hdr = Input_Header{
			priority    = prio,
			edge        = u8(hot.Hot_Trigger_Edge.Both),
			passthrough = passthrough,
			active      = true,
			is_native   = true,
		},
		handle_tag = tag,
	})
	_bit256_set(&_hot_in.bound_buckets, aid)
	_bit256_set(&_hot_in.dirty_actions, aid)
	return _pack_input_handle(aid, tag, _hot_in.reset_epoch)
}

hot_input_bind_native_vector :: proc(
	is_look:     bool,
	priority:    int,
	cb:          Hot_Input_Native_Vector_Cb,
	owner:       rawptr = nil,
	passthrough: bool   = true,
) -> hot.Hot_Input_Handle {
	if cb == nil do return 0
	_hot_in_ensure_init()

	aid := is_look ? HOT_ACTION_LOOK : HOT_ACTION_MOVE
	b := &_hot_in.buckets[aid]
	if b.slots == nil do b.slots = make([dynamic]Hot_Input_Slot, 0, 8, _hot_in.allocator)
	for i := len(b.slots) - 1; i >= 0; i -= 1 {
		s := b.slots[i]
		if !s.hdr.is_native || s.proc_slot == 0 || int(s.proc_slot) >= len(_hot_in.targets) do continue
		t := _hot_in.targets[s.proc_slot]
		if t.is_native && ((owner != nil && t.native_owner == owner) || (owner == nil && t.native_vector_cb == cb)) {
			_hot_in_free_native_target(s.proc_slot)
			ordered_remove(&b.slots, i)
			if i < b.active_count && b.active_count > 0 do b.active_count -= 1
		}
	}

	pslot, alloc_ok := _hot_in_alloc_native_target(_Hot_Input_Target{
		hot_slot         = -1,
		is_native        = true,
		native_vector_cb = cb,
		native_owner     = owner,
	})
	if !alloc_ok do return 0
	tag  := _hot_in_mint_tag(b)
	prio := u8(clamp(priority, 0, HOT_INPUT_MAX_PRIORITY))
	append(&b.slots, Hot_Input_Slot{
		entity_idx = 0,
		entity_gen = 0,
		proc_slot  = pslot,
		hdr = Input_Header{
			priority    = prio,
			edge        = u8(hot.Hot_Trigger_Edge.Held),
			passthrough = passthrough,
			active      = true,
			is_native   = true,
		},
		handle_tag = tag,
	})
	_bit256_set(&_hot_in.bound_buckets, aid)
	_bit256_set(&_hot_in.dirty_actions, aid)
	return _pack_input_handle(aid, tag, _hot_in.reset_epoch)
}

hot_input_unbind_native_channel :: proc(aid: u8, owner: rawptr) {
	if !_hot_in.initialized || owner == nil || aid == HOT_ACTION_NONE do return
	b := &_hot_in.buckets[aid]
	removed := false
	for i := len(b.slots) - 1; i >= 0; i -= 1 {
		s := b.slots[i]
		if !s.hdr.is_native || s.proc_slot == 0 || int(s.proc_slot) >= len(_hot_in.targets) do continue
		if _hot_in.targets[s.proc_slot].is_native && _hot_in.targets[s.proc_slot].native_owner == owner {
			_hot_in_free_native_target(s.proc_slot)
			ordered_remove(&b.slots, i)
			if i < b.active_count && b.active_count > 0 do b.active_count -= 1
			removed = true
		}
	}
	if removed {
		_bit256_set(&_hot_in.dirty_actions, aid)
		_hot_in_recompute_bucket_bits(aid)
	}
}

hot_input_unbind_native_all :: proc(owner: rawptr) {
	if !_hot_in.initialized || owner == nil do return
	for aid_i := 1; aid_i < HOT_INPUT_MAX_ACTIONS; aid_i += 1 {
		aid := u8(aid_i)
		if !_bit256_test(_hot_in.bound_buckets, aid) do continue
		hot_input_unbind_native_channel(aid, owner)
	}
}

hot_input_bind_vector :: proc(
	tH:               Transform_Handle,
	is_look:          bool,
	target_proc:      string,
	priority:         int  = 1,
	state_mask:       u32  = 0,
	passthrough:      bool = false,
	node_uid:         int  = 0,
	replace_existing: bool = false,
) -> hot.Hot_Input_Handle {
	aid := is_look ? HOT_ACTION_LOOK : HOT_ACTION_MOVE
	return _hot_in_bind_channel(tH, aid, target_proc, .Held, priority, state_mask, passthrough, node_uid, replace_existing)
}

@(private = "file")
_hot_in_bind_channel :: proc(
	tH:               Transform_Handle,
	aid:              u8,
	target_proc:      string,
	edge:             hot.Hot_Trigger_Edge,
	priority:         int,
	state_mask:       u32,
	passthrough:      bool,
	node_uid:         int,
	replace_existing: bool,
) -> hot.Hot_Input_Handle {
	_hot_in_ensure_init()
	if tH == {} || tH.generation == 0 do return 0
	if w := ctx_world(); w != nil && !pool_valid(&w.transforms, Handle(tH)) {
		return 0
	}

	b := &_hot_in.buckets[aid]
	if b.slots == nil do b.slots = make([dynamic]Hot_Input_Slot, 0, 8, _hot_in.allocator)
	if replace_existing {
		for i := len(b.slots) - 1; i >= 0; i -= 1 {
			if _slot_to_transform(b.slots[i]) == tH && b.slots[i].state_mask == state_mask {
				ordered_remove(&b.slots, i)
				if i < b.active_count && b.active_count > 0 do b.active_count -= 1
			}
		}
	}

	pslot := _hot_in_intern_target(target_proc, node_uid)
	tag   := _hot_in_mint_tag(b)
	prio  := u8(clamp(priority, 0, HOT_INPUT_MAX_PRIORITY))

	slot := Hot_Input_Slot{
		state_mask = state_mask,
		entity_idx = u32(tH.index),
		entity_gen = u16(tH.generation),
		proc_slot  = pslot,
		hdr = Input_Header{
			priority    = prio,
			edge        = u8(edge),
			passthrough = passthrough,
			active      = true,
			was_pressed = false,
		},
		handle_tag = tag,
	}
	append(&b.slots, slot)

	ek := _entity_key(tH)
	es := _hot_in.entities[ek]
	_bit256_set(&es.bound_actions, aid)
	_hot_in.entities[ek] = es

	_bit256_set(&_hot_in.bound_buckets, aid)
	_bit256_set(&_hot_in.dirty_actions, aid)

	return _pack_input_handle(aid, tag, _hot_in.reset_epoch)
}

hot_input_bind_batch :: proc(tH: Transform_Handle, descs: []hot.Hot_Input_Desc) -> int {
	if len(descs) == 0 do return 0
	bound := 0
	for d in descs {
		act := d.action != nil ? string(d.action) : ""
		tp  := d.target_proc != nil ? string(d.target_proc) : ""
		if act == "" do continue
		h: hot.Hot_Input_Handle
		if act == "Move" || act == "__Move" {
			h = hot_input_bind_vector(tH, false, tp, int(d.priority), d.state_mask, d.passthrough)
		} else if act == "Look" || act == "__Look" {
			h = hot_input_bind_vector(tH, true, tp, int(d.priority), d.state_mask, d.passthrough)
		} else {
			h = hot_input_bind(tH, act, tp, d.edge, int(d.priority), d.state_mask, d.passthrough)
		}
		if h != 0 do bound += 1
	}
	return bound
}

// O(1) hot-swap of an existing binding's callback procedure (`target_proc == ""` parks slot at nil without unbinding!).
hot_input_swap :: proc(handle: hot.Hot_Input_Handle, target_proc: string, node_uid: int = 0) -> bool {
	aid, i, ok := _hot_in_locate_handle(handle)
	if !ok do return false
	b := &_hot_in.buckets[aid]
	new_pslot := _hot_in_intern_target(target_proc, node_uid)
	if b.slots[i].proc_slot != new_pslot {
		old_s      := b.slots[i]
		was_parked := old_s.proc_slot == 0
		now_parked := new_pslot == 0
		need_cancel := now_parked && old_s.hdr.was_pressed && _hot_in_edge_receives_cancel(aid, old_s.hdr.edge)

		// Mutate slot, dirty bits, and bucket bits BEFORE invoking any re-entrant cancel callback!
		b.slots[i].proc_slot = new_pslot
		if now_parked {
			b.slots[i].hdr.was_pressed = false
		}
		if was_parked != now_parked {
			_bit256_set(&_hot_in.dirty_actions, aid)
		}
		_hot_in_recompute_bucket_bits(aid)

		if need_cancel {
			_hot_in.stolen_cancels += 1
			_ = _hot_in_dispatch_slot_target(old_s, aid, 0.0, {}, false)
		}
	}
	return true
}

// 1-bit live mute/unmute of a single input binding (marks only its action bucket dirty).
hot_input_set_active :: proc(handle: hot.Hot_Input_Handle, active: bool) -> bool {
	aid, i, ok := _hot_in_locate_handle(handle)
	if !ok do return false
	b := &_hot_in.buckets[aid]
	if b.slots[i].hdr.active != active {
		b.slots[i].hdr.active = active
		_bit256_set(&_hot_in.dirty_actions, aid)
	}
	return true
}

hot_input_unbind :: proc(handle: hot.Hot_Input_Handle) -> bool {
	aid, i, ok := _hot_in_locate_handle(handle)
	if !ok do return false
	b := &_hot_in.buckets[aid]
	s := b.slots[i]
	if s.hdr.is_native {
		_hot_in_free_native_target(s.proc_slot)
	}
	ordered_remove(&b.slots, i)
	if i < b.active_count && b.active_count > 0 {
		b.active_count -= 1
	}
	_bit256_set(&_hot_in.dirty_actions, aid)
	_hot_in_recompute_bucket_bits(aid)
	return true
}

hot_input_unbind_action_for_entity :: proc(tH: Transform_Handle, action_name: string) {
	if !_hot_in.initialized do return
	if action_name == "" {
		// Unbind ALL discrete actions for `tH`
		ek := _entity_key(tH)
		if es, ok := _hot_in.entities[ek]; ok {
			for aid_i := 1; aid_i <= int(HOT_ACTION_MAX_DISCRETE); aid_i += 1 {
				aid := u8(aid_i)
				if !_bit256_test(es.bound_actions, aid) do continue
				_hot_in_remove_entity_from_bucket(tH, aid)
				_bit256_clear(&es.bound_actions, aid)
			}
			_hot_in.entities[ek] = es
		}
		return
	}
	aid := _hot_in_intern_action(action_name, false)
	if aid == HOT_ACTION_NONE do return
	_hot_in_remove_entity_from_bucket(tH, aid)
	ek := _entity_key(tH)
	if es, ok := _hot_in.entities[ek]; ok {
		_bit256_clear(&es.bound_actions, aid)
		_hot_in.entities[ek] = es
	}
}

hot_input_unbind_vector_for_entity :: proc(tH: Transform_Handle, is_look: bool) {
	if !_hot_in.initialized do return
	aid := is_look ? HOT_ACTION_LOOK : HOT_ACTION_MOVE
	_hot_in_remove_entity_from_bucket(tH, aid)
	ek := _entity_key(tH)
	if es, ok := _hot_in.entities[ek]; ok {
		_bit256_clear(&es.bound_actions, aid)
		_hot_in.entities[ek] = es
	}
}

hot_input_unbind_all_for_entity :: proc(tH: Transform_Handle, count_as_pruned: bool = false) {
	if !_hot_in.initialized do return
	ek := _entity_key(tH)
	if es, ok := _hot_in.entities[ek]; ok {
		for wi in 0 ..< 4 {
			word := es.bound_actions[wi]
			for word != 0 {
				bit := u8(0)
				for ((word >> bit) & 1) == 0 do bit += 1
				aid := u8(wi * 64) + bit
				removed := _hot_in_remove_entity_from_bucket(tH, aid)
				if count_as_pruned && removed > 0 {
					_hot_in.dead_slots_pruned += u64(removed)
				}
				word &= ~(u64(1) << bit)
			}
		}
		delete_key(&_hot_in.entities, ek)
	}
}

@(private = "file")
_hot_in_remove_entity_from_bucket :: proc(tH: Transform_Handle, aid: u8) -> int {
	b := &_hot_in.buckets[aid]
	removed := 0
	for i := len(b.slots) - 1; i >= 0; i -= 1 {
		if _slot_to_transform(b.slots[i]) == tH {
			ordered_remove(&b.slots, i)
			if i < b.active_count && b.active_count > 0 {
				b.active_count -= 1
			}
			removed += 1
		}
	}
	if removed > 0 {
		_bit256_set(&_hot_in.dirty_actions, aid)
		_hot_in_recompute_bucket_bits(aid)
	}
	return removed
}

// =============================================================================
// Per-Entity Private State Mask & 1-Bit Entity Mute (`~1 ns`, Lazy Dirty Marking)
// =============================================================================

hot_input_set_mask :: proc(tH: Transform_Handle, mask: u32) {
	if tH == {} || tH.generation == 0 do return
	_hot_in_ensure_init()

	ek := _entity_key(tH)
	es := _hot_in.entities[ek]
	if es.state_mask == mask do return
	es.state_mask = mask
	_hot_in.entities[ek] = es
	for wi in 0 ..< 4 {
		_hot_in.dirty_actions[wi] |= es.bound_actions[wi]
	}
}

hot_input_set_flag_bit :: proc(tH: Transform_Handle, bit_mask: u32) {
	if tH == {} || tH.generation == 0 do return
	_hot_in_ensure_init()

	ek := _entity_key(tH)
	es := _hot_in.entities[ek]
	next := es.state_mask | bit_mask
	if next == es.state_mask do return
	es.state_mask = next
	_hot_in.entities[ek] = es
	for wi in 0 ..< 4 {
		_hot_in.dirty_actions[wi] |= es.bound_actions[wi]
	}
}

hot_input_clear_flag_bit :: proc(tH: Transform_Handle, bit_mask: u32) {
	if tH == {} || tH.generation == 0 do return
	_hot_in_ensure_init()

	ek := _entity_key(tH)
	es := _hot_in.entities[ek]
	next := es.state_mask & ~bit_mask
	if next == es.state_mask do return
	es.state_mask = next
	_hot_in.entities[ek] = es
	for wi in 0 ..< 4 {
		_hot_in.dirty_actions[wi] |= es.bound_actions[wi]
	}
}

hot_input_get_mask :: proc(tH: Transform_Handle) -> u32 {
	if !_hot_in.initialized do return 0
	if es, ok := _hot_in.entities[_entity_key(tH)]; ok {
		return es.state_mask
	}
	return 0
}

hot_input_set_entity_enabled :: proc(tH: Transform_Handle, enabled: bool) {
	if tH == {} || tH.generation == 0 do return
	_hot_in_ensure_init()

	ek := _entity_key(tH)
	es := _hot_in.entities[ek]
	dis := !enabled
	if es.disabled == dis do return
	es.disabled = dis
	_hot_in.entities[ek] = es
	for wi in 0 ..< 4 {
		_hot_in.dirty_actions[wi] |= es.bound_actions[wi]
	}
}

// =============================================================================
// Anti-Stuck-Key / Stolen-Release Latch Flush & Hot Dispatch
// =============================================================================

// Delivers ONE clean cancel signal (`pressed = false` or `{0, 0}` for Move/Look) to any latched
// slot (`was_pressed == true`) that was just muted, masked out (Stun/State change), or shadowed
// behind a newly active higher-priority exclusive binding. Cost when idle: 0.5 ns (4 u64 checks)!
hot_input_flush_stolen_latches :: proc() -> int {
	if !_hot_in.initialized || !_bit256_any(_hot_in.latched_actions) do return 0
	cancels := 0
	for wi in 0 ..< 4 {
		// Only inspect buckets that BOTH have a latched slot AND were dirtied/trimmed since last flush!
		mask := _hot_in.latched_actions[wi] & (_hot_in.dirty_actions[wi] | _hot_in.pending_latch_check[wi])
		for mask != 0 {
			bit := u8(0)
			for ((mask >> bit) & 1) == 0 do bit += 1
			aid := u8(wi * 64) + bit
			mask &= ~(u64(1) << bit)
			cancels += _hot_in_flush_stolen_latches_for_bucket(aid)
		}
	}
	return cancels
}

@(private = "file")
_hot_in_flush_stolen_latches_for_bucket :: proc(aid: u8) -> int {
	_hot_in_trim_bucket(aid)
	_bit256_clear(&_hot_in.pending_latch_check, aid)
	b := &_hot_in.buckets[aid]
	if len(b.slots) == 0 do return 0

	// Determine which slots in `0 ..< active_count` are shadowed behind an exclusive (`!passthrough`) higher-prio slot
	stack_cancels: [16]Hot_Input_Slot
	n_cancels := 0
	dyn_cancels: [dynamic]Hot_Input_Slot

	seen_exclusive := false
	for i := 0; i < len(b.slots); i += 1 {
		s := &b.slots[i]
		is_trimmed  := i >= b.active_count
		is_shadowed := !is_trimmed && seen_exclusive
		if !is_trimmed && !s.hdr.passthrough {
			seen_exclusive = true
		}
		if (is_trimmed || is_shadowed) && s.hdr.was_pressed {
			s.hdr.was_pressed = false
			if s.proc_slot != 0 && _hot_in_edge_receives_cancel(aid, s.hdr.edge) {
				if n_cancels < len(stack_cancels) {
					stack_cancels[n_cancels] = s^
					n_cancels += 1
				} else {
					if dyn_cancels == nil do dyn_cancels = make([dynamic]Hot_Input_Slot, 0, 8, context.temp_allocator)
					append(&dyn_cancels, s^)
				}
			}
		}
	}
	_hot_in_recompute_bucket_bits(aid)

	for ci in 0 ..< n_cancels {
		_hot_in.stolen_cancels += 1
		_ = _hot_in_dispatch_slot_target(stack_cancels[ci], aid, 0.0, {}, false)
	}
	for cs in dyn_cancels {
		_hot_in.stolen_cancels += 1
		_ = _hot_in_dispatch_slot_target(cs, aid, 0.0, {}, false)
	}
	return n_cancels + len(dyn_cancels)
}

// Zero-string hot dispatch by pinned `u8` `Action_ID` (`1..253`).
hot_input_dispatch_action_id :: proc(aid: u8, pressed: bool, released: bool = false, held: bool = false) -> int {
	if !_hot_in.initialized || (!pressed && !released && !held) do return 0
	if aid == HOT_ACTION_NONE || aid > HOT_ACTION_MAX_DISCRETE || !_bit256_test(_hot_in.bound_buckets, aid) do return 0

	_hot_in.dispatch_calls += 1
	// Flush any latches stolen by mask/mute/priority changes (including chained re-entrant mutations)
	// and always ensure bucket is cleanly trimmed before snapshotting!
	for _ in 0 ..< 4 {
		if (_bit256_test(_hot_in.dirty_actions, aid) || _bit256_test(_hot_in.pending_latch_check, aid)) && _bit256_test(_hot_in.latched_actions, aid) {
			_hot_in_flush_stolen_latches_for_bucket(aid)
		} else {
			break
		}
	}
	_hot_in_trim_bucket(aid)

	b := &_hot_in.buckets[aid]
	active_cnt := min(b.active_count, len(b.slots))

	// Snapshot trimmed hot prefix onto stack (0 heap allocs for <= 64 slots!) so callbacks may re-entrantly bind/unbind
	stack_snap: [64]Hot_Input_Slot
	snap: []Hot_Input_Slot
	dyn_snap: [dynamic]Hot_Input_Slot
	if active_cnt <= len(stack_snap) {
		for i in 0 ..< active_cnt do stack_snap[i] = b.slots[i]
		snap = stack_snap[:active_cnt]
	} else {
		dyn_snap = make([dynamic]Hot_Input_Slot, active_cnt, context.temp_allocator)
		copy(dyn_snap[:], b.slots[:active_cnt])
		snap = dyn_snap[:]
	}

	start_epoch := _hot_in.reset_epoch
	fired := 0
	for s in snap {
		if !_hot_in.initialized || _hot_in.reset_epoch != start_epoch do return fired
		edge := hot.Hot_Trigger_Edge(s.hdr.edge)
		want_press   := false
		want_release := false
		switch edge {
		case .Pressed:
			want_press = pressed
		case .Released:
			want_release = released
		case .Both:
			want_press   = pressed
			want_release = released
		case .Held:
			want_press   = pressed || held
			want_release = released && (s.hdr.was_pressed || want_press)
		}

		// Update `was_pressed` latch on the live slot in bucket BEFORE invoking any callbacks!
		// Only cancel-capable pressable edges (`.Both`, `.Held`) ever latch; `.Released` clears cleanly.
		if released {
			for &ls in b.slots {
				if ls.handle_tag == s.handle_tag {
					ls.hdr.was_pressed = false
					break
				}
			}
		} else if want_press && (edge == .Both || edge == .Held) {
			for &ls in b.slots {
				if ls.handle_tag == s.handle_tag {
					ls.hdr.was_pressed = true
					break
				}
			}
			_bit256_set(&_hot_in.latched_actions, aid)
		}

		consumed := false
		if want_press {
			fired += 1
			if _hot_in_dispatch_slot_target(s, aid, 1.0, {}, true) do consumed = true
		}
		if !_hot_in.initialized || _hot_in.reset_epoch != start_epoch do return fired
		if want_release {
			fired += 1
			if _hot_in_dispatch_slot_target(s, aid, 0.0, {}, false) do consumed = true
		}
		if !_hot_in.initialized || _hot_in.reset_epoch != start_epoch do return fired

		// Exclusive (`!passthrough`) OR a native listener returning `consumed = true` stops lower priorities.
		// Any previously-latched lower slot is guaranteed its single clean cancel via the stolen-release pass below!
		if !s.hdr.passthrough || consumed {
			break
		}
	}

	// Stolen-release guarantee: if physical key was released and ANY slot in this bucket (shadowed or trimmed)
	// still has `was_pressed == true`, clear its latch and deliver ONE clean Released cancel signal!
	if released && _bit256_test(_hot_in.latched_actions, aid) {
		stack_rel: [16]Hot_Input_Slot
		n_rel := 0
		dyn_rel: [dynamic]Hot_Input_Slot

		w := ctx_world()
		for &ls in b.slots {
			if !ls.hdr.was_pressed do continue
			ls.hdr.was_pressed = false
			alive, _ := _hot_in_entity_matches(ls, w)
			if alive && ls.proc_slot != 0 && _hot_in_edge_receives_cancel(aid, ls.hdr.edge) {
				if n_rel < len(stack_rel) {
					stack_rel[n_rel] = ls
					n_rel += 1
				} else {
					if dyn_rel == nil do dyn_rel = make([dynamic]Hot_Input_Slot, 0, 8, context.temp_allocator)
					append(&dyn_rel, ls)
				}
			}
		}
		for ri in 0 ..< n_rel {
			fired += 1
			_hot_in.stolen_cancels += 1
			_ = _hot_in_dispatch_slot_target(stack_rel[ri], aid, 0.0, {}, false)
		}
		for rs in dyn_rel {
			fired += 1
			_hot_in.stolen_cancels += 1
			_ = _hot_in_dispatch_slot_target(rs, aid, 0.0, {}, false)
		}
	}

	_hot_in_recompute_bucket_bits(aid)
	return fired
}

// Dispatches a discrete physical action event (`pressed`, `released`, `held`) by name (thin wrapper over `u8` dispatch).
hot_input_dispatch_action :: proc(action_name: string, pressed: bool, released: bool = false, held: bool = false) -> int {
	if !_hot_in.initialized || (!pressed && !released && !held) do return 0
	aid := _hot_in_intern_action(action_name, false)
	if aid == HOT_ACTION_NONE do return 0
	return hot_input_dispatch_action_id(aid, pressed, released, held)
}

// Dispatches dedicated 2D analog vector channels (`Move` WASD/Left Stick, `Look` Mouse/Right Stick).
// Delivers `{0, 0}` cancel once when a latched channel stops or is stolen by a higher-priority skill/UI/Stun!
hot_input_dispatch_vector :: proc(is_look: bool, vec: [2]f32) -> int {
	if !_hot_in.initialized do return 0
	aid := is_look ? HOT_ACTION_LOOK : HOT_ACTION_MOVE
	if !_bit256_test(_hot_in.bound_buckets, aid) do return 0

	_hot_in.dispatch_calls += 1
	for _ in 0 ..< 4 {
		if (_bit256_test(_hot_in.dirty_actions, aid) || _bit256_test(_hot_in.pending_latch_check, aid)) && _bit256_test(_hot_in.latched_actions, aid) {
			_hot_in_flush_stolen_latches_for_bucket(aid)
		} else {
			break
		}
	}
	_hot_in_trim_bucket(aid)

	b := &_hot_in.buckets[aid]
	active_cnt := min(b.active_count, len(b.slots))
	non_zero := vec.x != 0 || vec.y != 0

	fired := 0
	if active_cnt > 0 {
		stack_snap: [32]Hot_Input_Slot
		snap: []Hot_Input_Slot
		dyn_snap: [dynamic]Hot_Input_Slot
		if active_cnt <= len(stack_snap) {
			for i in 0 ..< active_cnt do stack_snap[i] = b.slots[i]
			snap = stack_snap[:active_cnt]
		} else {
			dyn_snap = make([dynamic]Hot_Input_Slot, active_cnt, context.temp_allocator)
			copy(dyn_snap[:], b.slots[:active_cnt])
			snap = dyn_snap[:]
		}

		start_epoch := _hot_in.reset_epoch
		mag := non_zero ? linalg.length(vec) : f32(0.0)
		for s in snap {
			if !_hot_in.initialized || _hot_in.reset_epoch != start_epoch do return fired
			consumed := false
			if non_zero {
				for &ls in b.slots {
					if ls.handle_tag == s.handle_tag {
						ls.hdr.was_pressed = true
						break
					}
				}
				_bit256_set(&_hot_in.latched_actions, aid)
				fired += 1
				consumed = _hot_in_dispatch_slot_target(s, aid, mag, vec, true)
			} else if s.hdr.was_pressed {
				for &ls in b.slots {
					if ls.handle_tag == s.handle_tag {
						ls.hdr.was_pressed = false
						break
					}
				}
				fired += 1
				consumed = _hot_in_dispatch_slot_target(s, aid, 0.0, {}, false)
			}
			if !_hot_in.initialized || _hot_in.reset_epoch != start_epoch do return fired
			if !s.hdr.passthrough || consumed do break
		}
	}

	// Stolen-release guarantee for vectors: when input returns to `{0, 0}`, any shadowed
	// or trimmed slot still carrying `was_pressed == true` gets ONE clean `{0, 0}` cancel.
	if !non_zero && _bit256_test(_hot_in.latched_actions, aid) {
		stack_rel: [16]Hot_Input_Slot
		n_rel := 0
		dyn_rel: [dynamic]Hot_Input_Slot

		w := ctx_world()
		for &ls in b.slots {
			if !ls.hdr.was_pressed do continue
			ls.hdr.was_pressed = false
			alive, _ := _hot_in_entity_matches(ls, w)
			if alive && ls.proc_slot != 0 {
				if n_rel < len(stack_rel) {
					stack_rel[n_rel] = ls
					n_rel += 1
				} else {
					if dyn_rel == nil do dyn_rel = make([dynamic]Hot_Input_Slot, 0, 8, context.temp_allocator)
					append(&dyn_rel, ls)
				}
			}
		}
		for ri in 0 ..< n_rel {
			fired += 1
			_hot_in.stolen_cancels += 1
			_ = _hot_in_dispatch_slot_target(stack_rel[ri], aid, 0.0, {}, false)
		}
		for rs in dyn_rel {
			fired += 1
			_hot_in.stolen_cancels += 1
			_ = _hot_in_dispatch_slot_target(rs, aid, 0.0, {}, false)
		}
	}

	_hot_in_recompute_bucket_bits(aid)
	return fired
}

// =============================================================================
// Query, Reset & Telemetry Helpers
// =============================================================================

hot_input_bound_buckets :: proc() -> [4]u64 {
	if !_hot_in.initialized do return {}
	return _hot_in.bound_buckets
}

hot_input_has_move_listeners :: proc() -> bool {
	if !_hot_in.initialized do return false
	if !_bit256_test(_hot_in.bound_buckets, HOT_ACTION_MOVE) do return false
	_hot_in_trim_bucket(HOT_ACTION_MOVE)
	return _hot_in.buckets[HOT_ACTION_MOVE].active_count > 0
}

hot_input_bucket_inspect :: proc(aid: u8) -> Hot_Input_Bucket_Info {
	if !_hot_in.initialized || aid == HOT_ACTION_NONE do return {}
	if _bit256_test(_hot_in.dirty_actions, aid) {
		_hot_in_trim_bucket(aid)
	}
	b := &_hot_in.buckets[aid]
	info := Hot_Input_Bucket_Info{
		total_slots  = len(b.slots),
		active_slots = min(b.active_count, len(b.slots)),
		is_latched   = _bit256_test(_hot_in.latched_actions, aid),
	}
	if info.active_slots > 0 {
		top := b.slots[0]
		info.top_priority    = top.hdr.priority
		info.top_passthrough = top.hdr.passthrough
		if top.proc_slot > 0 && int(top.proc_slot) < len(_hot_in.targets) {
			t := _hot_in.targets[top.proc_slot]
			info.top_target = t.is_native ? "(native callback)" : t.target_proc
		}
	}
	return info
}

hot_input_has_active_listeners :: proc() -> bool {
	if !_hot_in.initialized do return false
	return _bit256_any(_hot_in.bound_buckets)
}

hot_input_has_look_listeners :: proc() -> bool {
	if !_hot_in.initialized do return false
	if !_bit256_test(_hot_in.bound_buckets, HOT_ACTION_LOOK) do return false
	_hot_in_trim_bucket(HOT_ACTION_LOOK)
	return _hot_in.buckets[HOT_ACTION_LOOK].active_count > 0
}

hot_input_active_discrete_binding_count :: proc() -> int {
	if !_hot_in.initialized do return 0
	total := 0
	for aid_i := 1; aid_i <= int(HOT_ACTION_MAX_DISCRETE); aid_i += 1 {
		total += len(_hot_in.buckets[aid_i].slots)
	}
	return total
}

hot_input_entities_using_proc :: proc(proc_name: string, out: ^[dynamic]Transform_Handle, seen: ^map[u64]bool, w: ^World) {
	if !_hot_in.initialized || proc_name == "" do return
	for aid_i := 1; aid_i < HOT_INPUT_MAX_ACTIONS; aid_i += 1 {
		aid := u8(aid_i)
		if !_bit256_test(_hot_in.bound_buckets, aid) do continue
		for s in _hot_in.buckets[aid].slots {
			if s.proc_slot == 0 || int(s.proc_slot) >= len(_hot_in.targets) do continue
			if _hot_in.targets[s.proc_slot].target_proc != proc_name do continue
			tH := _slot_to_transform(s)
			if w != nil && !pool_valid(&w.transforms, Handle(tH)) do continue
			ek := _entity_key(tH)
			if !seen^[ek] {
				seen^[ek] = true
				append(out, tH)
			}
		}
	}
}

hot_input_telemetry :: proc() -> Hot_Input_Telemetry {
	if !_hot_in.initialized do return {}
	tel := Hot_Input_Telemetry{
		interned_actions  = _hot_in.interned_count,
		trim_passes       = _hot_in.trim_passes,
		dispatch_calls    = _hot_in.dispatch_calls,
		stolen_cancels    = _hot_in.stolen_cancels,
		dead_slots_pruned = _hot_in.dead_slots_pruned,
	}
	for aid_i := 1; aid_i < HOT_INPUT_MAX_ACTIONS; aid_i += 1 {
		b := &_hot_in.buckets[aid_i]
		tel.total_slots  += len(b.slots)
		tel.active_slots += b.active_count
	}
	return tel
}

hot_input_reset_all :: proc() {
	if !_hot_in.initialized do return
	alloc := _hot_in.allocator

	_hot_in.reset_epoch += 1
	if _hot_in.reset_epoch == 0 do _hot_in.reset_epoch = 1

	for aid_i := 0; aid_i < HOT_INPUT_MAX_ACTIONS; aid_i += 1 {
		clear(&_hot_in.buckets[aid_i].slots)
		_hot_in.buckets[aid_i].active_count = 0
		_hot_in.buckets[aid_i].next_tag     = 0
	}
	_hot_in.dirty_actions       = {}
	_hot_in.latched_actions     = {}
	_hot_in.pending_latch_check = {}
	_hot_in.bound_buckets   = {}
	clear(&_hot_in.entities)

	// Keep interned action names & target table compact by resetting on Play stop
	for k in _hot_in.action_to_id {
		delete(k, alloc)
	}
	clear(&_hot_in.action_to_id)
	for aid_i := 0; aid_i < HOT_INPUT_MAX_ACTIONS; aid_i += 1 {
		_hot_in.id_to_action[aid_i] = ""
	}
	_hot_in.id_to_action[HOT_ACTION_MOVE] = "Move"
	_hot_in.id_to_action[HOT_ACTION_LOOK] = "Look"
	_hot_in.next_action_id = 1
	_hot_in.interned_count = 0

	for ti := 1; ti < len(_hot_in.targets); ti += 1 {
		if _hot_in.targets[ti].target_proc != "" do delete(_hot_in.targets[ti].target_proc, alloc)
	}
	resize(&_hot_in.targets, 1)
	clear(&_hot_in.free_targets)
	for k in _hot_in.target_key_to_id {
		delete(k, alloc)
	}
	clear(&_hot_in.target_key_to_id)

	_hot_in.trim_passes       = 0
	_hot_in.dispatch_calls    = 0
	_hot_in.stolen_cancels    = 0
	_hot_in.dead_slots_pruned = 0
}
