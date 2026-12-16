package engine

import "base:runtime"
import "core:math"
import "core:slice"
import "core:strings"
import "gfx"
import hot "hot_api"

GPU_VFX_USER_SLOTS :: 248

@(private = "file")
_vfx_rt: struct {
	initialized:      bool,
	elapsed:          f32,
	wind:             [3]f32,
	slot_owners:      [gfx.VFX_MAX_EMITTERS]Transform_Handle,
	slot_used:        [gfx.VFX_MAX_EMITTERS]bool,
	contact_procs:    map[Transform_Handle]string,
	sub_templates_ok: bool,
	total_contacts:   u64,
	seed:             u32,
}

@(private = "file")
_gpu_vfx_ensure_init :: proc() {
	if _vfx_rt.initialized do return
	_vfx_rt.initialized = true
	if _vfx_rt.contact_procs == nil {
		_vfx_rt.contact_procs = make(map[Transform_Handle]string, 16, runtime.default_allocator())
	}
	_gpu_vfx_upload_sub_templates()
}

@(private = "file")
_gpu_vfx_upload_sub_templates :: proc() {
	if _vfx_rt.sub_templates_ok do return
	_vfx_rt.sub_templates_ok = true
	// Reserve slots 248..255 for preset GPU sub-emitters (0-latency bounce spawns)
	presets := [8]GPU_VFX_Preset{
		.SDF_Sparks,
		.Volumetric_Smoke,
		.Energy_Ribbon,
		.Boids_Swarm,
		.Ember_Heat_Smoke,
		.Fluid_Splash,
		.Realistic_Flame,
		.Liquid_Gel,
	}
	for p, i in presets {
		tmp: GPU_VFX_Emitter
		slot := GPU_VFX_USER_SLOTS + i
		gpu_vfx_apply_preset(&tmp, p)
		tmp.sub_emit_count = 0
		tmp.report_contacts = false
		desc := _gpu_vfx_to_desc(&tmp, {0, 0, 0}, slot, -1)
		gfx.gpu_particles_queue_emitter(slot, desc)
	}
}

@(private = "file")
_gpu_vfx_alloc_slot :: proc(owner: Transform_Handle) -> int {
	for i in 0 ..< GPU_VFX_USER_SLOTS {
		if _vfx_rt.slot_used[i] && _vfx_rt.slot_owners[i] == owner {
			return i
		}
	}
	for i in 0 ..< GPU_VFX_USER_SLOTS {
		if !_vfx_rt.slot_used[i] {
			_vfx_rt.slot_used[i]   = true
			_vfx_rt.slot_owners[i] = owner
			return i
		}
	}
	return -1
}

gpu_vfx_release_slot :: proc(slot: int) {
	if slot < 0 || slot >= GPU_VFX_USER_SLOTS do return
	_vfx_rt.slot_used[slot]   = false
	_vfx_rt.slot_owners[slot] = {}
	gfx.gpu_particles_clear_emitter(slot)
}

gpu_vfx_unbind_entity :: proc(owner: Transform_Handle) {
	if _vfx_rt.contact_procs == nil do return
	if old, ok := _vfx_rt.contact_procs[owner]; ok {
		delete(old, runtime.default_allocator())
		delete_key(&_vfx_rt.contact_procs, owner)
	}
}

gpu_vfx_clear_all :: proc() {
	for i in 0 ..< GPU_VFX_USER_SLOTS {
		_vfx_rt.slot_used[i]   = false
		_vfx_rt.slot_owners[i] = {}
	}
	if w := ctx_world(); w != nil {
		if pool := g_p_u__v_f_x__emitters(w); pool != nil {
			it := pool_iterator(pool)
			for comp, _ in pool_next(&it) {
				comp._burst_fired  = false
				comp._spawn_accum  = 0
				comp._play_elapsed = 0
				comp._slot_bound   = false
				comp._runtime_slot = -1
			}
		}
	}
	_vfx_rt.sub_templates_ok = false
	_vfx_rt.total_contacts   = 0
	gfx.gpu_particles_clear_pool()
	_gpu_vfx_upload_sub_templates()
}

// Script / Runtime Procedural API (exposed to V2 Odin Scripts & Blueprint via hot.* V13)

