package cad_csg

// Async CSG blast jobs, `csg_trigger_blast`, `csg_fixed_step`, blast FX, volume-role gizmos & shutdown.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:sync"
import "core:time"
import engine "haati:engine"
import gfx "haati:engine/gfx"
import "haati:engine/gizmos"
import physics3d "haati:packages/physics3d"
import sdf "haati:packages/physics_sdf"

// ============================================================================
// ASYNC WORKER & VISUAL LATENCY MASKING STATE
// ============================================================================

CSG_Async_Chunk_Input :: struct {
	coord:                [3]i32,
	aabb_min:             [3]f32,
	aabb_max:             [3]f32,
	neighbor_face_mask:   u8,
	destructible_hulls:   [dynamic]CSG_Convex,
	indestructible_hulls: [dynamic]CSG_Convex,
	neighbor_hulls:       [dynamic]CSG_Convex,
	voxel_grid64:         ^CSG_Voxel_Grid64,
}

CSG_Async_Blast_Job :: struct {
	volume_owner:      engine.Transform_Handle,
	world_id:          u64,
	blast_gen:         u64,
	local_blast_pos:   [3]f32,
	world_blast_pos:   [3]f32,
	blast_radius:      f32,
	blast_impulse:     f32,
	blast_jaggedness:  f32,
	anchor_min_y:      f32,
	has_floor_anchor:  bool,
	scorch_color:      [4]u8,
	blast_mat_slot:    u8,
	stamp_shape:       CSG_Stamp_Shape,
	stamp_quality:     u8,
	vol_kind:          CSG_Volume_Kind,
	inv_bone_scale:    f32,
	is_voxel_sdf:      bool,
	is_dynamic:        bool,
	need_coarse_hulls: bool,
	white_vcol:        bool,
	spawn_debris:      bool,
	stamp_rot:         quaternion128,
	stamp_half_size:   [3]f32,
	seed:              u32,
	touched_chunks:    [dynamic]CSG_Async_Chunk_Input,
}

CSG_Async_Chunk_Output :: struct {
	coord:                [3]i32,
	destructible_hulls:   [dynamic]CSG_Convex,
	indestructible_hulls: [dynamic]CSG_Convex,
	voxel_grid64:         ^CSG_Voxel_Grid64,
	coarse_hulls_dirty:   bool,
	verts:                [dynamic]gfx.Vertex,
	indices:              [dynamic]u32,
	submeshes:            [dynamic]engine.Mesh_Submesh,
}

CSG_Async_Blast_Result :: struct {
	volume_owner:     engine.Transform_Handle,
	world_id:         u64,
	blast_gen:        u64,
	world_blast_pos:  [3]f32,
	blast_radius:     f32,
	blast_impulse:    f32,
	seed:             u32,
	spawn_debris:     bool,
	chunk_outputs:    [dynamic]CSG_Async_Chunk_Output,
	detached_islands: [dynamic]CSG_Detached_Island,
}

// Red Faction style immediate visual explosion/dust effect (masks 1-2 frame async CSG swap)
CSG_Blast_FX :: struct {
	world_pos: [3]f32,
	radius:    f32,
	age:       f32,
	duration:  f32,
	seed:      u32,
}

// Live dynamic debris entity tracked for automatic cleanup once `ttl` expires
CSG_Active_Debris :: struct {
	tH:        engine.Transform_Handle,
	mesh_guid: engine.Asset_GUID,
	body_id:   physics3d.BodyID,
	ttl:       f32,
}

@(private = "file")
_CSG_Pending_Blast :: struct {
	volume_owner:    engine.Transform_Handle,
	world_id:        u64,
	blast_gen:       u64,
	local_pos:       [3]f32,
	world_pos:       [3]f32,
	local_rot:       quaternion128,
	local_half:      [3]f32,
	eff_radius:      f32,
	local_world_rad: f32,
	impulse:         f32,
	jaggedness:      f32,
	scorch_col:      [4]u8,
	blast_slot:      u8,
	shape:           CSG_Stamp_Shape,
	stamp_q:         u8,
	seed:            u32,
	emit_fx:         bool,
	use_vox_sdf:     bool,
}

@(private = "file")
_worker_state: struct {
	mutex:           sync.Mutex,
	running:         bool,
	in_flight_fence: engine.Job_Fence,
	results:         [dynamic]CSG_Async_Blast_Result,
	pending_blasts:  [dynamic]_CSG_Pending_Blast,
	blast_fx:        [dynamic]CSG_Blast_FX,
	debris_list:     [dynamic]CSG_Active_Debris,
	blast_Links:     u32,
}

// Synchronizes `vol.physics_world_id` and `vol.physics_world_gen` to the live `SDF_World` epoch.
// Clears stale handle slots ONLY when migrating from a previous non-zero world/generation.
@(private = "package")
_csg_sync_volume_world_epoch :: proc(vol: ^CSGVolume, w: ^engine.World) {
	if vol == nil || w == nil || !physics3d._state.world_ready do return
	cur_pgen := physics3d._state.world_generation
	if vol.physics_world_id != w.id || vol.physics_world_gen != cur_pgen {
		if vol.physics_world_id != 0 {
			for _, ch in vol.chunks {
				if ch != nil {
					ch.static_body = 0
					ch.dirty_physics = true
				}
			}
			vol.dynamic_body = 0
			vol.faker_static_body = 0
			vol.runtime_flags -= {.Has_Physics_Sync}
		}
		vol.physics_world_id  = w.id
		vol.physics_world_gen = cur_pgen
	}
}

// Detaches all live SDF physics bodies owned by a disabled/deactivated `CSGVolume`.
@(private = "package")
_csg_detach_all_volume_bodies :: proc(vol: ^CSGVolume, w: ^engine.World) {
	if vol == nil do return
	same_epoch := w != nil && physics3d._state.world_ready &&
	              vol.physics_world_id == w.id &&
	              vol.physics_world_gen == physics3d._state.world_generation
	if same_epoch {
		if physics3d.is_body_valid(vol.dynamic_body) do _csg_remove_sdf_body(&vol.dynamic_body)
		if physics3d.is_body_valid(vol.faker_static_body) do _csg_remove_sdf_body(&vol.faker_static_body)
		for _, ch in vol.chunks {
			if ch != nil && physics3d.is_body_valid(ch.static_body) {
				_csg_remove_sdf_body(&ch.static_body)
				ch.dirty_physics = true
			}
		}
	} else {
		vol.dynamic_body = 0
		vol.faker_static_body = 0
		for _, ch in vol.chunks {
			if ch != nil {
				ch.static_body = 0
				ch.dirty_physics = true
			}
		}
		vol.physics_world_id = 0
		vol.physics_world_gen = 0
	}
	vol.runtime_flags -= {.Has_Physics_Sync}
}
@(private = "file")
_free_async_chunk_output :: proc(co: ^CSG_Async_Chunk_Output) {
	if co == nil do return
	for &h in co.destructible_hulls do convex_destroy(&h)
	delete(co.destructible_hulls)
	co.destructible_hulls = nil
	for &h in co.indestructible_hulls do convex_destroy(&h)
	delete(co.indestructible_hulls)
	co.indestructible_hulls = nil
	if co.voxel_grid64 != nil {
		csg_voxel64_free(co.voxel_grid64)
		co.voxel_grid64 = nil
	}
	delete(co.verts)
	co.verts = nil
	delete(co.indices)
	co.indices = nil
	delete(co.submeshes)
	co.submeshes = nil
}

@(private = "file")
_free_detached_island :: proc(isl: ^CSG_Detached_Island) {
	if isl == nil do return
	for &h in isl.hulls do convex_destroy(&h)
	delete(isl.hulls)
	isl.hulls = nil
}

@(private = "file")
_free_async_blast_result :: proc(res: ^CSG_Async_Blast_Result) {
	if res == nil do return
	for &co in res.chunk_outputs {
		_free_async_chunk_output(&co)
	}
	delete(res.chunk_outputs)
	res.chunk_outputs = nil
	for &isl in res.detached_islands {
		_free_detached_island(&isl)
	}
	delete(res.detached_islands)
	res.detached_islands = nil
}

@(private = "file")
_extract_floating_convex_islands :: proc(
	hulls:                ^[dynamic]CSG_Convex,
	indestructible_hulls: []CSG_Convex,
	neighbor_hulls:       []CSG_Convex,
	anchor_min_y:         f32,
	has_floor_anchor:     bool,
	out_islands:          ^[dynamic]CSG_Detached_Island,
	alloc:                runtime.Allocator,
) {
	n := len(hulls^)
	if n <= 1 || out_islands == nil do return

	comp_id := make([]int, n, context.temp_allocator)
	for i in 0 ..< n do comp_id[i] = -1
	q := make([dynamic]int, 0, n, context.temp_allocator)

	Comp_Info :: struct {
		anchored: bool,
		vol_sum:  f32,
		count:    int,
	}
	comps := make([dynamic]Comp_Info, 0, 8, context.temp_allocator)
	floor_y := anchor_min_y + 0.08
	any_anchored := false
	max_vol_ci := 0

	for i in 0 ..< n {
		if comp_id[i] >= 0 do continue
		ci := len(comps)
		info := Comp_Info{}
		clear(&q)
		comp_id[i] = ci
		append(&q, i)
		head := 0
		for head < len(q) {
			u := q[head]
			head += 1
			hu := &hulls^[u]
			ext := hu.aabb_max - hu.aabb_min
			info.vol_sum += max(ext.x, 0.01) * max(ext.y, 0.01) * max(ext.z, 0.01)
			info.count += 1
			if !info.anchored {
				if has_floor_anchor && hu.aabb_min.y <= floor_y {
					info.anchored = true
				}
				if !info.anchored {
					for &ih in indestructible_hulls {
						if convex_touches(hu^, ih, 0.04) { info.anchored = true; break }
					}
				}
				if !info.anchored {
					for &nh in neighbor_hulls {
						if convex_touches(hu^, nh, 0.04) { info.anchored = true; break }
					}
				}
			}
			for v in 0 ..< n {
				if comp_id[v] >= 0 do continue
				if convex_touches(hu^, hulls^[v], 0.04) {
					comp_id[v] = ci
					append(&q, v)
				}
			}
		}
		if info.anchored do any_anchored = true
		append(&comps, info)
		if info.vol_sum > comps[max_vol_ci].vol_sum do max_vol_ci = ci
	}

	if len(comps) <= 1 do return
	if !any_anchored {
		comps[max_vol_ci].anchored = true
	}

	// Build detached islands for every unanchored connected component
	for ci in 0 ..< len(comps) {
		if comps[ci].anchored || len(out_islands^) >= 6 do continue
		sum_c := [3]f32{0, 0, 0}
		w_sum := f32(0)
		for i in 0 ..< n {
			if comp_id[i] != ci do continue
			h := &hulls^[i]
			ext := h.aabb_max - h.aabb_min
			w := max(ext.x * ext.y * ext.z, 1e-4)
			sum_c += (h.aabb_min + h.aabb_max) * (0.5 * w)
			w_sum += w
		}
		if w_sum <= 1e-6 do continue
		local_com := sum_c / w_sum
		ihulls := make([dynamic]CSG_Convex, 0, comps[ci].count, alloc)
		for i in 0 ..< n {
			if comp_id[i] != ci do continue
			ch := convex_clone(hulls^[i], alloc)
			for &pl in ch.planes {
				pl.dist -= linalg.dot(pl.normal, local_com)
			}
			ch.aabb_min -= local_com
			ch.aabb_max -= local_com
			append(&ihulls, ch)
		}
		append(out_islands, CSG_Detached_Island{
			local_com   = local_com,
			voxel_count = max(comps[ci].count * 64, 64),
			hulls       = ihulls,
		})
	}

	// Remove detached hulls from parent chunk
	for i := n - 1; i >= 0; i -= 1 {
		if !comps[comp_id[i]].anchored {
			convex_destroy(&hulls^[i])
			ordered_remove(hulls, i)
		}
	}
}

