package engine

// =============================================================================
// Dynamic Time-Sliced Cubemap Reflection Probes & Rayless GI (`reflection_probes.odin`)
// =============================================================================
// 3-Tier Hybrid Placement Architecture inside a 64-slot 2048x2048 HDR GPU LRU atlas
// (up to 32 active shader slots per frame):
//   - Tier 1 (Manual): User-placed `ReflectionProbe` components (highest priority,
//     draggable box projection bounds, hero rooms / mirrors / puddles).
//   - Tier 2 (Async EQS Auto): World-snapped 3D cells near the predictive camera
//     anchor refined via async `Air3D_Grid` + `Wall_Clearance_3D` EQS worker queries to
//     sit cleanly in open air (and stay dormant inside solid CSG walls), with
//     automatically estimated parallax box extents.
//   - Tier 3 (Fixed Grid Fallback): Immediate world-snapped probes for unbaked
//     or far terrain where `NavVolume3D` has not streamed yet (automatically
//     promoted to Tier 2 EQS once 3D nav chunks stream in).
//
// Caching, Distance Scaling, Prediction & Void Control:
//   - 64-slot LRU VRAM atlas keeps off-area rooms resident instead of erasing them.
//   - Predictive look-ahead + smoothed velocity lead shifts the active window
//     forward with Schmitt-trigger cell hysteresis to prevent oscillation.
//   - Forza Horizon distance scaling throttles update cadence by distance/frustum.
//   - Void_Environment_Mode defaults to Void_Black with Procedural_Sky & Skybox_HDRI hooks.

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:slice"
import gfx "gfx"
import hot "haati:engine/hot_api"

GI_Probe_Quality_Preset :: enum u8 {
	Low    = 0,
	Medium = 1,
	High   = 2,
	Custom = 3,
}

Void_Environment_Mode :: enum u8 {
	Void_Black     = 0,
	Auto_From_Sun  = 1,
	Procedural_Sky = 2,
	Solid_Color    = 3,
	Skybox_HDRI    = 4,
}

// Optional callback hook for a future HDRI / Skybox system to provide per-face
// linear RGB background colors when `void_mode == .Skybox_HDRI`.
skybox_void_clear_hook: proc(face: int, skybox_path: string) -> (color: [4]f32, ok: bool)

GI_Probe_Settings :: struct {
	enabled:                    bool                    `decor:header("Dynamic Cubemap Probes") decor:tooltip(desc="Enable real-time time-sliced reflection probes and diffuse GI light bounce.")`,
	quality_preset:             GI_Probe_Quality_Preset `decor:tooltip(desc="Scales active probe budget, grid spacing, and faces captured per frame (select Custom to override sliders below).")`,
	faces_per_frame:            int                     `decor:header("Performance & Streaming Budget") decor:range(1, 6) decor:tooltip(desc="Cubemap faces rendered per frame when probes are dirty (Custom preset; Low=1, Medium=2, High=4).")`,
	max_active_probes:          int                     `decor:range(1, 32) decor:tooltip(desc="Maximum active probes pushed to shaders out of 64 VRAM-resident LRU slots (Custom preset; Low=14, Medium=24, High=32).")`,
	grid_spacing_m:             f32                     `decor:range(6.0, 64.0) decor:tooltip(desc="World-snapped spacing in meters for automatic probes (Custom preset; Low=24m, Medium=20m, High=16m).")`,
	auto_eqs_probes:            bool                    `decor:header("3-Tier Hybrid Placement") decor:tooltip(desc="Use async 3D EQS Air3D queries when NavVolume3D is present to place probes in open room air and reject solid interiors.")`,
	fixed_grid_fallback:        bool                    `decor:tooltip(desc="Fall back to a world-snapped fixed probe grid in open areas where NavVolume3D has not baked yet.")`,
	near_update_dist_m:         f32                     `decor:header("Distance Scaling & Prediction (Forza Horizon)") decor:range(10.0, 150.0) decor:tooltip(desc="Probes within this distance update at full per-frame cadence.")`,
	mid_update_dist_m:          f32                     `decor:range(30.0, 300.0) decor:tooltip(desc="Probes within this ring throttle updates to once every 6 steps.")`,
	far_update_dist_m:          f32                     `decor:range(80.0, 600.0) decor:tooltip(desc="Far ring probes throttle updates to once every 24 steps (beyond this: 48 steps).")`,
	predictive_lookahead:       bool                    `decor:tooltip(desc="Bias probe placement ahead along smoothed camera forward and velocity vectors with hysteresis anti-thrash.")`,
	lookahead_forward_bias:     f32                     `decor:range(0.0, 0.75) decor:tooltip(desc="Fraction of probe grid reach shifted forward along the camera view direction.")`,
	velocity_lead_sec:          f32                     `decor:range(0.0, 2.5) decor:tooltip(desc="Seconds of camera velocity lead added to the predictive probe anchor.")`,
	void_mode:                  Void_Environment_Mode   `decor:header("Environment & Void") decor:tooltip(desc="Controls empty void background captured into cubemap probe faces (Auto_From_Sun by default: sunlit exteriors reflect sky, dark sunless rooms stay pitch black).")`,
	void_solid_color:           [4]f32                  `decor:color() decor:tooltip(desc="Void background color when Void Mode is Solid_Color.")`,
	skybox_hdri_path:           string                  `decor:tooltip(desc="Asset path reserved for a future HDRI skybox when Void Mode is Skybox_HDRI.")`,
	spec_intensity:             f32                     `decor:range(0.0, 3.0) decor:tooltip(desc="Specular reflection bounce multiplier sampled by Lit & PBR shaders.")`,
	diffuse_gi_intensity:       f32                     `decor:range(0.0, 3.0) decor:tooltip(desc="Indirect diffuse multi-bounce GI irradiance multiplier sampled by Lit & PBR shaders.")`,
	sky_top_color:              [4]f32                  `decor:color() decor:tooltip(desc="Sky zenith color used by Procedural_Sky and Auto_From_Sun modes.")`,
	sky_horizon_color:          [4]f32                  `decor:color() decor:tooltip(desc="Sky horizon color used by Procedural_Sky and Auto_From_Sun modes.")`,
	sky_ground_color:           [4]f32                  `decor:color() decor:tooltip(desc="Sky nadir/ground bounce color used by Procedural_Sky and Auto_From_Sun modes.")`,
}

@(project_settings={name="Global Illumination & Probes"})
gi_probe_settings := GI_Probe_Settings{
	enabled                    = true,
	quality_preset             = .Medium,
	faces_per_frame            = 2,
	max_active_probes          = 24,
	grid_spacing_m             = 20.0,
	auto_eqs_probes            = true,
	fixed_grid_fallback        = true,
	near_update_dist_m         = 45.0,
	mid_update_dist_m          = 120.0,
	far_update_dist_m          = 300.0,
	predictive_lookahead       = true,
	lookahead_forward_bias     = 0.40,
	velocity_lead_sec          = 0.75,
	void_mode                  = .Auto_From_Sun,
	void_solid_color           = {0.08, 0.09, 0.11, 1.0},
	skybox_hdri_path           = "",
	spec_intensity             = 1.0,
	diffuse_gi_intensity       = 0.65,
	sky_top_color              = {0.58, 0.72, 0.92, 1.0},
	sky_horizon_color          = {0.38, 0.42, 0.48, 1.0},
	sky_ground_color           = {0.04, 0.04, 0.05, 1.0},
}

gi_probe_effective_limits :: proc(s: GI_Probe_Settings) -> (faces_per_frame, max_probes: int, spacing: f32) {
	switch s.quality_preset {
	case .Low:
		return 1, 14, 24.0
	case .Medium:
		return 2, 24, 20.0
	case .High:
		return 4, 32, 16.0
	case .Custom:
		return clamp(s.faces_per_frame, 1, 6), clamp(s.max_active_probes, 1, gfx.PROBE_UBO_MAX), clamp(s.grid_spacing_m, 6.0, 64.0)
	}
	return 2, 24, 20.0
}