gpu_vfx_emit_burst :: proc(target: Transform_Handle, count: i32, world_pos_override: [3]f32 = {}, has_pos_override := false) {
	_gpu_vfx_ensure_init()
	w := ctx_world()
	if w == nil || count <= 0 do return
	pos := world_pos_override
	if !has_pos_override && target != {} && pool_valid(&w.transforms, Handle(target)) {
		pos = transform_world_position(target)
	}
	slot := 0
	dir := [3]f32{0, 1, 0}
	heat := f32(1.4)
	if _, comp := transform_get_comp(target, GPU_VFX_Emitter); comp != nil {
		if !comp._slot_bound || comp._runtime_slot < 0 {
			alloc_slot := _gpu_vfx_alloc_slot(target)
			if alloc_slot < 0 do return
			comp._runtime_slot = i32(alloc_slot)
			comp._slot_bound   = true
		}
		slot = int(comp._runtime_slot)
		sub_slot := comp.sub_emit_preset != .Custom && comp.sub_emit_count > 0 ? (GPU_VFX_USER_SLOTS + int(comp.sub_emit_preset) - 1) : -1
		gfx.gpu_particles_queue_emitter(slot, _gpu_vfx_to_desc(comp, pos, slot, sub_slot))
		dir  = comp.world_direction
		heat = comp.heat_emission
	} else {
		// Entities without a GPU_VFX_Emitter reuse the pre-uploaded Sparks sub-template slot (zero slot leak!)
		slot = GPU_VFX_USER_SLOTS
	}
	_vfx_rt.seed += 1
	gfx.gpu_particles_queue_spawn(gfx.Gpu_Vfx_Spawn_Req{
		pos_speed    = {pos.x, pos.y, pos.z, -1},
		dir          = dir,
		count        = u32(clamp(count, 1, 65536)),
		col_override = {0, 0, 0, -1},
		meta         = {u32(slot), _vfx_rt.seed, transmute(u32)heat, 0},
	})
}

gpu_vfx_set_rate :: proc(target: Transform_Handle, spawn_rate: f32) {
	w := ctx_world()
	if w == nil || target == {} do return
	if _, comp := transform_get_comp(target, GPU_VFX_Emitter); comp != nil {
		if math.is_nan(spawn_rate) || math.is_inf(spawn_rate, 0) {
			comp.spawn_rate = 0
		} else {
			comp.spawn_rate = clamp(spawn_rate, f32(0), f32(10_000_000.0))
		}
	}
}

@(private = "file")
_vfx_finite_f32 :: #force_inline proc(v, fallback: f32) -> f32 {
	return (math.is_nan(v) || math.is_inf(v, 0)) ? fallback : v
}

gpu_vfx_set_color :: proc(target: Transform_Handle, color_start, color_end: [4]f32) {
	w := ctx_world()
	if w == nil || target == {} do return
	if _, comp := transform_get_comp(target, GPU_VFX_Emitter); comp != nil {
		for k in 0 ..< 4 {
			comp.color_start[k] = _vfx_finite_f32(color_start[k], 1.0)
			comp.color_end[k]   = _vfx_finite_f32(color_end[k], 0.0)
		}
	}
}

gpu_vfx_set_attractor :: proc(target: Transform_Handle, attractor_world_pos: [3]f32, strength: f32) {
	w := ctx_world()
	if w == nil || target == {} do return
	if _, comp := transform_get_comp(target, GPU_VFX_Emitter); comp != nil {
		for k in 0 ..< 3 {
			comp.attractor_position[k] = _vfx_finite_f32(attractor_world_pos[k], 0.0)
		}
		comp.attractor_strength = _vfx_finite_f32(strength, 0.0)
	}
}

gpu_vfx_set_wind :: proc(wind: [3]f32) {
	_gpu_vfx_ensure_init()
	for k in 0 ..< 3 {
		_vfx_rt.wind[k] = _vfx_finite_f32(wind[k], 0.0)
	}
}

gpu_vfx_bind_contact :: proc(target: Transform_Handle, proc_name: string) {
	_gpu_vfx_ensure_init()
	if target == {} do return
	if old, ok := _vfx_rt.contact_procs[target]; ok {
		delete(old, runtime.default_allocator())
		delete_key(&_vfx_rt.contact_procs, target)
	}
	owned_name := ""
	if len(proc_name) > 0 {
		owned_name = strings.clone(proc_name, runtime.default_allocator())
		_vfx_rt.contact_procs[target] = owned_name
	}
	if w := ctx_world(); w != nil {
		if _, comp := transform_get_comp(target, GPU_VFX_Emitter); comp != nil {
			// Do not alias `_vfx_rt.contact_procs`'s owned string into `comp.contact_event_proc`
			// (avoids UAF/double-free on unbind or destroy). Dispatch reads `_vfx_rt.contact_procs` first.
			comp.report_contacts = len(owned_name) > 0
		}
	}
}

