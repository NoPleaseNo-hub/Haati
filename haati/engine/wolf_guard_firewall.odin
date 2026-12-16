package engine

// =============================================================================
// WOLFGUARD V4 — PROACTIVE RUNTIME FIREWALLS (NaN / RAM SPIKE / SOFT FREEZE)
// =============================================================================
// Stops death spirals BEFORE they corrupt physics/render state, OOM the OS, or
// force an external Guardian hard kill:
//   1. Live NaN / Inf / Exploding-Transform Firewall: zero-alloc linear scrub
//      over `World.transforms` clamping NaN/Inf TRS, zero quaternions, |pos|>1e7,
//      and |scale|>1e5, recording culprit entities in a fixed 32-slot ring.
//   2. Async-Safe Memory Spike Sentinel: polls OS working set (`current_working_set_mb`)
//      at 2 Hz with zero allocations, detects sustained runaway MB/s growth, and
//      raises a soft Play-Mode stop request before OS OOM.
//   3. Soft Play-Mode Freeze Fuse: tracks consecutive slow sim frames (>450 ms)
//      or single huge stalls (>1500 ms) so runaway gameplay loops drop cleanly
//      back to Edit Mode instead of triggering external Guardian kill.

import "core:fmt"
import "core:math"
import "core:sync"
import "core:time"
import "log"
import ow "overwatch_ipc"

WG_FIREWALL_MAX_POS       :: f32(1e7)
WG_FIREWALL_MAX_SCALE     :: f32(1e5)
WG_FIREWALL_INCIDENT_CAP  :: 32

WG_FIREWALL_MEM_WARN_RATE_MBS  :: f32(128.0)
WG_FIREWALL_MEM_CRIT_RATE_MBS  :: f32(256.0)
WG_FIREWALL_MEM_WARN_TOTAL_MB  :: f32(6144.0)
WG_FIREWALL_MEM_CRIT_TOTAL_MB  :: f32(12288.0)
WG_FIREWALL_SIM_WARN_MS        :: f32(450.0)
WG_FIREWALL_SIM_CRIT_SINGLE_MS :: f32(1500.0)
WG_FIREWALL_SIM_CRIT_STREAK    :: 3

WG_Shield_Level :: enum u8 {
	Healthy  = 0,
	Warning  = 1,
	Critical = 2,
}

WG_Firewall_Incident_Kind :: enum u8 {
	None             = 0,
	Non_Finite_TRS   = 1,
	Exploding_Bounds = 2,
	Memory_Spike     = 3,
	Sim_Freeze_Fuse  = 4,
}

WG_Firewall_Incident :: struct {
	kind:        WG_Firewall_Incident_Kind,
	entity:      Handle,
	entity_name: [64]u8,
	name_len:    int,
	detail:      [128]u8,
	detail_len:  int,
	timestamp_s: f64,
}

WG_Firewall_Status :: struct {
	level:                     WG_Shield_Level,
	total_scrubbed_transforms: u64,
	scrubbed_this_session:     u64,
	rss_mb:                    f32,
	rss_peak_mb:               f32,
	rss_growth_mb_s:           f32,
	mem_level:                 WG_Shield_Level,
	last_sim_ms:               f32,
	sim_stall_streak:          i32,
	sim_fuse_trips:            u64,
	soft_pause_requested:      bool,
	soft_pause_reason:         [160]u8,
	soft_pause_reason_len:     int,
	incident_count:            int,
}

@(private = "file")
_wg_fw: struct {
	mu:                        sync.Mutex,
	start_tick:                time.Tick,
	start_ready:               bool,

	// NaN / exploding transform firewall
	total_scrubbed:            u64,
	warn_budget:               int,

	// Memory sentinel (2 Hz zero-alloc polling)
	last_mem_poll_tick:        time.Tick,
	has_mem_poll:              bool,
	rss_mb:                    f32,
	rss_peak_mb:               f32,
	rss_growth_mb_s:           f32,
	mem_warn_streak:           i32,
	mem_crit_streak:           i32,
	mem_level:                 WG_Shield_Level,

	// Soft Play-Mode freeze fuse
	last_sim_ms:               f32,
	sim_stall_streak:          i32,
	sim_fuse_trips:            u64,

	// Soft-pause Play Mode handoff flag
	soft_pause_requested:      bool,
	soft_pause_reason:         [160]u8,
	soft_pause_reason_len:     int,

	// Fixed 32-slot zero-alloc incident ring
	incidents:                 [WG_FIREWALL_INCIDENT_CAP]WG_Firewall_Incident,
	incident_write:            u64,
}