@(private = "file")
_execute_blast_job :: proc(job: ^CSG_Async_Blast_Job) -> CSG_Async_Blast_Result {
	prev_alloc := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev_alloc

	res := CSG_Async_Blast_Result{
		volume_owner     = job.volume_owner,
		world_id         = job.world_id,
		blast_gen        = job.blast_gen,
		world_blast_pos  = job.world_blast_pos,
		blast_radius     = job.blast_radius,
		blast_impulse    = job.blast_impulse,
		seed             = job.seed,
		spawn_debris     = job.spawn_debris,
		chunk_outputs    = make([dynamic]CSG_Async_Chunk_Output, 0, len(job.touched_chunks), alloc),
		detached_islands = make([dynamic]CSG_Detached_Island, 0, 4, alloc),
	}

	jaggedness := job.blast_jaggedness
	scorch_col := job.scorch_color if job.scorch_color[3] > 0 else [4]u8{88, 80, 74, 255}
	b_slot     := job.blast_mat_slot if job.blast_mat_slot > 0 else u8(1)
	half_size  := job.stamp_half_size
	if half_size.x <= 1e-4 && half_size.y <= 1e-4 && half_size.z <= 1e-4 {
		half_size = {job.blast_radius, job.blast_radius, job.blast_radius}
	}
	stamp_q := job.stamp_quality if job.stamp_quality > 0 else u8(128)

	if job.is_voxel_sdf {
		sun_vec := [3]f32{0, 0, 0}
		for &in_ch in job.touched_chunks {
			out_ch := CSG_Async_Chunk_Output{
				coord                = in_ch.coord,
				destructible_hulls   = in_ch.destructible_hulls,
				indestructible_hulls = in_ch.indestructible_hulls,
				verts                = make([dynamic]gfx.Vertex, 0, 128, alloc),
				indices              = make([dynamic]u32, 0, 256, alloc),
				submeshes            = make([dynamic]engine.Mesh_Submesh, 0, 2, alloc),
			}
			grid := in_ch.voxel_grid64
			in_ch.voxel_grid64 = nil
			if grid == nil {
				grid = csg_voxel64_init_fcsg_from_hulls(
					out_ch.destructible_hulls[:],
					in_ch.aabb_min,
					in_ch.aabb_max,
					alloc,
					in_ch.neighbor_hulls[:],
					job.white_vcol,
				)
			}
			for &nh in in_ch.neighbor_hulls do convex_destroy(&nh)
			delete(in_ch.neighbor_hulls)
			in_ch.neighbor_hulls = nil

			if grid != nil {
				_ = csg_voxel64_carve_stamp(
					grid,
					job.stamp_shape,
					job.local_blast_pos,
					job.stamp_rot,
					half_size,
					stamp_q,
					job.seed,
					jaggedness,
					scorch_col,
					b_slot,
					defer_crumb_prune = true,
				)
				_ = csg_voxel64_extract_floating_islands(
					grid,
					out_ch.indestructible_hulls[:],
					job.anchor_min_y,
					job.has_floor_anchor && !job.is_dynamic,
					in_ch.neighbor_face_mask,
					32,
					&res.detached_islands,
					alloc,
				)
				if job.need_coarse_hulls {
					csg_voxel64_build_coarse_hulls(grid, &out_ch.destructible_hulls, alloc)
					out_ch.coarse_hulls_dirty = false
				} else {
					out_ch.coarse_hulls_dirty = true
				}
				csg_voxel64_triangulate_fcsg_chunk(
					grid,
					out_ch.indestructible_hulls[:],
					&out_ch.verts,
					&out_ch.indices,
					&out_ch.submeshes,
					sun_vec,
					job.white_vcol,
				)
				out_ch.voxel_grid64 = grid
			}
			append(&res.chunk_outputs, out_ch)
			in_ch.destructible_hulls = nil
			in_ch.indestructible_hulls = nil
		}
		delete(job.touched_chunks)
		return res
	}

	cutter: CSG_Convex
	ok: bool
	if job.stamp_shape == .Sphere && stamp_q == 128 &&
	   abs(half_size.x - half_size.y) < 1e-3 && abs(half_size.x - half_size.z) < 1e-3 &&
	   jaggedness > 0.001 {
		cutter, ok = csg_make_blast_convex(
			job.local_blast_pos,
			half_size.x,
			job.seed,
			jaggedness,
			scorch_col,
			alloc,
			b_slot,
		)
	} else {
		cutter, ok = csg_make_stamp_convex(
			job.stamp_shape,
			job.local_blast_pos,
			job.stamp_rot,
			half_size,
			stamp_q,
			job.seed,
			jaggedness,
			scorch_col,
			alloc,
			b_slot,
		)
	}
	defer if ok do convex_destroy(&cutter)

	for &in_ch in job.touched_chunks {
		if in_ch.voxel_grid64 != nil {
			csg_voxel64_free(in_ch.voxel_grid64)
			in_ch.voxel_grid64 = nil
		}

		out_ch := CSG_Async_Chunk_Output{
			coord                = in_ch.coord,
			destructible_hulls   = in_ch.destructible_hulls,
			indestructible_hulls = in_ch.indestructible_hulls,
			verts                = make([dynamic]gfx.Vertex, 0, 128, alloc),
			indices              = make([dynamic]u32, 0, 256, alloc),
			submeshes            = make([dynamic]engine.Mesh_Submesh, 0, 2, alloc),
		}

		if ok {
			is_ghoul := job.vol_kind == .Ghoul_Bone
			inv_bs := max(job.inv_bone_scale, f32(1e-4))
			min_ext := is_ghoul ? (f32(0.004) * inv_bs) : f32(0.004)
			convex_list_subtract(&out_ch.destructible_hulls, cutter, alloc, allow_vaporize = !is_ghoul, min_extent = min_ext)
			if len(out_ch.destructible_hulls) <= 36 {
				_ = csg_clean_and_simplify_hulls(&out_ch.destructible_hulls, alloc, min_extent = min_ext)
			} else {
				prune_ext := is_ghoul ? min_ext : f32(0.006)
				for hi := len(out_ch.destructible_hulls) - 1; hi >= 0; hi -= 1 {
					if !convex_rebuild_bounds_and_prune(&out_ch.destructible_hulls[hi], prune_redundant = false, min_extent = prune_ext) {
						convex_destroy(&out_ch.destructible_hulls[hi])
						ordered_remove(&out_ch.destructible_hulls, hi)
					}
				}
			}
			// Never run world-Y-anchored floating-island extraction on `.Ghoul_Bone` volumes:
			// bones live inside animated skeletons where local Y may point distally and spawning
			// visible dynamic `.Brush_Volume` blocks under skeleton bones corrupts the rig!
			if !is_ghoul {
				_extract_floating_convex_islands(
					&out_ch.destructible_hulls,
					out_ch.indestructible_hulls[:],
					in_ch.neighbor_hulls[:],
					job.anchor_min_y,
					job.has_floor_anchor && !job.is_dynamic,
					&res.detached_islands,
					alloc,
				)
			}
		}

		combined := make([dynamic]CSG_Convex, 0, len(out_ch.destructible_hulls) + len(out_ch.indestructible_hulls), context.temp_allocator)
		append(&combined, ..out_ch.destructible_hulls[:])
		append(&combined, ..out_ch.indestructible_hulls[:])
		csg_triangulate_hulls(combined[:], &out_ch.verts, &out_ch.indices, &out_ch.submeshes, {}, in_ch.neighbor_hulls[:], job.white_vcol)

		for &nh in in_ch.neighbor_hulls do convex_destroy(&nh)
		delete(in_ch.neighbor_hulls)
		in_ch.neighbor_hulls = nil

		append(&res.chunk_outputs, out_ch)
		in_ch.destructible_hulls = nil
		in_ch.indestructible_hulls = nil
	}
	delete(job.touched_chunks)
	return res
}

@(private = "file")
_csg_blast_job_worker :: proc(raw: rawptr) {
	job := cast(^CSG_Async_Blast_Job)raw
	if job == nil do return
	res := _execute_blast_job(job)
	free(job, runtime.default_allocator())
	sync.lock(&_worker_state.mutex)
	if _worker_state.running {
		append(&_worker_state.results, res)
	} else {
		prev := context.allocator
		context.allocator = runtime.default_allocator()
		_free_async_blast_result(&res)
		context.allocator = prev
	}
	sync.unlock(&_worker_state.mutex)
}

@(private = "file")
_ensure_worker_started :: proc() {
	sync.lock(&_worker_state.mutex)
	defer sync.unlock(&_worker_state.mutex)
	if _worker_state.running do return
	prev := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev
	_worker_state.results = make([dynamic]CSG_Async_Blast_Result, alloc)
	_worker_state.blast_fx = make([dynamic]CSG_Blast_FX, alloc)
	_worker_state.debris_list = make([dynamic]CSG_Active_Debris, alloc)
	_worker_state.running = true
}

@(private = "package")
_csg_worker_fence :: proc() -> ^engine.Job_Fence {
	_ensure_worker_started()
	return &_worker_state.in_flight_fence
}

// Ensures any queued or in-flight async blast jobs finish and commit to `vol.chunks`
// before a new blast snapshots `ch.destructible_hulls`, so rapid-fire blast spam never drops a crater
// or overwrites newer craters with an older in-flight snapshot ("turning back time")!
@(private = "package")
_flush_in_flight_worker_blasts :: proc() {
	if !_worker_state.running do return
	engine.job_wait(&_worker_state.in_flight_fence, assist_bg = true)
	csg_drain_completed_results(drain_all = true)
}

