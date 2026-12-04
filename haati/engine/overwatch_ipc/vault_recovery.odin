package overwatch_ipc

// =============================================================================
// Emergency Disk Spill & Rolling Retention for Wolf Guard Vault v3
// =============================================================================
// Whenever Wolf Guard detects an unexpected crash or confirmed main-thread hang
// termination, it spills Zone 1 (`tabs_json`) and Zone 2 (`scene_bytes`) from
// the RAM Vault onto disk (`logs/recovery/crash_<ts>.scene` & `last_crash.*`)
// with a rolling retention cap (`max_keep = 3` timestamped crash sets).

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

Vault_Spill_Result :: struct {
	scene_file:      string,
	tabs_file:       string,
	orig_scene_path: string,
	scene_bytes_len: int,
	tabs_bytes_len:  int,
	spilled:         bool,
}

@(private = "file")
_prune_rolling_recovery_files :: proc(recovery_dir: string, suffix: string, max_keep: int) {
	if max_keep <= 0 || recovery_dir == "" do return
	dh, err := os.open(recovery_dir)
	if err != nil do return
	defer os.close(dh)

	entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
	if rerr != nil do return

	matched := make([dynamic]string, 0, 16, context.temp_allocator)
	for e in entries {
		if e.type == .Directory do continue
		if strings.has_prefix(e.name, "crash_") && strings.has_suffix(e.name, suffix) {
			append(&matched, e.name)
		}
	}
	if len(matched) <= max_keep do return

	slice.sort(matched[:])
	drop_n := len(matched) - max_keep
	for i in 0 ..< drop_n {
		fp, jerr := filepath.join({recovery_dir, matched[i]}, context.temp_allocator)
		if jerr == nil {
			_ = os.remove(fp)
		}
	}
}

spill_vault_recovery_to_disk :: proc(
	view:         rawptr,
	recovery_dir: string,
	reason_tag:   string,
	max_keep      := 3,
	allocator     := context.temp_allocator,
) -> Vault_Spill_Result {
	res: Vault_Spill_Result
	if view == nil || recovery_dir == "" do return res
	hdr := cast(^Wolf_Guard_Vault_Header)view
	if hdr.magic != WD_VAULT_MAGIC do return res

	// Read Zone 0 scene path (tear-proof seqlock)
	orig_path := ""
	for _ in 0 ..< 16 {
		mseq1 := intrinsics.atomic_load(&hdr.meta_seq)
		if mseq1 == 0 do break
		if (mseq1 & 1) != 0 {
			intrinsics.cpu_relax()
			continue
		}
		path_n := clamp(int(hdr.scene_path_len), 0, len(hdr.scene_path_buf))
		cand := path_n > 0 ? strings.clone(string(hdr.scene_path_buf[:path_n]), context.temp_allocator) : ""
		mseq2 := intrinsics.atomic_load(&hdr.meta_seq)
		if mseq1 == mseq2 {
			orig_path = cand
			break
		}
		intrinsics.cpu_relax()
	}

	// Read Zone 1 dirty tabs JSON (tear-proof seqlock)
	tabs_bytes: []u8 = nil
	for _ in 0 ..< 16 {
		tseq1 := intrinsics.atomic_load(&hdr.tabs_seq)
		if tseq1 == 0 do break
		if (tseq1 & 1) != 0 {
			intrinsics.cpu_relax()
			continue
		}
		tabs_sz := int(hdr.tabs_json_len)
		cand_t: []u8 = nil
		if tabs_sz > 0 && tabs_sz <= WD_VAULT_TABS_ZONE_CAP {
			cand_t = make([]u8, tabs_sz, context.temp_allocator)
			src := rawptr(uintptr(view) + uintptr(WD_VAULT_TABS_ZONE_OFF))
			mem.copy(raw_data(cand_t), src, tabs_sz)
		}
		tseq2 := intrinsics.atomic_load(&hdr.tabs_seq)
		if tseq1 == tseq2 {
			tabs_bytes = cand_t
			break
		}
		intrinsics.cpu_relax()
	}

	// Read Zone 2 unsaved scene bytes (V4 double-buffered with fallback, or V3 seqlock)
	scene_bytes, _, _ := wd_vault_read_scene_zone(view, context.temp_allocator)

	if len(scene_bytes) == 0 && len(tabs_bytes) == 0 {
		return res
	}

	_ = os.make_directory_all(recovery_dir)

	ts_ms := time.now()._nsec / 1_000_000
	for _ in 0 ..< 64 {
		c_sc, _ := filepath.join({recovery_dir, fmt.tprintf("crash_%d.scene", ts_ms)}, context.temp_allocator)
		c_tb, _ := filepath.join({recovery_dir, fmt.tprintf("crash_%d_tabs.json", ts_ms)}, context.temp_allocator)
		if !os.exists(c_sc) && !os.exists(c_tb) {
			break
		}
		ts_ms += 1
	}

	if orig_path != "" {
		res.orig_scene_path = strings.clone(orig_path, allocator)
	}

	if len(scene_bytes) > 0 {
		sc_ts, _   := filepath.join({recovery_dir, fmt.tprintf("crash_%d.scene", ts_ms)}, context.temp_allocator)
		sc_last, _ := filepath.join({recovery_dir, "last_crash.scene"}, context.temp_allocator)
		if os.write_entire_file(sc_ts, scene_bytes) == nil {
			res.scene_file = strings.clone(sc_ts, allocator)
			res.scene_bytes_len = len(scene_bytes)
			res.spilled = true
		}
		_ = os.write_entire_file(sc_last, scene_bytes)
		_prune_rolling_recovery_files(recovery_dir, ".scene", max_keep)
	}

	if len(tabs_bytes) > 0 {
		tb_ts, _   := filepath.join({recovery_dir, fmt.tprintf("crash_%d_tabs.json", ts_ms)}, context.temp_allocator)
		tb_last, _ := filepath.join({recovery_dir, "last_crash_tabs.json"}, context.temp_allocator)
		if os.write_entire_file(tb_ts, tabs_bytes) == nil {
			res.tabs_file = strings.clone(tb_ts, allocator)
			res.tabs_bytes_len = len(tabs_bytes)
			res.spilled = true
		}
		_ = os.write_entire_file(tb_last, tabs_bytes)
		_prune_rolling_recovery_files(recovery_dir, "_tabs.json", max_keep)
	}

	meta_path, _ := filepath.join({recovery_dir, "last_crash_meta.txt"}, context.temp_allocator)
	meta_txt := fmt.tprintf("reason=%s\nts_ms=%d\nscene_path=%s\nscene_bytes=%d\ntabs_bytes=%d\n",
		reason_tag != "" ? reason_tag : "crash",
		ts_ms,
		orig_path,
		len(scene_bytes),
		len(tabs_bytes),
	)
	_ = os.write_entire_file(meta_path, transmute([]u8)meta_txt)
	return res
}
