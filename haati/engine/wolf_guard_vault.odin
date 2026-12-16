package engine

// =============================================================================
// OUT-OF-PROCESS WOLF_GUARD KERNEL RAM VAULT (`wolf_guard_vault.odin`)
// =============================================================================
// Cross-platform 16 MB shared-memory RAM Vault (`CreateFileMappingW` on Windows,
// POSIX `shm_open`/`mmap` on Linux/SteamOS via `overwatch_ipc`) split into
// 3 independently seqlocked zones so updating Camera/Selection (~200 ns) or
// Dirty Code Studio Tabs (~2 us) NEVER serializes or re-copies the Scene:
//   - Zone 0 `[0 .. 32 KB)`:     Header, Black-Box Rings, Camera, Selection & Scene Path/GUID (`meta_seq`)
//   - Zone 1 `[32 KB .. 2 MB)`:  Dirty Code Studio Tabs JSON (`tabs_seq`)
//   - Zone 2 `[2 MB .. 16 MB)`:  Serialized Unsaved Scene Bytes (`scene_seq`)

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
@(require) import crash_journal "crash_journal"
import ow "overwatch_ipc"

WOLF_GUARD_VAULT_MAGIC           :: ow.WD_VAULT_MAGIC
WOLF_GUARD_VAULT_CAP             :: ow.WD_VAULT_CAP
WOLF_GUARD_VAULT_HDR_ZONE_CAP    :: ow.WD_VAULT_HDR_ZONE_CAP
WOLF_GUARD_VAULT_TABS_ZONE_OFF   :: ow.WD_VAULT_TABS_ZONE_OFF
WOLF_GUARD_VAULT_TABS_ZONE_CAP   :: ow.WD_VAULT_TABS_ZONE_CAP
WOLF_GUARD_VAULT_SCENE_SLOT_CAP  :: ow.WD_VAULT_SCENE_SLOT_CAP
WOLF_GUARD_VAULT_SCENE_SLOT0_OFF :: ow.WD_VAULT_SCENE_SLOT0_OFF
WOLF_GUARD_VAULT_SCENE_SLOT1_OFF :: ow.WD_VAULT_SCENE_SLOT1_OFF
WOLF_GUARD_VAULT_SCENE_ZONE_OFF  :: ow.WD_VAULT_SCENE_ZONE_OFF
WOLF_GUARD_VAULT_SCENE_ZONE_CAP  :: ow.WD_VAULT_SCENE_ZONE_CAP

Wolf_Guard_Vault_Header :: ow.Wolf_Guard_Vault_Header
Wolf_Guard_Vault_Handle :: distinct rawptr

@(private = "file")
_WD_Vault_Box :: struct {
	mapping: ow.Vault_Mapping,
}

@(private = "file")
_active_vault_box: ^_WD_Vault_Box = nil
@(private = "file")
_active_vault_mu: sync.RW_Mutex

@(private = "file")
_wolf_guard_posix_term_clean :: proc "contextless" () {
	if vh := wolf_guard_active_vault_header(); vh != nil {
		intrinsics.atomic_store_explicit(&vh.clean_exit, 1, .Release)
	}
}

wolf_guard_vault_set_active :: proc(h: Wolf_Guard_Vault_Handle) {
	box := cast(^_WD_Vault_Box)h
	sync.rw_mutex_lock(&_active_vault_mu)
	intrinsics.atomic_store_explicit(&_active_vault_box, box, .Release)
	sync.rw_mutex_unlock(&_active_vault_mu)
	when ODIN_OS != .Windows {
		if box != nil {
			crash_journal.install_graceful_term_handler(_wolf_guard_posix_term_clean)
		}
	}
}

wolf_guard_active_vault_header :: #force_inline proc "contextless" () -> ^ow.Wolf_Guard_Vault_Header {
	box := intrinsics.atomic_load_explicit(&_active_vault_box, .Acquire)
	if box == nil do return nil
	return box.mapping.header
}

wolf_guard_vault_raw_header :: proc "contextless" (h: Wolf_Guard_Vault_Handle) -> ^ow.Wolf_Guard_Vault_Header {
	if h == nil do return nil
	box := cast(^_WD_Vault_Box)h
	return box.mapping.header
}

