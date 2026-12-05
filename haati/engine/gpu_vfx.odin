package engine

import "core:math"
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
		_vfx_rt.contact_procs = make(map[Transform_Handle]string)
	}
	_gpu_vfx_upload_sub_templates()
}

@(private = "file")
_gpu_vfx_upload_sub_templates :: proc() {
	if _vfx_rt.sub_templates_ok do return
	_vfx_rt.sub_templates_ok = true
	// Reserve slots 248..254 for preset GPU sub-emitters (0-latency bounce spawns)
	presets := [6]GPU_VFX_Preset{
		.SDF_Sparks,
		.Volumetric_Smoke,
		.Energy_Ribbon,
		.Boids_Swarm,
		.Ember_Heat_Smoke,
		.Fluid_Splash,
	}
	tmp: GPU_VFX_Emitter
	for p, i in presets {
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
	return 0
}

gpu_vfx_release_slot :: proc(slot: int) {
	if slot < 0 || slot >= GPU_VFX_USER_SLOTS do return
	_vfx_rt.slot_used[slot]   = false
	_vfx_rt.slot_owners[slot] = {}
}

gpu_vfx_unbind_entity :: proc(owner: Transform_Handle) {
	if _vfx_rt.contact_procs == nil do return
	if old, ok := _vfx_rt.contact_procs[owner]; ok {
		delete(old)
		delete_key(&_vfx_rt.contact_procs, owner)
	}
}

gpu_vfx_clear_all :: proc() {
	for i in 0 ..< GPU_VFX_USER_SLOTS {
		_vfx_rt.slot_used[i]   = false
		_vfx_rt.slot_owners[i] = {}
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
		if comp._runtime_slot < 0 {
			comp._runtime_slot = i32(_gpu_vfx_alloc_slot(target))
		}
		slot = int(comp._runtime_slot)
		sub_slot := comp.sub_emit_preset != .Custom && comp.sub_emit_count > 0 ? (GPU_VFX_USER_SLOTS + int(comp.sub_emit_preset) - 1) : -1
		gfx.gpu_particles_queue_emitter(slot, _gpu_vfx_to_desc(comp, pos, slot, sub_slot))
		dir  = comp.world_direction
		heat = comp.heat_emission
	} else {
		slot = _gpu_vfx_alloc_slot(target)
	}
	_vfx_rt.seed += 1
	gfx.gpu_particles_queue_spawn(gfx.Gpu_Vfx_Spawn_Req{
		pos_speed    = {pos.x, pos.y, pos.z, -1},
		dir_count    = {dir.x, dir.y, dir.z, transmute(f32)u32(clamp(count, 1, 65536))},
		col_override = {0, 0, 0, -1},
		meta         = {u32(slot), _vfx_rt.seed, transmute(u32)heat, 0},
	})
}

gpu_vfx_set_rate :: proc(target: Transform_Handle, spawn_rate: f32) {
	w := ctx_world()
	if w == nil || target == {} do return
	if _, comp := transform_get_comp(target, GPU_VFX_Emitter); comp != nil {
		comp.spawn_rate = max(spawn_rate, 0)
	}
}

gpu_vfx_set_color :: proc(target: Transform_Handle, color_start, color_end: [4]f32) {
	w := ctx_world()
	if w == nil || target == {} do return
	if _, comp := transform_get_comp(target, GPU_VFX_Emitter); comp != nil {
		comp.color_start = color_start
		comp.color_end   = color_end
	}
}

gpu_vfx_set_attractor :: proc(target: Transform_Handle, attractor_world_pos: [3]f32, strength: f32) {
	w := ctx_world()
	if w == nil || target == {} do return
	if _, comp := transform_get_comp(target, GPU_VFX_Emitter); comp != nil {
		comp.attractor_position = attractor_world_pos
		comp.attractor_strength = strength
	}
}

gpu_vfx_set_wind :: proc(wind: [3]f32) {
	_gpu_vfx_ensure_init()
	_vfx_rt.wind = wind
}

gpu_vfx_bind_contact :: proc(target: Transform_Handle, proc_name: string) {
	_gpu_vfx_ensure_init()
	if target == {} do return
	if old, ok := _vfx_rt.contact_procs[target]; ok {
		delete(old)
		delete_key(&_vfx_rt.contact_procs, target)
	}
	if len(proc_name) > 0 {
		_vfx_rt.contact_procs[target] = strings.clone(proc_name)
	}
	if w := ctx_world(); w != nil {
		if _, comp := transform_get_comp(target, GPU_VFX_Emitter); comp != nil {
			comp.report_contacts    = len(proc_name) > 0
			comp.contact_event_proc = proc_name
		}
	}
}

// 1-click live stress preset launcher for Editor Profiler inspection
gpu_vfx_spawn_stress_scene_preset :: proc(preset_id: int) {
	_gpu_vfx_ensure_init()
	gpu_vfx_clear_all()
	_ = gfx.gpu_particles_bake_benchmark_sdf_room()

	em := gfx.Gpu_Vfx_Emitter{
		pos_radius    = {0, 4.0, 0, 1.8},
		dir_spread    = {0, 1.0, 0, 1.2},
		vel_life      = {4.0, 12.0, 3.5, 6.0},
		size_rot      = {0.14, 0.05, 0.28, 0.8},
		color_start   = {2.8, 1.15, 0.25, 1.0},
		color_end     = {0.4, 0.12, 0.9, 0.0},
		physics       = {9.81, 0.22, 0.72, 0.14},
		turbulence    = {3.2, 0.8, 0.3, 1.8},
		sdf_params    = {f32(gfx.Vfx_Sdf_Mode.Bounce), 0.08, 1, 0},
		p2p_params    = {f32(gfx.Vfx_P2P_Mode.None), 0.72, 4.5, 2.2},
		p2p_extra     = {1.4, 12, f32(GPU_VFX_USER_SLOTS), 3},
		render_params = {f32(gfx.Vfx_Render_Mode.Sprite), f32(gfx.Vfx_Blend_Mode.Additive), 1, 0},
		flags         = {1, 255, 0, 0},
	}

	spawn_total := 65536
	switch preset_id {
	case 0: // 64K SDF Sparks + Sub-Emitters
		em.sdf_params.x = f32(gfx.Vfx_Sdf_Mode.Bounce)
	case 1: // 64K Boids + Ember-Smoke Heat Coupling
		em.physics.x    = 0.0
		em.p2p_params.x = f32(gfx.Vfx_P2P_Mode.Boids)
		em.attractor_pos = {0, 3.0, 0, 3.5}
		em.color_start  = {0.4, 1.9, 3.2, 1.0}
		em.color_end    = {0.8, 0.3, 2.4, 0.0}
		em.p2p_extra.z  = f32(GPU_VFX_USER_SLOTS + 4)
		em.p2p_extra.w  = 1
	case 2: // 1,024 Glowing 64-Node Ribbons
		spawn_total     = gfx.VFX_MAX_RIBBONS
		em.physics.x    = 0.0
		em.vel_life     = {5.0, 10.0, 8.0, 12.0}
		em.size_rot     = {0.22, 0.04, 0, 0}
		em.turbulence.x = 8.0
		em.attractor_pos = {0, 3.5, 0, 5.5}
		em.render_params.x = f32(gfx.Vfx_Render_Mode.Ribbon)
		em.p2p_extra.z  = -1
		em.p2p_extra.w  = 0
	}

	gfx.gpu_particles_queue_emitter(255, em)
	rem := spawn_total
	for rem > 0 {
		b := min(rem, 16384)
		_vfx_rt.seed += 1
		gfx.gpu_particles_queue_spawn(gfx.Gpu_Vfx_Spawn_Req{
			pos_speed    = {0, 4.0, 0, -1},
			dir_count    = {0, 1, 0, transmute(f32)u32(b)},
			col_override = {0, 0, 0, -1},
			meta         = {255, _vfx_rt.seed, transmute(u32)f32(1.5), 0},
		})
		rem -= b
	}
	gfx.gpu_particles_step(1.0 / 60.0, _vfx_rt.elapsed, _vfx_rt.wind, true)
}

gpu_vfx_total_contacts :: proc() -> u64 {
	return _vfx_rt.total_contacts
}

// True when the GPU particle pool or any playing scene emitter has active work.
gpu_vfx_has_active_work :: proc() -> bool {
	if gfx.gpu_particles_is_active() do return true
	w := ctx_world()
	if w == nil do return false
	pool := g_p_u__v_f_x__emitters(w)
	if pool == nil || pool.count == 0 do return false
	it := pool_iterator(pool)
	for comp, _ in pool_next(&it) {
		if comp.owner == {} || !pool_valid(&w.transforms, Handle(comp.owner)) do continue
		if comp.playing && (comp.spawn_rate > 0 || (!comp._burst_fired && comp.burst_on_start > 0)) {
			return true
		}
	}
	return false
}

// Per-frame GPU VFX synchronization, emission & non-blocking async contact harvest
@(update={order=55})
gpu_vfx_tick :: proc(dt: f32) {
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
			if comp.owner == {} || !pool_valid(&w.transforms, Handle(comp.owner)) do continue
			if comp.preset != comp._last_preset {
				gpu_vfx_apply_preset(comp, comp.preset)
			}
			if comp._runtime_slot < 0 {
				comp._runtime_slot = i32(_gpu_vfx_alloc_slot(comp.owner))
			}
			slot := int(comp._runtime_slot)
			pos := transform_world_position(comp.owner)
			sub_slot := -1
			if comp.sub_emit_preset != .Custom && comp.sub_emit_count > 0 {
				sub_slot = GPU_VFX_USER_SLOTS + int(comp.sub_emit_preset) - 1
			}
			desc := _gpu_vfx_to_desc(comp, pos, slot, sub_slot)
			gfx.gpu_particles_queue_emitter(slot, desc)

			if !comp.playing do continue

			emit_n := 0
			if !comp._burst_fired && comp.burst_on_start > 0 {
				emit_n += int(comp.burst_on_start)
				comp._burst_fired = true
			}
			if comp.spawn_rate > 0 {
				comp._spawn_accum += comp.spawn_rate * step_dt
				n_rate := int(math.floor(comp._spawn_accum))
				if n_rate > 0 {
					emit_n += n_rate
					comp._spawn_accum -= f32(n_rate)
				}
			}
			if emit_n > 0 {
				emitted_any = true
				d := desc.dir_spread.xyz
				for emit_n > 0 {
					batch := min(emit_n, 16384)
					_vfx_rt.seed += 1
					gfx.gpu_particles_queue_spawn(gfx.Gpu_Vfx_Spawn_Req{
						pos_speed    = {pos.x, pos.y, pos.z, -1},
						dir_count    = {d.x, d.y, d.z, transmute(f32)u32(batch)},
						col_override = {0, 0, 0, -1},
						meta         = {u32(slot), _vfx_rt.seed, transmute(u32)comp.heat_emission, 0},
					})
					emit_n -= batch
				}
			}
		}
	}

	if !emitted_any && !gfx.gpu_particles_is_active() {
		return
	}

	gfx.gpu_particles_step(step_dt, _vfx_rt.elapsed, _vfx_rt.wind, true)

	// Non-blocking harvest of async GPU contacts -> capped script dispatch (0 frame stall!)
	_, contacts, updated := gfx.gpu_particles_poll_async_results()
	if updated && len(contacts) > 0 {
		_vfx_rt.total_contacts += u64(len(contacts))
		if application_is_playing() {
			dispatched := 0
			for c in contacts {
				if dispatched >= 32 do break
				e_idx := int(transmute(u32)c.normal_meta.w)
				if e_idx < 0 || e_idx >= GPU_VFX_USER_SLOTS || !_vfx_rt.slot_used[e_idx] do continue
				owner := _vfx_rt.slot_owners[e_idx]
				if owner == {} || w == nil || !pool_valid(&w.transforms, Handle(owner)) do continue

				cb_name := ""
				if bound, ok := _vfx_rt.contact_procs[owner]; ok && len(bound) > 0 {
					cb_name = bound
				} else if _, comp := transform_get_comp(owner, GPU_VFX_Emitter); comp != nil && len(comp.contact_event_proc) > 0 {
					cb_name = comp.contact_event_proc
				}
				if len(cb_name) == 0 do continue

				frame := hot.Hot_Call_Frame{input_count = 3}
				frame.inputs[0] = hot.Hot_Slot{pin_type = .Vec3, pass_mode = .Copy_Value, val_vec3 = c.pos_speed.xyz}
				frame.inputs[1] = hot.Hot_Slot{pin_type = .Vec3, pass_mode = .Copy_Value, val_vec3 = c.normal_meta.xyz}
				frame.inputs[2] = hot.Hot_Slot{pin_type = .Float, pass_mode = .Copy_Value, val_f32 = c.pos_speed.w}
				_ = hot_proc_invoke(cb_name, owner, step_dt, &frame)
				dispatched += 1
			}
		}
	}
}

@(phase={key=ExitingPlayMode})
gpu_vfx_on_exit_play :: proc() {
	gpu_vfx_clear_all()
	w := ctx_world()
	if w == nil do return
	if pool := g_p_u__v_f_x__emitters(w); pool != nil {
		it := pool_iterator(pool)
		for comp, _ in pool_next(&it) {
			comp._burst_fired = false
			comp._spawn_accum = 0
		}
	}
}
