package engine

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:math/linalg"
import core "haati:engine/core"

// =============================================================================
// NavMeshAgent Component — A* Path Following (2.5D Ground + 3D Flying) & Steering
// =============================================================================

@(component={max=1024, menu="AI/NavMeshAgent"})
@(typ_guid={guid = "7a4e91c2-5b8d-4f13-9c62-3d8a1e5b7f40"})
NavMeshAgent :: struct {
	using base: CompData,

	speed:             f32,
	stopping_distance: f32,
	radius:            f32,
	auto_orient:       bool,
	is_flying:         bool,
	invoker_radius:    f32,
	target_position:   [3]f32,
	has_destination:   bool,

	waypoints:            [dynamic][3]f32 `json:"-" inspect:"-"`,
	waypoint_idx:         int `json:"-" inspect:"-"`,
	arrived:              bool `json:"-" inspect:"-"`,
	nav_version:          u64 `json:"-" inspect:"-"`,
	async_path_in_flight: bool `json:"-" inspect:"-"`,
	async_request_id:     u64 `json:"-" inspect:"-"`,
}

Nav_Controller_Move_Proc :: #type proc(owner: Transform_Handle, desired_horizontal_vel: [3]f32, dt: f32) -> bool

@(private = "file")
_nav_controller_mover: Nav_Controller_Move_Proc

// Registers an optional physics character-controller driver hook so agents attached to a controller move via swept velocity instead of teleporting.
nav_agent_register_controller_mover :: proc(cb: Nav_Controller_Move_Proc) {
	_nav_controller_mover = cb
}

reset_NavMeshAgent :: proc(comp: ^NavMeshAgent) {
	cleanup_NavMeshAgent(comp)
	comp.speed             = 4.5
	comp.stopping_distance = 0.25
	comp.radius            = 0.35
	comp.auto_orient       = true
}

cleanup_NavMeshAgent :: proc(comp: ^NavMeshAgent) {
	if comp == nil do return
	if comp.waypoints != nil {
		delete(comp.waypoints)
		comp.waypoints = nil
	}
	comp_zero(comp)
}

on_destroy_NavMeshAgent :: proc(comp: ^NavMeshAgent) {
	if comp == nil do return
	if comp.waypoints != nil {
		delete(comp.waypoints)
		comp.waypoints = nil
	}
}

@(private = "file")
_Nav_Async_Path_Job :: struct {
	req_id:       u64,
	owner:        Transform_Handle,
	start:        [3]f32,
	goal:         [3]f32,
	agent_radius: f32,
	is_flying:    bool,
	out_path:     [][3]f32,
	ok:           bool,
	nav_version:  u64,
	fence:        core.Job_Fence,
	done:         bool,
}

@(private = "file")
_nav_async_state: struct {
	jobs:        [dynamic]^_Nav_Async_Path_Job,
	next_req_id: u64,
}

@(private = "file")
_nav_async_path_worker :: proc(user_data: rawptr) {
	job := cast(^_Nav_Async_Path_Job)user_data
	if job == nil do return
	defer intrinsics.atomic_store_explicit(&job.done, true, .Release)

	if job.is_flying {
		if nav3d_chunk_count() > 0 {
			job.nav_version = nav3d_version()
			pts, ok := nav3d_find_path(job.start, job.goal, max(job.agent_radius, f32(0.35)), runtime.default_allocator())
			job.out_path = pts
			job.ok = ok && len(pts) > 0
		} else {
			pts := make([][3]f32, 1, runtime.default_allocator())
			pts[0] = job.goal
			job.out_path = pts
			job.ok = true
		}
		return
	}

	nm := navmesh_read_lock()
	defer navmesh_read_unlock()
	if nm != nil {
		job.nav_version = nm.version
		pts, ok := navmesh_find_path(nm, job.start, job.goal, runtime.default_allocator(), max(job.agent_radius, f32(0.0)))
		job.out_path = pts
		job.ok = ok && len(pts) > 0
	} else {
		pts := make([][3]f32, 1, runtime.default_allocator())
		pts[0] = job.goal
		job.out_path = pts
		job.ok = true
	}
}

@(private = "file")
_nav_agents_harvest_async :: proc(w: ^World) {
	if _nav_async_state.jobs == nil do return
	for i := len(_nav_async_state.jobs) - 1; i >= 0; i -= 1 {
		job := _nav_async_state.jobs[i]
		if !intrinsics.atomic_load_explicit(&job.done, .Acquire) do continue
		core.job_wait(&job.fence, assist_bg = true)
		ordered_remove(&_nav_async_state.jobs, i)

		if w != nil && pool_valid(&w.transforms, Handle(job.owner)) {
			_, agent := transform_get_comp(job.owner, NavMeshAgent)
			if agent != nil && agent.async_request_id == job.req_id {
				agent.async_path_in_flight = false
				agent.nav_version = job.nav_version
				if job.ok && len(job.out_path) > 0 {
					prev_alloc := context.allocator
					context.allocator = runtime.default_allocator()
					if agent.waypoints == nil {
						agent.waypoints = make([dynamic][3]f32, 0, len(job.out_path))
					} else {
						clear(&agent.waypoints)
					}
					for pt in job.out_path {
						append(&agent.waypoints, pt)
					}
					context.allocator = prev_alloc
					agent.waypoint_idx = len(agent.waypoints) > 1 ? 1 : 0
				} else if len(agent.waypoints) == 0 {
					agent.has_destination = false
				}
			}
		}

		if job.out_path != nil {
			delete(job.out_path, runtime.default_allocator())
		}
		free(job, runtime.default_allocator())
	}
}