wolf_guard_blocking_begin :: proc() {
	sync.rw_mutex_shared_lock(&_active_vault_mu)
	defer sync.rw_mutex_shared_unlock(&_active_vault_mu)
	if vh := wolf_guard_active_vault_header(); vh != nil {
		intrinsics.atomic_add_explicit(&vh.legit_blocking_depth, 1, .Acq_Rel)
		intrinsics.atomic_store_explicit(&vh.heartbeat_ns, time.tick_now()._nsec, .Release)
	}
}

wolf_guard_blocking_end :: proc() {
	sync.rw_mutex_shared_lock(&_active_vault_mu)
	defer sync.rw_mutex_shared_unlock(&_active_vault_mu)
	if vh := wolf_guard_active_vault_header(); vh != nil {
		intrinsics.atomic_store_explicit(&vh.heartbeat_ns, time.tick_now()._nsec, .Release)
		prev := intrinsics.atomic_sub_explicit(&vh.legit_blocking_depth, 1, .Acq_Rel)
		if prev <= 0 {
			intrinsics.atomic_store_explicit(&vh.legit_blocking_depth, 0, .Release)
		}
	}
}

// Signals an already-running Unified Overwatch+Guardian daemon to attach or detach SHM recording.
// Returns true iff the unified daemon is attached and alive; returns false if Wolf Guard is disarmed.
wolf_guard_notify_unified_overwatch :: proc(active: bool, show_gui: bool, shm_name: string) -> bool {
	sync.rw_mutex_shared_lock(&_active_vault_mu)
	defer sync.rw_mutex_shared_unlock(&_active_vault_mu)
	box := intrinsics.atomic_load_explicit(&_active_vault_box, .Acquire)
	if box == nil || box.mapping.header == nil do return false
	vh := box.mapping.header
	gpid := intrinsics.atomic_load_explicit(&vh.guardian_pid, .Acquire)
	if gpid == 0 do return false
	alive, _ := ow.is_pid_alive(gpid)
	if !alive do return false

	ow.write_fixed_str(vh.live_ow_shm_name[:], shm_name)
	intrinsics.atomic_store_explicit(&vh.live_ow_show_gui, u32(1 if show_gui else 0), .Relaxed)
	intrinsics.atomic_store_explicit(&vh.live_ow_active, u32(1 if active else 0), .Release)
	_ = intrinsics.atomic_add_explicit(&vh.live_ow_seq, 1, .Acq_Rel)
	ow.vault_shm_signal_wake(&box.mapping)
	return true
}

wolf_guard_vault_create :: proc(vault_name: string) -> (Wolf_Guard_Vault_Handle, bool) {
	m, ok := ow.vault_shm_create(vault_name)
	if !ok || m.header == nil {
		return nil, false
	}
	now_ns := time.now()._nsec
	m.header.main_thread_id      = ow.current_thread_id()
	m.header.heartbeat_ns        = time.tick_now()._nsec
	m.header.bb_session_start_ns = now_ns

	box := new(_WD_Vault_Box, runtime.default_allocator())
	box.mapping = m
	return Wolf_Guard_Vault_Handle(box), true
}

wolf_guard_vault_write_meta :: proc(h: Wolf_Guard_Vault_Handle, snap: Relaunch_SHM_Snapshot) -> bool {
	if h == nil do return false
	box := cast(^_WD_Vault_Box)h
	if box.mapping.header == nil do return false

	hdr := box.mapping.header
	intrinsics.atomic_add(&hdr.meta_seq, 1) // Odd = updating Zone 0
	hdr.cam_pos     = snap.cam_pos
	hdr.cam_yaw     = snap.cam_yaw
	hdr.cam_pitch   = snap.cam_pitch
	hdr.cam_dist    = snap.cam_dist
	hdr.cam_target  = snap.cam_target
	hdr.cam_ortho   = 1 if snap.cam_ortho else 0
	hdr.cam_2d_mode = 1 if snap.cam_2d_mode else 0
	hdr.scene_guid  = snap.scene_guid

	sel_n := min(len(snap.selected_lids), ow.WD_MAX_SEL)
	hdr.selected_count = u32(sel_n)
	for i in 0 ..< sel_n {
		hdr.selected_lids[i] = snap.selected_lids[i]
	}

	path_n := min(len(snap.scene_path), len(hdr.scene_path_buf))
	hdr.scene_path_len = u32(path_n)
	if path_n > 0 {
		mem.copy(&hdr.scene_path_buf[0], raw_data(snap.scene_path), path_n)
	}
	intrinsics.atomic_add(&hdr.meta_seq, 1) // Even = valid Zone 0
	return true
}