// Public flush helper so callers/tests can deterministically wait for all in-flight async CSG
// blasts & 64^3 voxel carves on IronLane `.Background` workers to finish and commit.
csg_flush_async_blasts :: proc() {
	_flush_in_flight_worker_blasts()
}

// Enqueues a Red Faction style runtime boolean blast at `world_pos` with `radius`.
// - Spawns immediate visual shockwave/dust particles on frame T0 to hide the 1-frame async latency.
// - Dispatches the touched 8m^3 chunks (both polyhedral CSG and `.Lazy_Voxel_SDF` 64^3) to IronLane `.Background` workers.
csg_trigger_blast :: proc(
	world_pos:             [3]f32,
	radius:                f32 = 1.6,
	impulse:               f32 = 12.0,
	cut_material_override: engine.Asset_GUID = {},
	cut_albedo_override:   [4]u8 = {0, 0, 0, 0},
	target_owner:          engine.Transform_Handle = {},
) -> int {
	r := max(radius, f32(0.05))
	return csg_apply_stamp_core(
		shape                 = .Sphere,
		world_pos             = world_pos,
		world_rot             = quaternion128(1),
		world_size            = {r * 2.0, r * 2.0, r * 2.0},
		quality               = 128,
		impulse               = impulse,
		emit_fx               = true,
		ignore_yield          = false,
		jaggedness_override   = -1.0,
		cut_material_override = cut_material_override,
		cut_albedo_override   = cut_albedo_override,
		target_owner          = target_owner,
	)
}

// Shared carving core for blasts (`csg_trigger_blast`), pure gameplay geometric stamps (`destruct_mesh_stamp`),
// and physics-aware impact craters (`destruct_mesh_stamp_impact`).
@(private = "package")
csg_apply_stamp_core :: proc(
	shape:                 CSG_Stamp_Shape,
	world_pos:             [3]f32,
	world_rot:             quaternion128,
	world_size:            [3]f32,
	quality:               u8 = 128,
	impulse:               f32 = 12.0,
	emit_fx:               bool = true,
	ignore_yield:          bool = false,
	jaggedness_override:   f32 = -1.0,
	cut_material_override: engine.Asset_GUID = {},
	cut_albedo_override:   [4]u8 = {0, 0, 0, 0},
	target_owner:          engine.Transform_Handle = {},
) -> int {
	w := engine.ctx_world()
	if w == nil do return 0
	_ensure_worker_started()

	// Drain any completed or in-flight async blasts before snapshotting chunk hulls / 64^3 grids
	// so rapid-fire blast/stamp spam always carves cumulatively into the latest geometry!
	_flush_in_flight_worker_blasts()

	prev_alloc := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev_alloc

	_worker_state.blast_Links += 1
	seed := _worker_state.blast_Links * 2654435761 + u32(transmute(u32)world_pos.x)

	safe_size := [3]f32{
		max(abs(world_size.x), f32(0.10)),
		max(abs(world_size.y), f32(0.10)),
		max(abs(world_size.z), f32(0.10)),
	}
	world_half := safe_size * 0.5
	radius := max(world_half.x, max(world_half.y, world_half.z))
	stamp_q := quality if quality > 0 else u8(128)
	w_rot := world_rot
	if linalg.length2(w_rot) < 1e-4 {
		w_rot = quaternion128(1)
	} else {
		w_rot = linalg.normalize(w_rot)
	}

	broadphase_r := max(radius * 4.5, radius + 2.0) if !ignore_yield else max(linalg.length(world_half) * 1.5, radius + 0.5)
	blast_candidates := _csg_gather_sphere_candidates(w, world_pos, broadphase_r, target_owner, context.temp_allocator)

	// 1. Immediate Frame T0 Visual Latency Masking (skipped for pure geometric stamps where `emit_fx == false`)
	if emit_fx && (target_owner == {} || len(blast_candidates) > 0) {
		append(&_worker_state.blast_fx, CSG_Blast_FX{
			world_pos = world_pos,
			radius    = radius,
			age       = 0.0,
			duration  = max(csg_settings.blast_fx_duration_sec, 0.25),
			seed      = seed,
		})
	}
	if emit_fx && target_owner == {} {
		physics3d.rope_cut_at_point(w, world_pos, radius)
	}

	use_async_workers := csg_settings.async_destruction_worker && engine.job_system_worker_count() > 0

	// 2. Process all overlapping CSGVolumes and their 8m^3 spatial chunks
	touched_count := 0
	for cand_h in blast_candidates {
		_, vol := engine.transform_get_comp(cand_h, CSGVolume)
		if vol == nil || !vol.enabled || vol.volume_role != .Solid_Rendered || !engine.transform_active_in_hierarchy(vol.owner) do continue
		if (.Compiled not_in vol.runtime_flags) || len(vol.brush_aabbs) != len(vol.brushes) {
			csg_volume_rebuild(vol)
		}

		tw := engine.transform_world(vol.owner)
		vol_m := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
		vol_det := linalg.determinant(vol_m)
		if math.is_nan(vol_det) || math.is_inf(vol_det, 0) || abs(vol_det) < 1e-15 do continue
		inv_m := linalg.inverse(vol_m)
		lp4 := inv_m * [4]f32{world_pos.x, world_pos.y, world_pos.z, 1.0}
		local_pos := lp4.xyz

		wx := linalg.quaternion128_mul_vector3(w_rot, [3]f32{1, 0, 0})
		wy := linalg.quaternion128_mul_vector3(w_rot, [3]f32{0, 1, 0})
		wz := linalg.quaternion128_mul_vector3(w_rot, [3]f32{0, 0, 1})
		lx_raw := (inv_m * [4]f32{wx.x, wx.y, wx.z, 0.0}).xyz
		ly_raw := (inv_m * [4]f32{wy.x, wy.y, wy.z, 0.0}).xyz
		lz_raw := (inv_m * [4]f32{wz.x, wz.y, wz.z, 0.0}).xyz
		lx_len := max(linalg.length(lx_raw), f32(1e-4))
		ly_len := max(linalg.length(ly_raw), f32(1e-4))
		lz_len := max(linalg.length(lz_raw), f32(1e-4))
		bx := lx_raw / lx_len
		by := ly_raw - bx * linalg.dot(ly_raw, bx)
		by = linalg.normalize0(by)
		if linalg.length2(by) < 0.25 {
			by = linalg.normalize0(linalg.cross(bx, [3]f32{0, 0, 1} if abs(bx.z) < 0.9 else [3]f32{1, 0, 0}))
		}
		bz := linalg.normalize0(linalg.cross(bx, by))
		local_rot := linalg.normalize(linalg.quaternion_from_matrix3_f32(matrix[3, 3]f32{
			bx.x, by.x, bz.x,
			bx.y, by.y, bz.y,
			bx.z, by.z, bz.z,
		}))
		local_half := [3]f32{
			world_half.x * lx_len,
			world_half.y * ly_len,
			world_half.z * lz_len,
		}
		abs_vol_s := [3]f32{max(abs(tw.scale.x), f32(1e-4)), max(abs(tw.scale.y), f32(1e-4)), max(abs(tw.scale.z), f32(1e-4))}
		min_vol_s := min(abs_vol_s.x, min(abs_vol_s.y, abs_vol_s.z))
		local_world_rad := radius / min_vol_s

		eff_radius: f32 = radius
		local_eff_radius: f32 = max(local_half.x, max(local_half.y, local_half.z))
		jaggedness: f32 = 0.0
		scorch_col: [4]u8 = csg_get_material_row(vol.material_preset).scorch_color
		should_fracture := true

		if !ignore_yield {
			res_mult := vol.blast_resistance if vol.blast_resistance > 0.05 else 1.0
			adj_impulse := impulse / res_mult
			adj_radius  := radius / math.sqrt(res_mult)
			sf, er, jag, scol, _ := csg_eval_blast_against_material(vol.material_preset, adj_radius, adj_impulse)
			should_fracture = sf
			scorch_col = scol
			jaggedness = jag
			if should_fracture && radius > 1e-4 {
				scale_r := er / radius
				local_half *= scale_r
				eff_radius = er
				local_eff_radius = er / min_vol_s
			}
		} else {
			eff_radius = max(world_half.x, max(world_half.y, world_half.z))
			local_eff_radius = max(local_half.x, max(local_half.y, local_half.z))
			jaggedness = 0.0
		}

		if jaggedness_override >= 0.0 {
			jaggedness = jaggedness_override
		}

		if !engine.asset_guid_is_empty(cut_material_override) && engine.asset_guid_is_empty(vol.faker_cut_material_guid) {
			vol.faker_cut_material_guid = cut_material_override
		}
		blast_slot := csg_volume_register_cut_material(vol, cut_material_override)
		if cut_albedo_override.a > 0 {
			scorch_col = cut_albedo_override
		} else if !engine.asset_guid_is_empty(cut_material_override) {
			scorch_col = {255, 255, 255, 255}
		}

		if !should_fracture {
			continue
		}

		use_vox_sdf := (vol.destruction_backend == .Lazy_Voxel_SDF && (vol.kind != .Ghoul_Bone))

		// =========================================================================
		// SPARSE 64^3 CUT-ONLY `.FMESH` STAMP / BLAST PATH
		// =========================================================================
		if use_vox_sdf && _faker_mesh_eligible(vol) {
			faker_wlock := physics3d.physics_write_lock() if physics3d._state.world_ready else false
			carved_n := _apply_faker_cut64_stamp(
				vol,
				shape,
				local_pos,
				local_rot,
				local_half,
				stamp_q,
				seed,
				jaggedness,
				scorch_col,
				blast_slot,
				alloc,
			)
			if carved_n == 0 {
				if faker_wlock do physics3d.physics_write_unlock(faker_wlock)
				continue
			}
			touched_count += 1
			_csg_emit_destruction_event(CSG_Destruction_Event{
				entity       = cand_h,
				kind         = .Blast_Crater,
				world_pos    = world_pos,
				world_normal = {0, 1, 0},
				radius       = eff_radius,
				impulse      = impulse,
				fractured    = true,
			})
			if vol.recorded_blasts == nil {
				vol.recorded_blasts = make([dynamic]CSG_Recorded_Blast, 0, 16, alloc)
			}
			append(&vol.recorded_blasts, CSG_Recorded_Blast{
				local_pos  = local_pos,
				radius     = max(local_half.x, max(local_half.y, local_half.z)),
				local_half = local_half,
				local_rot  = engine.quat_from_native(local_rot),
				jaggedness = jaggedness,
				seed       = seed,
				mat_slot   = blast_slot,
				shape      = shape,
				quality    = stamp_q,
				has_stamp  = true,
				color      = scorch_col,
			})
			if physics3d._state.world_ready {
				if (.Dynamic_Rigidbody in vol.flags) {
					_sync_volume_dynamic_body(vol, true)
				} else {
					_ = _sync_faker_mesh_physics_body(vol, false)
				}
				if physics3d._state.world != nil {
					sdf.sdf_notify_csg_carved(physics3d._state.world, world_pos, eff_radius * 1.75)
				}
			}
			if faker_wlock do physics3d.physics_write_unlock(faker_wlock)
			csg_volume_repack_gpu_mesh(vol)
			continue
		}

		// =========================================================================
		// UNIFIED IRONLANE `.Background` ASYNC CARVE & TRIANGULATE PATH
		// (Covers BOTH `.Lazy_Voxel_SDF` 64^3 `.fcsg` AND Polyhedral Convex CSG!)
		// =========================================================================
		if vol.blast_async_gen == 0 {
			vol.blast_async_gen = _csg_next_async_gen()
		}
		pb := _CSG_Pending_Blast{
			volume_owner    = vol.owner,
			world_id        = w.id,
			blast_gen       = vol.blast_async_gen,
			local_pos       = local_pos,
			world_pos       = world_pos,
			local_rot       = local_rot,
			local_half      = local_half,
			eff_radius      = eff_radius,
			local_world_rad = local_world_rad,
			impulse         = impulse,
			jaggedness      = jaggedness,
			scorch_col      = scorch_col,
			blast_slot      = blast_slot,
			shape           = shape,
			stamp_q         = stamp_q,
			seed            = seed,
			emit_fx         = emit_fx,
			use_vox_sdf     = use_vox_sdf,
		}
		// Serialize overlapping async blasts per volume so a second stamp hitting the same chunk
		// before Job #1 commits queues and runs against Job #1's carved geometry instead of overwriting it!
		if use_async_workers && vol.async_blast_in_flight > 0 {
			append(&_worker_state.pending_blasts, pb)
			touched_count += 1
			continue
		}
		dispatched_n := _csg_dispatch_volume_blast_job(w, vol, pb, use_async_workers, alloc, prev_alloc)
		if dispatched_n == 0 do continue
		touched_count += dispatched_n
		_csg_emit_destruction_event(CSG_Destruction_Event{
			entity       = cand_h,
			kind         = .Blast_Crater,
			world_pos    = world_pos,
			world_normal = {0, 1, 0},
			radius       = eff_radius,
			impulse      = impulse,
			fractured    = true,
		})
	}

	if touched_count > 0 {
		pad := [3]f32{radius + 0.5, radius + 0.5, radius + 0.5}
		engine.nav_quarantine_begin(world_pos - pad, world_pos + pad, 0.45, world_pos, radius)
	}

	return touched_count
}

