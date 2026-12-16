package engine

import "core:sync"
import "core:time"
import "log"

DEBUG_PRINT_MAX_ENTRIES    :: 24
DEBUG_PRINT_3D_MAX_ENTRIES :: 32
DEBUG_PRINT_LOG_BURST_CAP  :: 64

Debug_Print_Entry :: struct {
	key_id:     u64,
	text_buf:   [256]u8,
	text_len:   int,
	color:      [3]u8, // Pure RGB 0..255 (alpha derived directly from `remaining` fade!)
	font_scale: f32,
	remaining:  f32,
	total:      f32,
}

Debug_Print_3D_Entry :: struct {
	key_id:     u64,
	world_pos:  [3]f32,
	text_buf:   [256]u8,
	text_len:   int,
	color:      [3]u8, // Pure RGB 0..255 (alpha derived directly from `remaining` fade!)
	font_scale: f32,
	remaining:  f32,
	total:      f32,
}

@(private = "file")
_Debug_Print_HUD :: struct {
	mu:              sync.Mutex,
	entries:         [DEBUG_PRINT_MAX_ENTRIES]Debug_Print_Entry,
	count:           int,
	entries_3d:      [DEBUG_PRINT_3D_MAX_ENTRIES]Debug_Print_3D_Entry,
	count_3d:        int,
	log_burst_count: int,
	log_burst_start: time.Tick,
}

@(private = "file")
_debug_print_hud: _Debug_Print_HUD

// Caps synchronous console log spam (e.g. accidental `for { hot.print("spam") }` infinite loops)
// so WolfGuard's loop fuse trips in <5 ms instead of stalling >500 ms on 10,000 stdout writes.
@(private = "file")
_debug_print_take_log_budget :: proc() -> (allow: bool, emit_notice: bool) {
	sync.mutex_lock(&_debug_print_hud.mu)
	defer sync.mutex_unlock(&_debug_print_hud.mu)
	now := time.tick_now()
	if _debug_print_hud.log_burst_count == 0 || time.tick_since(_debug_print_hud.log_burst_start) >= 50 * time.Millisecond {
		_debug_print_hud.log_burst_start = now
		_debug_print_hud.log_burst_count = 1
		return true, false
	}
	_debug_print_hud.log_burst_count += 1
	if _debug_print_hud.log_burst_count <= DEBUG_PRINT_LOG_BURST_CAP {
		return true, false
	}
	if _debug_print_hud.log_burst_count == DEBUG_PRINT_LOG_BURST_CAP + 1 {
		return false, true
	}
	return false, false
}

debug_print_entry_text :: proc(e: ^Debug_Print_Entry) -> string {
	if e == nil || e.text_len <= 0 do return ""
	n := clamp(e.text_len, 0, len(e.text_buf))
	return string(e.text_buf[:n])
}

debug_print_3d_entry_text :: proc(e: ^Debug_Print_3D_Entry) -> string {
	if e == nil || e.text_len <= 0 do return ""
	n := clamp(e.text_len, 0, len(e.text_buf))
	return string(e.text_buf[:n])
}

@(private = "file")
_copy_debug_text :: #force_inline proc(dst: ^[256]u8, text: string) -> int {
	n := min(len(text), len(dst) - 1)
	if n > 0 do copy(dst[:n], text[:n])
	dst[n] = 0
	return n
}

@(private = "file")
_clamp_debug_font_scale :: #force_inline proc(s: f32) -> f32 {
	return s > 0 ? clamp(s, 0.5, 4.0) : 1.0
}

// Queues an Unreal-style timed message for viewport overlay display (and optionally Console log).
// Non-zero `key_id` coalesces in-place so per-tick debug readouts don't spam the screen.
print_screen :: proc(
	msg:        string,
	duration:   f32   = 3.0,
	color:      [3]u8 = {51, 219, 255},
	key_id:     u64   = 0,
	also_log:   bool  = true,
	font_scale: f32   = 1.0,
) {
	if also_log {
		if allow, notice := _debug_print_take_log_budget(); allow {
			log.infof("[Print] %s", msg)
		} else if notice {
			log.infof("[Print] (rate-limited: suppressing console log burst spam this frame)")
		}
	}
	if duration <= 0 do return

	sync.mutex_lock(&_debug_print_hud.mu)
	defer sync.mutex_unlock(&_debug_print_hud.mu)

	fscale := _clamp_debug_font_scale(font_scale)
	write_slot := proc(dst: ^Debug_Print_Entry, text: string, dur: f32, col: [3]u8, kid: u64, fs: f32) {
		dst.key_id     = kid
		dst.remaining  = dur
		dst.total      = dur
		dst.color      = col
		dst.font_scale = fs
		dst.text_len   = _copy_debug_text(&dst.text_buf, text)
	}

	if key_id != 0 {
		for i := 0; i < _debug_print_hud.count; i += 1 {
			if _debug_print_hud.entries[i].key_id == key_id {
				write_slot(&_debug_print_hud.entries[i], msg, duration, color, key_id, fscale)
				return
			}
		}
	}

	if _debug_print_hud.count < DEBUG_PRINT_MAX_ENTRIES {
		// Prepend newest entry at index 0 so most recent messages stay visible at top-left.
		for i := _debug_print_hud.count; i > 0; i -= 1 {
			_debug_print_hud.entries[i] = _debug_print_hud.entries[i - 1]
		}
		_debug_print_hud.count += 1
		write_slot(&_debug_print_hud.entries[0], msg, duration, color, key_id, fscale)
		return
	}

	// Evict oldest (tail) and insert newest at slot 0.
	for i := DEBUG_PRINT_MAX_ENTRIES - 1; i > 0; i -= 1 {
		_debug_print_hud.entries[i] = _debug_print_hud.entries[i - 1]
	}
	write_slot(&_debug_print_hud.entries[0], msg, duration, color, key_id, fscale)
}

