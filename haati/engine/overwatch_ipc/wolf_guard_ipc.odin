package overwatch_ipc

// =============================================================================
// Wolf Guard Kernel RAM Vault v3 Wire ABI & Always-On Black-Box Flight Ring
// =============================================================================
// L0 Leaf definitions shared cleanly between `haati:engine` and `tools/overwatch`
// (`builds/Haati_Overwatch.exe`) with zero circular imports or GPU/SDL deps.
//
// Vault Layout (32 MB pagefile-backed kernel mapping; untouched pages take 0 RAM):
//   - Zone 0 `[0 .. 32 KB)`:     Wolf_Guard_Vault_Header + Always-On Black-Box Rings (`meta_seq`)
//   - Zone 1 `[32 KB .. 2 MB)`:  Dirty Code Studio Tabs (`tabs_seq`)
//   - Zone 2 `[2 MB .. 32 MB)`:  Double-Buffered Scene Snapshot Slots (`Slot 0`: 15 MB, `Slot 1`: 15 MB)

import "base:intrinsics"
import "core:hash"
import "core:mem"

WD_VAULT_MAGIC           :: u64(0x4854_5744_564C_5433) // "HTWDVLT3"
WD_VAULT_CAP             :: 32 * 1024 * 1024
WD_VAULT_HDR_ZONE_CAP    :: 32768
WD_VAULT_TABS_ZONE_OFF   :: WD_VAULT_HDR_ZONE_CAP
WD_VAULT_TABS_ZONE_CAP   :: 2 * 1024 * 1024 - WD_VAULT_TABS_ZONE_OFF
WD_VAULT_SCENE_SLOT_CAP  :: 15 * 1024 * 1024
WD_VAULT_SCENE_SLOT0_OFF :: 2 * 1024 * 1024
WD_VAULT_SCENE_SLOT1_OFF :: WD_VAULT_SCENE_SLOT0_OFF + WD_VAULT_SCENE_SLOT_CAP
WD_VAULT_SCENE_ZONE_OFF  :: WD_VAULT_SCENE_SLOT0_OFF
WD_VAULT_SCENE_ZONE_CAP  :: WD_VAULT_SCENE_SLOT_CAP

WD_MAX_SEL              :: 64
WD_BLACKBOX_EVENT_CAP   :: 64
WD_BLACKBOX_EVENT_MASK  :: u64(WD_BLACKBOX_EVENT_CAP - 1)
WD_BLACKBOX_FRAME_CAP   :: 120
WD_HANG_EXIT_CODE       :: u32(0xDEAD_484E)

Wolf_Guard_Blackbox_Event :: struct {
	seq:          u64,
	frame_number: u64,
	elapsed_ms:   f64,
	kind:         Overwatch_Event_Kind,
	phase:        Overwatch_Phase,
	_pad:         [2]u8,
	duration_ms:  f32,
	category:     [24]u8,
	detail:       [96]u8,
}

#assert(size_of(Wolf_Guard_Blackbox_Event) == 152)

Wolf_Guard_Blackbox_Frame :: struct {
	seq:           u64,
	frame_number:  u64,
	dt_ms:         f32,
	culprit_phase: Overwatch_Phase,
	flags:         u8,
	_pad:          [2]u8,
}

#assert(size_of(Wolf_Guard_Blackbox_Frame) == 24)