// Clones overlapping chunks of `vol` and dispatches a single blast/stamp job (sync or async).
@(private = "file")
_csg_dispatch_volume_blast_job :: proc(
	w:                 ^engine.World,
	vol:               ^CSGVolume,
	pb:                _CSG_Pending_Blast,
	use_async_workers: bool,
	alloc:             runtime.Allocator,
	prev_alloc:        runtime.Allocator,
) -> int {
	if w == nil || vol == nil do return 0
	bound_r := linalg.length(pb.local_half)
	b_min := pb.local_pos - [3]f32{bound_r, bound_r, bound_r}
	b_max := pb.local_pos + [3]f32{bound_r, bound_r, bound_r}
	vol_lo, _, has_vol_lo := csg_volume_local_aabb(vol)
	anchor_min_y := vol_lo.y if has_vol_lo else f32(0.0)
	touched := make([dynamic]CSG_Async_Chunk_Input, 0, 8, alloc)
	blast_margin := max(0.25, vol.chunk_size / f32(CSG64_RES - 4) * (2.0 if pb.use_vox_sdf else 1.5))
	nbr_scratch := make([dynamic]CSG_Convex, 0, 16, context.temp_allocator)
	nbr_dirs := [6][3]i32{{-1, 0, 0}, {+1, 0, 0}, {0, -1, 0}, {0, +1, 0}, {0, 0, -1}, {0, 0, +1}}
	for coord, ch in vol.chunks {
		if len(ch.destructible_hulls) == 0 && ch.voxel_grid64 == nil do continue
		if !aabb_overlaps(ch.aabb_min, ch.aabb_max, b_min, b_max, blast_margin) do continue

		d_clone := make([dynamic]CSG_Convex, len(ch.destructible_hulls), alloc)
		for h, i in ch.destructible_hulls {
			d_clone[i] = convex_clone(h, alloc)
		}
		i_clone := make([dynamic]CSG_Convex, len(ch.indestructible_hulls), alloc)
		for h, i in ch.indestructible_hulls {
			i_clone[i] = convex_clone(h, alloc)
		}
		var_vox: ^CSG_Voxel_Grid64 = nil
		n_clone: [dynamic]CSG_Convex = nil
		if pb.use_vox_sdf && ch.voxel_grid64 != nil {
			var_vox = csg_voxel64_clone(ch.voxel_grid64, alloc)
		} else {
			clear(&nbr_scratch)
			_csg_gather_neighbor_hulls(vol, coord, ch, &nbr_scratch)
			if len(nbr_scratch) > 0 {
				n_clone = make([dynamic]CSG_Convex, len(nbr_scratch), alloc)
				for nh, ni in nbr_scratch {
					n_clone[ni] = convex_clone(nh, alloc)
				}
			}
		}
		nmask := u8(0)
		for dir, di in nbr_dirs {
			if nch, ok_n := vol.chunks[coord + dir]; ok_n && nch != nil && (len(nch.destructible_hulls) > 0 || len(nch.indestructible_hulls) > 0 || nch.voxel_grid64 != nil) {
				nmask |= u8(1) << uint(di)
			}
		}

		append(&touched, CSG_Async_Chunk_Input{
			coord                = coord,
			aabb_min             = ch.aabb_min,
			aabb_max             = ch.aabb_max,
			neighbor_face_mask   = nmask,
			destructible_hulls   = d_clone,
			indestructible_hulls = i_clone,
			neighbor_hulls       = n_clone,
			voxel_grid64         = var_vox,
		})
	}

	if len(touched) == 0 {
		delete(touched)
		return 0
	}

	if vol.recorded_blasts == nil {
		vol.recorded_blasts = make([dynamic]CSG_Recorded_Blast, 0, 16, alloc)
	}
	append(&vol.recorded_blasts, CSG_Recorded_Blast{
		local_pos  = pb.local_pos,
		radius     = max(pb.local_half.x, max(pb.local_half.y, pb.local_half.z)),
		local_half = pb.local_half,
		local_rot  = engine.quat_from_native(pb.local_rot),
		jaggedness = pb.jaggedness,
		seed       = pb.seed,
		mat_slot   = pb.blast_slot,
		shape      = pb.shape,
		quality    = pb.stamp_q,
		has_stamp  = true,
		color      = pb.scorch_col,
	})

	tw := engine.transform_world(vol.owner)
	inv_bs := f32(1.0)
	if vol.kind == .Ghoul_Bone {
		bs := max(max(abs(tw.scale.x), abs(tw.scale.y)), abs(tw.scale.z))
		if bs > 1e-4 do inv_bs = f32(1.0) / bs
	}

	job := CSG_Async_Blast_Job{
		volume_owner      = vol.owner,
		world_id          = w.id,
		blast_gen         = vol.blast_async_gen,
		local_blast_pos   = pb.local_pos,
		world_blast_pos   = pb.world_pos,
		blast_radius      = pb.eff_radius,
		blast_impulse     = pb.impulse,
		blast_jaggedness  = pb.jaggedness,
		anchor_min_y      = anchor_min_y,
		has_floor_anchor  = has_vol_lo,
		scorch_color      = pb.scorch_col,
		blast_mat_slot    = pb.blast_slot,
		stamp_shape       = pb.shape,
		stamp_quality     = pb.stamp_q,
		vol_kind          = vol.kind,
		inv_bone_scale    = inv_bs,
		is_voxel_sdf      = pb.use_vox_sdf,
		is_dynamic        = (.Dynamic_Rigidbody in vol.flags),
		need_coarse_hulls = (.Dynamic_Rigidbody in vol.flags) || abs(tw.scale.x - 1.0) >= 1e-3 || abs(tw.scale.y - 1.0) >= 1e-3 || abs(tw.scale.z - 1.0) >= 1e-3,
		white_vcol        = _csg_vol_has_custom_material(vol),
		spawn_debris      = pb.emit_fx,
		stamp_rot         = pb.local_rot,
		stamp_half_size   = pb.local_half,
		seed              = pb.seed,
		touched_chunks    = touched,
	}

	n_touched := len(touched)
	if use_async_workers {
		vol.async_blast_in_flight += 1
		jp := new(CSG_Async_Blast_Job, alloc)
		jp^ = job
		engine.job_dispatch(_csg_blast_job_worker, jp, &_worker_state.in_flight_fence, lane = .Background)
	} else {
		res := _execute_blast_job(&job)
		sync.lock(&_worker_state.mutex)
		append(&_worker_state.results, res)
		sync.unlock(&_worker_state.mutex)
		context.allocator = prev_alloc
		csg_drain_completed_results(drain_all = true)
		context.allocator = alloc
	}
	return n_touched
}

@(private = "file")
_csg_pump_pending_blasts_for_vol :: proc(w: ^engine.World, vol: ^CSGVolume, alloc, prev_alloc: runtime.Allocator) {
	if w == nil || vol == nil || vol.async_blast_in_flight > 0 || len(_worker_state.pending_blasts) == 0 do return
	use_async := csg_settings.async_destruction_worker && engine.job_system_worker_count() > 0
	for i := 0; i < len(_worker_state.pending_blasts); {
		pb := _worker_state.pending_blasts[i]
		if pb.volume_owner != vol.owner {
			i += 1
			continue
		}
		ordered_remove(&_worker_state.pending_blasts, i)
		if pb.world_id != w.id || pb.blast_gen != vol.blast_async_gen do continue
		if !vol.enabled || (.Compiled not_in vol.runtime_flags) do break
		dispatched := _csg_dispatch_volume_blast_job(w, vol, pb, use_async, alloc, prev_alloc)
		if dispatched > 0 {
			_csg_emit_destruction_event(CSG_Destruction_Event{
				entity       = vol.owner,
				kind         = .Blast_Crater,
				world_pos    = pb.world_pos,
				world_normal = {0, 1, 0},
				radius       = pb.eff_radius,
				impulse      = pb.impulse,
				fractured    = true,
			})
			if use_async && vol.async_blast_in_flight > 0 do break
		}
	}
}

// ============================================================================
// PRE-PHYSICS BATCH COMMIT & VISUAL LATENCY MASKING
// ============================================================================