// Stress preset launcher moved to editor-side `haati/engine_editor/vfx_bench`.
gpu_vfx_total_contacts :: proc() -> u64 {
	return _vfx_rt.total_contacts
}

// True when the GPU particle pool or any enabled, active, playing scene emitter has active work.
gpu_vfx_has_active_work :: proc() -> bool {
	if gfx.gpu_particles_is_active() do return true
	w := ctx_world()
	if w == nil do return false
	pool := g_p_u__v_f_x__emitters(w)
	if pool == nil || pool.count == 0 do return false
	it := pool_iterator(pool)
	for comp, _ in pool_next(&it) {
		if !comp.enabled || comp.owner == {} || !pool_valid(&w.transforms, Handle(comp.owner)) || !transform_active_in_hierarchy(comp.owner) do continue
		oneshot_done := !comp.looping && comp._play_elapsed > max(comp.life_max, f32(0.1))
		if comp.playing && ((!oneshot_done && comp.spawn_rate > 0) || (!comp._burst_fired && comp.burst_on_start > 0)) {
			return true
		}
	}
	return false
}

// Per-frame GPU VFX synchronization, emission & non-blocking async contact harvest
@(update={order=55})
gpu_vfx_tick :: proc(dt: f32) {
	water_surfaces_tick(dt)
	w := ctx_world()
	pool := w != nil ? g_p_u__v_f_x__emitters(w) : nil
	has_emitters := pool != nil && pool.count > 0
	if !has_emitters && !gfx.gpu_particles_is_active() {
		return
	}

	_gpu_vfx_ensure_init()
	_gpu_vfx_upload_sub_templates()

	step_dt := clamp(dt, 0.0, 0.05)
	_vfx_rt.elapsed += step_dt

	emitted_any := false
	if has_emitters {
		it := pool_iterator(pool)
		for comp, _ in pool_next(&it) {
			if !comp.enabled || comp.owner == {} || !pool_valid(&w.transforms, Handle(comp.owner)) || !transform_active_in_hierarchy(comp.owner) {
				if comp._slot_bound && comp._runtime_slot >= 0 {
					gpu_vfx_release_slot(int(comp._runtime_slot))
				}
				comp._slot_bound   = false
				comp._runtime_slot = -1
				continue
			}
			if !comp._preset_synced {
				comp._last_preset   = comp.preset
				comp._preset_synced = true
			} else if comp.preset != comp._last_preset {
				gpu_vfx_apply_preset(comp, comp.preset)
			}
			if !comp._slot_bound || comp._runtime_slot < 0 {
				alloc_slot := _gpu_vfx_alloc_slot(comp.owner)
				if alloc_slot < 0 do continue
				comp._runtime_slot = i32(alloc_slot)
				comp._slot_bound   = true
			}
			slot := int(comp._runtime_slot)
			pos := transform_world_position(comp.owner)
			sub_slot := -1
			if comp.sub_emit_preset != .Custom && comp.sub_emit_count > 0 {
				sub_slot = GPU_VFX_USER_SLOTS + int(comp.sub_emit_preset) - 1
			}
			desc := _gpu_vfx_to_desc(comp, pos, slot, sub_slot)
			gfx.gpu_particles_queue_emitter(slot, desc)

			if !comp.playing {
				comp._burst_fired  = false
				comp._spawn_accum  = 0
				comp._play_elapsed = 0
				continue
			}

			comp._play_elapsed += step_dt
			one_shot_duration := max(comp.life_max, f32(0.1))
			allow_rate := comp.looping || comp._play_elapsed <= one_shot_duration

			GPU_VFX_MAX_EMIT_PER_FRAME :: 65536
			emit_n := 0
			if !comp._burst_fired && comp.burst_on_start > 0 {
				emit_n += min(int(comp.burst_on_start), GPU_VFX_MAX_EMIT_PER_FRAME)
				comp._burst_fired = true
			}
			if math.is_nan(comp._spawn_accum) || math.is_inf(comp._spawn_accum, 0) || comp._spawn_accum < 0 {
				comp._spawn_accum = 0
			}
			if allow_rate && !math.is_nan(comp.spawn_rate) && !math.is_inf(comp.spawn_rate, 0) && comp.spawn_rate > 0 {
				delta_emit := min(f64(comp.spawn_rate) * f64(step_dt), f64(GPU_VFX_MAX_EMIT_PER_FRAME))
				accum64 := min(f64(comp._spawn_accum) + delta_emit, f64(GPU_VFX_MAX_EMIT_PER_FRAME))
				n_rate := clamp(int(math.floor(accum64)), 0, GPU_VFX_MAX_EMIT_PER_FRAME)
				if n_rate > 0 {
					emit_n += n_rate
					rem_accum := accum64 - f64(n_rate)
					comp._spawn_accum = f32(clamp(rem_accum, 0.0, 1.0))
				} else {
					comp._spawn_accum = f32(accum64)
				}
			}
			emit_n = min(emit_n, GPU_VFX_MAX_EMIT_PER_FRAME)
			if emit_n > 0 {
				emitted_any = true
				d := desc.dir_spread.xyz
				for emit_n > 0 {
					batch := min(emit_n, 16384)
					_vfx_rt.seed += 1
					gfx.gpu_particles_queue_spawn(gfx.Gpu_Vfx_Spawn_Req{
						pos_speed    = {pos.x, pos.y, pos.z, -1},
						dir          = d,
						count        = u32(batch),
						col_override = {0, 0, 0, -1},
						meta         = {u32(slot), _vfx_rt.seed, transmute(u32)comp.heat_emission, 0},
					})
					emit_n -= batch
				}
			}
			if !comp.looping && comp._play_elapsed > one_shot_duration {
				comp.playing = false
			}
		}
	}

	if !emitted_any && !gfx.gpu_particles_is_active() {
		return
	}

	gfx.gpu_particles_step(step_dt, _vfx_rt.elapsed, _vfx_rt.wind, true)

	// Non-blocking harvest of async GPU contacts -> capped script & coalesced Gameplay_Event dispatch (0 frame stall!)
	_, contacts, updated := gfx.gpu_particles_poll_async_results()
	if updated && len(contacts) > 0 {
		_vfx_rt.total_contacts += u64(len(contacts))
		if application_is_playing() {
			_ = gpu_vfx_dispatch_contacts_slice(contacts, step_dt)
		}
	}
}