Reflection_Probe_Tier :: enum u8 {
	None       = 0,
	Manual     = 1,
	EQS_Auto   = 2,
	Fixed_Grid = 3,
}

Reflection_Probe_Slot_State :: struct {
	active:             bool,
	in_active_set:      bool,
	tier:               Reflection_Probe_Tier,
	owner_entity:       Transform_Handle,
	cell_key:           [3]i32,
	pos:                [3]f32,
	radius:             f32,
	box_min:            [3]f32,
	box_max:            [3]f32,
	box_projection:     bool,
	intensity:          f32,
	diffuse_boost:      f32,
	priority:           i32,
	update_mode:        Reflection_Probe_Update_Mode,
	near_clip:          f32,
	far_clip:           f32,
	valid:              bool,
	dirty:              bool,
	valid_fade:         f32,
	accum_passes:       u8,
	captured_mask:      u8,
	next_face:          int,
	last_capture_frame: u64,
	last_used_frame:    u64,
}

Reflection_Probe_Debug_Info :: struct {
	slot:           int,
	tier:           Reflection_Probe_Tier,
	owner_entity:   Transform_Handle,
	pos:            [3]f32,
	radius:         f32,
	box_min:        [3]f32,
	box_max:        [3]f32,
	box_projection: bool,
	intensity:      f32,
	valid:          bool,
	dirty:          bool,
	in_active_set:  bool,
	faces_captured: int,
}

@(private = "file")
_Probe_Cell_State :: enum u8 {
	Uninitialized = 0,
	Pending_EQS   = 1,
	EQS_Placed    = 2,
	Grid_Fallback = 3,
	Dormant_Solid = 4,
}

@(private = "file")
_Probe_Cell_Record :: struct {
	state:      _Probe_Cell_State,
	pos:        [3]f32,
	box_min:    [3]f32,
	box_max:    [3]f32,
	eqs_pending: bool,
}

@(private = "file")
_Probe_EQS_Req :: struct {
	in_use:     bool,
	generation: u64,
	cell_key:   [3]i32,
	center:     [3]f32,
	spacing:    f32,
}

@(private = "file")
_Probe_Desired :: struct {
	tier:           Reflection_Probe_Tier,
	owner_entity:   Transform_Handle,
	cell_key:       [3]i32,
	pos:            [3]f32,
	radius:         f32,
	box_min:        [3]f32,
	box_max:        [3]f32,
	box_projection: bool,
	intensity:      f32,
	diffuse_boost:  f32,
	priority:       i32,
	update_mode:    Reflection_Probe_Update_Mode,
	near_clip:      f32,
	far_clip:       f32,
}

@(private = "file")
MAX_PROBE_EQS_INFLIGHT :: 2

@(private = "file")
_probe_mgr: struct {
	generation:         u64,
	last_step_frame:    u64,
	step_counter:       u64,
	last_light_hash:    u64,
	has_light_hash:     bool,
	last_spacing:       f32,
	eqs_in_flight:      int,
	eqs_reqs:           [8]_Probe_EQS_Req,
	has_prev_cam:       bool,
	prev_cam_pos:       [3]f32,
	smooth_vel:         [3]f32,
	smooth_fwd:         [3]f32,
	last_predicted_pos: [3]f32,
	anchor_cell:        [3]i32,
	has_anchor_cell:    bool,
	slots:              [gfx.PROBE_RESIDENT_SLOTS]Reflection_Probe_Slot_State,
	cells:              map[[3]i32]_Probe_Cell_Record,
} = {
	generation = 1,
	smooth_fwd = {0, 0, -1},
}

@(private)
_srgb_to_linear_rgb :: #force_inline proc(c: [4]f32) -> [3]f32 {
	return srgb_to_linear_rgb(c.rgb)
}

@(private = "file")
_probe_cell_center :: #force_inline proc(key: [3]i32, spacing: f32) -> [3]f32 {
	y := key.y == 0 ? f32(1.8) : f32(key.y) * spacing
	return {f32(key.x) * spacing, y, f32(key.z) * spacing}
}

@(private = "file")
_probe_point_inside_aabb :: #force_inline proc(p, bmin, bmax: [3]f32) -> bool {
	return p.x >= bmin.x && p.x <= bmax.x &&
	       p.y >= bmin.y && p.y <= bmax.y &&
	       p.z >= bmin.z && p.z <= bmax.z
}

@(private = "file")
_probe_aabb_overlaps :: #force_inline proc(amin, amax, bmin, bmax: [3]f32) -> bool {
	return amin.x <= bmax.x && amax.x >= bmin.x &&
	       amin.y <= bmax.y && amax.y >= bmin.y &&
	       amin.z <= bmax.z && amax.z >= bmin.z
}

@(private = "file")
_probe_estimate_room_box :: proc(pos: [3]f32, spacing: f32) -> (box_min, box_max: [3]f32) {
	max_ext := clamp(spacing * 1.15, 6.0, 48.0)
	axes := [6][3]f32{
		{ 1,  0,  0},
		{-1,  0,  0},
		{ 0,  1,  0},
		{ 0, -1,  0},
		{ 0,  0,  1},
		{ 0,  0, -1},
	}
	dists := [6]f32{max_ext, max_ext, max_ext * 0.65, max_ext * 0.65, max_ext, max_ext}
	has_nav3d := nav3d_has_chunk_near_point(pos, max_ext)

	for dir, ai in axes {
		limit := dists[ai]
		best := limit
		if hit, hdist, has_phys := _probe_raycast_safe(pos, dir, limit); has_phys && hit {
			best = min(best, hdist + 0.15)
		} else if has_nav3d {
			d := f32(0.5)
			for d <= limit {
				if !nav3d_is_point_free(pos + dir * d) {
					best = min(best, d + 0.35)
					break
				}
				d += 0.5
			}
		}
		dists[ai] = max(best, 1.5)
	}
	box_min = {pos.x - dists[1], pos.y - dists[3], pos.z - dists[5]}
	box_max = {pos.x + dists[0], pos.y + dists[2], pos.z + dists[4]}
	return box_min, box_max
}

@(private = "file")
_probe_raycast_safe :: proc(origin, dir: [3]f32, max_dist: f32) -> (hit: bool, dist: f32, has_bridge: bool) {
	return _eqs_raycast_worker_safe(origin, dir, max_dist, true)
}

@(private = "file")
_probe_eqs_on_complete :: proc(res: ^hot.Hot_EQS_Result, user_data: rawptr) {
	req := cast(^_Probe_EQS_Req)user_data
	if req == nil do return
	defer {
		req.in_use = false
		if _probe_mgr.eqs_in_flight > 0 {
			_probe_mgr.eqs_in_flight -= 1
		}
	}
	if req.generation != _probe_mgr.generation do return
	if _probe_mgr.cells == nil {
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		_probe_mgr.cells = make(map[[3]i32]_Probe_Cell_Record, 64)
		context.allocator = prev_a
	}

	if res != nil && res.status == .Success && res.count > 0 {
		bmin, bmax := _probe_estimate_room_box(res.best_pos, req.spacing)
		_probe_mgr.cells[req.cell_key] = _Probe_Cell_Record{
			state       = .EQS_Placed,
			pos         = res.best_pos,
			box_min     = bmin,
			box_max     = bmax,
			eqs_pending = false,
		}
		// Mark matching slot dirty if it had a placeholder Grid position before EQS completed.
		for &slot in _probe_mgr.slots {
			if slot.active && (slot.tier == .EQS_Auto || slot.tier == .Fixed_Grid) && slot.cell_key == req.cell_key {
				if linalg.length2(slot.pos - res.best_pos) > 0.25 * 0.25 {
					slot.valid = false
					slot.dirty = true
					slot.captured_mask = 0
					slot.next_face = 0
				}
			}
		}
		return
	}

	// Zero open-air candidates inside a cell covered by NavVolume3D -> buried inside solid CSG/world geometry!
	if nav3d_has_chunk_near_point(req.center, req.spacing * 0.5) {
		_probe_mgr.cells[req.cell_key] = _Probe_Cell_Record{
			state       = .Dormant_Solid,
			pos         = req.center,
			eqs_pending = false,
		}
		return
	}

	if gi_probe_settings.fixed_grid_fallback {
		bmin, bmax := _probe_estimate_room_box(req.center, req.spacing)
		_probe_mgr.cells[req.cell_key] = _Probe_Cell_Record{
			state       = .Grid_Fallback,
			pos         = req.center,
			box_min     = bmin,
			box_max     = bmax,
			eqs_pending = false,
		}
	} else {
		_probe_mgr.cells[req.cell_key] = _Probe_Cell_Record{
			state       = .Dormant_Solid,
			pos         = req.center,
			eqs_pending = false,
		}
	}
}