// Drains completed async CSG results, swaps GPU meshes, performs batched SDF
// collider shape updates, wakes sleeping bodies in the blast AABB, and spawns debris.
csg_drain_completed_results :: proc(drain_all: bool = false) {
	if !_worker_state.running do return
	w := engine.ctx_world()
	if w == nil do return

	world_alloc := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = world_alloc

	max_swaps := int(max(csg_settings.max_chunk_swaps_per_tick, 1))
	swaps_done := 0

	for drain_all || swaps_done < max_swaps {
		has_res := false
		res: CSG_Async_Blast_Result

		sync.lock(&_worker_state.mutex)
		if len(_worker_state.results) > 0 {
			res = _worker_state.results[0]
			ordered_remove(&_worker_state.results, 0)
			has_res = true
		}
		sync.unlock(&_worker_state.mutex)

		if !has_res do break
		swaps_done += 1

		// Validate target volume still exists in active world
		vol: ^CSGVolume = nil
		if res.world_id == w.id && res.volume_owner != {} && engine.pool_valid(&w.transforms, engine.Handle(res.volume_owner)) {
			_, vol = engine.transform_get_comp(res.volume_owner, CSGVolume)
		}

		if vol == nil || (.Compiled not_in vol.runtime_flags) || vol.blast_async_gen != res.blast_gen {
			_free_async_blast_result(&res)
			continue
		}

		// Apply each modified chunk under `physics_write_lock` so live `physics_sdf` reader views
		// never see a dangling `ch.voxel_grid64` pointer during atomic swap + body sync!
		swap_wlock := physics3d.physics_write_lock() if physics3d._state.world_ready else false
		for &co in res.chunk_outputs {
			ch, exists := vol.chunks[co.coord]
			if exists && ch != nil {
				for &h in ch.destructible_hulls do convex_destroy(&h)
				delete(ch.destructible_hulls)
				for &h in ch.indestructible_hulls do convex_destroy(&h)
				delete(ch.indestructible_hulls)
				delete(ch.verts)
				delete(ch.indices)
				delete(ch.submeshes)

				old_vox := ch.voxel_grid64
				if co.voxel_grid64 != nil {
					ch.voxel_grid64 = co.voxel_grid64
					co.voxel_grid64 = nil
				}
				ch.destructible_hulls = co.destructible_hulls
				ch.indestructible_hulls = co.indestructible_hulls
				ch.coarse_hulls_dirty = co.coarse_hulls_dirty
				ch.verts = co.verts
				ch.indices = co.indices
				ch.submeshes = co.submeshes
				ch.dirty_gpu = true
				ch.dirty_physics = true

				if len(ch.verts) > 0 {
					lo := ch.verts[0].position
					hi := ch.verts[0].position
					for v in ch.verts[1:] {
						lo.x = min(lo.x, v.position.x)
						lo.y = min(lo.y, v.position.y)
						lo.z = min(lo.z, v.position.z)
						hi.x = max(hi.x, v.position.x)
						hi.y = max(hi.y, v.position.y)
						hi.z = max(hi.z, v.position.z)
					}
					ch.aabb_min = lo
					ch.aabb_max = hi
				} else {
					ch.aabb_min = {}
					ch.aabb_max = {}
				}
				vol.runtime_flags -= {.Has_Cached_Local_AABB}
				vol.csg_tri_async_gen = _csg_next_async_gen()

				if physics3d._state.world_ready && (.Dynamic_Rigidbody not_in vol.flags) {
					_sync_chunk_physics_body(vol, ch)
				} else {
					_csg_remove_sdf_body(&ch.static_body)
				}
				if old_vox != nil && old_vox != ch.voxel_grid64 {
					csg_voxel64_free(old_vox)
				}
			} else {
				_free_async_chunk_output(&co)
			}
		}
		delete(res.chunk_outputs)

		if vol != nil {
			if physics3d._state.world_ready && (.Dynamic_Rigidbody in vol.flags) {
				_sync_volume_dynamic_body(vol, true)
			}
			if physics3d._state.world_ready && physics3d._state.world != nil {
				sdf.sdf_notify_csg_carved(physics3d._state.world, res.world_blast_pos, res.blast_radius * 1.75)
			}
		}
		if swap_wlock do physics3d.physics_write_unlock(swap_wlock)

		if vol != nil {
			// Spawn detached floating islands as independent dynamic rigidbody `CSGVolume` entities!
			if len(res.detached_islands) > 0 && vol.kind != .Ghoul_Bone {
				tw_p := engine.transform_world(vol.owner)
				model_p := engine.trs_matrix(tw_p.position, tw_p.rotation, tw_p.scale)
				sc_active := engine.sm_scene_get_active()
				parent_h := engine.Transform_Handle(sc_active.root.handle) if sc_active != nil else engine.Transform_Handle{}
				if tr_p := engine.pool_get(&w.transforms, engine.Handle(vol.owner)); tr_p != nil && tr_p.parent.handle != {} {
					parent_h = engine.Transform_Handle(tr_p.parent.handle)
				}
				base_name := "CSG"
				if tr_p := engine.pool_get(&w.transforms, engine.Handle(vol.owner)); tr_p != nil && len(tr_p.name) > 0 {
					base_name = tr_p.name
				}
				src_chunk_sz  := vol.chunk_size
				src_mat       := vol.custom_material_guid
				src_dmg_mat   := vol.damage_material_guid
				src_dmg_thr   := vol.damage_strain_threshold
				src_cut_mat   := vol.faker_cut_material_guid
				src_preset    := vol.material_preset
				src_dest_mode := vol.destruction_backend
				src_col_ch    := vol.collision_channel
				src_blk_ch    := vol.blocks_channels
				src_col_mask  := vol.collision_mask
				src_flags     := vol.flags

				par_scl := [3]f32{1, 1, 1}
				if parent_h != {} && engine.pool_valid(&w.transforms, engine.Handle(parent_h)) {
					ptw := engine.transform_world(parent_h)
					par_scl = {
						ptw.scale.x if abs(ptw.scale.x) > 1e-4 else f32(1.0),
						ptw.scale.y if abs(ptw.scale.y) > 1e-4 else f32(1.0),
						ptw.scale.z if abs(ptw.scale.z) > 1e-4 else f32(1.0),
					}
				}
				isl_local_scl := [3]f32{tw_p.scale.x / par_scl.x, tw_p.scale.y / par_scl.y, tw_p.scale.z / par_scl.z}

				for &isl, ii in res.detached_islands {
					if len(isl.hulls) == 0 do continue
					context.allocator = world_alloc
					isl_name := fmt.tprintf("%s_Detached_%d", base_name, ii + 1)
					new_h := engine.transform_new(isl_name, parent_h)
					if new_h != {} {
						world_com := (model_p * [4]f32{isl.local_com.x, isl.local_com.y, isl.local_com.z, 1.0}).xyz
						engine.transform_set_world_position(new_h, world_com)
						engine.transform_set_world_rotation(new_h, tw_p.rotation)
						if nt := engine.pool_get(&w.transforms, engine.Handle(new_h)); nt != nil {
							nt.scale = isl_local_scl
						}
						_, new_ptr := engine.transform_add_comp(new_h, .CSGVolume)
						new_vol := cast(^CSGVolume)new_ptr
						if new_vol != nil {
							reset_CSGVolume(new_vol)
							new_vol.chunk_size              = src_chunk_sz
							new_vol.kind                    = .Brush_Volume
							new_vol.volume_role             = .Solid_Rendered
							new_vol.custom_material_guid    = src_mat
							new_vol.damage_material_guid    = src_dmg_mat
							new_vol.damage_strain_threshold = src_dmg_thr
							new_vol.faker_cut_material_guid = src_cut_mat
							new_vol.material_preset         = src_preset
							new_vol.destruction_backend     = src_dest_mode
							new_vol.collision_channel       = src_col_ch
							new_vol.blocks_channels         = src_blk_ch
							new_vol.collision_mask          = src_col_mask
							new_vol.flags                   = (src_flags - {.Has_Been_Sliced, .Preserve_Craters}) + {.Dynamic_Rigidbody, .Cast_Planar_Shadows}
							new_vol.runtime_hulls           = isl.hulls
							isl.hulls                       = nil

							push_dir := linalg.normalize0(world_com - res.world_blast_pos)
							if linalg.length2(push_dir) < 0.1 do push_dir = {0, 1, 0}
							spd := clamp(res.blast_impulse * 0.22, f32(0.8), f32(8.5))
							new_vol.pending_lin_vel = push_dir * spd + [3]f32{0, 0.85, 0}
							new_vol.pending_ang_vel = linalg.cross(push_dir, [3]f32{0, 1, 0}) * clamp(spd * 0.65, f32(0.4), f32(4.0))
							new_vol.runtime_flags += {.Has_Pending_Vel}

							context.allocator = alloc
							csg_volume_rebuild(new_vol)
							csg_volume_sync_colliders_only(new_vol)
							_csg_register_sliced_debris_volume(new_h, new_vol)
						}
					}
					context.allocator = alloc
					_free_detached_island(&isl)
				}
			}
			delete(res.detached_islands)
			res.detached_islands = nil

			// Repack combined GPU mesh for the volume (outside physics write lock); re-resolve pointer after any island spawns.
			if res.volume_owner != {} && engine.pool_valid(&w.transforms, engine.Handle(res.volume_owner)) {
				_, vol = engine.transform_get_comp(res.volume_owner, CSGVolume)
			}
			if vol != nil {
				if vol.blast_async_gen == res.blast_gen && vol.async_blast_in_flight > 0 {
					vol.async_blast_in_flight -= 1
				}
				csg_volume_repack_gpu_mesh(vol)
				_csg_pump_pending_blasts_for_vol(w, vol, alloc, world_alloc)
			}
			rpad := [3]f32{res.blast_radius + 1.0, res.blast_radius + 1.0, res.blast_radius + 1.0}
			engine.navmesh_notify_geometry_changed(res.world_blast_pos - rpad, res.world_blast_pos + rpad)
			_csg_mark_world_sdf_dirty()
		}
	}
}

