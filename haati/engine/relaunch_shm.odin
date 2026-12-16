package engine

// =============================================================================
// ZERO-DISK OS SHARED-MEMORY RELAUNCH SNAPSHOT (`relaunch_shm.odin`)
// =============================================================================
// Uses OS shared memory (`CreateFileMappingW` on Windows, POSIX `shm_open`/`mmap`
// on Linux/SteamOS via `overwatch_ipc`) so an editor restart hands its live unsaved
// scene bytes, 3D camera state, and entity selection across processes in RAM.

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:strings"
import "core:time"
import ow "overwatch_ipc"

RELAUNCH_SHM_MAGIC   :: u64(0x4D48_5348_4D30_3031) // "MHSHM001"
RELAUNCH_SHM_MAX_SEL :: 64

Relaunch_SHM_Header :: struct {
	magic:            u64,
	total_bytes:      u32,
	bridged:          u32,
	consumed:         u32,
	has_scene_bytes:  u32,

	// 3D / 2D Scene Camera state
	cam_pos:          [3]f32,
	cam_yaw:          f32,
	cam_pitch:        f32,
	cam_dist:         f32,
	cam_target:       [3]f32,
	cam_ortho:        u32,
	cam_2d_mode:      u32,

	// Active scene identity & selection (`Local_ID` survives handle re-allocation!)
	scene_guid:       [16]u8,
	selected_count:   u32,
	selected_lids:    [RELAUNCH_SHM_MAX_SEL]u64,

	scene_path_len:   u32,
	scene_bytes_len:  u32,
}

#assert(offset_of(Relaunch_SHM_Header, magic) == 0)
#assert(offset_of(Relaunch_SHM_Header, total_bytes) == 8)
#assert(offset_of(Relaunch_SHM_Header, bridged) == 12)
#assert(offset_of(Relaunch_SHM_Header, consumed) == 16)
#assert(offset_of(Relaunch_SHM_Header, selected_lids) == 88)
#assert(size_of(Relaunch_SHM_Header) == 608)
#assert(align_of(Relaunch_SHM_Header) >= 8)

Relaunch_SHM_Snapshot :: struct {
	has_scene_bytes: bool,
	scene_dirty:     bool,
	cam_pos:         [3]f32,
	cam_yaw:         f32,
	cam_pitch:       f32,
	cam_dist:        f32,
	cam_target:      [3]f32,
	cam_ortho:       bool,
	cam_2d_mode:     bool,
	scene_guid:      [16]u8,
	selected_lids:   []u64,
	scene_path:      string,
	scene_bytes:     []byte,
}

Relaunch_SHM_Handle :: distinct rawptr

@(private = "file")
_Relaunch_SHM_Box :: struct {
	mapping: ow.Raw_SHM_Mapping,
}

relaunch_shm_snapshot_destroy :: proc(snap: ^Relaunch_SHM_Snapshot, allocator := context.allocator) {
	if snap == nil do return
	if snap.selected_lids != nil do delete(snap.selected_lids, allocator)
	if snap.scene_path    != ""  do delete(snap.scene_path, allocator)
	if snap.scene_bytes   != nil do delete(snap.scene_bytes, allocator)
	snap^ = {}
}

relaunch_shm_create :: proc(shm_name: string, snap: Relaunch_SHM_Snapshot) -> (Relaunch_SHM_Handle, bool) {
	if shm_name == "" do return nil, false

	hdr_sz   := size_of(Relaunch_SHM_Header)
	path_sz  := len(snap.scene_path)
	bytes_sz := len(snap.scene_bytes)
	total_sz := hdr_sz + path_sz + bytes_sz
	if total_sz <= 0 || u64(total_sz) > 256 * 1024 * 1024 {
		return nil, false
	}

	m, ok := ow.raw_shm_create(shm_name, uint(total_sz))
	if !ok || m.view == nil {
		return nil, false
	}

	mem.zero(m.view, total_sz)
	hdr := cast(^Relaunch_SHM_Header)m.view
	hdr.magic           = RELAUNCH_SHM_MAGIC
	hdr.total_bytes     = u32(total_sz)
	hdr.bridged         = 0
	hdr.consumed        = 0
	hdr.has_scene_bytes = (snap.has_scene_bytes ? u32(1) : u32(0)) | (snap.scene_dirty ? u32(2) : u32(0))
	hdr.cam_pos         = snap.cam_pos
	hdr.cam_yaw         = snap.cam_yaw
	hdr.cam_pitch       = snap.cam_pitch
	hdr.cam_dist        = snap.cam_dist
	hdr.cam_target      = snap.cam_target
	hdr.cam_ortho       = 1 if snap.cam_ortho else 0
	hdr.cam_2d_mode     = 1 if snap.cam_2d_mode else 0
	hdr.scene_guid      = snap.scene_guid

	sel_n := min(len(snap.selected_lids), RELAUNCH_SHM_MAX_SEL)
	hdr.selected_count = u32(sel_n)
	for i in 0 ..< sel_n {
		hdr.selected_lids[i] = snap.selected_lids[i]
	}

	hdr.scene_path_len  = u32(path_sz)
	hdr.scene_bytes_len = u32(bytes_sz)

	base := uintptr(m.view) + uintptr(hdr_sz)
	if path_sz > 0 {
		mem.copy(rawptr(base), raw_data(snap.scene_path), path_sz)
	}
	if bytes_sz > 0 {
		mem.copy(rawptr(base + uintptr(path_sz)), raw_data(snap.scene_bytes), bytes_sz)
	}

	box := new(_Relaunch_SHM_Box, runtime.default_allocator())
	box.mapping = m
	return Relaunch_SHM_Handle(box), true
}