@(private = "file")
_wg_fw_now_sec :: proc() -> f64 {
	if !_wg_fw.start_ready {
		_wg_fw.start_tick = time.tick_now()
		_wg_fw.start_ready = true
	}
	return time.duration_seconds(time.tick_since(_wg_fw.start_tick))
}

@(private = "file")
_wg_fw_push_incident_locked :: proc(kind: WG_Firewall_Incident_Kind, h: Handle, entity_name: string, detail: string) {
	idx := _wg_fw.incident_write % WG_FIREWALL_INCIDENT_CAP
	_wg_fw.incident_write += 1
	inc := &_wg_fw.incidents[idx]
	inc^ = WG_Firewall_Incident{
		kind        = kind,
		entity      = h,
		timestamp_s = _wg_fw_now_sec(),
	}
	inc.name_len   = copy(inc.entity_name[:], entity_name)
	inc.detail_len = copy(inc.detail[:], detail)
}

@(private = "file")
_wg_fw_request_soft_pause_locked :: proc(reason: string) {
	_wg_fw.soft_pause_requested = true
	_wg_fw.soft_pause_reason_len = copy(_wg_fw.soft_pause_reason[:], reason)
}

// Fast zero-alloc NaN / Inf / exploding-bounds transform firewall pass.
// Safe to call every frame in Edit Mode (before render) AND in Play Mode.
wg_firewall_scrub_world :: proc(w: ^World = nil) -> int {
	world := w != nil ? w : ctx_world()
	if world == nil do return 0

	repaired := 0
	it := pool_iterator(&world.transforms)
	for t, h in pool_next(&it) {
		pos := t.position
		rot := t.rotation
		scl := t.scale

		non_finite :=
			_is_non_finite_u32(pos[0]) | _is_non_finite_u32(pos[1]) | _is_non_finite_u32(pos[2]) |
			_is_non_finite_u32(rot[0]) | _is_non_finite_u32(rot[1]) | _is_non_finite_u32(rot[2]) | _is_non_finite_u32(rot[3]) |
			_is_non_finite_u32(scl[0]) | _is_non_finite_u32(scl[1]) | _is_non_finite_u32(scl[2])

		len2 := rot[0] * rot[0] + rot[1] * rot[1] + rot[2] * rot[2] + rot[3] * rot[3]
		len2_bad := math.is_nan(len2) || math.is_inf(len2) || len2 < 1e-8
		exploded :=
			abs(pos[0]) > WG_FIREWALL_MAX_POS || abs(pos[1]) > WG_FIREWALL_MAX_POS || abs(pos[2]) > WG_FIREWALL_MAX_POS ||
			abs(scl[0]) > WG_FIREWALL_MAX_SCALE || abs(scl[1]) > WG_FIREWALL_MAX_SCALE || abs(scl[2]) > WG_FIREWALL_MAX_SCALE

		if non_finite == 0 && !len2_bad && !exploded {
			continue
		}

		was_non_finite := false
		was_exploded   := false

		for i in 0 ..< 3 {
			if math.is_nan(pos[i]) || math.is_inf(pos[i]) {
				pos[i] = 0
				was_non_finite = true
			} else if pos[i] > WG_FIREWALL_MAX_POS {
				pos[i] = WG_FIREWALL_MAX_POS
				was_exploded = true
			} else if pos[i] < -WG_FIREWALL_MAX_POS {
				pos[i] = -WG_FIREWALL_MAX_POS
				was_exploded = true
			}
		}

		rot_bad := false
		for i in 0 ..< 4 {
			if math.is_nan(rot[i]) || math.is_inf(rot[i]) {
				rot_bad = true
				break
			}
		}
		if rot_bad || len2_bad {
			rot = QUAT_IDENTITY
			was_non_finite = true
		}

		for i in 0 ..< 3 {
			if math.is_nan(scl[i]) || math.is_inf(scl[i]) {
				scl[i] = 1
				was_non_finite = true
			} else if scl[i] > WG_FIREWALL_MAX_SCALE {
				scl[i] = WG_FIREWALL_MAX_SCALE
				was_exploded = true
			} else if scl[i] < -WG_FIREWALL_MAX_SCALE {
				scl[i] = -WG_FIREWALL_MAX_SCALE
				was_exploded = true
			}
		}

		if was_non_finite || was_exploded {
			t.position = pos
			t.rotation = rot
			t.scale    = scl
			t._world_ver += 1
			wg_mark_transform_dirty(h)
			repaired += 1

			kind := WG_Firewall_Incident_Kind.Non_Finite_TRS if was_non_finite else WG_Firewall_Incident_Kind.Exploding_Bounds
			reason := "Clamped NaN/Inf/zero-quat TRS" if was_non_finite else "Clamped exploding position/scale bounds"
			ename := t.name != "" ? t.name : "<unnamed>"

			sync.mutex_lock(&_wg_fw.mu)
			_wg_fw.total_scrubbed += 1
			_wg_fw_push_incident_locked(kind, h, ename, reason)
			do_log := _wg_fw.warn_budget < 8
			if do_log do _wg_fw.warn_budget += 1
			sync.mutex_unlock(&_wg_fw.mu)

			if do_log {
				log.warning(fmt.tprintf("[WolfGuard Firewall] %s on '%s'", reason, ename))
			}
		}
	}
	return repaired
}