// Pre-Physics Fixed Step (`order=950`, right before `physics3d`'s `order=1000` step!)
// Ensures all compiled CSG chunks have static SDF bodies and commits batched async swaps.
@(fixed_update={order=950})
csg_fixed_step :: proc(fixed_dt: f32) {
	w := engine.ctx_world()
	if w == nil do return

	// Pump GPU procedural mesh uploads & uncompiled CSG rebuilds BEFORE taking `physics_write_lock`
	// so background EQS/audio/WorldSDF reader threads never stall across GPU work.
	_ = csg_pump_faker_commits(8, 2.0)
	_ = csg_pump_csg_tri_commits(6, 1.5)
	{
		it_pre := engine.pool_iterator(csg_volumes(w))
		for vol, _ in engine.pool_next(&it_pre) {
			if !vol.enabled || !engine.transform_active_in_hierarchy(vol.owner) do continue
			if (.Compiled not_in vol.runtime_flags) || len(vol.brush_aabbs) != len(vol.brushes) {
				csg_volume_rebuild(vol)
			}
		}
	}

	expired_debris_meshes := make([dynamic]engine.Asset_GUID, 0, 8, context.temp_allocator)
	defer {
		for mg in expired_debris_meshes {
			engine.mesh_remove_procedural(mg)
		}
	}

	// Drain completed async CSG blasts BEFORE taking `wlock` (`csg_drain_completed_results`
	// brackets its own chunk SDF/body swap under `physics_write_lock` and releases it before GPU repack & island rebuild).
	csg_drain_completed_results()

	// Acquire the physics write lock ONLY around SDF/voxel/body mutations.
	sw := physics3d.physics_world_sdf()
	wlock := physics3d.physics_write_lock() if (physics3d._state.world_ready && sw != nil) else false
	defer if wlock do physics3d.physics_write_unlock(wlock)

	if !physics3d._state.world_ready || sw == nil do return

	scene := engine.sm_scene_get_active()
	root_h := engine.Handle{}
	root_is_identity := false
	if scene != nil && engine.pool_valid(&w.transforms, scene.root.handle) {
		root_t := engine.pool_get(&w.transforms, scene.root.handle)
		if root_t != nil && root_t.is_active && root_t.parent.handle == {} &&
		   root_t.position == {} &&
		   root_t.scale == {1, 1, 1} &&
		   abs(root_t.rotation[3]) > 0.999999 &&
		   (root_t.rotation[0]*root_t.rotation[0] + root_t.rotation[1]*root_t.rotation[1] + root_t.rotation[2]*root_t.rotation[2]) < 1e-12 {
			root_h = scene.root.handle
			root_is_identity = true
		}
	}

	// 1. Sync any newly compiled or dirty CSGVolume chunks to SDF
	cur_pgen := physics3d._state.world_generation
	any_unsynced := false
	it := engine.pool_iterator(csg_volumes(w))
	for vol, _ in engine.pool_next(&it) {
		if !vol.enabled {
			_csg_detach_all_volume_bodies(vol, w)
			continue
		}
		t_self := engine.pool_get(&w.transforms, engine.Handle(vol.owner))
		is_direct_root := root_is_identity && t_self != nil && t_self.parent.handle == root_h
		if is_direct_root {
			if !t_self.is_active {
				_csg_detach_all_volume_bodies(vol, w)
				continue
			}
		} else {
			if !engine.transform_active_in_hierarchy(vol.owner) {
				_csg_detach_all_volume_bodies(vol, w)
				continue
			}
		}
		if (.Compiled not_in vol.runtime_flags) || len(vol.brush_aabbs) != len(vol.brushes) {
			csg_volume_rebuild(vol)
		}
		_csg_sync_volume_world_epoch(vol, w)
		tw_cur: engine.Transform_World
		if is_direct_root {
			tw_cur = engine.Transform_World{
				position = t_self.position,
				rotation = t_self.rotation,
				scale    = t_self.scale,
			}
		} else {
			tw_cur = engine.transform_world(vol.owner)
		}
		if (.Faker_Hold_Physics in vol.runtime_flags) {
			any_unsynced = true
			continue
		}
		if (.Fused_Into_Ground in vol.runtime_flags) {
			if physics3d.is_body_valid(vol.dynamic_body) {
				_csg_remove_sdf_body(&vol.dynamic_body)
			}
			if physics3d.is_body_valid(vol.faker_static_body) {
				_csg_remove_sdf_body(&vol.faker_static_body)
			}
			for _, ch in vol.chunks {
				if ch != nil && physics3d.is_body_valid(ch.static_body) {
					_csg_remove_sdf_body(&ch.static_body)
				}
				if ch != nil do ch.dirty_physics = false
			}
			continue
		}
		if (.Dynamic_Rigidbody in vol.flags) {
			scaled_dyn := (.Has_Physics_Sync in vol.runtime_flags) &&
			              linalg.length2(tw_cur.scale - vol.last_physics_scale) > 1e-6
			// O(1) sleeping-pile fast-path: skip per-chunk map iteration & filter writes for 1,000+ resting CSG pieces!
			has_valid_dyn := physics3d.is_body_valid(vol.dynamic_body)
			if has_valid_dyn && !scaled_dyn && (.Has_Physics_Sync in vol.runtime_flags) && (.GPU_Dirty not_in vol.runtime_flags) && vol.lazy_collider_tier != 2 {
				sid_fast := physics3d.body_id_to_sdf(vol.dynamic_body)
				if sdf.sdf_body_is_valid(sw, sid_fast) && sw.bodies[sid_fast].sleeping {
					q_dot_fast := abs(linalg.dot(tw_cur.rotation, vol.last_physics_rot))
					if linalg.length2(tw_cur.position - vol.last_physics_pos) <= 1e-6 && q_dot_fast >= 0.999995 {
						continue
					}
				}
			}
			need_dyn_sync := !has_valid_dyn || scaled_dyn
			if !need_dyn_sync {
				for _, ch in vol.chunks {
					if ch.dirty_physics || physics3d.is_body_valid(ch.static_body) {
						need_dyn_sync = true
						break
					}
				}
			}
			if need_dyn_sync {
				_sync_volume_dynamic_body(vol, scaled_dyn)
				vol.last_physics_scale = tw_cur.scale
			}
			if physics3d.is_body_valid(vol.dynamic_body) {
				sid := physics3d.body_id_to_sdf(vol.dynamic_body)
				if sdf.sdf_body_is_valid(sw, sid) {
					_apply_csg_volume_collision_filter(vol, &sw.bodies[sid], true)
				}
				q_dot := abs(linalg.dot(tw_cur.rotation, vol.last_physics_rot))
				if (.Has_Physics_Sync in vol.runtime_flags) &&
				   (linalg.length2(tw_cur.position - vol.last_physics_pos) > 1e-6 || q_dot < 0.999995) {
					t_rot := engine.quat_to_native(tw_cur.rotation)
					sdf.sdf_body_set_pose(sw, sid, tw_cur.position, t_rot, true)
					sdf.sdf_body_set_velocity(sw, sid, {0, 0, 0}, {0, 0, 0})
					vol.last_physics_pos   = tw_cur.position
					vol.last_physics_rot   = tw_cur.rotation
					vol.last_physics_scale = tw_cur.scale
					vol.debris_settle_timer = 0
				} else if (.Has_Physics_Sync not_in vol.runtime_flags) || !sw.bodies[sid].sleeping {
					if pos, q, ok := sdf.sdf_body_get_pose(sw, sid); ok {
						rot_v := engine.quat_from_native(q)
						engine.transform_set_world_position(vol.owner, pos)
						engine.transform_set_world_rotation(vol.owner, rot_v)
						vol.last_physics_pos   = pos
						vol.last_physics_rot   = rot_v
						vol.last_physics_scale = tw_cur.scale
						vol.runtime_flags += {.Has_Physics_Sync}
					}
				}

				// Only tiny settled crumbs (`tier == 2`, < 0.14m) retire into the ground after resting cleanly.
				if vol.lazy_collider_tier == 2 && sdf.sdf_body_is_valid(sw, sid) {
					lv, av, _ := sdf.sdf_body_get_velocity(sw, sid)
					resting := sw.bodies[sid].sleeping || (linalg.length2(lv) < 0.08 * 0.08 && linalg.length2(av) < 0.15 * 0.15)
					if resting {
						vol.debris_settle_timer += fixed_dt
						if vol.debris_settle_timer >= 2.0 {
							_ = csg_fuse_debris_into_ground(vol)
						}
					} else {
						vol.debris_settle_timer = 0
					}
				}
			}
		} else {
			if physics3d.is_body_valid(vol.dynamic_body) {
				_csg_remove_sdf_body(&vol.dynamic_body)
			}
			moved_static := (.Has_Physics_Sync in vol.runtime_flags) &&
			                (linalg.length2(tw_cur.position - vol.last_physics_pos) > 1e-6 ||
			                 linalg.length2(tw_cur.rotation - vol.last_physics_rot) > 1e-5)
			scaled_static := (.Has_Physics_Sync in vol.runtime_flags) &&
			                 linalg.length2(tw_cur.scale - vol.last_physics_scale) > 1e-6
			if fk := csg_faker(vol); fk != nil && vol.kind == .Faker_Mesh && !engine.asset_guid_is_empty(fk.physics_guid) && fk.mesh_guid != fk.physics_guid {
				csg_volume_invalidate_faker_physics(vol)
			}
			use_analytic_body := csg_volume_uses_analytic_prims(vol)
			use_faker_body := !use_analytic_body && _faker_mesh_eligible(vol)
			if use_analytic_body || use_faker_body {
				need_fm := !physics3d.is_body_valid(vol.faker_static_body) || scaled_static
				if use_faker_body {
					if fk := csg_faker(vol); fk != nil && fk.physics_guid != fk.mesh_guid {
						need_fm = true
					}
				}
				if !need_fm {
					for _, ch in vol.chunks {
						if ch.dirty_physics || physics3d.is_body_valid(ch.static_body) {
							need_fm = true
							break
						}
					}
				}
				if need_fm {
					synced_ok := _sync_analytic_prims_physics_body(vol, false) if use_analytic_body else _sync_faker_mesh_physics_body(vol, false)
					if synced_ok {
						for _, ch in vol.chunks {
							if physics3d.is_body_valid(ch.static_body) {
								_csg_remove_sdf_body(&ch.static_body)
							}
							ch.dirty_physics = false
						}
					}
				} else if physics3d.is_body_valid(vol.faker_static_body) {
					fsid := physics3d.body_id_to_sdf(vol.faker_static_body)
					if sdf.sdf_body_is_valid(sw, fsid) {
						_apply_csg_volume_collision_filter(vol, &sw.bodies[fsid], false)
					}
					if moved_static {
						t_rot := engine.quat_to_native(tw_cur.rotation)
						sdf.sdf_body_set_pose(sw, fsid, tw_cur.position, t_rot, true)
					}
				}
			}
			if !physics3d.is_body_valid(vol.faker_static_body) {
				for _, ch in vol.chunks {
					if scaled_static || (ch.has_analytic_pose && linalg.length2(tw_cur.scale - ch.last_analytic_scale) > 1e-6) {
						ch.dirty_physics = true
					}
					if ch.dirty_physics {
						_sync_chunk_physics_body(vol, ch)
					} else if physics3d.is_body_valid(ch.static_body) {
						csid := physics3d.body_id_to_sdf(ch.static_body)
						if sdf.sdf_body_is_valid(sw, csid) {
							_apply_csg_volume_collision_filter(vol, &sw.bodies[csid], false)
						}
						if moved_static {
							t_rot := engine.quat_to_native(tw_cur.rotation)
							if ch.has_analytic_pose {
								b_pos := tw_cur.position + linalg.quaternion128_mul_vector3(t_rot, ch.analytic_local_pos * tw_cur.scale)
								b_rot := linalg.normalize(t_rot * ch.analytic_local_rot)
								sdf.sdf_body_set_pose(sw, csid, b_pos, b_rot, true)
							} else {
								sdf.sdf_body_set_pose(sw, csid, tw_cur.position, t_rot, true)
							}
						}
					}
				}
			} else if !use_faker_body && !use_analytic_body {
				_csg_remove_sdf_body(&vol.faker_static_body)
				for _, ch in vol.chunks {
					ch.dirty_physics = true
				}
				any_unsynced = true
			}
			vol.last_physics_pos   = tw_cur.position
			vol.last_physics_rot   = tw_cur.rotation
			vol.last_physics_scale = tw_cur.scale
			vol.runtime_flags += {.Has_Physics_Sync}
		}
	}
	_csg_physics_synced_world_id  = w.id
	_csg_physics_synced_world_gen = cur_pgen
	_csg_has_unsynced_volumes     = any_unsynced

	// (Async blast queue already pumped at top of `csg_fixed_step`.)

	// 3. Tick and sync dynamic debris transforms from SDF
	for i := len(_worker_state.debris_list) - 1; i >= 0; i -= 1 {
		deb := &_worker_state.debris_list[i]
		deb.ttl -= fixed_dt
		valid_t := deb.tH != {} && engine.pool_valid(&w.transforms, engine.Handle(deb.tH))
		if deb.ttl <= 0 || !valid_t {
			_csg_remove_sdf_body(&deb.body_id)
			if !engine.asset_guid_is_empty(deb.mesh_guid) {
				append(&expired_debris_meshes, deb.mesh_guid)
			}
			if valid_t {
				engine.transform_destroy(deb.tH)
			}
			ordered_remove(&_worker_state.debris_list, i)
			continue
		}

		if physics3d.is_body_valid(deb.body_id) {
			if pos, q, ok := sdf.sdf_body_get_pose(sw, physics3d.body_id_to_sdf(deb.body_id)); ok {
				if t := engine.pool_get(&w.transforms, engine.Handle(deb.tH)); t != nil {
					t.position = pos
					t.rotation = engine.quat_from_native(q)
				}
			}
		}
	}
}