@(private = "file")
_probe_submit_eqs_for_cell :: proc(key: [3]i32, center: [3]f32, spacing: f32) -> bool {
	if _probe_mgr.eqs_in_flight >= MAX_PROBE_EQS_INFLIGHT do return false
	slot_idx := -1
	for i in 0 ..< len(_probe_mgr.eqs_reqs) {
		if !_probe_mgr.eqs_reqs[i].in_use {
			slot_idx = i
			break
		}
	}
	if slot_idx < 0 do return false

	if _probe_mgr.generation == 0 do _probe_mgr.generation = 1
	req := &_probe_mgr.eqs_reqs[slot_idx]
	req^ = _Probe_EQS_Req{
		in_use     = true,
		generation = _probe_mgr.generation,
		cell_key   = key,
		center     = center,
		spacing    = spacing,
	}

	r := clamp(spacing * 0.45, 2.0, 6.0)
	step := max(spacing * 0.22, 1.25)
	vspan := max(spacing * 0.30, 2.0)

	desc := hot.Hot_EQS_Query_Desc{
		generator     = .Air3D_Grid,
		run_mode      = .Single_Best,
		origin        = center,
		target_pos    = center,
		radius        = r,
		step_size     = step,
		vertical_span = vspan,
		vertical_step = 1.5,
		scorer_count  = 2,
	}
	desc.scorers[0] = {kind = .Wall_Clearance_3D, weight = 1.0}
	// `invert = false` favors points CLOSER to cell center (`invert = true` favors distant kiting points).
	desc.scorers[1] = {kind = .Distance_To_Target, weight = 0.2, invert = false}

	qid := eqs_submit_query(desc, _probe_eqs_on_complete, req)
	if qid == 0 {
		req.in_use = false
		return false
	}
	_probe_mgr.eqs_in_flight += 1
	return true
}

@(private = "file")
_probe_hash_scene_lights :: proc() -> (hash_val: u64, light_count: int, has_dir_sun: bool, has_shadow_caster: bool) {
	w := ctx_world()
	if w == nil do return 0, 0, false, false
	ls, amb := scene_collect_lights_cached()
	n := len(ls)
	mode := render_effective_scene_lighting_mode()
	h := u64(14695981039346656037)
	mix_u32 :: #force_inline proc(acc: ^u64, v: u32) {
		acc^ = (acc^ ~ u64(v)) * 1099511628211
	}
	mix_f32 :: #force_inline proc(acc: ^u64, f: f32) {
		// Quantize slightly so sub-millimeter float jitter does not constantly invalidate probes.
		q := i32(math.round(f * 256.0))
		mix_u32(acc, u32(q))
	}
	mix_u32(&h, u32(mode))
	mix_u32(&h, u32(n))
	mix_f32(&h, amb)
	mix_u32(&h, u32(gi_probe_settings.void_mode))
	mix_f32(&h, gi_probe_settings.void_solid_color.x)
	mix_f32(&h, gi_probe_settings.void_solid_color.y)
	mix_f32(&h, gi_probe_settings.void_solid_color.z)
	mix_f32(&h, gi_probe_settings.sky_top_color.x)
	mix_f32(&h, gi_probe_settings.sky_top_color.y)
	mix_f32(&h, gi_probe_settings.sky_top_color.z)
	mix_f32(&h, gi_probe_settings.sky_horizon_color.x)
	mix_f32(&h, gi_probe_settings.sky_horizon_color.y)
	mix_f32(&h, gi_probe_settings.sky_horizon_color.z)
	mix_f32(&h, gi_probe_settings.sky_ground_color.x)
	mix_f32(&h, gi_probe_settings.sky_ground_color.y)
	mix_f32(&h, gi_probe_settings.sky_ground_color.z)
	for i in 0 ..< n {
		l := ls[i]
		if l.cast_shadows && l.intensity > 1e-4 && l.shadow_strength > 1e-4 {
			has_shadow_caster = true
		}
		if l.kind == .Directional && l.intensity > 1e-4 {
			has_dir_sun = true
		}
		mix_u32(&h, u32(l.kind))
		mix_f32(&h, l.position.x); mix_f32(&h, l.position.y); mix_f32(&h, l.position.z)
		mix_f32(&h, l.direction.x); mix_f32(&h, l.direction.y); mix_f32(&h, l.direction.z)
		mix_f32(&h, l.color.x); mix_f32(&h, l.color.y); mix_f32(&h, l.color.z)
		mix_f32(&h, l.intensity)
		mix_f32(&h, l.range)
		mix_f32(&h, l.inner_cos); mix_f32(&h, l.outer_cos)
		mix_u32(&h, l.cast_shadows ? 1 : 0)
		mix_f32(&h, l.shadow_strength)
	}
	return h, n, has_dir_sun, has_shadow_caster
}

// Wakes only reflection probes overlapping `pos` within `radius` (used for dynamic flares/lights)
// and resets temporal accumulation so sharp highlights update immediately.
reflection_probes_notify_dynamic_emitter :: proc(pos: [3]f32, radius: f32) {
	if radius <= 0.05 do return
	for &sl in _probe_mgr.slots {
		if !sl.active || sl.update_mode == .Manual do continue
		reach := radius + sl.radius
		if linalg.length2(sl.pos - pos) <= reach * reach {
			sl.dirty = true
			sl.captured_mask = 0
			sl.accum_passes = 0
		}
	}
}

reflection_probes_resolve_void_clear_color :: proc(face: int, has_directional_sun: bool) -> [4]f32 {
	s := &gi_probe_settings
	switch s.void_mode {
	case .Void_Black:
		return {0, 0, 0, 1}
	case .Solid_Color:
		lin := _srgb_to_linear_rgb(s.void_solid_color)
		return {lin.x, lin.y, lin.z, 1}
	case .Auto_From_Sun:
		if !has_directional_sun {
			return {0, 0, 0, 1}
		}
		fallthrough
	case .Procedural_Sky:
		col := s.sky_horizon_color
		if face == 2 {
			col = s.sky_top_color
		} else if face == 3 {
			col = s.sky_ground_color
		}
		lin := _srgb_to_linear_rgb(col)
		return {lin.x, lin.y, lin.z, 1}
	case .Skybox_HDRI:
		if skybox_void_clear_hook != nil {
			if hook_col, ok := skybox_void_clear_hook(face, s.skybox_hdri_path); ok {
				return hook_col
			}
		}
		return {0, 0, 0, 1}
	}
	return {0, 0, 0, 1}
}

reflection_probes_update_interval :: proc(dist: f32, behind_camera: bool) -> u64 {
	s := &gi_probe_settings
	near_d := max(s.near_update_dist_m, 1.0)
	mid_d  := max(s.mid_update_dist_m, near_d + 1.0)
	far_d  := max(s.far_update_dist_m, mid_d + 1.0)

	base := u64(1)
	if dist <= near_d {
		base = 1
	} else if dist <= mid_d {
		base = 6
	} else if dist <= far_d {
		base = 24
	} else {
		base = 48
	}
	if behind_camera {
		return base * 3
	}
	return base
}

reflection_probes_predicted_anchor :: proc() -> (cam_pos, predicted_pos: [3]f32, valid: bool) {
	return _probe_mgr.prev_cam_pos, _probe_mgr.last_predicted_pos, _probe_mgr.has_prev_cam
}