// Allocates (or returns) the GPU VFX slot index for `owner` (used by runtime emission & headless contact tests).
gpu_vfx_ensure_emitter_slot :: proc(owner: Transform_Handle) -> int {
	if owner == {} do return -1
	_gpu_vfx_ensure_init()
	slot := _gpu_vfx_alloc_slot(owner)
	if slot >= 0 {
		if _, comp := transform_get_comp(owner, GPU_VFX_Emitter); comp != nil {
			comp._runtime_slot = i32(slot)
			comp._slot_bound   = true
		}
	}
	return slot
}

// Spawns (or updates) a World-SDF-hugging VFX child emitter across `target`'s surface starting at `origin_world`.
// Enables open-ended gameplay scripts (e.g., accumulating `VFX.Fire` hits -> engulfing a whole mesh in SDF fire!)
// with zero hardcoded material reaction tables.
gpu_vfx_spawn_on_entity_surface :: proc(
	target:        Transform_Handle,
	origin_world:  [3]f32,
	preset:        GPU_VFX_Preset,
	spread_radius: f32 = 0,
) -> Transform_Handle {
	_gpu_vfx_ensure_init()
	w := ctx_world()
	if w == nil || target == {} || !pool_valid(&w.transforms, Handle(target)) do return {}

	center, bounds_r, has_b := entity_resolve_world_bounds(target)
	if !has_b {
		center   = transform_world_position(target)
		bounds_r = 0.75
	}
	eff_r := spread_radius > 0.05 ? spread_radius : clamp(bounds_r * 0.72, 0.28, 6.0)
	spawn_pt := origin_world
	if spawn_pt == {} {
		spawn_pt = center
	}

	// Reuse existing `_SurfaceVFX` child on `target` with matching preset (never hijack user-authored child emitters!)
	child_h: Transform_Handle
	if t := pool_get(&w.transforms, Handle(target)); t != nil {
		for ch in t.children {
			ct := pool_get(&w.transforms, ch.handle)
			if ct == nil || ct.name != "_SurfaceVFX" do continue
			ch_h := Transform_Handle(ch.handle)
			if _, existing := transform_get_comp(ch_h, GPU_VFX_Emitter); existing != nil && existing.preset == preset {
				child_h = ch_h
				break
			}
		}
	}
	if child_h == {} {
		child_h = transform_new("_SurfaceVFX", target)
		if child_h == {} do return {}
		_, _ = transform_add_comp(child_h, .GPU_VFX_Emitter)
	}
	transform_set_world_position(child_h, spawn_pt)
	if _, em := transform_get_comp(child_h, GPU_VFX_Emitter); em != nil {
		reset_GPU_VFX_Emitter(em)
		gpu_vfx_apply_preset(em, preset)
		em.spawn_radius = eff_r
		em.sdf_mode     = .Slide
		em.playing      = true
		em.looping      = true
		area_scale := clamp(eff_r / 0.55, 0.75, 4.0)
		em.spawn_rate *= area_scale
	}
	return child_h
}

