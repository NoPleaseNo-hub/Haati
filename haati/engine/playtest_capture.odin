package engine

// =============================================================================
// ONE-KEY `F9` LIVE PLAYTEST FLIGHT RECORDER (`builds/captures/<timestamp>/`)
// =============================================================================
// Zero-overhead 120-frame rolling telemetry ring + on-demand snapshot dump of:
//   1. `frame_ring.txt`          — last 120 frames (frame_ms, physics bp/np/sol, contacts, awake/sleeping, CSG, VFX)
//   2. `physics_csg_capture.txt` — shape breakdown, top 15 non-sleeping dynamic bodies, CSG & `.fmesh` counts
//   3. `ide_capture.txt`         — active IDE buffer/cursor/autocomplete/diagnostics + Blueprint + Hot Cartridge status
//
// Plugins (`physics3d`, `cad_csg`) register lightweight callbacks at init so
// `haati/engine` keeps zero upward dependencies on `plugins/*`.

import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

PLAYTEST_FRAME_RING_CAP :: 120

Playtest_Physics_Frame_Stats :: struct {
	step_ms:          f32,
	broadphase_ms:    f32,
	narrowphase_ms:   f32,
	solver_ms:        f32,
	active_bodies:    int,
	sleeping_bodies:  int,
	broadphase_pairs: int,
	reduced_contacts: int,
}

Playtest_Frame_Sample :: struct {
	frame_seq:        u64,
	frame_ms:         f32,
	phys:             Playtest_Physics_Frame_Stats,
	csg_volumes:      int,
	gpu_vfx_emitters: int,
}

Playtest_Physics_Sample_Fn :: #type proc() -> Playtest_Physics_Frame_Stats
Playtest_CSG_Count_Fn      :: #type proc() -> int
Playtest_Text_Report_Fn    :: #type proc(allocator := context.temp_allocator) -> string

@(private = "file")
_Playtest_Capture_State :: struct {
	mu:              sync.Mutex,
	ring:            [PLAYTEST_FRAME_RING_CAP]Playtest_Frame_Sample,
	write_idx:       int,
	count:           int,
	frame_seq:       u64,
	dump_seq:        u32,
	phys_sample_fn:  Playtest_Physics_Sample_Fn,
	phys_report_fn:  Playtest_Text_Report_Fn,
	csg_count_fn:    Playtest_CSG_Count_Fn,
	csg_report_fn:   Playtest_Text_Report_Fn,
}

@(private = "file")
_pt_cap: _Playtest_Capture_State

playtest_capture_register_physics_provider :: proc(sample_fn: Playtest_Physics_Sample_Fn, report_fn: Playtest_Text_Report_Fn) {
	sync.mutex_lock(&_pt_cap.mu)
	_pt_cap.phys_sample_fn = sample_fn
	_pt_cap.phys_report_fn = report_fn
	sync.mutex_unlock(&_pt_cap.mu)
}

playtest_capture_register_csg_provider :: proc(count_fn: Playtest_CSG_Count_Fn, report_fn: Playtest_Text_Report_Fn) {
	sync.mutex_lock(&_pt_cap.mu)
	_pt_cap.csg_count_fn  = count_fn
	_pt_cap.csg_report_fn = report_fn
	sync.mutex_unlock(&_pt_cap.mu)
}

// O(1) zero-allocation per-frame sample push into the 120-frame rolling flight ring.
playtest_capture_record_frame :: proc(frame_ms: f32) {
	sync.mutex_lock(&_pt_cap.mu)
	pfn := _pt_cap.phys_sample_fn
	cfn := _pt_cap.csg_count_fn
	sync.mutex_unlock(&_pt_cap.mu)

	phys_st := pfn() if pfn != nil else Playtest_Physics_Frame_Stats{}
	csg_n   := cfn() if cfn != nil else 0
	vfx_n   := 0
	if w := ctx_world(); w != nil {
		if pool := g_p_u__v_f_x__emitters(w); pool != nil {
			vfx_n = pool.count
		}
	}

	sync.mutex_lock(&_pt_cap.mu)
	_pt_cap.frame_seq += 1
	_pt_cap.ring[_pt_cap.write_idx] = Playtest_Frame_Sample{
		frame_seq        = _pt_cap.frame_seq,
		frame_ms         = frame_ms,
		phys             = phys_st,
		csg_volumes      = csg_n,
		gpu_vfx_emitters = vfx_n,
	}
	_pt_cap.write_idx = (_pt_cap.write_idx + 1) % PLAYTEST_FRAME_RING_CAP
	if _pt_cap.count < PLAYTEST_FRAME_RING_CAP {
		_pt_cap.count += 1
	}
	sync.mutex_unlock(&_pt_cap.mu)
}

