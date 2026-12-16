package audio

import "base:intrinsics"
import "core:c"
import "core:math"
import "core:sync"
import sdl "vendor:sdl3"
import mix "vendor:sdl3/mixer"

// =============================================================================
// Submix Audio Buses, 2-Pole Biquad Low-Pass Filter & Voice->Music Sidechain
// =============================================================================

Audio_Bus_Kind :: enum u8 {
	Master         = 0,
	Music          = 1,
	SFX            = 2,
	Voice_Dialogue = 3,
	UI             = 4,
	Ambience       = 5,
}

AUDIO_BUS_COUNT    :: 6
AUDIO_MAX_CHANNELS :: 8

@(private = "package")
_audio_bus_idx :: #force_inline proc "contextless" (bus: Audio_Bus_Kind) -> int {
	i := int(bus)
	if i < 0 || i >= AUDIO_BUS_COUNT do return int(Audio_Bus_Kind.SFX)
	return i
}

// Direct Form II Transposed 2-pole Biquad filter coefficients.
Audio_Biquad_Coeffs :: struct {
	b0, b1, b2: f32,
	a1, a2:     f32,
}

// Lock-free 16-slot ring-buffered biquad filter state with seqlock verification shared
// between main thread and SDL3_mixer audio thread.
// `state`: bit 31 = enabled, bits 0..3 = active slot (0..15), bits 4..30 = monotonic publish generation.
// `z1/z2/last_reset_gen` are owned EXCLUSIVELY by the audio thread (reset via atomic `reset_gen`).
// `last_cutoff_hz/last_enabled` are owned EXCLUSIVELY by the main thread to avoid redundant publishes.
Audio_Atomic_Biquad :: struct {
	slots:            [16]Audio_Biquad_Coeffs,
	state:            u32,
	reset_gen:        u32,
	last_reset_gen:   u32,
	last_cutoff_hz:   f32,
	last_sample_rate: f32,
	last_enabled:     bool,
	z1:               [AUDIO_MAX_CHANNELS]f32,
	z2:               [AUDIO_MAX_CHANNELS]f32,
}

audio_biquad_publish :: proc(bq: ^Audio_Atomic_Biquad, enabled: bool, coeffs: Audio_Biquad_Coeffs) {
	if bq == nil do return
	cur := sync.atomic_load_explicit(&bq.state, .Relaxed)
	gen := (cur & 0x7FFF_FFFF)
	if !enabled {
		if (cur & 0x8000_0000) == 0 do return
		sync.atomic_store_explicit(&bq.state, gen, .Release)
		bq.last_enabled = false
		return
	}
	next_gen := (gen + 1) & 0x7FFF_FFFF
	bq.slots[next_gen & 15] = coeffs
	sync.atomic_store_explicit(&bq.state, next_gen | 0x8000_0000, .Release)
	bq.last_enabled = true
}

@(private = "file")
_audio_f32_finite :: proc "contextless" (v: f32) -> bool {
	return v == v && v <= 1e30 && v >= -1e30
}

// Publishes biquad low-pass coefficients ONLY when enabled state or cutoff changed by >= 1 Hz.
audio_biquad_publish_lowpass :: proc(bq: ^Audio_Atomic_Biquad, enabled: bool, cutoff_hz: f32, sample_rate: f32) {
	if bq == nil do return
	if !enabled {
		if !bq.last_enabled do return
		bq.last_cutoff_hz = 22000.0
		audio_biquad_publish(bq, false, {})
		return
	}
	if !_audio_f32_finite(cutoff_hz) || !_audio_f32_finite(sample_rate) do return
	if bq.last_enabled && abs(cutoff_hz - bq.last_cutoff_hz) < 1.0 && abs(sample_rate - bq.last_sample_rate) < 1.0 {
		return
	}
	bq.last_cutoff_hz = cutoff_hz
	bq.last_sample_rate = sample_rate
	audio_biquad_publish(bq, true, audio_biquad_lowpass_coeffs(cutoff_hz, sample_rate))
}