Wolf_Guard_Vault_Header :: struct {
	magic:                u64,
	clean_exit:           u32, // Set to 1 on graceful quit / Relaunch so guardian stands down
	guardian_attached:    u32,
	consumed:             u32, // Set to 1 by resurrected editor once snapshot is restored
	guardian_pid:         u32,

	// Hang & Deadlock detection + Win32 Remote Thread Capture
	main_thread_id:       u32,
	inflight_phase:       u32,
	legit_blocking_depth: i32, // >0 suppresses hang detection during modal OS dialogs / blocking waits
	hang_kill_requested:  u32, // Set to 1 by Guardian before TerminateProcess on confirmed hang
	heartbeat_ns:         i64,
	inflight_enter_ns:    i64,
	frame_counter:        u64,
	inflight_label:       [96]u8,

	// Unified Overwatch attach / wake control (zero duplicate process!)
	live_ow_seq:          u32,
	live_ow_active:       u32,
	live_ow_show_gui:     u32,
	_pad_ow:              u32,
	live_ow_shm_name:     [128]u8,

	// Always-On Black-Box Flight Ring (survives crashes even while Overwatch GUI is off)
	bb_session_start_ns:  i64,
	bb_event_write_seq:   u64,
	bb_frame_write_seq:   u64,
	bb_events:            [WD_BLACKBOX_EVENT_CAP]Wolf_Guard_Blackbox_Event,
	bb_frames:            [WD_BLACKBOX_FRAME_CAP]Wolf_Guard_Blackbox_Frame,

	// Zone 0: Lightweight Camera + Selection + Scene Meta (`meta_seq` even = stable)
	meta_seq:             u32,
	cam_ortho:            u32,
	cam_2d_mode:          u32,
	selected_count:       u32,
	cam_pos:              [3]f32,
	cam_yaw:              f32,
	cam_pitch:            f32,
	cam_dist:             f32,
	cam_target:           [3]f32,
	scene_path_len:       u32,
	scene_guid:           [16]u8,
	selected_lids:        [WD_MAX_SEL]u64,
	scene_path_buf:       [512]u8,

	// Zone 1: Dirty Code Studio Tabs (`tabs_seq` even = stable)
	tabs_seq:             u32,
	tabs_json_len:        u32,

	// Zone 2: Unsaved Scene Bytes (V3 legacy seqlock OR V4 double-buffered ping-pong)
	scene_seq:            u32,
	has_scene_bytes:      u32,
	scene_bytes_len:      u32,
	v4_double_buf_active: u32,    // 1 when V4 ping-pong Slot 0 <-> Slot 1 is active
	scene_active_slot:    u32,    // 0 or 1 — atomically flipped only after inactive slot is committed
	_pad_v4:              u32,
	scene_slot_seq:       [2]u32, // per-slot seqlock (even = stable)
	scene_slot_has:       [2]u32, // 1 if slot holds scene bytes
	scene_slot_len:       [2]u32, // byte length stored in slot
	scene_slot_crc:       [2]u32, // IEEE CRC32 of payload in slot
}

#assert(size_of(Wolf_Guard_Vault_Header) <= WD_VAULT_HDR_ZONE_CAP)

// Lock-free SPSC producer for always-on black-box user/editor milestones.
// Skips `.Frame_Spike` events so slow background frames never crowd out user actions.
wd_push_blackbox_event :: proc(
	hdr:          ^Wolf_Guard_Vault_Header,
	frame_number: u64,
	elapsed_ms:   f64,
	kind:         Overwatch_Event_Kind,
	phase:        Overwatch_Phase,
	duration_ms:  f32,
	category:     string,
	detail:       string,
) {
	if hdr == nil || kind == .Frame_Spike do return
	next_seq := intrinsics.atomic_load_explicit(&hdr.bb_event_write_seq, .Relaxed) + 1
	slot := &hdr.bb_events[next_seq & WD_BLACKBOX_EVENT_MASK]
	// Invalidate slot sequence with Seq_Cst barrier before writing payload fields individually.
	intrinsics.atomic_store_explicit(&slot.seq, 0, .Release)
	intrinsics.atomic_thread_fence(.Seq_Cst)
	slot.frame_number = frame_number
	slot.elapsed_ms   = elapsed_ms
	slot.kind         = kind
	slot.phase        = phase
	slot._pad         = {}
	slot.duration_ms  = duration_ms
	write_fixed_str(slot.category[:], category)
	write_fixed_str(slot.detail[:], detail)
	intrinsics.atomic_store_explicit(&slot.seq, next_seq, .Release)
	intrinsics.atomic_store_explicit(&hdr.bb_event_write_seq, next_seq, .Release)
}