@(private = "file")
_probe_compute_predicted_anchor :: proc(cam_pos, cam_forward: [3]f32, dt, spacing: f32) -> (predicted_pos: [3]f32, anchor_cell: [3]i32) {
	fwd := linalg.length(cam_forward) > 1e-4 ? linalg.normalize0(cam_forward) : [3]f32{0, 0, -1}
	eff_dt := clamp(dt > 0 ? dt : f32(1.0 / 60.0), f32(1.0 / 240.0), f32(0.1))

	if !_probe_mgr.has_prev_cam {
		_probe_mgr.has_prev_cam = true
		_probe_mgr.prev_cam_pos = cam_pos
		_probe_mgr.smooth_vel = {}
		_probe_mgr.smooth_fwd = fwd
	} else {
		delta := cam_pos - _probe_mgr.prev_cam_pos
		jump_dist := linalg.length(delta)
		_probe_mgr.prev_cam_pos = cam_pos
		if jump_dist > spacing * 4.0 {
			_probe_mgr.smooth_vel = {}
			_probe_mgr.smooth_fwd = fwd
			_probe_mgr.has_anchor_cell = false
		} else {
			alpha := clamp(1.0 - math.exp(-eff_dt * 5.0), f32(0.01), f32(1.0))
			inst_vel := delta / eff_dt
			_probe_mgr.smooth_vel = _probe_mgr.smooth_vel + (inst_vel - _probe_mgr.smooth_vel) * alpha
			blended_fwd := _probe_mgr.smooth_fwd + (fwd - _probe_mgr.smooth_fwd) * alpha
			if linalg.length(blended_fwd) > 1e-4 {
				_probe_mgr.smooth_fwd = linalg.normalize0(blended_fwd)
			} else {
				_probe_mgr.smooth_fwd = fwd
			}
		}
	}

	if gi_probe_settings.predictive_lookahead {
		grid_reach := spacing * 2.0
		fwd_shift := _probe_mgr.smooth_fwd * (grid_reach * clamp(gi_probe_settings.lookahead_forward_bias, 0.0, 0.75))
		fwd_shift.y *= 0.35
		speed := linalg.length(_probe_mgr.smooth_vel)
		vel_shift := [3]f32{}
		if speed > 0.05 {
			vel_shift = _probe_mgr.smooth_vel * clamp(gi_probe_settings.velocity_lead_sec, 0.0, 2.5)
			max_vel_lead := grid_reach * 0.55
			if vlen := linalg.length(vel_shift); vlen > max_vel_lead && vlen > 1e-5 {
				vel_shift = (vel_shift / vlen) * max_vel_lead
			}
		}
		predicted_pos = cam_pos + fwd_shift + vel_shift
	} else {
		predicted_pos = cam_pos
	}
	_probe_mgr.last_predicted_pos = predicted_pos

	fx := predicted_pos.x / spacing
	fy := predicted_pos.y > spacing * 0.75 ? (predicted_pos.y / spacing) : f32(0)
	fz := predicted_pos.z / spacing
	if !_probe_mgr.has_anchor_cell {
		_probe_mgr.anchor_cell = {i32(math.round(fx)), i32(math.round(fy)), i32(math.round(fz))}
		_probe_mgr.has_anchor_cell = true
	} else {
		// Schmitt-trigger cell hysteresis: avoid edge oscillation until >= 0.65 cells crossed.
		if abs(fx - f32(_probe_mgr.anchor_cell.x)) >= 0.65 {
			_probe_mgr.anchor_cell.x = i32(math.round(fx))
		}
		if fy == 0 {
			_probe_mgr.anchor_cell.y = 0
		} else if abs(fy - f32(_probe_mgr.anchor_cell.y)) >= 0.65 {
			_probe_mgr.anchor_cell.y = i32(math.round(fy))
		}
		if abs(fz - f32(_probe_mgr.anchor_cell.z)) >= 0.65 {
			_probe_mgr.anchor_cell.z = i32(math.round(fz))
		}
	}
	return predicted_pos, _probe_mgr.anchor_cell
}

// Marks all active slots (and optionally clears cached auto/EQS cell placements) dirty.
reflection_probes_mark_all_dirty :: proc() {
	for &slot in _probe_mgr.slots {
		if slot.active {
			slot.dirty = true
			slot.captured_mask = 0
			slot.next_face = 0
		}
	}
}

reflection_probes_refresh_auto :: proc() {
	// Bump generation ONLY — do NOT clear `eqs_reqs[i].in_use` here; active background workers still
	// hold `&eqs_reqs[i]` and `_probe_eqs_on_complete` drops stale generations and releases `in_use` safely.
	_probe_mgr.generation += 1
	if _probe_mgr.cells != nil {
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		clear(&_probe_mgr.cells)
		context.allocator = prev_a
	}
	for &slot in _probe_mgr.slots {
		if slot.active && (slot.tier == .EQS_Auto || slot.tier == .Fixed_Grid) {
			slot.valid = false
			slot.dirty = true
			slot.captured_mask = 0
			slot.next_face = 0
		}
	}
}

reflection_probes_reset :: proc() {
	// Bump generation ONLY so in-flight EQS workers retire their own `eqs_reqs[i]` slots without races.
	_probe_mgr.generation += 1
	if _probe_mgr.cells != nil {
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		delete(_probe_mgr.cells)
		_probe_mgr.cells = nil
		context.allocator = prev_a
	}
	_probe_mgr.slots = {}
	_probe_mgr.last_step_frame = 0
	_probe_mgr.step_counter = 0
	_probe_mgr.last_light_hash = 0
	_probe_mgr.has_light_hash = false
	_probe_mgr.last_spacing = 0
	_probe_mgr.has_prev_cam = false
	_probe_mgr.prev_cam_pos = {}
	_probe_mgr.smooth_vel = {}
	_probe_mgr.smooth_fwd = {0, 0, -1}
	_probe_mgr.last_predicted_pos = {}
	_probe_mgr.anchor_cell = {}
	_probe_mgr.has_anchor_cell = false
	gfx.set_reflection_probes(nil)
	gfx.shadow_invalidate_atlas()
}

// Invalidates reflection probes and cached EQS auto-probe cells overlapping [bounds_min, bounds_max]
// whenever static/CSG geometry changes or blasts occur.
reflection_probes_notify_geometry_changed :: proc(bounds_min, bounds_max: [3]f32) {
	pad := [3]f32{2.0, 2.0, 2.0}
	emin := bounds_min - pad
	emax := bounds_max + pad

	if _probe_mgr.cells != nil && len(_probe_mgr.cells) > 0 {
		stale := make([dynamic][3]i32, 0, 8, context.temp_allocator)
		for k, rec in _probe_mgr.cells {
			if _probe_point_inside_aabb(rec.pos, emin - 4.0, emax + 4.0) ||
			   _probe_aabb_overlaps(rec.box_min, rec.box_max, emin, emax) {
				append(&stale, k)
			}
		}
		if len(stale) > 0 {
			prev_a := context.allocator
			context.allocator = runtime.default_allocator()
			for k in stale {
				delete_key(&_probe_mgr.cells, k)
			}
			context.allocator = prev_a
		}
	}

	for &slot in _probe_mgr.slots {
		if !slot.active do continue
		if slot.tier == .Manual && slot.update_mode == .Manual do continue
		smin := linalg.min(slot.box_min, slot.pos - [3]f32{slot.radius, slot.radius, slot.radius})
		smax := linalg.max(slot.box_max, slot.pos + [3]f32{slot.radius, slot.radius, slot.radius})
		if _probe_aabb_overlaps(smin, smax, emin, emax) {
			slot.dirty = true
			slot.captured_mask = 0
			slot.next_face = 0
		}
	}
}