audio_biquad_process :: proc "contextless" (bq: ^Audio_Atomic_Biquad, pcm: []f32, channels: int) {
	if bq == nil || len(pcm) == 0 do return
	rg := sync.atomic_load_explicit(&bq.reset_gen, .Acquire)
	if rg != bq.last_reset_gen {
		bq.z1 = {}
		bq.z2 = {}
		bq.last_reset_gen = rg
	}
	// Seqlock-verified read from 16-slot ring so a preempted callback never observes torn poles.
	coeffs: Audio_Biquad_Coeffs
	enabled := false
	for _ in 0 ..< 4 {
		st1 := sync.atomic_load_explicit(&bq.state, .Acquire)
		if (st1 & 0x8000_0000) == 0 {
			bq.z1 = {}
			bq.z2 = {}
			return
		}
		coeffs = bq.slots[st1 & 15]
		sync.atomic_thread_fence(.Acquire)
		st2 := sync.atomic_load_explicit(&bq.state, .Acquire)
		if st1 == st2 {
			enabled = true
			break
		}
	}
	if !enabled do return
	audio_biquad_process_interleaved(pcm, channels, coeffs, &bq.z1, &bq.z2)
}

audio_biquad_reset :: proc(bq: ^Audio_Atomic_Biquad) {
	if bq == nil do return
	bq.last_enabled     = false
	bq.last_cutoff_hz   = 22000.0
	bq.last_sample_rate = 0.0
	// Advance monotonic generation instead of zeroing so a preempted audio callback
	// cannot suffer a seqlock ABA match if the filter is immediately republished.
	next_gen := ((sync.atomic_load_explicit(&bq.state, .Relaxed) & 0x7FFF_FFFF) + 1) & 0x7FFF_FFFF
	sync.atomic_store_explicit(&bq.state, next_gen, .Release)
	sync.atomic_add_explicit(&bq.reset_gen, 1, .Release)
}

_Audio_Bus_Runtime :: struct {
	group:            ^mix.Group,
	volume:           f32,
	lowpass_hz:       f32,
	muted:            bool,
	solo:             bool,
	peak_bits:        u32, // Written lock-free via CAS-max from SDL3_mixer audio thread
	meter_peak:       f32, // Smoothed linear VU peak [0..2]
	meter_hold:       f32, // Peak-hold bar [0..2]
	meter_hold_timer: f32,
	lpf:              Audio_Atomic_Biquad,
}

_Audio_Bus_Play_Snap :: struct {
	volume:     f32,
	lowpass_hz: f32,
	muted:      bool,
	solo:       bool,
}

@(private = "file")
_bus_mgr: struct {
	initialized:          bool,
	buses:                [AUDIO_BUS_COUNT]_Audio_Bus_Runtime,
	duck_env:             f32,
	has_play_snap:        bool,
	play_snap:            [AUDIO_BUS_COUNT]_Audio_Bus_Play_Snap,
	stepped_in_play_tick: bool,
	last_lpf_sr:          f32,
}

audio_bus_name :: proc(bus: Audio_Bus_Kind) -> string {
	switch bus {
	case .Master:         return "Master"
	case .Music:          return "Music"
	case .SFX:            return "SFX"
	case .Voice_Dialogue: return "Voice"
	case .UI:             return "UI"
	case .Ambience:       return "Ambience"
	}
	return "SFX"
}

audio_linear_to_db :: proc(linear: f32) -> f32 {
	if !_audio_f32_finite(linear) || linear <= 1e-4 do return -80.0
	return clamp(20.0 * math.log10(linear), -80.0, 12.0)
}

@(private = "file")
_ensure_bus_defaults :: proc() {
	if _bus_mgr.initialized do return
	_bus_mgr.initialized = true
	for i in 0 ..< AUDIO_BUS_COUNT {
		_bus_mgr.buses[i].volume     = 1.0
		_bus_mgr.buses[i].lowpass_hz = 22000.0
		_bus_mgr.buses[i].muted      = false
		_bus_mgr.buses[i].solo       = false
		audio_biquad_reset(&_bus_mgr.buses[i].lpf)
	}
}