// Processes a working-set RSS sample (called automatically at 2 Hz by `wg_firewall_poll_memory`,
// and directly by unit tests for deterministic runaway-alloc validation).
wg_firewall_feed_memory_sample :: proc(rss_mb: f32, dt_sec: f32, is_playing := false) -> WG_Shield_Level {
	sync.mutex_lock(&_wg_fw.mu)
	defer sync.mutex_unlock(&_wg_fw.mu)

	prev_rss := _wg_fw.rss_mb
	_wg_fw.rss_mb = rss_mb
	if rss_mb > _wg_fw.rss_peak_mb {
		_wg_fw.rss_peak_mb = rss_mb
	}

	rate: f32 = 0
	if prev_rss > 0 && dt_sec > 0.01 {
		rate = (rss_mb - prev_rss) / dt_sec
	}
	_wg_fw.rss_growth_mb_s = rate

	if rate >= WG_FIREWALL_MEM_CRIT_RATE_MBS {
		_wg_fw.mem_crit_streak += 1
		_wg_fw.mem_warn_streak += 1
	} else if rate >= WG_FIREWALL_MEM_WARN_RATE_MBS {
		_wg_fw.mem_crit_streak = 0
		_wg_fw.mem_warn_streak += 1
	} else {
		_wg_fw.mem_crit_streak = 0
		_wg_fw.mem_warn_streak = 0
	}

	lvl := WG_Shield_Level.Healthy
	if rss_mb >= WG_FIREWALL_MEM_CRIT_TOTAL_MB || _wg_fw.mem_crit_streak >= 3 {
		lvl = .Critical
		_wg_fw_push_incident_locked(.Memory_Spike, {}, "MemorySentinel", "Runaway RAM allocation spike detected")
		if is_playing {
			_wg_fw_request_soft_pause_locked("Runaway RAM spike detected — WolfGuard paused Play Mode before OOM")
		}
	} else if rss_mb >= WG_FIREWALL_MEM_WARN_TOTAL_MB || _wg_fw.mem_warn_streak >= 2 {
		lvl = .Warning
	}
	_wg_fw.mem_level = lvl
	return lvl
}

// Zero-alloc 2 Hz memory sentinel tick called once per editor frame.
wg_firewall_poll_memory :: proc(is_playing := false) {
	now := time.tick_now()
	if !_wg_fw.has_mem_poll {
		_wg_fw.last_mem_poll_tick = now
		_wg_fw.has_mem_poll = true
		_ = wg_firewall_feed_memory_sample(ow.current_working_set_mb(), 0, is_playing)
		return
	}
	dt := f32(time.duration_seconds(time.tick_since(_wg_fw.last_mem_poll_tick)))
	if dt < 0.5 do return
	_wg_fw.last_mem_poll_tick = now
	_ = wg_firewall_feed_memory_sample(ow.current_working_set_mb(), dt, is_playing)
}

// Soft Play-Mode Freeze Fuse: records the wall-clock duration of a Play-Mode simulation
// tick and requests a clean return to Edit Mode if sustained stalls threaten a hard freeze.
wg_firewall_record_sim_frame :: proc(sim_ms: f32, is_playing: bool) -> bool {
	sync.mutex_lock(&_wg_fw.mu)
	defer sync.mutex_unlock(&_wg_fw.mu)

	_wg_fw.last_sim_ms = sim_ms
	if !is_playing {
		_wg_fw.sim_stall_streak = 0
		return false
	}

	if sim_ms >= WG_FIREWALL_SIM_CRIT_SINGLE_MS {
		_wg_fw.sim_stall_streak += WG_FIREWALL_SIM_CRIT_STREAK
	} else if sim_ms >= WG_FIREWALL_SIM_WARN_MS {
		_wg_fw.sim_stall_streak += 1
	} else {
		_wg_fw.sim_stall_streak = 0
	}

	if _wg_fw.sim_stall_streak >= WG_FIREWALL_SIM_CRIT_STREAK {
		_wg_fw.sim_fuse_trips += 1
		_wg_fw.sim_stall_streak = 0
		_wg_fw_push_incident_locked(.Sim_Freeze_Fuse, {}, "PlayMode", "Sustained simulation stall tripped Soft Freeze Fuse")
		_wg_fw_request_soft_pause_locked("Play-Mode freeze detected (>450ms stall) — WolfGuard returned cleanly to Edit Mode")
		return true
	}
	return false
}