@(private = "file")
_probe_schedule_slots :: proc(w: ^World, cam_pos, predicted_pos: [3]f32, anchor_cell: [3]i32, continuous_shift := false) {
	if !gi_probe_settings.enabled {
		_probe_mgr.slots = {}
		return
	}

	_, max_probes, spacing := gi_probe_effective_limits(gi_probe_settings)
	if abs(_probe_mgr.last_spacing - spacing) > 0.01 && _probe_mgr.last_spacing > 0 {
		reflection_probes_refresh_auto()
	}
	_probe_mgr.last_spacing = spacing

	if _probe_mgr.cells == nil {
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		_probe_mgr.cells = make(map[[3]i32]_Probe_Cell_Record, 64)
		context.allocator = prev_a
	}

	desired := make([dynamic]_Probe_Desired, 0, gfx.PROBE_UBO_MAX, context.temp_allocator)

	// -------------------------------------------------------------------------
	// TIER 1: Manual `ReflectionProbe` components (priority desc, distance asc)
	// -------------------------------------------------------------------------
	_Manual_Cand :: struct {
		owner:  Transform_Handle,
		pos:    [3]f32,
		comp:   ^ReflectionProbe,
		dist2:  f32,
	}
	manuals := make([dynamic]_Manual_Cand, 0, 16, context.temp_allocator)
	if w != nil {
		it := pool_iterator(reflection_probes(w))
		for pr, _ in pool_next(&it) {
			if !pr.enabled do continue
			if !transform_active_in_hierarchy(pr.owner) do continue
			pos := transform_world_position(Transform_Handle(pr.owner))
			d := pos - cam_pos
			append(&manuals, _Manual_Cand{
				owner = Transform_Handle(pr.owner),
				pos   = pos,
				comp  = pr,
				dist2 = linalg.dot(d, d),
			})
		}
		slice.sort_by(manuals[:], proc(a, b: _Manual_Cand) -> bool {
			if a.comp.priority != b.comp.priority do return a.comp.priority > b.comp.priority
			return a.dist2 < b.dist2
		})
	}

	for mc in manuals {
		if len(desired) >= max_probes do break
		ext := [3]f32{max(mc.comp.box_extents.x, 0.5), max(mc.comp.box_extents.y, 0.5), max(mc.comp.box_extents.z, 0.5)}
		append(&desired, _Probe_Desired{
			tier           = .Manual,
			owner_entity   = mc.owner,
			pos            = mc.pos,
			radius         = max(mc.comp.influence_radius, 0.5),
			box_min        = mc.pos - ext,
			box_max        = mc.pos + ext,
			box_projection = mc.comp.box_projection,
			intensity      = max(mc.comp.intensity, 0.0),
			diffuse_boost  = max(mc.comp.diffuse_gi_boost, 0.0),
			priority       = mc.comp.priority,
			update_mode    = mc.comp.update_mode,
			near_clip      = clamp(mc.comp.near_clip, 0.05, 2.0),
			far_clip       = clamp(mc.comp.far_clip, 5.0, 350.0),
		})
	}

	// -------------------------------------------------------------------------
	// TIER 2 & 3: Predictive 5x5 Auto EQS Probes + Fixed Grid Fallback
	// -------------------------------------------------------------------------
	if len(desired) < max_probes && (gi_probe_settings.auto_eqs_probes || gi_probe_settings.fixed_grid_fallback) {
		cx := anchor_cell.x
		cy := anchor_cell.y
		cz := anchor_cell.z

		_Cell_Cand :: struct {
			key:    [3]i32,
			center: [3]f32,
			dist2:  f32,
		}
		cell_cands := make([dynamic]_Cell_Cand, 0, 75, context.temp_allocator)
		dy_min := cy == 0 ? i32(0) : i32(-1)
		dy_max := cy == 0 ? i32(0) : i32(1)
		for dy in dy_min ..= dy_max {
			for dz in i32(-2) ..= i32(2) {
				for dx in i32(-2) ..= i32(2) {
					key := [3]i32{cx + dx, cy + dy, cz + dz}
					ctr := _probe_cell_center(key, spacing)
					delta := ctr - predicted_pos
					append(&cell_cands, _Cell_Cand{key = key, center = ctr, dist2 = linalg.dot(delta, delta)})
				}
			}
		}
		slice.sort_by(cell_cands[:], proc(a, b: _Cell_Cand) -> bool {
			return a.dist2 < b.dist2
		})

		has_any_3d := nav3d_chunk_count() > 0
		raycast_box_budget := continuous_shift ? 4 : 64
		for cc in cell_cands {
			if len(desired) >= max_probes do break

			// Skip cells already well-covered by a Tier-1 Manual probe.
			covered_manual := false
			for &d in desired {
				if d.tier == .Manual {
					r75 := d.radius * 0.75
					if _probe_point_inside_aabb(cc.center, d.box_min, d.box_max) ||
					   linalg.length2(cc.center - d.pos) < r75 * r75 {
						covered_manual = true
						break
					}
				}
			}
			if covered_manual do continue

			cell_3d_cov := has_any_3d && nav3d_has_chunk_near_point(cc.center, spacing * 0.5)
			prev_a := context.allocator
			context.allocator = runtime.default_allocator()
			rec, exists := _probe_mgr.cells[cc.key]

			// Promote Grid_Fallback -> async EQS refinement as soon as NavVolume3D covers this cell!
			if exists && rec.state == .Grid_Fallback && !rec.eqs_pending && gi_probe_settings.auto_eqs_probes && cell_3d_cov {
				if _probe_submit_eqs_for_cell(cc.key, cc.center, spacing) {
					rec.eqs_pending = true
					_probe_mgr.cells[cc.key] = rec
				}
			}

			if !exists {
				if gi_probe_settings.auto_eqs_probes && cell_3d_cov {
					if _probe_submit_eqs_for_cell(cc.key, cc.center, spacing) {
						rec = _Probe_Cell_Record{state = .Pending_EQS, pos = cc.center, eqs_pending = true}
						_probe_mgr.cells[cc.key] = rec
					}
				} else if gi_probe_settings.fixed_grid_fallback {
					cand_pos := cc.center
					free := !cell_3d_cov || nav3d_is_point_free(cand_pos)
					if !free && cell_3d_cov {
						// Try vertical nudge into open room air above floor/wall before declaring dormant.
						for off_y in ([2]f32{1.5, -1.5}) {
							test_p := cand_pos + {0, off_y, 0}
							if nav3d_is_point_free(test_p) {
								cand_pos = test_p
								free = true
								break
							}
						}
					}
					if free {
						bmin, bmax: [3]f32
						if raycast_box_budget > 0 {
							bmin, bmax = _probe_estimate_room_box(cand_pos, spacing)
							raycast_box_budget -= 1
						} else {
							ext_xz := clamp(spacing * 1.15, 6.0, 48.0)
							ext_y  := max(ext_xz * 0.65, 1.5)
							bmin = cand_pos - [3]f32{ext_xz, ext_y, ext_xz}
							bmax = cand_pos + [3]f32{ext_xz, ext_y, ext_xz}
						}
						rec = _Probe_Cell_Record{state = .Grid_Fallback, pos = cand_pos, box_min = bmin, box_max = bmax}
					} else {
						rec = _Probe_Cell_Record{state = .Dormant_Solid, pos = cand_pos}
					}
					_probe_mgr.cells[cc.key] = rec
				}
			}
			context.allocator = prev_a

			rec, exists = _probe_mgr.cells[cc.key]
			if !exists do continue
			if rec.state == .EQS_Placed || rec.state == .Grid_Fallback {
				tier: Reflection_Probe_Tier = rec.state == .EQS_Placed ? .EQS_Auto : .Fixed_Grid
				append(&desired, _Probe_Desired{
					tier           = tier,
					cell_key       = cc.key,
					pos            = rec.pos,
					radius         = spacing * 1.35,
					box_min        = rec.box_min,
					box_max        = rec.box_max,
					box_projection = true,
					intensity      = 1.0,
					diffuse_boost  = 1.0,
					priority       = tier == .EQS_Auto ? -1 : -2,
					update_mode    = .Dynamic_Time_Sliced,
					near_clip      = 0.15,
					far_clip       = 300.0,
				})
			}
		}
	}

	// -------------------------------------------------------------------------
	// Persistent 64-Slot LRU Atlas Matching (retains off-area probes in VRAM)
	// -------------------------------------------------------------------------
	claimed: [gfx.PROBE_RESIDENT_SLOTS]bool
	matched_slot := make([]int, len(desired), context.temp_allocator)
	for i in 0 ..< len(desired) do matched_slot[i] = -1

	// Pass 1: Keep existing resident slots (active or cached) for matching owner_entity / cell_key
	for &d, di in desired {
		for s in 0 ..< gfx.PROBE_RESIDENT_SLOTS {
			if claimed[s] || !_probe_mgr.slots[s].active do continue
			sl := &_probe_mgr.slots[s]
			same_id := false
			if d.tier == .Manual && sl.tier == .Manual && sl.owner_entity == d.owner_entity && d.owner_entity != {} {
				same_id = true
			} else if (d.tier == .EQS_Auto || d.tier == .Fixed_Grid) && (sl.tier == .EQS_Auto || sl.tier == .Fixed_Grid) && sl.cell_key == d.cell_key {
				same_id = true
			}
			if same_id {
				claimed[s] = true
				matched_slot[di] = s
				break
			}
		}
	}

	// Pass 2: Assign remaining desired probes to free (or least-recently-used) atlas slots
	for _, di in desired {
		if matched_slot[di] >= 0 do continue
		chosen := -1
		for s in 0 ..< gfx.PROBE_RESIDENT_SLOTS {
			if !claimed[s] && !_probe_mgr.slots[s].active {
				chosen = s
				break
			}
		}
		if chosen < 0 {
			best_used := max(u64)
			for s in 0 ..< gfx.PROBE_RESIDENT_SLOTS {
				if !claimed[s] {
					used := _probe_mgr.slots[s].last_used_frame
					if chosen < 0 || used < best_used {
						best_used = used
						chosen = s
					}
				}
			}
		}
		if chosen >= 0 {
			claimed[chosen] = true
			matched_slot[di] = chosen
			_probe_mgr.slots[chosen] = {}
		}
	}

	// Pass 3: Apply desired attributes onto matched slots & preserve warm cached captures
	for &d, di in desired {
		s := matched_slot[di]
		if s < 0 do continue
		sl := &_probe_mgr.slots[s]
		pos_d2   := sl.active ? linalg.length2(sl.pos - d.pos) : f32(0.0)
		moved    := sl.active && pos_d2 > 0.15 * 0.15
		big_jump := sl.active && pos_d2 > 2.0 * 2.0
		was_new := !sl.active

		sl.active         = true
		sl.in_active_set  = true
		sl.last_used_frame = _probe_mgr.step_counter
		sl.tier           = d.tier
		sl.owner_entity   = d.owner_entity
		sl.cell_key       = d.cell_key
		sl.pos            = d.pos
		sl.radius         = d.radius
		sl.box_min        = d.box_min
		sl.box_max        = d.box_max
		prev_intensity   := sl.intensity
		sl.box_projection = d.box_projection
		sl.intensity      = d.intensity
		sl.diffuse_boost  = d.diffuse_boost
		sl.priority       = d.priority
		sl.update_mode    = d.update_mode
		sl.near_clip      = d.near_clip
		sl.far_clip       = d.far_clip

		if d.tier == .Manual && d.intensity <= 1e-4 {
			// Pure ambient/darkness volume (`intensity == 0`): valid immediately with zero cubemap face captures!
			sl.valid         = true
			sl.dirty         = false
			sl.valid_fade    = 1.0
			sl.accum_passes  = 6
			sl.captured_mask = 0x3F
		} else if was_new || big_jump || (d.tier == .Manual && prev_intensity <= 1e-4) {
			sl.valid = false
			sl.dirty = true
			sl.accum_passes = 0
			sl.captured_mask = 0
			sl.next_face = 0
		} else if moved && d.update_mode != .Manual {
			sl.dirty = true
			sl.accum_passes = 0
			sl.captured_mask = 0
			sl.next_face = 0
		}
	}

	// Retain unclaimed slots in the 64-slot VRAM LRU cache instead of erasing them!
	for s in 0 ..< gfx.PROBE_RESIDENT_SLOTS {
		if !claimed[s] && _probe_mgr.slots[s].active {
			_probe_mgr.slots[s].in_active_set = false
		}
	}
}

