package audio

import "core:c"
import "core:math"
import "core:math/linalg"
import "core:sync"
import sdl "vendor:sdl3"
import mix "vendor:sdl3/mixer"
import engine "haati:engine"

// =============================================================================
// Multi-Core Spatial Audio Occlusion, WorldSDF Air Diffraction & Room Acoustics
// =============================================================================
// Reuses the engine's exact WorldSDF (`engine.world_sdf_query_distance`) and
// physics solid raycast (`engine.audio_occlusion_raycast`) shared with lighting
// and EQS so sound travels through air, bends around doorways/corners, feels
// wall thickness, and responds to room enclosure.

Audio_Ray_Query_Proc :: proc(origin, dir: [3]f32, max_dist: f32) -> bool
Audio_SDF_Query_Proc :: proc(p: [3]f32) -> f32

Audio_Air_Acoustics :: struct {
	occlusion:         f32, // [0..1] effective direct occlusion after doorway/corner diffraction
	diffraction:       f32, // [0..1] amount of sound bending through open air around solid obstacle
	room_enclosure:    f32, // [0..1] 0 = open outdoor sky, 1 = tight enclosed room
	air_absorption_hz: f32, // atmospheric distance HF rolloff [3200..22000 Hz]
	distance:          f32,
}

// Atmospheric HF rolloff over distance in dry room air (~0.018 /m exponential).
audio_air_absorption_cutoff_hz :: proc(distance: f32) -> f32 {
	d := max(distance, f32(0.0))
	return clamp(f32(22000.0) * math.exp(-d * 0.018), f32(3200.0), f32(22000.0))
}

// Maps smoothed occlusion factor `[0..1]` into volume attenuation multiplier and cutoff frequency.
audio_compute_occlusion_gain_and_cutoff :: proc(occlusion_factor: f32, target_lpf_hz: f32 = 1400.0) -> (gain_mult: f32, cutoff_hz: f32) {
	occ := clamp(occlusion_factor, 0.0, 1.0)
	gain_mult = math.lerp(f32(1.0), f32(0.32), occ)
	min_hz := clamp(target_lpf_hz, 200.0, 12000.0)
	cutoff_hz = math.lerp(f32(20000.0), min_hz, occ)
	return gain_mult, cutoff_hz
}

// Combines occlusion, air diffraction, room enclosure early-reflection presence, and distance
// air absorption into final track gain multiplier and biquad LPF cutoff.
audio_compute_acoustics_gain_and_cutoff :: proc(
	occlusion_factor:   f32,
	diffraction_factor: f32,
	room_enclosure:     f32,
	air_absorption_hz:  f32,
	target_lpf_hz:      f32 = 1400.0,
) -> (gain_mult: f32, cutoff_hz: f32) {
	base_gain, occ_hz := audio_compute_occlusion_gain_and_cutoff(occlusion_factor, target_lpf_hz)
	enc := clamp(room_enclosure, 0.0, 1.0)
	diff := clamp(diffraction_factor, 0.0, 1.0)
	occ := clamp(occlusion_factor, 0.0, 1.0)
	// Enclosed rooms add subtle early-reflection body when sound reaches the listener;
	// diffracted air paths recover warmth without restoring full dry high-frequency sparkle.
	enclosure_boost := 1.0 + enc * 0.14 * (1.0 - occ * 0.65)
	gain_mult = base_gain * enclosure_boost

	eff_hz := occ > 0.02 ? occ_hz : f32(22000.0)
	if diff > 0.02 {
		// Bent air waves naturally soften high frequencies relative to direct LOS.
		diff_cap := math.lerp(f32(22000.0), max(target_lpf_hz * 2.6, 3600.0), diff)
		eff_hz = min(eff_hz, diff_cap)
	}
	if air_absorption_hz > 100.0 && air_absorption_hz < eff_hz {
		eff_hz = air_absorption_hz
	}
	// Very tight enclosed chambers slightly warm extreme air treble (>13 kHz).
	if enc > 0.35 {
		room_cap := math.lerp(f32(22000.0), f32(13500.0), (enc - 0.35) / 0.65)
		eff_hz = min(eff_hz, room_cap)
	}
	return gain_mult, clamp(eff_hz, f32(200.0), f32(22000.0))
}