@(private = "file")
_Vfx_Coalesce_Key :: struct {
	emitter_idx: i32,
	cx, cy, cz:  i32,
}

@(private = "file")
_Vfx_Coalesce_Cell :: struct {
	emitter_idx: i32,
	owner:       Transform_Handle,
	pos_sum:     [3]f32,
	nrm_sum:     [3]f32,
	energy_sum:  f32,
	hit_count:   i32,
}

// Coalesces raw GPU contact points into 0.35m spatial cells, resolves the impacted entity &
// its open-ended `surface_tag` within a strict per-frame physics query budget (max 16 cells),
// and dispatches standard `Hot_Gameplay_Event`s (immediate or delayed) + legacy `contact_event_proc`.
// Headless-testable without a Vulkan device!
gpu_vfx_dispatch_contacts_slice :: proc(contacts: []gfx.Gpu_Vfx_Contact, step_dt: f32) -> (dispatched_events: int) {
	if len(contacts) == 0 do return 0
	w := ctx_world()
	if w == nil do return 0

	direct_dispatched := 0
	COALESCE_INV_CELL :: f32(1.0 / 0.35)
	cells := make(map[_Vfx_Coalesce_Key]int, 32, context.temp_allocator)
	cell_list := make([dynamic]_Vfx_Coalesce_Cell, 0, 32, context.temp_allocator)

	for c in contacts {
		e_idx := int(c.emitter_idx)
		if e_idx < 0 || e_idx >= GPU_VFX_USER_SLOTS || !_vfx_rt.slot_used[e_idx] do continue
		owner := _vfx_rt.slot_owners[e_idx]
		if owner == {} || !pool_valid(&w.transforms, Handle(owner)) do continue

		_, comp := transform_get_comp(owner, GPU_VFX_Emitter)

		// Direct callback path (`contact_event_proc` / `vfx_bind_contact`)
		if direct_dispatched < 32 {
			cb_name := ""
			if bound, ok := _vfx_rt.contact_procs[owner]; ok && len(bound) > 0 {
				cb_name = bound
			} else if comp != nil && len(comp.contact_event_proc) > 0 {
				cb_name = comp.contact_event_proc
			}
			if len(cb_name) > 0 {
				frame := hot.Hot_Call_Frame{input_count = 3}
				frame.inputs[0] = hot.Hot_Slot{pin_type = .Vec3, pass_mode = .Copy_Value, val_vec3 = c.pos_speed.xyz}
				frame.inputs[1] = hot.Hot_Slot{pin_type = .Vec3, pass_mode = .Copy_Value, val_vec3 = c.normal}
				frame.inputs[2] = hot.Hot_Slot{pin_type = .Float, pass_mode = .Copy_Value, val_f32 = c.pos_speed.w}
				_ = hot_proc_invoke(cb_name, owner, step_dt, &frame)
				direct_dispatched += 1
			}
		}

		// Open-ended tag-based event coalescing (`comp.impact_tag != ""`)
		if comp != nil && comp.impact_tag != "" {
			p := c.pos_speed.xyz
			key := _Vfx_Coalesce_Key{
				emitter_idx = i32(e_idx),
				cx          = i32(math.floor(p.x * COALESCE_INV_CELL)),
				cy          = i32(math.floor(p.y * COALESCE_INV_CELL)),
				cz          = i32(math.floor(p.z * COALESCE_INV_CELL)),
			}
			spd := max(c.pos_speed.w, 0.1)
			if ci, exists := cells[key]; exists {
				cell_list[ci].pos_sum    += p
				cell_list[ci].nrm_sum    += c.normal
				cell_list[ci].energy_sum += spd
				cell_list[ci].hit_count  += 1
			} else {
				cells[key] = len(cell_list)
				append(&cell_list, _Vfx_Coalesce_Cell{
					emitter_idx = i32(e_idx),
					owner       = owner,
					pos_sum     = p,
					nrm_sum     = c.normal,
					energy_sum  = spd,
					hit_count   = 1,
				})
			}
		}
	}

	if len(cell_list) == 0 do return 0

	// Prioritize highest-energy coalesced impact cells within strict 16-query/frame budget
	if len(cell_list) > 16 {
		slice.sort_by(cell_list[:], proc(a, b: _Vfx_Coalesce_Cell) -> bool {
			return a.energy_sum > b.energy_sum
		})
	}
	limit := min(len(cell_list), 16)
	for i in 0 ..< limit {
		cell := cell_list[i]
		owner := cell.owner
		if owner == {} || !pool_valid(&w.transforms, Handle(owner)) do continue
		_, comp := transform_get_comp(owner, GPU_VFX_Emitter)
		if comp == nil || comp.impact_tag == "" do continue

		inv_n := f32(1.0) / f32(max(cell.hit_count, 1))
		avg_pos := cell.pos_sum * inv_n
		n_len := math.sqrt(cell.nrm_sum.x*cell.nrm_sum.x + cell.nrm_sum.y*cell.nrm_sum.y + cell.nrm_sum.z*cell.nrm_sum.z)
		avg_nrm := n_len > 1e-4 ? (cell.nrm_sum / n_len) : [3]f32{0, 1, 0}

		// Resolve impacted entity via one cheap raycast into the surface, falling back to a tight sphere overlap
		hit_ent := Transform_Handle{}
		ray_origin := avg_pos + avg_nrm * 0.18
		rh := visual_script_physics_raycast_runtime(owner, ray_origin, -avg_nrm, 0.55, hot.HOT_MASK_SOLID_MOVEMENT)
		if rh.hit && rh.entity.generation != 0 {
			hit_ent = hot_entity_to_transform(rh.entity)
		} else {
			cnt_ov, closest_ov := visual_script_physics_overlap_sphere_runtime(owner, avg_pos, 0.42, hot.HOT_MASK_SOLID_MOVEMENT)
			if cnt_ov > 0 && closest_ov != {} {
				hit_ent = closest_ov
			}
		}

		surf_tag := hit_ent != {} ? entity_resolve_surface_tag(hit_ent) : GAMEPLAY_TAG_NONE
		e_scale := comp.impact_energy_scale > 0.001 ? comp.impact_energy_scale : f32(1.0)
		energy  := cell.energy_sum * e_scale
		_ = gameplay_event_emit_delayed(
			comp.impact_tag,
			owner,
			hit_ent,
			{avg_pos.x, avg_pos.y, avg_pos.z, energy},
			u32(surf_tag),
			max(comp.impact_delay_sec, f32(0)),
		)
		dispatched_events += 1
	}
	return dispatched_events
}

@(private = "file")
_gpu_vfx_reset_play_session :: proc() {
	if _vfx_rt.contact_procs != nil {
		for _, proc_name in _vfx_rt.contact_procs {
			if proc_name != "" do delete(proc_name, runtime.default_allocator())
		}
		clear(&_vfx_rt.contact_procs)
	}
	gpu_vfx_clear_all()
}

@(phase={key=EnteredPlayMode})
gpu_vfx_on_enter_play :: proc() {
	_gpu_vfx_reset_play_session()
}

@(phase={key=ExitingPlayMode})
gpu_vfx_on_exit_play :: proc() {
	_gpu_vfx_reset_play_session()
}

@(phase={key=Shutdown})
gpu_vfx_shutdown :: proc() {
	if _vfx_rt.contact_procs != nil {
		for _, proc_name in _vfx_rt.contact_procs {
			if proc_name != "" do delete(proc_name, runtime.default_allocator())
		}
		delete(_vfx_rt.contact_procs)
		_vfx_rt.contact_procs = nil
	}
	_vfx_rt.initialized = false
}