// Tick and render Red Faction Blast Visual FX (shockwave rings, dust cloud billboards, flying sparks)
// in both Editor Scene3D and Game views!
csg_tick_and_draw_blast_fx :: proc(dt: f32) {
	// Also drain any completed async blasts when testing in Editor mode (outside Play mode)
	if !physics3d._state.world_ready {
		csg_drain_completed_results()
	}
	// Advance soft-deformer ripple oscillations & elastic springback recovery
	csg_tick_soft_deform_stamps(dt)

	if len(_worker_state.blast_fx) == 0 do return
	gizmos.in_world_space()
	gizmos.with_depth_test(true)

	for i := len(_worker_state.blast_fx) - 1; i >= 0; i -= 1 {
		fx := &_worker_state.blast_fx[i]
		fx.age += max(dt, 0.001)
		if fx.age >= fx.duration {
			ordered_remove(&_worker_state.blast_fx, i)
			continue
		}

		t := clamp(fx.age / fx.duration, 0.0, 1.0)
		inv_t := 1.0 - t

		// Expanding UT2003 Shockwave Rings & Flying Spark Streaks (no solid_sphere balls!)
		ring_r := fx.radius * (0.35 + math.sqrt(t) * 1.35)
		gizmos.with_color({1.0, 0.55, 0.15, inv_t * 0.90})
		gizmos.wire_circle(fx.world_pos, {0, 1, 0}, ring_r, 28)
		gizmos.wire_circle(fx.world_pos, {1, 0, 0}, ring_r * 0.85, 24)
		gizmos.wire_circle(fx.world_pos, {0, 0, 1}, ring_r * 0.85, 24)

		puff_count :: 10
		for p in 0 ..< puff_count {
			ang := f32(p) * (2.0 * math.PI / f32(puff_count)) + f32(fx.seed & 0xFF) * 0.02
			elev := (f32(p % 3) - 0.5) * 0.55
			dir := linalg.normalize0([3]f32{math.cos(ang), elev, math.sin(ang)})

			// Flying orange spark streak
			spark_start := fx.world_pos + dir * (fx.radius * t * 1.1)
			spark_end   := fx.world_pos + dir * (fx.radius * (t * 1.5 + 0.25))
			gizmos.with_color({1.0, 0.82, 0.30, inv_t * 0.95})
			gizmos.line(spark_start, spark_end)
		}
	}
}

@(private = "file")
_Role_Wire_Entry :: struct {
	brush_count: int,
	chunk_count: int,
	hull_sig:    u64,
	edges:       [dynamic][2][3]f32,
}

@(private = "file")
_role_wire_cache: map[engine.Transform_Handle]_Role_Wire_Entry

@(private = "file")
_role_wire_cache_clear :: proc() {
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	for _, entry in _role_wire_cache {
		delete(entry.edges)
	}
	clear(&_role_wire_cache)
}

@(private = "file")
_role_wire_cache_destroy :: proc() {
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	for _, entry in _role_wire_cache {
		delete(entry.edges)
	}
	delete(_role_wire_cache)
	_role_wire_cache = nil
}

// Draws color-coded wireframe gizmos for invisible Collision_Only (green) and Trigger_Volume (amber) CSGVolumes.
csg_draw_volume_role_gizmos :: proc() {
	w := engine.ctx_world()
	if w == nil do return
	it := engine.pool_iterator(csg_volumes(w))
	for vol, _ in engine.pool_next(&it) {
		if vol == nil || !vol.enabled || vol.volume_role == .Solid_Rendered do continue
		if vol.owner == {} || !engine.pool_valid(&w.transforms, engine.Handle(vol.owner)) do continue
		if !engine.transform_active_in_hierarchy(vol.owner) do continue
		if (.Compiled not_in vol.runtime_flags) || len(vol.brush_aabbs) != len(vol.brushes) {
			csg_volume_rebuild_hulls_only(vol)
		}
		col := [4]f32{1.0, 0.72, 0.16, 0.85} if vol.volume_role == .Trigger_Volume else [4]f32{0.25, 0.92, 0.42, 0.80}
		tw := engine.transform_world(vol.owner)
		model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
		gizmos.with_color(col)
		gizmos.with_matrix(model)

		// Compute fast structural signature so unchanged volumes replay cached wireframe edges instead of O(P^3) face extraction every frame.
		hsig := u64(14695981039346656037)
		for _, ch in vol.chunks {
			if ch == nil do continue
			hsig = (hsig ~ u64(len(ch.destructible_hulls))) * 1099511628211
			hsig = (hsig ~ u64(len(ch.indestructible_hulls))) * 1099511628211
			for &h in ch.destructible_hulls {
				hsig = (hsig ~ u64(len(h.planes))) * 1099511628211
				if len(h.planes) > 0 {
					hsig = (hsig ~ u64(transmute(u32)h.planes[0].dist)) * 1099511628211
				}
			}
			for &h in ch.indestructible_hulls {
				hsig = (hsig ~ u64(len(h.planes))) * 1099511628211
				if len(h.planes) > 0 {
					hsig = (hsig ~ u64(transmute(u32)h.planes[0].dist)) * 1099511628211
				}
			}
		}

		entry, found := &_role_wire_cache[vol.owner]
		if !found || entry.brush_count != len(vol.brushes) || entry.chunk_count != len(vol.chunks) || entry.hull_sig != hsig {
			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			if found {
				clear(&entry.edges)
			} else {
				_role_wire_cache[vol.owner] = _Role_Wire_Entry{
					edges = make([dynamic][2][3]f32, 0, 64),
				}
				entry = &_role_wire_cache[vol.owner]
			}
			faces := make([dynamic]CSG_Face_Poly, 0, 16, context.temp_allocator)
			for _, ch in vol.chunks {
				if ch == nil do continue
				for pass in 0 ..< 2 {
					hslice := ch.destructible_hulls[:] if pass == 0 else ch.indestructible_hulls[:]
					for &h in hslice {
						if len(h.planes) < 4 do continue
						clear(&faces)
						convex_extract_faces(h, &faces, context.temp_allocator)
						for f in faces {
							n := len(f.verts)
							if n < 3 do continue
							for i in 0 ..< n {
								append(&entry.edges, [2][3]f32{f.verts[i], f.verts[(i + 1) % n]})
							}
						}
					}
				}
			}
			entry.brush_count = len(vol.brushes)
			entry.chunk_count = len(vol.chunks)
			entry.hull_sig    = hsig
			context.allocator = prev_alloc
		}

		if len(entry.edges) > 0 {
			for e in entry.edges {
				gizmos.line(e[0], e[1])
			}
		} else {
			if lo, hi, ok := csg_volume_local_aabb(vol); ok {
				gizmos.wire_box((lo + hi) * 0.5, hi - lo)
			}
		}
	}
}

@(phase={key=DebugDraw, mode=App})
_csg_debug_draw_volume_roles :: proc() {
	csg_draw_volume_role_gizmos()
}

@(phase={key=ExitingPlayMode})
csg_exiting_play_mode :: proc() {
	// Always drain in-flight background CSG blast / faker / triangulation jobs BEFORE restoring
	// scene state (even if worker_state.running was cleared early) so stale worker commits cannot race!
	engine.job_wait(&_worker_state.in_flight_fence, assist_bg = true)
	_ = engine.job_flush_commits()
	csg_flush_faker_commits_shutdown()
	csg_flush_csg_tri_commits_shutdown()
	{
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		defer context.allocator = prev_alloc
		sync.lock(&_worker_state.mutex)
		for &res in _worker_state.results {
			_free_async_blast_result(&res)
		}
		clear(&_worker_state.results)
		clear(&_worker_state.pending_blasts)
		sync.unlock(&_worker_state.mutex)
	}
	_csg_reset_sliced_debris_ring()

	w := engine.ctx_world()
	if w != nil {
		it := engine.pool_iterator(csg_volumes(w))
		for vol, _ in engine.pool_next(&it) {
			vol.physics_world_id = 0
			vol.physics_world_gen = 0
			vol.async_blast_in_flight = 0
			vol.dynamic_body = 0
			vol.faker_static_body = 0
			for _, ch in vol.chunks {
				ch.static_body = 0
				ch.dirty_physics = true
			}
		}
	}
	for &deb in _worker_state.debris_list {
		if !engine.asset_guid_is_empty(deb.mesh_guid) {
			engine.mesh_remove_procedural(deb.mesh_guid)
		}
	}
	clear(&_worker_state.debris_list)
	clear(&_worker_state.blast_fx)
	csg_destruction_events_clear()
	_csg_physics_synced_world_id = 0
	_csg_has_unsynced_volumes = true
	_role_wire_cache_clear()
	csg_gpu_deform_shutdown()
}