// Lock-free SPSC producer for per-frame timing samples inside the Vault black-box ring.
wd_push_blackbox_frame :: proc(
	hdr:           ^Wolf_Guard_Vault_Header,
	frame_number:  u64,
	dt_ms:         f32,
	culprit_phase: Overwatch_Phase,
	flags:         u8,
) {
	if hdr == nil do return
	next_seq := intrinsics.atomic_load_explicit(&hdr.bb_frame_write_seq, .Relaxed) + 1
	slot := &hdr.bb_frames[next_seq % WD_BLACKBOX_FRAME_CAP]
	intrinsics.atomic_store_explicit(&slot.seq, 0, .Release)
	intrinsics.atomic_thread_fence(.Seq_Cst)
	slot.frame_number  = frame_number
	slot.dt_ms         = dt_ms
	slot.culprit_phase = culprit_phase
	slot.flags         = flags
	slot._pad          = {}
	intrinsics.atomic_store_explicit(&slot.seq, next_seq, .Release)
	intrinsics.atomic_store_explicit(&hdr.bb_frame_write_seq, next_seq, .Release)
}

// Reads valid black-box events in chronological order (oldest -> newest) into `out`.
wd_read_blackbox_events :: proc(hdr: ^Wolf_Guard_Vault_Header, out: []Wolf_Guard_Blackbox_Event) -> int {
	if hdr == nil || len(out) == 0 do return 0
	wseq := intrinsics.atomic_load_explicit(&hdr.bb_event_write_seq, .Acquire)
	if wseq == 0 do return 0

	start_seq := u64(1)
	if wseq > WD_BLACKBOX_EVENT_CAP {
		start_seq = wseq - WD_BLACKBOX_EVENT_CAP + 1
	}
	count := 0
	for seq := start_seq; seq <= wseq && count < len(out); seq += 1 {
		slot := &hdr.bb_events[seq & WD_BLACKBOX_EVENT_MASK]
		sseq1 := intrinsics.atomic_load_explicit(&slot.seq, .Acquire)
		if sseq1 != seq do continue
		cand := slot^
		intrinsics.atomic_thread_fence(.Acquire)
		sseq2 := intrinsics.atomic_load_explicit(&slot.seq, .Acquire)
		if sseq2 == seq {
			out[count] = cand
			count += 1
		}
	}
	return count
}

// Reads valid black-box frame samples in chronological order (oldest -> newest) into `out`.
wd_read_blackbox_frames :: proc(hdr: ^Wolf_Guard_Vault_Header, out: []Wolf_Guard_Blackbox_Frame) -> int {
	if hdr == nil || len(out) == 0 do return 0
	wseq := intrinsics.atomic_load_explicit(&hdr.bb_frame_write_seq, .Acquire)
	if wseq == 0 do return 0

	start_seq := u64(1)
	if wseq > WD_BLACKBOX_FRAME_CAP {
		start_seq = wseq - WD_BLACKBOX_FRAME_CAP + 1
	}
	count := 0
	for seq := start_seq; seq <= wseq && count < len(out); seq += 1 {
		slot := &hdr.bb_frames[seq % WD_BLACKBOX_FRAME_CAP]
		sseq1 := intrinsics.atomic_load_explicit(&slot.seq, .Acquire)
		if sseq1 != seq do continue
		cand := slot^
		intrinsics.atomic_thread_fence(.Acquire)
		sseq2 := intrinsics.atomic_load_explicit(&slot.seq, .Acquire)
		if sseq2 == seq {
			out[count] = cand
			count += 1
		}
	}
	return count
}

// Returns the byte offset inside the Kernel RAM Vault for double-buffered scene slot `0` or `1`.
wd_vault_scene_slot_offset :: #force_inline proc "contextless" (slot: u32) -> uintptr {
	return uintptr(WD_VAULT_SCENE_SLOT1_OFF) if (slot & 1) != 0 else uintptr(WD_VAULT_SCENE_SLOT0_OFF)
}