// Evaluates 3-part physical acoustic propagation using the same WorldSDF & solid raycast
// geometry used by lighting and EQS:
//   1. Direct path + 5-sample WorldSDF solid thickness absorption
//   2. 6-way air diffraction / doorway bypass probes around obstacles
//   3. 6-axis cardinal WorldSDF + ray room enclosure probe around emitter
audio_evaluate_air_acoustics :: proc(
	listener_pos:          [3]f32,
	src_pos:               [3]f32,
	enable_occlusion:      bool = true,
	enable_air_absorption: bool = true,
	ray_fn:                Audio_Ray_Query_Proc = nil,
	sdf_fn:                Audio_SDF_Query_Proc = nil,
) -> Audio_Air_Acoustics {
	ray_q: Audio_Ray_Query_Proc = ray_fn
	if ray_q == nil do ray_q = engine.audio_occlusion_raycast
	sdf_q: Audio_SDF_Query_Proc = sdf_fn
	if sdf_q == nil do sdf_q = engine.world_sdf_query_distance

	delta := src_pos - listener_pos
	dist := linalg.length(delta)
	out := Audio_Air_Acoustics{
		air_absorption_hz = enable_air_absorption ? audio_air_absorption_cutoff_hz(dist) : f32(22000.0),
		distance          = dist,
	}
	if !enable_occlusion || dist <= 0.15 {
		return out
	}

	dir := delta / dist
	trace_dist := max(dist - 0.15, 0.05)

	// 1. Direct path check (physics raycast + WorldSDF interior solid thickness).
	ray_blocked := ray_q(listener_pos, dir, trace_dist)
	solid_samples := 0
	max_penetration := f32(0.0)
	SAMPLE_N :: 5
	for si in 1 ..= SAMPLE_N {
		t := f32(si) / f32(SAMPLE_N + 1)
		p := listener_pos + delta * t
		d := sdf_q(p)
		if d < 0.05 {
			solid_samples += 1
			pen := max(0.05 - d, f32(0.0))
			if pen > max_penetration do max_penetration = pen
		}
	}

	raw_occ: f32 = 0.0
	if ray_blocked || solid_samples > 0 {
		// Thin wall (1 sample or grazing ray hit) starts around 0.58; thick solid mass scales toward 1.0.
		thickness_frac := f32(solid_samples) / f32(SAMPLE_N)
		depth_boost := clamp(max_penetration * 0.45, f32(0.0), f32(0.30))
		raw_occ = clamp(0.55 + thickness_frac * 0.35 + depth_boost, f32(0.50), f32(1.0))
		if !ray_blocked && solid_samples > 0 {
			// SDF-only grazing occlusion (e.g. non-physics CSG/static mesh OBB)
			raw_occ = clamp(0.35 + thickness_frac * 0.50 + depth_boost, f32(0.30), f32(0.95))
		}
	}

	// 2. Air diffraction / doorway bypass probes when direct path is obstructed.
	best_diff := f32(0.0)
	if raw_occ > 0.05 {
		up_ref := abs(dir.y) < 0.92 ? [3]f32{0, 1, 0} : [3]f32{1, 0, 0}
		right := linalg.normalize0(linalg.cross(dir, up_ref))
		up := linalg.normalize0(linalg.cross(right, dir))
		mid := (listener_pos + src_pos) * 0.5
		r_near := clamp(dist * 0.22, f32(0.85), f32(2.2))
		r_far  := clamp(dist * 0.42, f32(1.80), f32(4.0))
		offsets := [6][3]f32{
			right * r_near,
			-right * r_near,
			up * r_near,
			right * r_far,
			-right * r_far,
			up * r_far,
		}
		for off in offsets {
			wp := mid + off
			// Waypoint must sit in open air (not embedded inside solid geometry).
			if sdf_q(wp) <= 0.12 do continue
			v1 := wp - listener_pos
			d1 := linalg.length(v1)
			v2 := src_pos - wp
			d2 := linalg.length(v2)
			if d1 <= 0.1 || d2 <= 0.1 do continue
			if ray_q(listener_pos, v1 / d1, max(d1 - 0.1, 0.05)) do continue
			if ray_q(wp, v2 / d2, max(d2 - 0.15, 0.05)) do continue
			detour := max((d1 + d2) / dist - 1.0, f32(0.0))
			diff := math.exp(-detour * 2.4)
			if diff > best_diff do best_diff = diff
		}
	}

	eff_occ := clamp(raw_occ * (1.0 - 0.65 * best_diff), f32(0.0), f32(1.0))

	// 3. Room enclosure / bounce density probe (6 cardinal axes around source using WorldSDF + rays).
	ENCLOSURE_PROBE_DIST :: f32(7.5)
	cardinals := [6][3]f32{
		{ 1,  0,  0},
		{-1,  0,  0},
		{ 0,  1,  0},
		{ 0, -1,  0},
		{ 0,  0,  1},
		{ 0,  0, -1},
	}
	enclosure_sum := f32(0.0)
	for cdir in cardinals {
		// Step along axis with SDF to estimate proximity to nearby wall/ceiling/floor cheaply.
		hit_dist := ENCLOSURE_PROBE_DIST
		if ray_q(src_pos + cdir * 0.18, cdir, ENCLOSURE_PROBE_DIST) {
			// Refine distance with 3 SDF steps along the cardinal ray.
			t := f32(0.4)
			for _ in 0 ..< 4 {
				d := sdf_q(src_pos + cdir * t)
				if d <= 0.15 {
					hit_dist = t
					break
				}
				t += max(d, f32(0.45))
				if t >= ENCLOSURE_PROBE_DIST do break
			}
			enclosure_sum += 1.0 - clamp(hit_dist / ENCLOSURE_PROBE_DIST, f32(0.0), f32(0.85))
		} else {
			// Check mid-range WorldSDF in case a non-physics wall encloses the room.
			d_mid := sdf_q(src_pos + cdir * (ENCLOSURE_PROBE_DIST * 0.45))
			if d_mid < 1.2 {
				enclosure_sum += clamp((1.2 - d_mid) / 1.2, f32(0.0), f32(0.65))
			}
		}
	}

	out.occlusion      = eff_occ
	out.diffraction    = best_diff
	out.room_enclosure = clamp(enclosure_sum / 6.0, f32(0.0), f32(1.0))
	return out
}