relaunch_shm_wait_bridged :: proc(h: Relaunch_SHM_Handle, timeout_ms: int = 3000) -> bool {
	if h == nil do return false
	box := cast(^_Relaunch_SHM_Box)h
	if box.mapping.view == nil do return false

	hdr := cast(^Relaunch_SHM_Header)box.mapping.view
	t0 := time.tick_now()
	for {
		if intrinsics.atomic_load(&hdr.bridged) != 0 {
			return true
		}
		if time.duration_milliseconds(time.tick_since(t0)) >= f64(timeout_ms) {
			break
		}
		time.sleep(5 * time.Millisecond)
	}
	return false
}

relaunch_shm_read :: proc(shm_name: string, allocator := context.allocator) -> (snap: Relaunch_SHM_Snapshot, ok: bool) {
	if shm_name == "" do return {}, false

	hdr_map, mok := ow.raw_shm_open(shm_name, uint(size_of(Relaunch_SHM_Header)))
	if !mok || hdr_map.view == nil {
		return {}, false
	}
	hdr_peek := (cast(^Relaunch_SHM_Header)hdr_map.view)^
	ow.raw_shm_close(&hdr_map)

	RELAUNCH_SHM_MAX_BYTES :: u32(256 * 1024 * 1024)
	if hdr_peek.magic != RELAUNCH_SHM_MAGIC ||
	   hdr_peek.total_bytes < u32(size_of(Relaunch_SHM_Header)) ||
	   hdr_peek.total_bytes > RELAUNCH_SHM_MAX_BYTES {
		return {}, false
	}
	mapped_len := int(hdr_peek.total_bytes)

	full_map, fok := ow.raw_shm_open(shm_name, uint(mapped_len))
	if !fok || full_map.view == nil {
		return {}, false
	}
	defer {
		ow.raw_shm_close(&full_map)
		ow.raw_shm_unlink(shm_name)
	}

	hdr := cast(^Relaunch_SHM_Header)full_map.view
	if hdr.magic != RELAUNCH_SHM_MAGIC || hdr.total_bytes != hdr_peek.total_bytes {
		return {}, false
	}
	hdr_sz   := size_of(Relaunch_SHM_Header)
	path_u   := u64(hdr.scene_path_len)
	bytes_u  := u64(hdr.scene_bytes_len)
	avail    := u64(mapped_len - hdr_sz)
	if path_u > avail || bytes_u > avail - path_u {
		return {}, false
	}
	path_sz  := int(path_u)
	bytes_sz := int(bytes_u)

	snap.has_scene_bytes = (hdr.has_scene_bytes & 1) != 0
	snap.scene_dirty     = (hdr.has_scene_bytes & 2) != 0
	snap.cam_pos         = hdr.cam_pos
	snap.cam_yaw         = hdr.cam_yaw
	snap.cam_pitch       = hdr.cam_pitch
	snap.cam_dist        = hdr.cam_dist
	snap.cam_target      = hdr.cam_target
	snap.cam_ortho       = hdr.cam_ortho != 0
	snap.cam_2d_mode     = hdr.cam_2d_mode != 0
	snap.scene_guid      = hdr.scene_guid

	sel_n := min(int(hdr.selected_count), RELAUNCH_SHM_MAX_SEL)
	if sel_n > 0 {
		snap.selected_lids = make([]u64, sel_n, allocator)
		for i in 0 ..< sel_n {
			snap.selected_lids[i] = hdr.selected_lids[i]
		}
	}

	base := uintptr(full_map.view) + uintptr(hdr_sz)
	if path_sz > 0 {
		raw_str := string((cast([^]byte)rawptr(base))[:path_sz])
		snap.scene_path = strings.clone(raw_str, allocator)
	}
	if bytes_sz > 0 {
		snap.scene_bytes = make([]byte, bytes_sz, allocator)
		mem.copy(raw_data(snap.scene_bytes), rawptr(base + uintptr(path_sz)), bytes_sz)
	}

	intrinsics.atomic_store(&hdr.consumed, 1)
	return snap, true
}

relaunch_shm_close :: proc(h: Relaunch_SHM_Handle, unlink_if_owner := false) {
	if h == nil do return
	box := cast(^_Relaunch_SHM_Box)h
	ow.raw_shm_close(&box.mapping, unlink_if_owner)
	free(box, runtime.default_allocator())
}

// Cross-platform OS process liveness check reusing `overwatch_ipc.is_pid_alive`,
// used by pre-warming Doppelganger children to exit cleanly if the parent editor closes.
relaunch_pid_is_alive :: proc(pid: u32) -> (alive: bool, exit_code: u32) {
	return ow.is_pid_alive(pid)
}