wolf_guard_vault_write_tabs :: proc(h: Wolf_Guard_Vault_Handle, tabs_json: []byte) -> bool {
	if h == nil do return false
	box := cast(^_WD_Vault_Box)h
	if box.mapping.view == nil || box.mapping.header == nil do return false
	tabs_sz := len(tabs_json)
	if tabs_sz > WOLF_GUARD_VAULT_TABS_ZONE_CAP {
		return false
	}

	hdr := box.mapping.header
	intrinsics.atomic_add(&hdr.tabs_seq, 1) // Odd = updating Zone 1
	hdr.tabs_json_len = u32(tabs_sz)
	if tabs_sz > 0 {
		dst := rawptr(uintptr(box.mapping.view) + uintptr(WOLF_GUARD_VAULT_TABS_ZONE_OFF))
		mem.copy(dst, raw_data(tabs_json), tabs_sz)
	}
	intrinsics.atomic_add(&hdr.tabs_seq, 1) // Even = valid Zone 1
	return true
}

wolf_guard_vault_write_scene :: proc(h: Wolf_Guard_Vault_Handle, has_scene_bytes: bool, scene_bytes: []byte) -> bool {
	if h == nil do return false
	box := cast(^_WD_Vault_Box)h
	if box.mapping.view == nil || box.mapping.header == nil do return false
	bytes_sz := len(scene_bytes)
	if bytes_sz > WOLF_GUARD_VAULT_SCENE_ZONE_CAP {
		return false
	}

	hdr := box.mapping.header
	intrinsics.atomic_store_explicit(&hdr.v4_double_buf_active, 0, .Release)
	intrinsics.atomic_add(&hdr.scene_seq, 1) // Odd = updating Zone 2
	hdr.has_scene_bytes = 1 if has_scene_bytes else 0
	hdr.scene_bytes_len = u32(bytes_sz)
	if bytes_sz > 0 {
		dst := rawptr(uintptr(box.mapping.view) + uintptr(WOLF_GUARD_VAULT_SCENE_ZONE_OFF))
		mem.copy(dst, raw_data(scene_bytes), bytes_sz)
	}
	intrinsics.atomic_add(&hdr.scene_seq, 1) // Even = valid Zone 2
	return true
}

// Acquires the INACTIVE Zone 2 Vault slot (15 MB) for direct zero-copy background writing.
// The currently active slot remains 100% untouched until `wolf_guard_vault_commit_scene_slot`.
wolf_guard_vault_begin_scene_slot :: proc(h: Wolf_Guard_Vault_Handle) -> (dst: []u8, slot_idx: u32, ok: bool) {
	if h == nil do return nil, 0, false
	box := cast(^_WD_Vault_Box)h
	if box.mapping.view == nil || box.mapping.header == nil do return nil, 0, false
	hdr := box.mapping.header

	is_v4 := intrinsics.atomic_load_explicit(&hdr.v4_double_buf_active, .Acquire) != 0
	inactive: u32 = 0
	if is_v4 {
		active := intrinsics.atomic_load_explicit(&hdr.scene_active_slot, .Acquire) & 1
		inactive = 1 - active
	}
	intrinsics.atomic_add_explicit(&hdr.scene_slot_seq[inactive], 1, .Acq_Rel) // Odd = writing inactive slot
	ptr := cast([^]u8)(uintptr(box.mapping.view) + ow.wd_vault_scene_slot_offset(inactive))
	return ptr[:WOLF_GUARD_VAULT_SCENE_SLOT_CAP], inactive, true
}