// Zero-allocation per-track cooked PCM callback executing on SDL3_mixer's audio thread.
// `userdata` is a heap-allocated `^Audio_Atomic_Biquad` whose address stays stable across pool growth.
_track_cooked_lpf_cb :: proc "c" (userdata: rawptr, track: ^mix.Track, spec: ^sdl.AudioSpec, pcm: ^c.float, samples: c.int) {
	_ = track
	if userdata == nil || pcm == nil || samples <= 0 do return
	lpf := cast(^Audio_Atomic_Biquad)userdata
	buf := ([^]f32)(pcm)[:int(samples)]
	if spec != nil && spec.freq > 0 {
		sync.atomic_store_explicit(&_audio_state.sample_rate_hz, u32(spec.freq), .Relaxed)
	}
	ch := spec != nil ? int(spec.channels) : 2
	audio_biquad_process(lpf, buf, ch)
}

@(private = "file")
_Audio_Occlusion_Job :: struct {
	src:       ^AudioSource,
	src_pos:   [3]f32,
	enable_oc: bool,
	enable_aa: bool,
	acoustics: Audio_Air_Acoustics,
}

@(private = "file")
_Audio_Occlusion_Ctx :: struct {
	jobs:         []_Audio_Occlusion_Job,
	listener_pos: [3]f32,
}