// Computes normalized Audio EQ Cookbook 2-pole Butterworth low-pass biquad coefficients.
audio_biquad_lowpass_coeffs :: proc(cutoff_hz: f32, sample_rate: f32 = 48000.0, q: f32 = 0.70710678) -> Audio_Biquad_Coeffs {
	sr_in := _audio_f32_finite(sample_rate) ? sample_rate : 48000.0
	sr := max(sr_in, 8000.0)
	nyquist := sr * 0.49
	fc_in := _audio_f32_finite(cutoff_hz) ? cutoff_hz : nyquist
	fc := clamp(fc_in, 20.0, nyquist)
	q_in := _audio_f32_finite(q) ? q : 0.70710678
	q_safe := max(q_in, 0.1)

	w0 := 2.0 * f32(math.PI) * fc / sr
	cos_w0 := math.cos(w0)
	sin_w0 := math.sin(w0)
	alpha := sin_w0 / (2.0 * q_safe)

	b0 := (1.0 - cos_w0) * 0.5
	b1 := 1.0 - cos_w0
	b2 := (1.0 - cos_w0) * 0.5
	a0 := 1.0 + alpha
	a1 := -2.0 * cos_w0
	a2 := 1.0 - alpha

	inv_a0 := 1.0 / max(a0, 1e-6)
	return Audio_Biquad_Coeffs{
		b0 = b0 * inv_a0,
		b1 = b1 * inv_a0,
		b2 = b2 * inv_a0,
		a1 = a1 * inv_a0,
		a2 = a2 * inv_a0,
	}
}

// Filters interleaved float32 PCM samples in-place (up to 8ch 7.1 surround, Direct Form II Transposed, 0 allocations).
audio_biquad_process_interleaved :: proc "contextless" (
	pcm:      []f32,
	channels: int,
	coeffs:   Audio_Biquad_Coeffs,
	z1:       ^[AUDIO_MAX_CHANNELS]f32,
	z2:       ^[AUDIO_MAX_CHANNELS]f32,
) {
	ch := clamp(channels, 1, AUDIO_MAX_CHANNELS)
	if len(pcm) == 0 || z1 == nil || z2 == nil do return

	for i := 0; i < len(pcm); i += 1 {
		c_idx := i % ch
		x := pcm[i]
		if !(x == x) || x > 1e6 || x < -1e6 do x = 0
		y := coeffs.b0 * x + z1[c_idx]
		z1_next := coeffs.b1 * x - coeffs.a1 * y + z2[c_idx]
		z2_next := coeffs.b2 * x - coeffs.a2 * y
		// Finite + anti-denormal FTZ guards prevent NaN/Inf latch and x86 subnormal CPU stalls.
		if !(z1_next == z1_next) || z1_next > 1e6 || z1_next < -1e6 || abs(z1_next) < 1e-20 do z1_next = 0
		if !(z2_next == z2_next) || z2_next > 1e6 || z2_next < -1e6 || abs(z2_next) < 1e-20 do z2_next = 0
		if !(y == y) || y > 1e6 || y < -1e6 do y = 0
		z1[c_idx] = z1_next
		z2[c_idx] = z2_next
		pcm[i] = y
	}
}

// Exponential attack/release envelope follower for voice->music sidechain ducking.
audio_sidechain_step_envelope :: proc(
	current_env: f32,
	trigger_peak: f32,
	dt:          f32,
	attack_sec:  f32 = 0.015,
	release_sec: f32 = 0.22,
) -> f32 {
	cur  := _audio_f32_finite(current_env)  ? clamp(current_env,  0.0, 16.0) : 0.0
	tgt  := _audio_f32_finite(trigger_peak) ? clamp(trigger_peak, 0.0, 16.0) : 0.0
	dt_c := _audio_f32_finite(dt)           ? clamp(dt,           0.0, 10.0) : 0.0
	atk  := _audio_f32_finite(attack_sec)   ? max(attack_sec,  0.001) : 0.015
	rel  := _audio_f32_finite(release_sec)  ? max(release_sec, 0.005) : 0.22
	rate := tgt > cur ? atk : rel
	alpha := 1.0 - math.exp(-dt_c / rate)
	res := cur + (tgt - cur) * clamp(alpha, 0.0, 1.0)
	return _audio_f32_finite(res) ? clamp(res, 0.0, 16.0) : 0.0
}

// Maps sidechain envelope `[0..1+]` into linear gain attenuation (down to `duck_db`).
audio_sidechain_duck_gain :: proc(env: f32, threshold: f32 = 0.05, duck_db: f32 = -9.0) -> f32 {
	if !_audio_f32_finite(env) || env <= threshold do return 1.0
	excess := clamp((env - threshold) / max(1.0 - threshold, 0.05), 0.0, 1.0)
	min_gain := math.pow(f32(10.0), duck_db / 20.0)
	return math.lerp(f32(1.0), min_gain, excess)
}