// Reads Zone 2 scene payload coherently.
//   - When V4 double-buffering is active (`v4_double_buf_active != 0`), reads `scene_active_slot`
//     first and validates its seqlock + CRC32; if a mid-write crash tore that slot, seamlessly
//     falls back to the opposite intact slot (`1 - active`) so recovery never loses the scene.
//   - Otherwise falls back to the V3 single-slot seqlock reader on Slot 0.
wd_vault_read_scene_zone :: proc(view: rawptr, allocator := context.temp_allocator) -> (bytes: []u8, has_bytes: bool, valid: bool) {
	if view == nil do return nil, false, false
	hdr := cast(^Wolf_Guard_Vault_Header)view

	if intrinsics.atomic_load_explicit(&hdr.v4_double_buf_active, .Acquire) != 0 {
		primary := intrinsics.atomic_load_explicit(&hdr.scene_active_slot, .Acquire) & 1
		order := [2]u32{primary, 1 - primary}
		for slot in order {
			for _ in 0 ..< 8 {
				sseq1 := intrinsics.atomic_load_explicit(&hdr.scene_slot_seq[slot], .Acquire)
				if sseq1 == 0 do break
				if (sseq1 & 1) != 0 {
					intrinsics.cpu_relax()
					continue
				}
				slot_has := hdr.scene_slot_has[slot] != 0
				slot_len := int(hdr.scene_slot_len[slot])
				slot_crc := hdr.scene_slot_crc[slot]
				cand: []u8 = nil
				if slot_has && slot_len > 0 && slot_len <= WD_VAULT_SCENE_SLOT_CAP {
					cand = make([]u8, slot_len, allocator)
					src := rawptr(uintptr(view) + wd_vault_scene_slot_offset(slot))
					mem.copy(raw_data(cand), src, slot_len)
				}
				intrinsics.atomic_thread_fence(.Acquire)
				sseq2 := intrinsics.atomic_load_explicit(&hdr.scene_slot_seq[slot], .Acquire)
				if sseq1 == sseq2 {
					if !slot_has {
						return nil, false, true
					}
					if cand != nil && hash.crc32(cand) == slot_crc {
						return cand, true, true
					}
					if cand != nil do delete(cand, allocator)
					break // CRC mismatch on this slot — fall back to other slot
				}
				if cand != nil do delete(cand, allocator)
				intrinsics.cpu_relax()
			}
		}
		return nil, false, false
	}

	// Legacy V3 single-slot seqlock reader
	for _ in 0 ..< 16 {
		sseq1 := intrinsics.atomic_load_explicit(&hdr.scene_seq, .Acquire)
		if sseq1 == 0 do break
		if (sseq1 & 1) != 0 {
			intrinsics.cpu_relax()
			continue
		}
		bytes_sz := int(hdr.scene_bytes_len)
		c_has := false
		cand: []u8 = nil
		if hdr.has_scene_bytes != 0 && bytes_sz > 0 && bytes_sz <= WD_VAULT_SCENE_ZONE_CAP {
			c_has = true
			cand = make([]u8, bytes_sz, allocator)
			src := rawptr(uintptr(view) + uintptr(WD_VAULT_SCENE_ZONE_OFF))
			mem.copy(raw_data(cand), src, bytes_sz)
		}
		intrinsics.atomic_thread_fence(.Acquire)
		sseq2 := intrinsics.atomic_load_explicit(&hdr.scene_seq, .Acquire)
		if sseq1 == sseq2 {
			return cand, c_has, true
		}
		if cand != nil do delete(cand, allocator)
		intrinsics.cpu_relax()
	}
	return nil, false, false
}

// Derives the companion OS wake event name for `vault_name` into `dst` (zero heap allocs).
wd_wake_event_name :: proc(vault_name: string, dst: []u8) -> string {
	if len(dst) == 0 || vault_name == "" do return ""
	prefix := "Local\\Haati_WD_Wake_"
	tail := vault_name
	for i := len(vault_name) - 1; i >= 0; i -= 1 {
		if vault_name[i] == '\\' || vault_name[i] == '/' {
			tail = vault_name[i + 1:]
			break
		}
	}
	pos := 0
	for i := 0; i < len(prefix) && pos < len(dst) - 1; i += 1 {
		dst[pos] = prefix[i]
		pos += 1
	}
	for i := 0; i < len(tail) && pos < len(dst) - 1; i += 1 {
		c := tail[i]
		if c == '\\' || c == '/' do c = '_'
		dst[pos] = c
		pos += 1
	}
	dst[pos] = 0
	return string(dst[:pos])
}