// Encodes probe atlas slot (0..63), box-projection flag (+128), and `diffuse_gi_boost` ambient
// multiplier (`hi = 1 + round(boost * 64)` in bits 8..16) losslessly inside IEEE-754 f32.
probe_pack_slot_and_flags :: #force_inline proc(slot: int, box_proj: bool, diffuse_boost: f32 = 1.0) -> f32 {
	lo := clamp(slot, 0, gfx.PROBE_RESIDENT_SLOTS - 1) + (box_proj ? 128 : 0)
	hi := 1 + clamp(int(math.round(clamp(diffuse_boost, 0.0, 4.0) * 64.0)), 0, 256)
	return f32(lo + (hi << 8))
}

@(private = "file")
_probe_upload_uniforms :: proc(has_lighting: bool) {
	mode := render_effective_scene_lighting_mode()
	enabled := gi_probe_settings.enabled && (mode != .Unlit) && has_lighting

	sky_top_lin := _srgb_to_linear_rgb(gi_probe_settings.sky_top_color)
	sky_hor_lin := _srgb_to_linear_rgb(gi_probe_settings.sky_horizon_color)

	enable_amb_enclosure := gi_any_sdf_gi_is_active() || graphics_settings.ambient_enclosure_when_gi_off
	u := gfx.Probe_Uniform_Data{
		probe_sky_top     = {sky_top_lin.x, sky_top_lin.y, sky_top_lin.z, 1.0 / f32(gfx.PROBE_ATLAS_SIZE)},
		probe_sky_horizon = {sky_hor_lin.x, sky_hor_lin.y, sky_hor_lin.z, 1.0 if enable_amb_enclosure else 0.0},
	}

	if !enabled {
		gfx.set_reflection_probes(&u)
		return
	}

	out_n := 0
	for s in 0 ..< gfx.PROBE_RESIDENT_SLOTS {
		sl := &_probe_mgr.slots[s]
		has_amb_mod := abs(sl.diffuse_boost - 1.0) > 1e-3
		if !sl.active || !sl.in_active_set || !sl.valid || sl.radius <= 0.01 || (sl.intensity <= 1e-4 && !has_amb_mod) do continue
		if sl.tier != .Manual do continue
		if out_n >= gfx.PROBE_UBO_MAX do break
		eff_int := sl.intensity * clamp(sl.valid_fade, 0.0, 1.0)
		u.probes[out_n] = gfx.Gpu_Probe{
			pos_radius   = {sl.pos.x, sl.pos.y, sl.pos.z, sl.radius},
			box_min_int  = {sl.box_min.x, sl.box_min.y, sl.box_min.z, eff_int},
			box_max_slot = {sl.box_max.x, sl.box_max.y, sl.box_max.z, probe_pack_slot_and_flags(s, sl.box_projection, sl.diffuse_boost)},
		}
		out_n += 1
	}
	for s in 0 ..< gfx.PROBE_RESIDENT_SLOTS {
		if out_n >= gfx.PROBE_UBO_MAX do break
		sl := &_probe_mgr.slots[s]
		if !sl.active || !sl.in_active_set || !sl.valid || sl.radius <= 0.01 || sl.intensity <= 1e-4 do continue
		if sl.tier == .Manual do continue
		eff_int := sl.intensity * clamp(sl.valid_fade, 0.0, 1.0)
		u.probes[out_n] = gfx.Gpu_Probe{
			pos_radius   = {sl.pos.x, sl.pos.y, sl.pos.z, sl.radius},
			box_min_int  = {sl.box_min.x, sl.box_min.y, sl.box_min.z, eff_int},
			box_max_slot = {sl.box_max.x, sl.box_max.y, sl.box_max.z, probe_pack_slot_and_flags(s, sl.box_projection, sl.diffuse_boost)},
		}
		out_n += 1
	}

	// Keep warm valid LRU-cached probes in remaining UBO slots so moving across anchor cells never pops reflections!
	if out_n < gfx.PROBE_UBO_MAX {
		_Warm_Probe :: struct {
			slot:  int,
			dist2: f32,
		}
		warm := make([dynamic]_Warm_Probe, 0, gfx.PROBE_RESIDENT_SLOTS, context.temp_allocator)
		for s in 0 ..< gfx.PROBE_RESIDENT_SLOTS {
			sl := &_probe_mgr.slots[s]
			if !sl.active || sl.in_active_set || !sl.valid || sl.radius <= 0.01 || sl.intensity <= 1e-4 do continue
			delta := sl.pos - _probe_mgr.prev_cam_pos
			append(&warm, _Warm_Probe{slot = s, dist2 = linalg.dot(delta, delta)})
		}
		slice.sort_by(warm[:], proc(a, b: _Warm_Probe) -> bool {
			return a.dist2 < b.dist2
		})
		for wp in warm {
			if out_n >= gfx.PROBE_UBO_MAX do break
			sl := &_probe_mgr.slots[wp.slot]
			eff_int := sl.intensity * clamp(sl.valid_fade, 0.0, 1.0)
			u.probes[out_n] = gfx.Gpu_Probe{
				pos_radius   = {sl.pos.x, sl.pos.y, sl.pos.z, sl.radius},
				box_min_int  = {sl.box_min.x, sl.box_min.y, sl.box_min.z, eff_int},
				box_max_slot = {sl.box_max.x, sl.box_max.y, sl.box_max.z, probe_pack_slot_and_flags(wp.slot, sl.box_projection, sl.diffuse_boost)},
			}
			out_n += 1
		}
	}

	// Screen-Probe Lumen / Cascaded SDFGI owns indirect diffuse GI; when GI Solver is Off,
	// probe diffuse GI stays disabled by default unless explicitly opted in via Graphics Settings.
	diff_gi: f32 = 0.0
	if !gi_any_sdf_gi_is_active() && graphics_settings.probe_diffuse_gi_when_gi_off {
		diff_gi = max(gi_probe_settings.diffuse_gi_intensity, 0.0)
	}
	u.probe_info = {
		f32(out_n),
		max(gi_probe_settings.spec_intensity, 0.0),
		diff_gi,
		out_n > 0 ? 1.0 : 0.0,
	}
	gfx.set_reflection_probes(&u)
}