@(private = "file")
_group_post_mix_cb :: proc "c" (userdata: rawptr, group: ^mix.Group, spec: ^sdl.AudioSpec, pcm: ^c.float, samples: c.int) {
	_ = group
	if pcm == nil || samples <= 0 do return
	idx := int(uintptr(userdata))
	if idx < 0 || idx >= AUDIO_BUS_COUNT do return

	buf := ([^]f32)(pcm)[:int(samples)]
	bus := &_bus_mgr.buses[idx]

	if spec != nil && spec.freq > 0 {
		sync.atomic_store_explicit(&_audio_state.sample_rate_hz, u32(spec.freq), .Relaxed)
	}
	ch := spec != nil ? int(spec.channels) : 2
	audio_biquad_process(&bus.lpf, buf, ch)

	// Measure post-LPF peak across every bus lock-free for live Mixer VU meters & Voice->Music ducking.
	peak: f32 = 0
	for s in buf {
		if !(s == s) do continue
		a := abs(s)
		if a > 16.0 do a = 16.0
		if a > peak do peak = a
	}
	if peak > 0 {
		peak_bits := transmute(u32)peak
		cur_bits := sync.atomic_load_explicit(&bus.peak_bits, .Relaxed)
		for peak > transmute(f32)cur_bits {
			old_bits, exchanged := sync.atomic_compare_exchange_weak_explicit(&bus.peak_bits, cur_bits, peak_bits, .Relaxed, .Relaxed)
			if exchanged do break
			cur_bits = old_bits
		}
	}
}

audio_bus_set_volume :: proc(bus: Audio_Bus_Kind, vol: f32) {
	_ensure_bus_defaults()
	if !_audio_f32_finite(vol) do return
	_bus_mgr.buses[_audio_bus_idx(bus)].volume = clamp(vol, 0.0, 2.0)
}

audio_bus_get_volume :: proc(bus: Audio_Bus_Kind) -> f32 {
	_ensure_bus_defaults()
	return _bus_mgr.buses[_audio_bus_idx(bus)].volume
}

audio_bus_set_mute :: proc(bus: Audio_Bus_Kind, muted: bool) {
	_ensure_bus_defaults()
	_bus_mgr.buses[_audio_bus_idx(bus)].muted = muted
}

audio_bus_is_muted :: proc(bus: Audio_Bus_Kind) -> bool {
	_ensure_bus_defaults()
	return _bus_mgr.buses[_audio_bus_idx(bus)].muted
}

audio_bus_set_solo :: proc(bus: Audio_Bus_Kind, solo: bool) {
	_ensure_bus_defaults()
	idx := _audio_bus_idx(bus)
	if idx == int(Audio_Bus_Kind.Master) do return
	_bus_mgr.buses[idx].solo = solo
}

audio_bus_is_solo :: proc(bus: Audio_Bus_Kind) -> bool {
	_ensure_bus_defaults()
	idx := _audio_bus_idx(bus)
	if idx == int(Audio_Bus_Kind.Master) do return false
	return _bus_mgr.buses[idx].solo
}

audio_bus_any_solo :: proc() -> bool {
	_ensure_bus_defaults()
	for i in 1 ..< AUDIO_BUS_COUNT {
		if _bus_mgr.buses[i].solo do return true
	}
	return false
}

audio_bus_get_lowpass :: proc(bus: Audio_Bus_Kind) -> f32 {
	_ensure_bus_defaults()
	return _bus_mgr.buses[_audio_bus_idx(bus)].lowpass_hz
}

audio_bus_get_meter :: proc(bus: Audio_Bus_Kind) -> (peak, hold: f32) {
	_ensure_bus_defaults()
	b := &_bus_mgr.buses[_audio_bus_idx(bus)]
	return b.meter_peak, b.meter_hold
}

audio_bus_get_duck_state :: proc() -> (env, gain, duck_db: f32) {
	_ensure_bus_defaults()
	env = _bus_mgr.duck_env
	gain = audio_sidechain_duck_gain(env)
	duck_db = audio_linear_to_db(gain)
	return env, gain, duck_db
}

audio_buses_reset_mix :: proc() {
	_ensure_bus_defaults()
	sr := audio_mixer_sample_rate()
	_bus_mgr.last_lpf_sr = sr
	for i in 0 ..< AUDIO_BUS_COUNT {
		b := &_bus_mgr.buses[i]
		b.volume     = 1.0
		b.lowpass_hz = 22000.0
		b.muted      = false
		b.solo       = false
		audio_biquad_publish_lowpass(&b.lpf, false, 22000.0, sr)
	}
}