// Atomically commits a finished inactive Zone 2 slot and flips `scene_active_slot` with Release ordering.
wolf_guard_vault_commit_scene_slot :: proc(
	h:             Wolf_Guard_Vault_Handle,
	slot_idx:      u32,
	has_bytes:     bool,
	written_len:   int,
	payload_crc32: u32,
) -> bool {
	if h == nil || written_len < 0 || written_len > WOLF_GUARD_VAULT_SCENE_SLOT_CAP do return false
	box := cast(^_WD_Vault_Box)h
	if box.mapping.header == nil do return false
	hdr := box.mapping.header
	slot := slot_idx & 1

	hdr.scene_slot_has[slot] = 1 if has_bytes else 0
	hdr.scene_slot_len[slot] = u32(written_len)
	hdr.scene_slot_crc[slot] = payload_crc32
	intrinsics.atomic_add_explicit(&hdr.scene_slot_seq[slot], 1, .Acq_Rel) // Even = coherent slot
	intrinsics.atomic_store_explicit(&hdr.scene_active_slot, slot, .Release)
	intrinsics.atomic_store_explicit(&hdr.v4_double_buf_active, 1, .Release)
	return true
}

// Aborts an in-progress inactive slot write without flipping `scene_active_slot`.
wolf_guard_vault_abort_scene_slot :: proc(h: Wolf_Guard_Vault_Handle, slot_idx: u32) {
	if h == nil do return
	box := cast(^_WD_Vault_Box)h
	if box.mapping.header == nil do return
	hdr := box.mapping.header
	slot := slot_idx & 1
	hdr.scene_slot_has[slot] = 0
	hdr.scene_slot_len[slot] = 0
	hdr.scene_slot_crc[slot] = 0
	intrinsics.atomic_add_explicit(&hdr.scene_slot_seq[slot], 1, .Acq_Rel)
}

// Convenience V4 double-buffered write: copies into the inactive slot, CRC32-checks, and atomically flips.
wolf_guard_vault_write_scene_v4 :: proc(h: Wolf_Guard_Vault_Handle, has_scene_bytes: bool, scene_bytes: []byte) -> bool {
	if len(scene_bytes) > WOLF_GUARD_VAULT_SCENE_SLOT_CAP do return false
	dst, slot, ok := wolf_guard_vault_begin_scene_slot(h)
	if !ok do return false
	crc: u32 = 0
	if has_scene_bytes && len(scene_bytes) > 0 {
		mem.copy(raw_data(dst), raw_data(scene_bytes), len(scene_bytes))
		crc = hash.crc32(scene_bytes)
	}
	return wolf_guard_vault_commit_scene_slot(h, slot, has_scene_bytes, len(scene_bytes), crc)
}

wolf_guard_vault_active_scene_slot :: proc "contextless" (h: Wolf_Guard_Vault_Handle) -> u32 {
	if h == nil do return 0
	box := cast(^_WD_Vault_Box)h
	if box.mapping.header == nil do return 0
	return intrinsics.atomic_load_explicit(&box.mapping.header.scene_active_slot, .Acquire) & 1
}

wolf_guard_vault_write :: proc(h: Wolf_Guard_Vault_Handle, snap: Relaunch_SHM_Snapshot, tabs_json: []byte) -> bool {
	ok_m := wolf_guard_vault_write_meta(h, snap)
	ok_t := wolf_guard_vault_write_tabs(h, tabs_json)
	ok_s := wolf_guard_vault_write_scene(h, snap.has_scene_bytes, snap.scene_bytes)
	return ok_m && ok_t && ok_s
}

wolf_guard_vault_mark_clean_exit :: proc(h: Wolf_Guard_Vault_Handle) {
	if h == nil do return
	box := cast(^_WD_Vault_Box)h
	if box.mapping.header == nil do return
	intrinsics.atomic_store(&box.mapping.header.clean_exit, 1)
	ow.vault_shm_signal_wake(&box.mapping)
}