// Queues a 3D world-anchored billboard text entry rendered through the active camera in Game & Scene views.
print_world_3d :: proc(
	msg:        string,
	world_pos:  [3]f32,
	duration:   f32   = 3.0,
	color:      [3]u8 = {255, 235, 89},
	font_scale: f32   = 1.0,
	key_id:     u64   = 0,
	also_log:   bool  = true,
) {
	if also_log {
		if allow, notice := _debug_print_take_log_budget(); allow {
			log.infof("[Print3D @(%.2f, %.2f, %.2f)] %s", world_pos.x, world_pos.y, world_pos.z, msg)
		} else if notice {
			log.infof("[Print3D] (rate-limited: suppressing console log burst spam this frame)")
		}
	}
	if duration <= 0 do return

	sync.mutex_lock(&_debug_print_hud.mu)
	defer sync.mutex_unlock(&_debug_print_hud.mu)

	fscale := _clamp_debug_font_scale(font_scale)
	write_slot := proc(dst: ^Debug_Print_3D_Entry, text: string, pos: [3]f32, dur: f32, col: [3]u8, kid: u64, fs: f32) {
		dst.key_id     = kid
		dst.world_pos  = pos
		dst.remaining  = dur
		dst.total      = dur
		dst.color      = col
		dst.font_scale = fs
		dst.text_len   = _copy_debug_text(&dst.text_buf, text)
	}

	if key_id != 0 {
		for i := 0; i < _debug_print_hud.count_3d; i += 1 {
			if _debug_print_hud.entries_3d[i].key_id == key_id {
				write_slot(&_debug_print_hud.entries_3d[i], msg, world_pos, duration, color, key_id, fscale)
				return
			}
		}
	}

	if _debug_print_hud.count_3d < DEBUG_PRINT_3D_MAX_ENTRIES {
		for i := _debug_print_hud.count_3d; i > 0; i -= 1 {
			_debug_print_hud.entries_3d[i] = _debug_print_hud.entries_3d[i - 1]
		}
		_debug_print_hud.count_3d += 1
		write_slot(&_debug_print_hud.entries_3d[0], msg, world_pos, duration, color, key_id, fscale)
		return
	}

	for i := DEBUG_PRINT_3D_MAX_ENTRIES - 1; i > 0; i -= 1 {
		_debug_print_hud.entries_3d[i] = _debug_print_hud.entries_3d[i - 1]
	}
	write_slot(&_debug_print_hud.entries_3d[0], msg, world_pos, duration, color, key_id, fscale)
}

debug_print_hud_tick :: proc(dt: f32) {
	if dt <= 0 do return
	sync.mutex_lock(&_debug_print_hud.mu)
	defer sync.mutex_unlock(&_debug_print_hud.mu)

	write_idx := 0
	for i := 0; i < _debug_print_hud.count; i += 1 {
		e := _debug_print_hud.entries[i]
		e.remaining -= dt
		if e.remaining > 0 {
			_debug_print_hud.entries[write_idx] = e
			write_idx += 1
		}
	}
	_debug_print_hud.count = write_idx

	write_3d := 0
	for i := 0; i < _debug_print_hud.count_3d; i += 1 {
		e := _debug_print_hud.entries_3d[i]
		e.remaining -= dt
		if e.remaining > 0 {
			_debug_print_hud.entries_3d[write_3d] = e
			write_3d += 1
		}
	}
	_debug_print_hud.count_3d = write_3d
	_debug_print_hud.log_burst_count = 0
}

debug_print_hud_clear :: proc() {
	sync.mutex_lock(&_debug_print_hud.mu)
	defer sync.mutex_unlock(&_debug_print_hud.mu)
	_debug_print_hud.count = 0
	_debug_print_hud.count_3d = 0
	_debug_print_hud.log_burst_count = 0
}

debug_print_hud_total_count :: proc() -> int {
	sync.mutex_lock(&_debug_print_hud.mu)
	defer sync.mutex_unlock(&_debug_print_hud.mu)
	return _debug_print_hud.count + _debug_print_hud.count_3d
}

debug_print_hud_snapshot :: proc(out: []Debug_Print_Entry) -> int {
	if len(out) == 0 do return 0
	sync.mutex_lock(&_debug_print_hud.mu)
	defer sync.mutex_unlock(&_debug_print_hud.mu)
	n := min(len(out), _debug_print_hud.count)
	for i := 0; i < n; i += 1 {
		out[i] = _debug_print_hud.entries[i]
	}
	return n
}

debug_print_3d_snapshot :: proc(out: []Debug_Print_3D_Entry) -> int {
	if len(out) == 0 do return 0
	sync.mutex_lock(&_debug_print_hud.mu)
	defer sync.mutex_unlock(&_debug_print_hud.mu)
	n := min(len(out), _debug_print_hud.count_3d)
	for i := 0; i < n; i += 1 {
		out[i] = _debug_print_hud.entries_3d[i]
	}
	return n
}