@(private = "file")
_audio_bus_publish_effective_lpf :: proc(bus: Audio_Bus_Kind, sr: f32) {
	idx := _audio_bus_idx(bus)
	b := &_bus_mgr.buses[idx]
	eff_hz := b.lowpass_hz
	if idx != int(Audio_Bus_Kind.Master) {
		master_hz := _bus_mgr.buses[int(Audio_Bus_Kind.Master)].lowpass_hz
		if master_hz < eff_hz do eff_hz = master_hz
	}
	audio_biquad_publish_lowpass(&b.lpf, eff_hz < 19500.0, eff_hz, sr)
}

@(private = "file")
_audio_buses_sync_sample_rate :: proc() {
	cur_sr := audio_mixer_sample_rate()
	if !_audio_f32_finite(cur_sr) || cur_sr <= 0.0 do return
	if abs(cur_sr - _bus_mgr.last_lpf_sr) <= 0.5 do return
	_bus_mgr.last_lpf_sr = cur_sr
	for i in 0 ..< AUDIO_BUS_COUNT {
		_audio_bus_publish_effective_lpf(Audio_Bus_Kind(i), cur_sr)
	}
}

audio_bus_set_lowpass :: proc(bus: Audio_Bus_Kind, cutoff_hz: f32, sample_rate: f32 = 0.0) {
	_ensure_bus_defaults()
	if !_audio_f32_finite(cutoff_hz) do return
	idx := _audio_bus_idx(bus)
	b := &_bus_mgr.buses[idx]
	b.lowpass_hz = clamp(cutoff_hz, 80.0, 22000.0)
	sr := (_audio_f32_finite(sample_rate) && sample_rate > 0.0) ? sample_rate : audio_mixer_sample_rate()
	if idx == int(Audio_Bus_Kind.Master) {
		// Cascade Master LPF onto every bus's independent biquad filter (flat SDL_mixer groups).
		for i in 0 ..< AUDIO_BUS_COUNT {
			_audio_bus_publish_effective_lpf(Audio_Bus_Kind(i), sr)
		}
	} else {
		_audio_bus_publish_effective_lpf(Audio_Bus_Kind(idx), sr)
	}
}

audio_bus_effective_gain :: proc(bus: Audio_Bus_Kind) -> f32 {
	_ensure_bus_defaults()
	idx := _audio_bus_idx(bus)
	if _bus_mgr.buses[int(Audio_Bus_Kind.Master)].muted do return 0.0
	if idx != int(Audio_Bus_Kind.Master) {
		if _bus_mgr.buses[idx].muted do return 0.0
		if audio_bus_any_solo() && !_bus_mgr.buses[idx].solo do return 0.0
	}
	master := _bus_mgr.buses[int(Audio_Bus_Kind.Master)].volume
	own    := _bus_mgr.buses[idx].volume
	if idx == int(Audio_Bus_Kind.Master) do own = 1.0
	duck: f32 = 1.0
	if idx == int(Audio_Bus_Kind.Music) || idx == int(Audio_Bus_Kind.Ambience) {
		duck = audio_sidechain_duck_gain(_bus_mgr.duck_env)
	}
	return master * own * duck
}