// Consumes any pending soft-pause Play-Mode request (called by editor main loop / simulate).
wg_firewall_take_soft_pause_request :: proc(out_reason: []u8 = nil) -> (requested: bool, reason_len: int) {
	sync.mutex_lock(&_wg_fw.mu)
	defer sync.mutex_unlock(&_wg_fw.mu)
	if !_wg_fw.soft_pause_requested do return false, 0
	_wg_fw.soft_pause_requested = false
	n := _wg_fw.soft_pause_reason_len
	if out_reason != nil && n > 0 {
		n = copy(out_reason, _wg_fw.soft_pause_reason[:n])
	}
	_wg_fw.soft_pause_reason_len = 0
	return true, n
}

wg_firewall_status :: proc() -> WG_Firewall_Status {
	sync.mutex_lock(&_wg_fw.mu)
	defer sync.mutex_unlock(&_wg_fw.mu)

	lvl := _wg_fw.mem_level
	if _wg_fw.soft_pause_requested || _wg_fw.sim_stall_streak >= 2 {
		lvl = .Critical
	} else if lvl == .Healthy && (_wg_fw.total_scrubbed > 0 || _wg_fw.sim_fuse_trips > 0) {
		lvl = .Warning
	}

	st := WG_Firewall_Status{
		level                     = lvl,
		total_scrubbed_transforms = _wg_fw.total_scrubbed,
		scrubbed_this_session     = _wg_fw.total_scrubbed,
		rss_mb                    = _wg_fw.rss_mb,
		rss_peak_mb               = _wg_fw.rss_peak_mb,
		rss_growth_mb_s           = _wg_fw.rss_growth_mb_s,
		mem_level                 = _wg_fw.mem_level,
		last_sim_ms               = _wg_fw.last_sim_ms,
		sim_stall_streak          = _wg_fw.sim_stall_streak,
		sim_fuse_trips            = _wg_fw.sim_fuse_trips,
		soft_pause_requested      = _wg_fw.soft_pause_requested,
		soft_pause_reason_len     = _wg_fw.soft_pause_reason_len,
		incident_count            = int(min(_wg_fw.incident_write, WG_FIREWALL_INCIDENT_CAP)),
	}
	if st.soft_pause_reason_len > 0 {
		copy(st.soft_pause_reason[:], _wg_fw.soft_pause_reason[:st.soft_pause_reason_len])
	}
	return st
}

// Copies recent incidents (newest last, chronological order) into caller-provided `out` slice.
wg_firewall_read_incidents :: proc(out: []WG_Firewall_Incident) -> int {
	if len(out) == 0 do return 0
	sync.mutex_lock(&_wg_fw.mu)
	defer sync.mutex_unlock(&_wg_fw.mu)

	total := _wg_fw.incident_write
	if total == 0 do return 0
	start := u64(0)
	if total > WG_FIREWALL_INCIDENT_CAP {
		start = total - WG_FIREWALL_INCIDENT_CAP
	}
	n := 0
	for seq := start; seq < total && n < len(out); seq += 1 {
		out[n] = _wg_fw.incidents[seq % WG_FIREWALL_INCIDENT_CAP]
		n += 1
	}
	return n
}

wg_firewall_reset :: proc() {
	sync.mutex_lock(&_wg_fw.mu)
	defer sync.mutex_unlock(&_wg_fw.mu)
	_wg_fw.total_scrubbed        = 0
	_wg_fw.warn_budget           = 0
	_wg_fw.has_mem_poll          = false
	_wg_fw.rss_mb                = 0
	_wg_fw.rss_peak_mb           = 0
	_wg_fw.rss_growth_mb_s       = 0
	_wg_fw.mem_warn_streak       = 0
	_wg_fw.mem_crit_streak       = 0
	_wg_fw.mem_level             = .Healthy
	_wg_fw.last_sim_ms           = 0
	_wg_fw.sim_stall_streak      = 0
	_wg_fw.sim_fuse_trips        = 0
	_wg_fw.soft_pause_requested  = false
	_wg_fw.soft_pause_reason_len = 0
	_wg_fw.incident_write        = 0
}