// Dispatches an async worker pathfinding request for ground (2.5D) or flying (3D) agents.
nav_agent_request_path_async :: proc(w: ^World, tH: Transform_Handle, goal: [3]f32) -> bool {
	if w == nil || !pool_valid(&w.transforms, Handle(tH)) do return false
	_, agent := transform_get_comp(tH, NavMeshAgent)
	if agent == nil do return false

	tw := transform_world(tH)
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	if _nav_async_state.jobs == nil {
		_nav_async_state.jobs = make([dynamic]^_Nav_Async_Path_Job, 0, 16)
	}
	_nav_async_state.next_req_id += 1
	req_id := _nav_async_state.next_req_id

	agent.target_position      = goal
	agent.has_destination      = true
	agent.arrived              = false
	agent.async_path_in_flight = true
	agent.async_request_id     = req_id

	job := new(_Nav_Async_Path_Job)
	job.req_id       = req_id
	job.owner        = tH
	job.start        = tw.position
	job.goal         = goal
	job.agent_radius = max(agent.radius, f32(0.0))
	job.is_flying    = agent.is_flying

	append(&_nav_async_state.jobs, job)
	core.job_dispatch(_nav_async_path_worker, job, &job.fence, lane = .Background)
	return true
}

// Synchronously waits for all in-flight async agent pathfinding jobs and applies them.
nav_agents_flush_async :: proc() {
	if _nav_async_state.jobs == nil do return
	for job in _nav_async_state.jobs {
		core.job_wait(&job.fence, assist_bg = true)
	}
	_nav_agents_harvest_async(ctx_world())
}

nav_agents_reset_async :: proc() {
	if _nav_async_state.jobs != nil {
		for job in _nav_async_state.jobs {
			core.job_wait(&job.fence, assist_bg = true)
			if job.out_path != nil {
				delete(job.out_path, runtime.default_allocator())
			}
			free(job, runtime.default_allocator())
		}
		delete(_nav_async_state.jobs)
		_nav_async_state.jobs = nil
	}
	_nav_async_state.next_req_id = 0
}

@(phase={key=ExitingPlayMode})
_nav_agents_on_exit_play :: proc() {
	nav_agents_reset_async()
}

@(phase={key=Shutdown})
_nav_agents_on_shutdown :: proc() {
	nav_agents_reset_async()
}

nav_agent_set_destination :: proc(w: ^World, tH: Transform_Handle, goal: [3]f32) -> bool {
	if w == nil || !pool_valid(&w.transforms, Handle(tH)) do return false
	_, agent := transform_get_comp(tH, NavMeshAgent)
	if agent == nil do return false

	tw := transform_world(tH)
	context.allocator = runtime.default_allocator()
	if agent.waypoints == nil {
		agent.waypoints = make([dynamic][3]f32, 0, 8)
	} else {
		clear(&agent.waypoints)
	}
	agent.waypoint_idx         = 0
	agent.target_position      = goal
	agent.has_destination      = true
	agent.arrived              = false
	agent.async_path_in_flight = false
	_nav_async_state.next_req_id += 1
	agent.async_request_id     = _nav_async_state.next_req_id

	if agent.is_flying {
		if nav3d_chunk_count() > 0 {
			agent.nav_version = nav3d_version()
			path, ok := nav3d_find_path(tw.position, goal, max(agent.radius, f32(0.35)), context.temp_allocator)
			if !ok || len(path) == 0 {
				agent.has_destination = false
				return false
			}
			for pt in path {
				append(&agent.waypoints, pt)
			}
		} else {
			append(&agent.waypoints, goal)
		}
		return true
	}

	nm := navmesh_read_lock()
	defer navmesh_read_unlock()
	if nm != nil {
		agent.nav_version = nm.version
		path, ok := navmesh_find_path(nm, tw.position, goal, context.temp_allocator, max(agent.radius, 0.0))
		if !ok || len(path) == 0 {
			agent.has_destination = false
			return false
		}
		for pt in path {
			append(&agent.waypoints, pt)
		}
	} else {
		append(&agent.waypoints, goal)
	}
	return true
}