// True when any active reflection probe has dirty faces, progressive refinement, or fade transitions pending.
reflection_probes_has_pending_work :: proc() -> bool {
	if !gi_probe_settings.enabled || render_effective_scene_lighting_mode() == .Unlit {
		return false
	}
	for s in 0 ..< gfx.PROBE_RESIDENT_SLOTS {
		sl := &_probe_mgr.slots[s]
		if !sl.active || !sl.in_active_set || sl.intensity <= 1e-4 do continue
		if sl.dirty {
			return true
		}
		if sl.valid && sl.valid_fade < 1.0 {
			return true
		}
		if sl.valid && sl.accum_passes < 6 && sl.update_mode == .Dynamic_Time_Sliced {
			return true
		}
	}
	return false
}

// Updates the 3-tier hybrid probe scheduler (with predictive look-ahead, 64-slot
// LRU caching, and Forza-scale distance throttling) and time-slices up to
// `faces_per_frame` cubemap face captures into the 2048x2048 HDR GPU atlas.
// Must be called BEFORE `gfx.pass_begin_*` (when `!gfx.pass_is_active()`).
reflection_probes_step_and_capture :: proc(cam_pos: [3]f32, view_kind: View_Kind, cam_forward: [3]f32 = {0, 0, -1}, dt: f32 = 1.0 / 60.0) {
	if gfx.device() != nil && gfx.frame_index > 0 && _probe_mgr.last_step_frame == gfx.frame_index {
		return
	}
	_probe_mgr.last_step_frame = gfx.frame_index
	_probe_mgr.step_counter += 1

	had_prev_anchor := _probe_mgr.has_anchor_cell && _probe_mgr.has_prev_cam
	prev_anchor := _probe_mgr.anchor_cell
	_, _, spacing := gi_probe_effective_limits(gi_probe_settings)
	predicted_pos, anchor_cell := _probe_compute_predicted_anchor(cam_pos, cam_forward, dt, spacing)
	continuous_shift := had_prev_anchor && _probe_mgr.has_anchor_cell && anchor_cell != prev_anchor

	w := ctx_world()
	_probe_schedule_slots(w, cam_pos, predicted_pos, anchor_cell, continuous_shift)

	gfx.probe_set_capture_use_shadows(graphics_settings.shadowed_probe_captures)

	lhash, lcount, has_dir_sun, scene_shadow_caster := _probe_hash_scene_lights()
	mode := render_effective_scene_lighting_mode()
	has_lighting := lcount > 0 || (view_kind == .SceneView && mode == .FakeLight)
	has_sun_for_void := has_dir_sun || (view_kind == .SceneView && mode == .FakeLight)
	has_shadow_caster := scene_shadow_caster || (view_kind == .SceneView && mode == .FakeLight)

	light_changed := _probe_mgr.has_light_hash && _probe_mgr.last_light_hash != lhash
	if !_probe_mgr.has_light_hash {
		_probe_mgr.last_light_hash = lhash
		_probe_mgr.has_light_hash = true
	} else if light_changed {
		_probe_mgr.last_light_hash = lhash
		for &sl in _probe_mgr.slots {
			if sl.active && sl.update_mode == .Dynamic_Time_Sliced {
				sl.dirty = true
				sl.accum_passes = 0
				sl.captured_mask = 0
				sl.next_face = 0
			}
		}
		if graphics_settings.shadowed_probe_captures && has_shadow_caster {
			gfx.shadow_invalidate_atlas()
		}
	}
	shadows_ready := !graphics_settings.shadowed_probe_captures || !has_shadow_caster || gfx.shadow_has_valid_atlas()

	eff_dt := clamp(dt > 0 ? dt : f32(1.0 / 60.0), f32(1.0 / 240.0), f32(0.1))
	fade_step := eff_dt / 0.35
	fade_dirty := false
	for &sl in _probe_mgr.slots {
		if sl.active && sl.in_active_set && sl.valid && sl.valid_fade < 1.0 {
			sl.valid_fade = min(sl.valid_fade + fade_step, f32(1.0))
			fade_dirty = true
		} else if !sl.valid {
			sl.valid_fade = 0.0
		}
	}

	shared_meshes: [dynamic]Render_Command
	shared_meshes_ready := false
	_probe_upload_uniforms(has_lighting)

	any_probe_pending := false
	if gi_probe_settings.enabled && gi_probe_settings.spec_intensity > 1e-4 && has_lighting && mode != .Unlit {
		for s in 0 ..< gfx.PROBE_RESIDENT_SLOTS {
			sl := &_probe_mgr.slots[s]
			if !sl.active || !sl.in_active_set || sl.intensity <= 1e-4 do continue
			dist := linalg.length(sl.pos - cam_pos)
			needs_refine := sl.valid && !sl.dirty && sl.accum_passes < 6 && dist <= 45.0 && sl.update_mode == .Dynamic_Time_Sliced
			if sl.dirty || needs_refine {
				any_probe_pending = true
				break
			}
		}
	}
	gfx.shadow_set_probe_dir_needed(any_probe_pending && graphics_settings.shadowed_probe_captures)

	// Headless / no-active-command-buffer mode: skip GPU draws cleanly after updating scheduler & UBO state.
	if !gi_probe_settings.enabled || !has_lighting || mode == .Unlit {
		return
	}
	if gfx.command_buffer() == nil || gfx.pass_is_active() {
		return
	}
	if !shadows_ready {
		return
	}
	if gi_any_sdf_gi_is_active() && gi_probe_settings.spec_intensity <= 1e-4 {
		return
	}

	eff_faces, _, _ := gi_probe_effective_limits(gi_probe_settings)
	// Throttle multi-face cubemap scene re-renders during fast camera flythroughs so crossing
	// a 16m probe boundary never stacks 4 extra full-scene render passes onto one frame;
	// restores full face budget immediately once camera slows down.
	cam_speed := linalg.length(_probe_mgr.smooth_vel)
	if cam_speed > 6.0 {
		eff_faces = 1
	} else if cam_speed > 2.0 {
		eff_faces = min(eff_faces, 2)
	}
	fwd := _probe_mgr.smooth_fwd

	// Capture up to `eff_faces` cubemap faces across dirty active-set slots:
	//   - Unvalid slots capture first (never throttled) weighted toward frustum/look-ahead trajectory.
	//   - Valid dirty slots follow Forza Horizon distance/behind-camera cadence throttling.
	//   - Nearby converged slots (<45m) stagger up to 6 jittered supersampled passes, then sleep.
	faces_done := 0
	for faces_done < eff_faces {
		best_slot := -1
		best_rank := 999
		best_score := f32(1e30)
		for s in 0 ..< gfx.PROBE_RESIDENT_SLOTS {
			sl := &_probe_mgr.slots[s]
			if !sl.active || !sl.in_active_set || sl.intensity <= 1e-4 do continue

			d := sl.pos - cam_pos
			dist := linalg.length(d)
			needs_refine := sl.valid && !sl.dirty && sl.accum_passes < 6 && dist <= 45.0 && sl.update_mode == .Dynamic_Time_Sliced
			if !sl.dirty && !needs_refine do continue

			dir := dist > 1e-4 ? (d / dist) : fwd
			facing := linalg.dot(dir, fwd)
			behind := dist > 2.0 && facing < -0.15

			if sl.valid {
				interval := reflection_probes_update_interval(dist, behind)
				if _probe_mgr.step_counter - sl.last_capture_frame < interval {
					continue
				}
			}

			rank := 4
			if !sl.valid {
				rank = sl.tier == .Manual ? 0 : 1
			} else if sl.dirty {
				rank = sl.tier == .Manual ? 2 : 3
			}
			score := dist * (behind ? f32(2.5) : (1.0 - 0.35 * max(facing, 0.0)))
			if rank < best_rank || (rank == best_rank && score < best_score) {
				best_rank = rank
				best_score = score
				best_slot = s
			}
		}
		if best_slot < 0 do break

		sl := &_probe_mgr.slots[best_slot]
		if !sl.dirty && sl.captured_mask == 0x3F {
			sl.captured_mask = 0
			sl.next_face = 0
			sl.dirty = true
		}
		for faces_done < eff_faces && sl.dirty {
			face := -1
			for step in 0 ..< 6 {
				cand := (sl.next_face + step) % 6
				if (sl.captured_mask & (u8(1) << u8(cand))) == 0 {
					face = cand
					break
				}
			}
			if face < 0 {
				sl.captured_mask = 0x3F
				gfx.probe_prefilter_slot(best_slot)
				sl.valid = true
				sl.dirty = false
				sl.accum_passes = min(sl.accum_passes + 1, u8(6))
				sl.last_capture_frame = _probe_mgr.step_counter
				break
			}

			if !shared_meshes_ready {
				shared_meshes = make([dynamic]Render_Command, 0, 128, context.temp_allocator)
				render_collect_probe_meshes(view_kind, &shared_meshes)
				shared_meshes_ready = true
			}

			jitter := sl.accum_passes == 0 ? [2]f32{} : gfx.probe_halton_jitter(int(sl.accum_passes))
			view, proj, _ := gfx.probe_face_vp(sl.pos, face, sl.near_clip, sl.far_clip, jitter)
			rv := render_view_make(view, proj, f32(gfx.PROBE_CAPTURE_SIZE), f32(gfx.PROBE_CAPTURE_SIZE), ~u32(0), view_kind)

			cmds := make([dynamic]Render_Command, 0, max(len(shared_meshes), 16), context.temp_allocator)
			prev_suppress := canvas_suppress_overlay_in_scene_3d()
			canvas_set_suppress_overlay_in_scene_3d(true)
			render_filter_probe_commands(rv, shared_meshes[:], &cmds)
			canvas_set_suppress_overlay_in_scene_3d(prev_suppress)

			clear_col := reflection_probes_resolve_void_clear_color(face, has_sun_for_void)
			if !gfx.pass_begin_probe_face(clear_col) {
				return
			}
			render_execute_probe_face(rv, cmds[:], apply_lights = true)
			gfx.pass_end()
			blend_alpha := sl.accum_passes == 0 ? f32(1.0) : (1.0 / f32(sl.accum_passes + 1))
			gfx.probe_commit_face(best_slot, face, blend_alpha)

			sl.captured_mask |= u8(1) << u8(face)
			sl.next_face = (face + 1) % 6
			sl.last_capture_frame = _probe_mgr.step_counter
			faces_done += 1

			if sl.captured_mask == 0x3F {
				gfx.probe_prefilter_slot(best_slot)
				sl.valid = true
				sl.dirty = false
				sl.accum_passes = min(sl.accum_passes + 1, u8(6))
				break
			}
		}
	}

	if faces_done > 0 || fade_dirty {
		_probe_upload_uniforms(has_lighting)
	}
}

