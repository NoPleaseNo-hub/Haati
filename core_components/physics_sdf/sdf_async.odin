package physics_sdf

// Double-Buffered Asynchronous SDF Physics Pipeline (`SDF_Async_Runner`).
// Allows rendering and gameplay to read completed physics snapshots (`read_bodies`,
// `read_particles`, `read_stats`) lock-free while the next `sdf_world_step` runs
// in parallel on Haati's job system (`core.job_dispatch`).

import "core:sync"
import "core:time"
import core "haati:engine/core"

SDF_Body_Snapshot :: struct {
	pos:      [3]f32,
	rot:      quaternion128,
	vel:      [3]f32,
	ang_vel:  [3]f32,
	sleeping: bool,
	active:   bool,
}

SDF_Particle_Snapshot :: struct {
	pos:    [3]f32,
	vel:    [3]f32,
	active: bool,
}

SDF_Pending_Cmd_Kind :: enum u8 {
	Impulse   = 0,
	Wake_AABB = 1,
}

SDF_Pending_Cmd :: struct {
	kind:    SDF_Pending_Cmd_Kind,
	body_id: u32,
	vec_a:   [3]f32,
	vec_b:   [3]f32,
}

SDF_Async_Runner :: struct {
	world:           ^SDF_World,
	read_bodies:     [dynamic]SDF_Body_Snapshot,
	write_bodies:    [dynamic]SDF_Body_Snapshot,
	read_particles:  [dynamic]SDF_Particle_Snapshot,
	write_particles: [dynamic]SDF_Particle_Snapshot,
	read_stats:      SDF_Step_Stats,
	write_stats:     SDF_Step_Stats,
	pending_cmds:    [dynamic]SDF_Pending_Cmd,
	job_fence:       core.Job_Fence,
	in_flight:       bool,
	pending_dt:      f32,
	write_async_ms:  f64,
	last_async_ms:   f64,
	cmd_mutex:       sync.Mutex,
}

@(private = "file")
_capture_snapshots :: proc(w: ^SDF_World, bs: ^[dynamic]SDF_Body_Snapshot, ps: ^[dynamic]SDF_Particle_Snapshot) {
	bn := min(len(w.bodies), len(bs^))
	for i in 0 ..< bn {
		b := &w.bodies[i]
		bs[i] = SDF_Body_Snapshot{
			pos      = b.pos,
			rot      = b.rot,
			vel      = b.vel,
			ang_vel  = b.ang_vel,
			sleeping = b.sleeping,
			active   = b.active,
		}
	}
	pn := min(len(w.particles), len(ps^))
	for i in 0 ..< pn {
		p := &w.particles[i]
		ps[i] = SDF_Particle_Snapshot{
			pos    = p.pos,
			vel    = p.vel,
			active = p.active,
		}
	}
}

@(private = "file")
_async_step_job :: proc(raw: rawptr) {
	r := cast(^SDF_Async_Runner)raw
	t0 := time.tick_now()
	sdf_world_step(r.world, r.pending_dt)
	_capture_snapshots(r.world, &r.write_bodies, &r.write_particles)
	r.write_stats = r.world.stats
	r.write_async_ms = time.duration_milliseconds(time.tick_since(t0))
	free_all(context.temp_allocator)
}

sdf_async_create :: proc(w: ^SDF_World, alloc := context.allocator) -> ^SDF_Async_Runner {
	r := new(SDF_Async_Runner, alloc)
	r.world = w
	nb := len(w.bodies) if w != nil else 0
	np := len(w.particles) if w != nil else 0
	r.read_bodies = make([dynamic]SDF_Body_Snapshot, nb, alloc)
	r.write_bodies = make([dynamic]SDF_Body_Snapshot, nb, alloc)
	r.read_particles = make([dynamic]SDF_Particle_Snapshot, np, alloc)
	r.write_particles = make([dynamic]SDF_Particle_Snapshot, np, alloc)
	r.pending_cmds = make([dynamic]SDF_Pending_Cmd, 0, 16, alloc)
	if w != nil {
		_capture_snapshots(w, &r.read_bodies, &r.read_particles)
		r.read_stats = w.stats
	}
	return r
}