wolf_guard_vault_close :: proc(h: Wolf_Guard_Vault_Handle) {
	if h == nil do return
	// C3: Drain any in-flight `.Background` snapshot job copying into this
	// vault's SHM mapping BEFORE unmapping and freeing `box`.
	wg_snapshot_wait_idle()
	box := cast(^_WD_Vault_Box)h
	sync.rw_mutex_lock(&_active_vault_mu)
	if intrinsics.atomic_load_explicit(&_active_vault_box, .Acquire) == box {
		intrinsics.atomic_store_explicit(&_active_vault_box, nil, .Release)
	}
	ow.vault_shm_close(&box.mapping)
	sync.rw_mutex_unlock(&_active_vault_mu)
	free(box, runtime.default_allocator())
}

wolf_guard_vault_spill_recovery :: proc(
	vault_name:   string,
	recovery_dir: string,
	reason_tag:   string,
	max_keep      := 3,
	allocator     := context.temp_allocator,
) -> ow.Vault_Spill_Result {
	m, ok := ow.vault_shm_open(vault_name)
	if !ok || m.view == nil {
		return {}
	}
	defer ow.vault_shm_close(&m)
	return ow.spill_vault_recovery_to_disk(m.view, recovery_dir, reason_tag, max_keep, allocator)
}

wolf_guard_vault_read_and_consume :: proc(
	vault_name: string,
	allocator := context.allocator,
) -> (snap: Relaunch_SHM_Snapshot, tabs_json: []byte, ok: bool) {
	m, mok := ow.vault_shm_open(vault_name)
	if !mok || m.view == nil || m.header == nil {
		return {}, nil, false
	}
	defer {
		ow.vault_shm_close(&m)
		ow.raw_shm_unlink(vault_name)
	}

	view := m.view
	hdr := m.header
	if hdr.magic != WOLF_GUARD_VAULT_MAGIC {
		intrinsics.atomic_store(&hdr.consumed, 1)
		return {}, nil, false
	}

	any_valid := false

	// Zone 0: Camera, selection & scene path (tear-proof seqlock reader)
	for _ in 0 ..< 16 {
		mseq1 := intrinsics.atomic_load(&hdr.meta_seq)
		if mseq1 == 0 do break
		if (mseq1 & 1) != 0 {
			intrinsics.cpu_relax()
			continue
		}

		c_cam_pos     := hdr.cam_pos
		c_cam_yaw     := hdr.cam_yaw
		c_cam_pitch   := hdr.cam_pitch
		c_cam_dist    := hdr.cam_dist
		c_cam_target  := hdr.cam_target
		c_cam_ortho   := hdr.cam_ortho != 0
		c_cam_2d_mode := hdr.cam_2d_mode != 0
		c_scene_guid  := hdr.scene_guid

		sel_n := clamp(int(hdr.selected_count), 0, ow.WD_MAX_SEL)
		c_lids: []u64 = nil
		if sel_n > 0 {
			c_lids = make([]u64, sel_n, allocator)
			for i in 0 ..< sel_n {
				c_lids[i] = hdr.selected_lids[i]
			}
		}

		path_n := clamp(int(hdr.scene_path_len), 0, len(hdr.scene_path_buf))
		c_path := ""
		if path_n > 0 {
			c_path = strings.clone(string(hdr.scene_path_buf[:path_n]), allocator)
		}

		mseq2 := intrinsics.atomic_load(&hdr.meta_seq)
		if mseq1 == mseq2 {
			any_valid          = true
			snap.cam_pos       = c_cam_pos
			snap.cam_yaw       = c_cam_yaw
			snap.cam_pitch     = c_cam_pitch
			snap.cam_dist      = c_cam_dist
			snap.cam_target    = c_cam_target
			snap.cam_ortho     = c_cam_ortho
			snap.cam_2d_mode   = c_cam_2d_mode
			snap.scene_guid    = c_scene_guid
			snap.selected_lids = c_lids
			snap.scene_path    = c_path
			break
		}
		if c_lids != nil do delete(c_lids, allocator)
		if c_path != "" do delete(c_path, allocator)
		intrinsics.cpu_relax()
	}

	// Zone 1: Dirty Code Studio Tabs (tear-proof seqlock reader)
	for _ in 0 ..< 16 {
		tseq1 := intrinsics.atomic_load(&hdr.tabs_seq)
		if tseq1 == 0 do break
		if (tseq1 & 1) != 0 {
			intrinsics.cpu_relax()
			continue
		}

		tabs_sz := int(hdr.tabs_json_len)
		c_tabs: []byte = nil
		if tabs_sz > 0 && tabs_sz <= WOLF_GUARD_VAULT_TABS_ZONE_CAP {
			c_tabs = make([]byte, tabs_sz, allocator)
			src := rawptr(uintptr(view) + uintptr(WOLF_GUARD_VAULT_TABS_ZONE_OFF))
			mem.copy(raw_data(c_tabs), src, tabs_sz)
		}

		tseq2 := intrinsics.atomic_load(&hdr.tabs_seq)
		if tseq1 == tseq2 {
			any_valid = true
			tabs_json = c_tabs
			break
		}
		if c_tabs != nil do delete(c_tabs, allocator)
		intrinsics.cpu_relax()
	}

	// Zone 2: Unsaved Scene Bytes (V4 double-buffered with fallback, or V3 seqlock)
	if c_bytes, c_has, z_ok := ow.wd_vault_read_scene_zone(view, allocator); z_ok {
		any_valid            = true
		snap.has_scene_bytes = c_has
		snap.scene_dirty     = c_has
		snap.scene_bytes     = c_bytes
	}

	intrinsics.atomic_store(&hdr.consumed, 1)
	return snap, tabs_json, any_valid
}