nav_agent_has_arrived :: proc(w: ^World, tH: Transform_Handle) -> bool {
	if w == nil || !pool_valid(&w.transforms, Handle(tH)) do return false
	_, agent := transform_get_comp(tH, NavMeshAgent)
	if agent == nil do return false
	return agent.arrived
}

@(update={order=50})
nav_agents_update :: proc(dt: f32) {
	w := ctx_world()
	if w == nil do return
	_nav_agents_harvest_async(w)

	pool := nav_mesh_agents(w)
	if pool == nil do return

	cur_nav2d_ver := navmesh_active_version()
	cur_nav3d_ver := nav3d_version()

	it := pool_iterator(pool)
	for agent, _ in pool_next(&it) {
		if !agent.enabled || !agent.has_destination || agent.arrived do continue
		if !pool_valid(&w.transforms, Handle(agent.owner)) do continue

		if agent.async_path_in_flight && len(agent.waypoints) == 0 {
			continue
		}

		cur_ver := agent.is_flying ? cur_nav3d_ver : cur_nav2d_ver
		if !agent.async_path_in_flight && cur_ver != 0 && cur_ver != agent.nav_version {
			_ = nav_agent_request_path_async(w, agent.owner, agent.target_position)
		}

		if len(agent.waypoints) == 0 || agent.waypoint_idx >= len(agent.waypoints) {
			agent.arrived = true
			agent.has_destination = false
			if _nav_controller_mover != nil && !agent.is_flying do _ = _nav_controller_mover(agent.owner, {}, dt)
			continue
		}

		obj_dt := transform_dt(agent.owner, dt)
		if obj_dt <= 1e-6 do continue
		rem_move := max(agent.speed, 0.0) * obj_dt
		stop_d := max(agent.stopping_distance, 0.05)

		tw := transform_world(agent.owner)
		cur_pos := tw.position
		moved_dir: [3]f32

		if _nav_controller_mover != nil && !agent.is_flying {
			for agent.waypoint_idx < len(agent.waypoints) {
				wp := agent.waypoints[agent.waypoint_idx]
				delta := wp - cur_pos
				dist_xz := math.sqrt(delta.x * delta.x + delta.z * delta.z)
				dist := max(linalg.length(delta), dist_xz)
				is_last := agent.waypoint_idx == len(agent.waypoints) - 1
				if is_last && dist <= stop_d {
					agent.arrived = true
					agent.has_destination = false
					break
				}
				if !is_last && dist_xz <= max(stop_d * 0.5, 0.1) {
					agent.waypoint_idx += 1
					continue
				}
				if dist <= 1e-4 {
					agent.waypoint_idx += 1
					continue
				}
				break
			}
			desired_vel: [3]f32
			if !agent.arrived && agent.waypoint_idx < len(agent.waypoints) {
				wp := agent.waypoints[agent.waypoint_idx]
				flat := [3]f32{wp.x - cur_pos.x, 0, wp.z - cur_pos.z}
				flat_len := linalg.length(flat)
				if flat_len > 1e-4 {
					moved_dir = flat / flat_len
					desired_vel = moved_dir * max(agent.speed, 0.0)
				}
			}
			if _nav_controller_mover(agent.owner, desired_vel, obj_dt) {
				if agent.auto_orient && linalg.length2(moved_dir) > 1e-6 {
					yaw := math.atan2(moved_dir.x, moved_dir.z)
					q := quat_from_native(linalg.quaternion_angle_axis(yaw, [3]f32{0, 1, 0}))
					transform_set_world_rotation(agent.owner, q)
				}
				continue
			}
		}

		for rem_move > 1e-6 && agent.waypoint_idx < len(agent.waypoints) {
			wp := agent.waypoints[agent.waypoint_idx]
			delta := wp - cur_pos
			dist := linalg.length(delta)
			is_last := agent.waypoint_idx == len(agent.waypoints) - 1
			if is_last && dist <= stop_d {
				agent.arrived = true
				agent.has_destination = false
				break
			}
			if dist <= 1e-4 {
				agent.waypoint_idx += 1
				continue
			}
			dir := delta / dist
			moved_dir = dir
			if !is_last && dist <= rem_move {
				cur_pos = wp
				rem_move -= dist
				agent.waypoint_idx += 1
			} else if is_last && (dist - stop_d) <= rem_move {
				advance := max(dist - stop_d, 0.0)
				cur_pos += dir * advance
				agent.arrived = true
				agent.has_destination = false
				break
			} else {
				cur_pos += dir * rem_move
				rem_move = 0
			}
		}

		transform_set_world_position(agent.owner, cur_pos)
		if agent.auto_orient {
			flat := [3]f32{moved_dir.x, 0, moved_dir.z}
			if linalg.length2(flat) > 1e-6 {
				yaw := math.atan2(flat.x, flat.z)
				q := quat_from_native(linalg.quaternion_angle_axis(yaw, [3]f32{0, 1, 0}))
				transform_set_world_rotation(agent.owner, q)
			}
		}
	}
}