sdf_async_destroy :: proc(r: ^SDF_Async_Runner, alloc := context.allocator) {
	if r == nil do return
	sdf_async_wait_and_swap(r)
	delete(r.read_bodies)
	delete(r.write_bodies)
	delete(r.read_particles)
	delete(r.write_particles)
	delete(r.pending_cmds)
	free(r, alloc)
}

sdf_async_is_done :: proc(r: ^SDF_Async_Runner) -> bool {
	if r == nil do return true
	if !r.in_flight do return true
	return core.job_fence_is_done(&r.job_fence)
}

@(private = "file")
_finish_swap :: proc(r: ^SDF_Async_Runner) {
	r.read_bodies, r.write_bodies = r.write_bodies, r.read_bodies
	r.read_particles, r.write_particles = r.write_particles, r.read_particles
	r.read_stats = r.write_stats
	r.last_async_ms = r.write_async_ms
	r.in_flight = false
}

sdf_async_try_swap :: proc(r: ^SDF_Async_Runner) -> bool {
	if r == nil || !r.in_flight do return false
	if !core.job_fence_is_done(&r.job_fence) do return false
	core.job_wait(&r.job_fence)
	_finish_swap(r)
	return true
}

sdf_async_wait_and_swap :: proc(r: ^SDF_Async_Runner) -> bool {
	if r == nil || !r.in_flight do return false
	core.job_wait(&r.job_fence)
	_finish_swap(r)
	return true
}

sdf_async_queue_impulse :: proc(r: ^SDF_Async_Runner, body_id: u32, impulse: [3]f32) {
	if r == nil do return
	sync.mutex_lock(&r.cmd_mutex)
	append(&r.pending_cmds, SDF_Pending_Cmd{
		kind    = .Impulse,
		body_id = body_id,
		vec_a   = impulse,
	})
	sync.mutex_unlock(&r.cmd_mutex)
}

sdf_async_queue_wake_aabb :: proc(r: ^SDF_Async_Runner, bmin, bmax: [3]f32) {
	if r == nil do return
	sync.mutex_lock(&r.cmd_mutex)
	append(&r.pending_cmds, SDF_Pending_Cmd{
		kind  = .Wake_AABB,
		vec_a = bmin,
		vec_b = bmax,
	})
	sync.mutex_unlock(&r.cmd_mutex)
}

sdf_async_begin_step :: proc(r: ^SDF_Async_Runner, dt: f32) -> bool {
	if r == nil || r.world == nil do return false
	if r.in_flight {
		if !sdf_async_try_swap(r) do return false
	}

	sync.mutex_lock(&r.cmd_mutex)
	for cmd in r.pending_cmds {
		switch cmd.kind {
		case .Impulse:
			if int(cmd.body_id) < len(r.world.bodies) {
				b := &r.world.bodies[cmd.body_id]
				if b.active && b.body_type == .Dynamic && b.inv_mass > 0.0 {
					b.sleeping = false
					b.sleep_timer = 0.0
					b.vel += cmd.vec_a * b.inv_mass
				}
			}
		case .Wake_AABB:
			sdf_world_wake_in_aabb(r.world, cmd.vec_a, cmd.vec_b)
		}
	}
	clear(&r.pending_cmds)
	sync.mutex_unlock(&r.cmd_mutex)

	// Pre-size write snapshot arrays on caller thread so worker performs zero array allocations
	if len(r.write_bodies) != len(r.world.bodies) {
		resize(&r.write_bodies, len(r.world.bodies))
	}
	if len(r.write_particles) != len(r.world.particles) {
		resize(&r.write_particles, len(r.world.particles))
	}

	r.pending_dt = dt
	r.in_flight = true
	core.job_dispatch(_async_step_job, r, &r.job_fence, lane = .Frame)
	return true
}

sdf_async_get_body_pose :: proc(r: ^SDF_Async_Runner, body_id: u32) -> (pos: [3]f32, rot: quaternion128, ok: bool) {
	if r == nil || int(body_id) >= len(r.read_bodies) do return {}, quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)), false
	s := r.read_bodies[body_id]
	return s.pos, s.rot, s.active
}