// Legacy in-EXE fallback guardian when `builds/Haati_Overwatch` is unavailable.
wolf_guard_run_guardian_blocking :: proc(editor_pid: int, vault_name: string, restart_exe: string, restart_args: []string) -> int {
	if editor_pid <= 0 || vault_name == "" || restart_exe == "" do return 0

	m, mok := ow.vault_shm_open(vault_name)
	if !mok || m.header == nil {
		return 0
	}
	defer ow.vault_shm_close(&m)

	hdr := m.header
	if hdr.magic != WOLF_GUARD_VAULT_MAGIC do return 0
	intrinsics.atomic_store(&hdr.guardian_attached, 1)
	intrinsics.atomic_store(&hdr.guardian_pid, u32(os.get_pid()))

	exit_code: u32 = 0
	waited := false
	for {
		if intrinsics.atomic_load_explicit(&hdr.clean_exit, .Acquire) != 0 {
			ow.raw_shm_unlink(vault_name)
			return 0
		}
		ec, ok_w := ow.wait_pid_exit(u32(editor_pid), 100)
		if ok_w {
			exit_code = ec
			waited = true
			break
		}
		if ec != 259 {
			break
		}
	}
	if !waited || exit_code == 0 || intrinsics.atomic_load_explicit(&hdr.clean_exit, .Acquire) != 0 {
		ow.raw_shm_unlink(vault_name)
		return 0
	}

	// Emergency disk spill before resurrection
	exe_dir := filepath.dir(restart_exe)
	repo_root := filepath.dir(exe_dir)
	rec_dir, _ := filepath.join({repo_root, "haati", "logs", "recovery"}, context.temp_allocator)
	if !os.exists(filepath.dir(rec_dir)) {
		rec_dir, _ = filepath.join({repo_root, "logs", "recovery"}, context.temp_allocator)
	}
	// Extract `--project=<dir>` or `--project <dir>` from restart_args so Safe Hub recovery
	// matches the originating external project accurately even in the fallback guardian.
	proj_root := ""
	for ai := 0; ai < len(restart_args); ai += 1 {
		a := restart_args[ai]
		if strings.has_prefix(a, "--project=") {
			proj_root = strings.trim_space(a[len("--project="):])
			break
		} else if a == "--project" && ai + 1 < len(restart_args) {
			proj_root = strings.trim_space(restart_args[ai + 1])
			break
		}
	}
	_ = ow.spill_vault_recovery_to_disk(m.view, rec_dir, fmt.tprintf("crash_0x%08X", exit_code), project_root = proj_root)

	now_sec := i64(time.to_unix_nanoseconds(time.now()) / 1_000_000_000)
	prev_sec := i64(0)
	if cd_s, has_cd := os.lookup_env("HAATI_WD_COOLDOWN_EPOCH", context.temp_allocator); has_cd && cd_s != "" {
		if parsed_sec, lok := strconv.parse_i64(cd_s); lok && parsed_sec > 0 {
			prev_sec = parsed_sec
		}
	}
	prev_streak := 0
	if st_s, has_st := os.lookup_env("HAATI_WD_CRASH_STREAK", context.temp_allocator); has_st && st_s != "" {
		if parsed_st, sok := strconv.parse_int(st_s); sok && parsed_st > 0 {
			prev_streak = parsed_st
		}
	}

	in_window := prev_sec > 0 && (now_sec - prev_sec) >= 0 && (now_sec - prev_sec) < 90
	if in_window && prev_streak >= 2 {
		ow.raw_shm_unlink(vault_name)
		return 0
	}
	use_safe_hub := in_window && prev_streak == 1
	next_streak  := in_window ? (prev_streak + 1) : 1

	env := make([dynamic]string, context.temp_allocator)
	if cur, err := os.environ(context.temp_allocator); err == nil {
		for kv in cur {
			if eq := strings.index_byte(kv, '='); eq > 0 {
				k := kv[:eq]
				if strings.equal_fold(k, "MH_RELAUNCH_PID") ||
				   strings.equal_fold(k, "MH_RELAUNCH_SEQ") ||
				   strings.equal_fold(k, "MH_SHM_NAME") ||
				   strings.equal_fold(k, "MH_SHM_HANDOFF") ||
				   strings.equal_fold(k, "MH_PROJECT_REBUILT") ||
				   strings.equal_fold(k, "HAATI_WOLF_GUARD_VAULT") ||
				   strings.equal_fold(k, "HAATI_WOLF_GUARD_EXIT_CODE") ||
				   strings.equal_fold(k, "HAATI_WD_COOLDOWN_EPOCH") ||
				   strings.equal_fold(k, "HAATI_WD_CRASH_STREAK") ||
				   strings.equal_fold(k, "HAATI_WD_SAFE_HUB") {
					continue
				}
			}
			append(&env, kv)
		}
	}
	append(&env, fmt.tprintf("HAATI_WOLF_GUARD_VAULT=%s", vault_name))
	append(&env, fmt.tprintf("HAATI_WOLF_GUARD_EXIT_CODE=0x%08X", exit_code))
	append(&env, fmt.tprintf("HAATI_WD_COOLDOWN_EPOCH=%d", now_sec))
	append(&env, fmt.tprintf("HAATI_WD_CRASH_STREAK=%d", next_streak))
	if use_safe_hub {
		append(&env, "HAATI_WD_SAFE_HUB=1")
	}

	cmd := make([dynamic]string, 0, 2 + len(restart_args), context.temp_allocator)
	append(&cmd, restart_exe)
	if use_safe_hub {
		for a in restart_args {
			if a != "" && a != "--project-hub" && !strings.has_prefix(a, "--project=") {
				append(&cmd, a)
			}
		}
		append(&cmd, "--project-hub")
	} else {
		for a in restart_args {
			if a != "" do append(&cmd, a)
		}
	}

	intrinsics.atomic_store(&hdr.consumed, 0)
	_, serr := os.process_start({
		command     = cmd[:],
		env         = env[:],
		working_dir = filepath.dir(restart_exe),
	})
	if serr != nil {
		ow.raw_shm_unlink(vault_name)
		return 0
	}

	t0 := time.tick_now()
	for time.duration_milliseconds(time.tick_since(t0)) < 6000.0 {
		if intrinsics.atomic_load(&hdr.consumed) != 0 {
			break
		}
		time.sleep(25 * time.Millisecond)
	}
	ow.raw_shm_unlink(vault_name)
	return 0
}