reflection_probes_stats :: proc() -> (total, manual, eqs_cnt, grid_cnt, dirty_cnt, valid_cnt: int) {
	for &sl in _probe_mgr.slots {
		if !sl.active || !sl.in_active_set do continue
		total += 1
		switch sl.tier {
		case .None:
		case .Manual:     manual += 1
		case .EQS_Auto:   eqs_cnt += 1
		case .Fixed_Grid: grid_cnt += 1
		}
		if sl.dirty do dirty_cnt += 1
		if sl.valid do valid_cnt += 1
	}
	return
}

reflection_probes_cache_stats :: proc() -> (resident_cnt, cached_cnt, active_ubo_cnt: int) {
	for &sl in _probe_mgr.slots {
		if !sl.active do continue
		resident_cnt += 1
		if !sl.in_active_set {
			cached_cnt += 1
		} else if sl.valid {
			active_ubo_cnt += 1
		}
	}
	return
}

reflection_probes_anchor_cell :: proc() -> ([3]i32, bool) {
	return _probe_mgr.anchor_cell, _probe_mgr.has_anchor_cell
}

// Marks currently active slots as baked/clean (for deterministic headless unit tests)
// and refreshes the GPU uniform block without requiring a live swapchain.
reflection_probes_test_mark_active_valid :: proc() {
	for &sl in _probe_mgr.slots {
		if sl.active && sl.in_active_set {
			sl.captured_mask = 0x3F
			sl.valid = true
			sl.valid_fade = 1.0
			sl.dirty = false
		}
	}
	_, lcount, _, _ := _probe_hash_scene_lights()
	_probe_upload_uniforms(lcount > 0)
}

reflection_probes_collect_debug_info :: proc(alloc := context.temp_allocator) -> []Reflection_Probe_Debug_Info {
	out := make([dynamic]Reflection_Probe_Debug_Info, 0, gfx.PROBE_RESIDENT_SLOTS, alloc)
	for &sl, idx in _probe_mgr.slots {
		if !sl.active do continue
		fc := 0
		for b in u8(0) ..< u8(6) {
			if (sl.captured_mask & (u8(1) << b)) != 0 do fc += 1
		}
		append(&out, Reflection_Probe_Debug_Info{
			slot           = idx,
			tier           = sl.tier,
			owner_entity   = sl.owner_entity,
			pos            = sl.pos,
			radius         = sl.radius,
			box_min        = sl.box_min,
			box_max        = sl.box_max,
			box_projection = sl.box_projection,
			intensity      = sl.intensity,
			valid          = sl.valid,
			dirty          = sl.dirty,
			in_active_set  = sl.in_active_set,
			faces_captured = fc,
		})
	}
	return out[:]
}