@(private = "file")
_occlusion_trace_worker :: proc(start, end: int, userdata: rawptr) {
	ctx := cast(^_Audio_Occlusion_Ctx)userdata
	for i := start; i < end; i += 1 {
		job := &ctx.jobs[i]
		job.acoustics = audio_evaluate_air_acoustics(
			ctx.listener_pos,
			job.src_pos,
			job.enable_oc,
			job.enable_aa,
		)
	}
}

// Traces ear-to-source occlusion, air diffraction, and WorldSDF room enclosure concurrently
// via `engine.job_parallel_for`, then smoothly damps parameters and publishes biquad LPF
// coefficients on the main thread.
audio_step_multicore_occlusion :: proc(w: ^engine.World, listener_pos: [3]f32, dt: f32) {
	if w == nil do return
	pool := audio_sources(w)
	if pool == nil do return

	sr := audio_mixer_sample_rate()
	jobs := make([dynamic]_Audio_Occlusion_Job, 0, 16, context.temp_allocator)
	it := engine.pool_iterator(pool)
	for src, _ in engine.pool_next(&it) {
		if !src.enabled || !engine.pool_valid(&w.transforms, engine.Handle(src.owner)) do continue
		if !_listener.ok || src.spatial_blend <= 0 || src.track == nil || !bool(mix.TrackPlaying(src.track)) {
			src.occlusion_factor = 0
			src.diffraction_factor = 0
			src.room_enclosure = 0
			src.effective_cutoff_hz = 22000.0
			src.last_distance = 0
			audio_biquad_publish_lowpass(src.lpf, false, 22000.0, sr)
			continue
		}
		sw := engine.transform_world(src.owner)
		dist := linalg.length(sw.position - _listener.pos)
		src.last_distance = dist
		if !src.enable_occlusion && !src.air_absorption {
			src.occlusion_factor = 0
			src.diffraction_factor = 0
			src.room_enclosure = 0
			hrtf_hz := spatial_hrtf_lowpass_hz(_listener.pos, _listener.rot, sw.position, src.spatial_blend)
			src.effective_cutoff_hz = hrtf_hz
			audio_biquad_publish_lowpass(src.lpf, hrtf_hz < 21500.0, hrtf_hz, sr)
			continue
		}
		append(&jobs, _Audio_Occlusion_Job{
			src       = src,
			src_pos   = sw.position,
			enable_oc = src.enable_occlusion,
			enable_aa = src.air_absorption,
		})
	}

	if len(jobs) == 0 do return

	ctx := _Audio_Occlusion_Ctx{
		jobs         = jobs[:],
		listener_pos = listener_pos,
	}
	engine.job_parallel_for(len(jobs), 4, _occlusion_trace_worker, &ctx)

	alpha := clamp(1.0 - math.exp(-max(dt, 0.0) * 10.0), f32(0.0), f32(1.0))
	alpha_room := clamp(1.0 - math.exp(-max(dt, 0.0) * 4.0), f32(0.0), f32(1.0))
	for j in jobs {
		a := j.acoustics
		j.src.occlusion_factor   += (a.occlusion - j.src.occlusion_factor) * alpha
		j.src.diffraction_factor += (a.diffraction - j.src.diffraction_factor) * alpha
		j.src.room_enclosure     += (a.room_enclosure - j.src.room_enclosure) * alpha_room
		j.src.last_distance       = a.distance
		_, ac_hz := audio_compute_acoustics_gain_and_cutoff(
			j.src.occlusion_factor,
			j.src.diffraction_factor,
			j.src.room_enclosure,
			a.air_absorption_hz,
			j.src.occlusion_lowpass_hz,
		)
		hrtf_hz := spatial_hrtf_lowpass_hz(_listener.pos, _listener.rot, j.src_pos, j.src.spatial_blend)
		cutoff := min(ac_hz, hrtf_hz)
		j.src.effective_cutoff_hz = cutoff
		audio_biquad_publish_lowpass(j.src.lpf, cutoff < 21500.0, cutoff, sr)
	}
}