audio_buses_step :: proc(dt: f32, from_play_tick := false) {
	_ensure_bus_defaults()
	_audio_buses_sync_sample_rate()
	if from_play_tick do _bus_mgr.stepped_in_play_tick = true
	dt_c := clamp(dt, f32(0.0), f32(0.25))
	decay := math.exp(-dt_c * 7.5)
	hold_decay := math.exp(-dt_c * 2.4)

	raw_peaks: [AUDIO_BUS_COUNT]f32
	master_peak: f32 = 0.0
	for i in 0 ..< AUDIO_BUS_COUNT {
		raw_peaks[i] = transmute(f32)intrinsics.atomic_exchange(&_bus_mgr.buses[i].peak_bits, u32(0))
		if i > 0 && raw_peaks[i] > master_peak {
			master_peak = raw_peaks[i]
		}
	}
	if master_peak > raw_peaks[0] {
		raw_peaks[0] = master_peak
	}

	for i in 0 ..< AUDIO_BUS_COUNT {
		b := &_bus_mgr.buses[i]
		pk := clamp(raw_peaks[i], f32(0.0), f32(2.0))
		if pk >= b.meter_peak {
			b.meter_peak = pk
		} else {
			b.meter_peak *= decay
			if b.meter_peak < 1e-4 do b.meter_peak = 0
		}
		if pk >= b.meter_hold {
			b.meter_hold = pk
			b.meter_hold_timer = 1.15
		} else if b.meter_hold_timer > 0 {
			b.meter_hold_timer -= dt_c
		} else {
			b.meter_hold *= hold_decay
			if b.meter_hold < 1e-4 do b.meter_hold = 0
		}
	}

	voice_peak := raw_peaks[int(Audio_Bus_Kind.Voice_Dialogue)]
	_bus_mgr.duck_env = audio_sidechain_step_envelope(_bus_mgr.duck_env, voice_peak, dt)
}

// Steps bus VU meters & ducking envelope from editor UI only when `audio_update` did not
// already step them this frame (covers both Edit Mode and Paused Play Mode without 2x decay).
audio_buses_step_editor_if_needed :: proc(dt: f32) {
	if _bus_mgr.stepped_in_play_tick {
		_bus_mgr.stepped_in_play_tick = false
		return
	}
	audio_buses_step(dt, from_play_tick = false)
}

audio_buses_ensure_groups :: proc(mixer: ^mix.Mixer) {
	_ensure_bus_defaults()
	if mixer == nil do return
	_audio_buses_sync_sample_rate()
	for i in 0 ..< AUDIO_BUS_COUNT {
		b := &_bus_mgr.buses[i]
		if b.group == nil {
			b.group = mix.CreateGroup(mixer)
			if b.group != nil {
				_ = mix.SetGroupPostMixCallback(
					b.group,
					transmute(mix.GroupMixCallback)_group_post_mix_cb,
					rawptr(uintptr(i)),
				)
			}
		}
	}
}

audio_bus_group :: proc(bus: Audio_Bus_Kind) -> ^mix.Group {
	_ensure_bus_defaults()
	return _bus_mgr.buses[_audio_bus_idx(bus)].group
}

audio_buses_snapshot_play_mode :: proc() {
	_ensure_bus_defaults()
	for i in 0 ..< AUDIO_BUS_COUNT {
		b := &_bus_mgr.buses[i]
		_bus_mgr.play_snap[i] = {
			volume     = b.volume,
			lowpass_hz = b.lowpass_hz,
			muted      = b.muted,
			solo       = b.solo,
		}
	}
	_bus_mgr.has_play_snap = true
}

audio_buses_restore_play_mode :: proc() {
	_ensure_bus_defaults()
	if !_bus_mgr.has_play_snap do return
	_bus_mgr.has_play_snap = false
	for i in 0 ..< AUDIO_BUS_COUNT {
		b := &_bus_mgr.buses[i]
		s := _bus_mgr.play_snap[i]
		b.volume     = s.volume
		b.lowpass_hz = s.lowpass_hz
		b.muted      = s.muted
		b.solo       = s.solo
	}
}

audio_buses_reset_runtime :: proc() {
	_ensure_bus_defaults()
	_bus_mgr.duck_env = 0.0
	sr := audio_mixer_sample_rate()
	_bus_mgr.last_lpf_sr = sr
	for i in 0 ..< AUDIO_BUS_COUNT {
		b := &_bus_mgr.buses[i]
		intrinsics.atomic_store(&b.peak_bits, u32(0))
		b.meter_peak = 0
		b.meter_hold = 0
		b.meter_hold_timer = 0
		audio_biquad_reset(&b.lpf)
		// Re-publish configured cutoff so active bus LPFs are never silently bypassed after reset.
		_audio_bus_publish_effective_lpf(Audio_Bus_Kind(i), sr)
	}
}

audio_buses_destroy_groups :: proc() {
	audio_buses_reset_runtime()
	for i in 0 ..< AUDIO_BUS_COUNT {
		if _bus_mgr.buses[i].group != nil {
			_ = mix.SetGroupPostMixCallback(_bus_mgr.buses[i].group, nil, nil)
			mix.DestroyGroup(_bus_mgr.buses[i].group)
			_bus_mgr.buses[i].group = nil
		}
	}
}