@(phase={key=Shutdown})
csg_shutdown :: proc() {
	engine.job_wait(&_worker_state.in_flight_fence, assist_bg = true)
	_ = engine.job_flush_commits()
	csg_flush_faker_commits_shutdown()
	sync.lock(&_worker_state.mutex)
	_worker_state.running = false
	sync.unlock(&_worker_state.mutex)
	csg_faker_src_cache_shutdown()
	csg_faker_mesh_sdf_cache_shutdown()
	csg_gpu_deform_shutdown()
	csg_flush_csg_tri_commits_shutdown()
	_csg_reset_sliced_debris_ring()
	csg_destruction_events_shutdown()
	_role_wire_cache_destroy()
	_csg_physics_synced_world_id = 0
	_csg_has_unsynced_volumes = true
	prev := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev

	for &res in _worker_state.results {
		_free_async_blast_result(&res)
	}
	delete(_worker_state.results)
	_worker_state.results = nil
	delete(_worker_state.pending_blasts)
	_worker_state.pending_blasts = nil
	delete(_worker_state.blast_fx)
	_worker_state.blast_fx = nil
	delete(_worker_state.debris_list)
	_worker_state.debris_list = nil
}

// ============================================================================
// ASYNC REGULAR CSG TRIANGULATION (JOBS V2 `.Background` + TIME-BUDGETED PUMP)
// ============================================================================

@(private = "file")
_Async_CSG_Tri_Chunk_In :: struct {
	coord:     [3]i32,
	hulls:     [dynamic]CSG_Convex,
	neighbors: [dynamic]CSG_Convex,
}

@(private = "file")
_Async_CSG_Tri_Chunk_Out :: struct {
	coord:     [3]i32,
	verts:     [dynamic]gfx.Vertex,
	indices:   [dynamic]u32,
	submeshes: [dynamic]engine.Mesh_Submesh,
}

@(private = "file")
_Async_CSG_Tri_Job :: struct {
	world_id:   u64,
	owner:      engine.Transform_Handle,
	gen:        u64,
	white_vcol: bool,
	in_chunks:  [dynamic]_Async_CSG_Tri_Chunk_In,
	out_chunks: [dynamic]_Async_CSG_Tri_Chunk_Out,
}

@(private = "file")
_pending_csg_tri_commits: [dynamic]^_Async_CSG_Tri_Job
@(private = "file")
_csg_tri_mu: sync.Mutex
@(private = "file")
_csg_tri_fence: engine.Job_Fence

@(private = "file")
_free_async_csg_tri_inputs :: proc(job: ^_Async_CSG_Tri_Job) {
	if job == nil do return
	for &ic in job.in_chunks {
		for &h in ic.hulls do convex_destroy(&h)
		delete(ic.hulls)
		for &nh in ic.neighbors do convex_destroy(&nh)
		delete(ic.neighbors)
	}
	delete(job.in_chunks)
	job.in_chunks = nil
}

@(private = "file")
_free_async_csg_tri_job :: proc(job: ^_Async_CSG_Tri_Job) {
	if job == nil do return
	_free_async_csg_tri_inputs(job)
	for &oc in job.out_chunks {
		delete(oc.verts)
		delete(oc.indices)
		delete(oc.submeshes)
	}
	delete(job.out_chunks)
	free(job, runtime.default_allocator())
}

@(private = "file")
_async_csg_tri_worker :: proc(raw: rawptr) {
	job := cast(^_Async_CSG_Tri_Job)raw
	if job == nil do return
	prev_alloc := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer {
		context.allocator = prev_alloc
		free_all(context.temp_allocator)
	}

	job.out_chunks = make([dynamic]_Async_CSG_Tri_Chunk_Out, 0, len(job.in_chunks), alloc)
	for &ic in job.in_chunks {
		oc := _Async_CSG_Tri_Chunk_Out{
			coord     = ic.coord,
			verts     = make([dynamic]gfx.Vertex, 0, max(len(ic.hulls) * 24, 16), alloc),
			indices   = make([dynamic]u32, 0, max(len(ic.hulls) * 36, 24), alloc),
			submeshes = make([dynamic]engine.Mesh_Submesh, 0, 2, alloc),
		}
		csg_triangulate_hulls(
			ic.hulls[:],
			&oc.verts,
			&oc.indices,
			&oc.submeshes,
			{0, 0, 0},
			ic.neighbors[:],
			job.white_vcol,
		)
		append(&job.out_chunks, oc)
	}
	_free_async_csg_tri_inputs(job)

	sync.mutex_lock(&_csg_tri_mu)
	append(&_pending_csg_tri_commits, job)
	sync.mutex_unlock(&_csg_tri_mu)
}

@(private = "package")
csg_dispatch_async_csg_triangulate :: proc(vol: ^CSGVolume) -> bool {
	if vol == nil || vol.owner == {} || gfx.device() == nil do return false
	if engine.job_system_worker_count() == 0 || (vol.kind == .Faker_Mesh) || vol.chunks == nil do return false
	for _, ch in vol.chunks {
		if ch != nil && ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts {
			return false
		}
	}
	w := engine.ctx_world()
	if w == nil do return false

	alloc := runtime.default_allocator()
	prev_alloc := context.allocator
	context.allocator = alloc
	defer context.allocator = prev_alloc

	job := new(_Async_CSG_Tri_Job, alloc)
	vol.csg_tri_async_gen = _csg_next_async_gen()
	job.world_id   = w.id
	job.owner      = vol.owner
	job.gen        = vol.csg_tri_async_gen
	job.white_vcol = _csg_vol_has_custom_material(vol)
	job.in_chunks  = make([dynamic]_Async_CSG_Tri_Chunk_In, 0, len(vol.chunks), alloc)

	neighbor_scratch := make([dynamic]CSG_Convex, 0, 16, context.temp_allocator)
	for coord, ch in vol.chunks {
		if ch == nil do continue
		ic := _Async_CSG_Tri_Chunk_In{
			coord     = coord,
			hulls     = make([dynamic]CSG_Convex, 0, len(ch.destructible_hulls) + len(ch.indestructible_hulls), alloc),
			neighbors = make([dynamic]CSG_Convex, 0, 8, alloc),
		}
		for &h in ch.destructible_hulls   do append(&ic.hulls, convex_clone(h, alloc))
		for &h in ch.indestructible_hulls do append(&ic.hulls, convex_clone(h, alloc))
		clear(&neighbor_scratch)
		_csg_gather_neighbor_hulls(vol, coord, ch, &neighbor_scratch)
		for &nh in neighbor_scratch do append(&ic.neighbors, convex_clone(nh, alloc))
		append(&job.in_chunks, ic)
	}

	engine.job_dispatch(_async_csg_tri_worker, job, &_csg_tri_fence, lane = .Background)
	return true
}

csg_pump_csg_tri_commits :: proc(max_jobs := 6, budget_ms := f64(1.5)) -> int {
	t0 := time.tick_now()
	committed := 0
	prev_alloc := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev_alloc

	for committed < max_jobs {
		sync.mutex_lock(&_csg_tri_mu)
		if len(_pending_csg_tri_commits) == 0 {
			sync.mutex_unlock(&_csg_tri_mu)
			break
		}
		job := _pending_csg_tri_commits[0]
		ordered_remove(&_pending_csg_tri_commits, 0)
		sync.mutex_unlock(&_csg_tri_mu)

		if job != nil {
			w := engine.ctx_world()
			if w != nil && w.id == job.world_id && engine.pool_valid(&w.transforms, engine.Handle(job.owner)) {
				if _, vol := engine.transform_get_comp(job.owner, CSGVolume); vol != nil && vol.csg_tri_async_gen == job.gen {
					for &oc in job.out_chunks {
						if ch, ok := vol.chunks[oc.coord]; ok && ch != nil {
							delete(ch.verts)
							delete(ch.indices)
							delete(ch.submeshes)
							ch.verts = oc.verts
							ch.indices = oc.indices
							ch.submeshes = oc.submeshes
							oc.verts = nil
							oc.indices = nil
							oc.submeshes = nil
							ch.dirty_gpu = true
							if (.Dynamic_Rigidbody not_in vol.flags) && !physics3d.is_body_valid(ch.static_body) {
								ch.dirty_physics = true
							}
						}
					}
					vol.runtime_flags += {.GPU_Dirty}
					csg_volume_upload_gpu_now(vol)
					committed += 1
				}
			}
			_free_async_csg_tri_job(job)
		}
		if time.duration_milliseconds(time.tick_since(t0)) >= budget_ms {
			break
		}
	}
	return committed
}

csg_flush_csg_tri_commits_shutdown :: proc() {
	engine.job_wait(&_csg_tri_fence, assist_bg = true)
	sync.mutex_lock(&_csg_tri_mu)
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	for job in _pending_csg_tri_commits {
		_free_async_csg_tri_job(job)
	}
	delete(_pending_csg_tri_commits)
	_pending_csg_tri_commits = nil
	context.allocator = prev_alloc
	sync.mutex_unlock(&_csg_tri_mu)
}

// ============================================================================
// BOUNDED DYNAMIC SLICED DEBRIS RING
// ============================================================================

MAX_SLICED_DEBRIS_VOLUMES :: 256

@(private = "package")
_sliced_debris_ring: [dynamic]engine.Transform_Handle

@(private = "package")
_csg_register_sliced_debris_volume :: proc(owner: engine.Transform_Handle, vol: ^CSGVolume) {
	if owner == {} || vol == nil || (.Dynamic_Rigidbody not_in vol.flags) do return
	tw := engine.transform_world(owner)
	vlo, vhi, vok := csg_volume_local_aabb(vol)
	if !vok do return
	ext := (vhi - vlo) * [3]f32{abs(tw.scale.x), abs(tw.scale.y), abs(tw.scale.z)}
	if max(ext.x, max(ext.y, ext.z)) >= 0.65 do return

	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	append(&_sliced_debris_ring, owner)
	w := engine.ctx_world()
	for len(_sliced_debris_ring) > MAX_SLICED_DEBRIS_VOLUMES {
		old_h := _sliced_debris_ring[0]
		ordered_remove(&_sliced_debris_ring, 0)
		if w != nil && old_h != {} && engine.pool_valid(&w.transforms, engine.Handle(old_h)) {
			context.allocator = prev_alloc
			engine.transform_destroy(old_h)
			context.allocator = runtime.default_allocator()
		}
	}
}

@(private = "file")
_csg_reset_sliced_debris_ring :: proc() {
	delete(_sliced_debris_ring)
	_sliced_debris_ring = nil
}