// Writes an immediate flight-recorder snapshot bundle into `<engine_root>/builds/captures/capture_<timestamp>/`
// containing `frame_ring.txt`, `physics_csg_capture.txt`, and `ide_capture.txt`.
playtest_capture_dump_now :: proc(
	ide_report:    string = "",
	bp_path:       string = "",
	custom_root:   string = "",
	allocator      := context.temp_allocator,
) -> (out_dir: string, ok: bool) {
	eng_r := custom_root != "" ? custom_root : engine_root(context.temp_allocator)
	if eng_r == "" do eng_r = resolve_repo_root(context.temp_allocator)
	if eng_r == "" do return "", false

	now := time.now()
	y, mon, d := time.date(now)
	hr, mn, sc := time.clock(now)

	sync.mutex_lock(&_pt_cap.mu)
	_pt_cap.dump_seq += 1
	seq := _pt_cap.dump_seq
	n_samp := _pt_cap.count
	w_idx  := _pt_cap.write_idx
	snap_ring := _pt_cap.ring
	phys_rep_fn := _pt_cap.phys_report_fn
	csg_rep_fn  := _pt_cap.csg_report_fn
	sync.mutex_unlock(&_pt_cap.mu)

	stamp := fmt.tprintf("capture_%04d%02d%02d_%02d%02d%02d_%02d", y, int(mon), d, hr, mn, sc, seq)
	cap_dir, jerr := filepath.join({eng_r, "builds", "captures", stamp}, context.temp_allocator)
	if jerr != nil do return "", false
	if os.make_directory_all(cap_dir) != nil do return "", false

	// 1. `frame_ring.txt` — 120-frame rolling perf timeline + avg/p95/max summary
	{
		b := strings.builder_make(0, 8192, context.temp_allocator)
		fmt.sbprintf(&b, "# Haati F9 Playtest Frame Ring (%d samples, playing=%v)\n", n_samp, application_is_playing())
		if n_samp > 0 {
			fms := make([]f32, n_samp, context.temp_allocator)
			pms := make([]f32, n_samp, context.temp_allocator)
			sum_f, sum_p: f64
			start := (w_idx - n_samp + PLAYTEST_FRAME_RING_CAP) % PLAYTEST_FRAME_RING_CAP
			for i in 0 ..< n_samp {
				s := snap_ring[(start + i) % PLAYTEST_FRAME_RING_CAP]
				fm := (math.is_nan(s.frame_ms) || math.is_inf(s.frame_ms)) ? f32(0) : s.frame_ms
				pm := (math.is_nan(s.phys.step_ms) || math.is_inf(s.phys.step_ms)) ? f32(0) : s.phys.step_ms
				fms[i] = fm
				pms[i] = pm
				sum_f += f64(fm)
				sum_p += f64(pm)
			}
			slice.sort(fms)
			slice.sort(pms)
			p95_i := clamp((n_samp * 95) / 100, 0, n_samp - 1)
			fmt.sbprintf(&b, "Summary: frame_ms avg=%.2f p95=%.2f max=%.2f | phys_ms avg=%.2f p95=%.2f max=%.2f\n\n",
				sum_f / f64(n_samp), fms[p95_i], fms[n_samp - 1],
				sum_p / f64(n_samp), pms[p95_i], pms[n_samp - 1])
			strings.write_string(&b, "seq      | frame_ms | phys_ms (bp/np/sol)       | awake/sleep | pairs | contacts | csg | vfx\n")
			strings.write_string(&b, "---------+----------+---------------------------+-------------+-------+----------+-----+----\n")
			for i in 0 ..< n_samp {
				s := snap_ring[(start + i) % PLAYTEST_FRAME_RING_CAP]
				fmt.sbprintf(&b, "%8d | %8.2f | %6.2f (%5.2f/%5.2f/%5.2f) | %5d/%-5d | %5d | %8d | %3d | %3d\n",
					s.frame_seq, s.frame_ms,
					s.phys.step_ms, s.phys.broadphase_ms, s.phys.narrowphase_ms, s.phys.solver_ms,
					s.phys.active_bodies, s.phys.sleeping_bodies,
					s.phys.broadphase_pairs, s.phys.reduced_contacts,
					s.csg_volumes, s.gpu_vfx_emitters)
			}
		} else {
			strings.write_string(&b, "(no frame samples recorded yet)\n")
		}
		fp, _ := filepath.join({cap_dir, "frame_ring.txt"}, context.temp_allocator)
		_ = os_write_file_atomic(fp, transmute([]u8)strings.to_string(b))
	}

	// 2. `physics_csg_capture.txt` — live SDF body / sleep diagnostics + CSG / `.fmesh` summary
	{
		b := strings.builder_make(0, 4096, context.temp_allocator)
		strings.write_string(&b, "# Haati F9 Physics & CSG Live Snapshot\n\n")
		if phys_rep_fn != nil {
			strings.write_string(&b, phys_rep_fn(context.temp_allocator))
			strings.write_byte(&b, '\n')
		} else {
			strings.write_string(&b, "[Physics] provider not registered\n\n")
		}
		if csg_rep_fn != nil {
			strings.write_string(&b, csg_rep_fn(context.temp_allocator))
			strings.write_byte(&b, '\n')
		} else {
			strings.write_string(&b, "[CSG] provider not registered\n\n")
		}
		if w := ctx_world(); w != nil {
			if pool := g_p_u__v_f_x__emitters(w); pool != nil {
				fmt.sbprintf(&b, "[GPU_VFX] emitters=%d total_contacts=%d\n", pool.count, gpu_vfx_total_contacts())
			}
		}
		fp, _ := filepath.join({cap_dir, "physics_csg_capture.txt"}, context.temp_allocator)
		_ = os_write_file_atomic(fp, transmute([]u8)strings.to_string(b))
	}

	// 3. `ide_capture.txt` — IDE buffer/cursor/autocomplete/diagnostics + Blueprint + Hot Cartridge status
	{
		b := strings.builder_make(0, 4096, context.temp_allocator)
		strings.write_string(&b, "# Haati F9 Embedded Odin IDE & Hot-Cartridge Snapshot\n")
		hot_st, hot_gen, hot_ms, hot_msg, hot_err := hot_cartridge_status()
		fmt.sbprintf(&b, "Active Blueprint: %s\n", bp_path != "" ? bp_path : "<none>")
		fmt.sbprintf(&b, "Hot Cartridge: status=%v gen=%d last_ms=%.1f msg=%q\n", hot_st, hot_gen, hot_ms, hot_msg)
		if hot_err != "" {
			fmt.sbprintf(&b, "Hot Cartridge Stderr:\n%s\n", hot_err)
		}
		strings.write_string(&b, "\n")
		if ide_report != "" {
			strings.write_string(&b, ide_report)
		} else {
			strings.write_string(&b, "(no IDE snapshot supplied)\n")
		}
		fp, _ := filepath.join({cap_dir, "ide_capture.txt"}, context.temp_allocator)
		_ = os_write_file_atomic(fp, transmute([]u8)strings.to_string(b))
	}

	print_screen(
		fmt.tprintf("[F9 Capture] Saved builds/captures/%s (IDE + 120-frame Physics/CSG dump)", stamp),
		5.0,
		{64, 235, 255},
		key_id = u64(0xF9CA_9701),
		also_log = true,
	)
	return strings.clone(cap_dir, allocator), true
}
