package engine

// =============================================================================
// Two-Stage Async Tiled Jigsaw/CSG NavMesh + Active Destruction Quarantine
// =============================================================================
// - Partitions the world into 16m x 16m XZ tiles with a 2-cell neighbor apron.
// - Stage 1 (Coarse, 16x16) restores routing quickly on dirty tiles.
// - Stage 2 (Fine, 64x64, ~0.25m cells) rasterizes static MeshRenderers plus
//   registered plugin geometry providers (Physics3D static colliders, CSG chunks)
//   into a multi-span 2.5D heightfield, erodes by agent radius, and runs greedy
//   2D rectangle merging so flat jigsaw floors stay low-poly while props/doorways
//   carve cleanly.
// - Destruction Quarantine immediately marks blast craters non-walkable on the
//   active NavMesh and suppresses Fine rebakes inside actively fracturing tiles
//   until debris settles, preventing wasted mid-destruction churn.

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:math/linalg"
import core "haati:engine/core"

NAV_TILE_SIZE  :: f32(16.0)
NAV_COARSE_RES :: i32(16)
NAV_FINE_RES   :: i32(64)
NAV_APRON      :: i32(3)

Nav_Geometry_Emit_Proc     :: #type proc(user_data: rawptr, v0, v1, v2: [3]f32)
Nav_Geometry_Provider_Proc :: #type proc(w: ^World, aabb_min, aabb_max: [3]f32, emit: Nav_Geometry_Emit_Proc, emit_user: rawptr)

@(private = "file")
_MAX_NAV_PROVIDERS :: 32

@(private = "file")
_nav_providers: struct {
	procs: [32]Nav_Geometry_Provider_Proc,
	count: int,
}

// Registers a geometry provider (e.g. physics3d static colliders, cad_csg chunks)
// without coupling `haati/engine` back to any plugin package.
nav_register_geometry_provider :: proc(provider: Nav_Geometry_Provider_Proc) {
	if provider == nil do return
	for i in 0 ..< _nav_providers.count {
		if _nav_providers.procs[i] == provider do return
	}
	if _nav_providers.count < _MAX_NAV_PROVIDERS {
		_nav_providers.procs[_nav_providers.count] = provider
		_nav_providers.count += 1
	}
}

@(private = "file")
_Nav_Bake_Stage :: enum u8 {
	None   = 0,
	Coarse = 1,
	Fine   = 2,
}

@(private = "file")
_Nav_Tile :: struct {
	coord:           [2]i32,
	polys:           [dynamic]Nav_Poly,
	has_coarse:      bool,
	has_fine:        bool,
	pending_coarse:  bool,
	pending_fine:    bool,
	invoker_managed: bool,
	enable_3d:       bool,
	has_3d:          bool,
	vol_min_y:       f32,
	vol_max_y:       f32,
	in_flight:       _Nav_Bake_Stage,
}

@(private = "file")
_Nav_Tile_Job :: struct {
	coord:         [2]i32,
	stage:         _Nav_Bake_Stage,
	res:           i32,
	agent_radius:  f32,
	agent_height:  f32,
	step_height:   f32,
	min_dot_y:     f32,
	build_3d:      bool,
	vol_min_y:     f32,
	vol_max_y:     f32,
	tris:          [][3][3]f32,
	out_polys:     [dynamic]Nav_Poly,
	out_chunks_3d: [dynamic]Nav3D_Chunk,
	fence:         core.Job_Fence,
	done:          bool,
}

@(private = "file")
_Nav_Obstacle_Record :: struct {
	aabb_min:   [3]f32,
	aabb_max:   [3]f32,
	xform_hash: u64,
	seen_seq:   u64,
}

@(private = "file")
_nav_tiled: struct {
	tiles:            map[[2]i32]_Nav_Tile,
	quarantine_until: map[[2]i32]f32,
	obstacles:        map[Transform_Handle]_Nav_Obstacle_Record,
	obs_world_ptr:    rawptr,
	obs_last_gen:     u64,
	obs_pending_gen:  u64,
	obs_last_t_cnt:   int,
	obs_last_mr_cnt:  int,
	obs_poll_tick:    u32,
	obs_debounce:     int,
	obs_seq:          u64,
	active_jobs:      [dynamic]^_Nav_Tile_Job,
	elapsed:          f32,
	need_rebuild:     bool,
	next_version:     u64,
	agent_radius:     f32,
	agent_height:     f32,
	step_height:      f32,
	max_slope_deg:    f32,
}

@(private = "file")
_nav_tiled_ensure_defaults :: proc() {
	if _nav_tiled.agent_radius <= 0 do _nav_tiled.agent_radius = 0.35
	if _nav_tiled.agent_height <= 0 do _nav_tiled.agent_height = 1.8
	if _nav_tiled.step_height  <= 0 do _nav_tiled.step_height  = 0.45
	if _nav_tiled.max_slope_deg <= 0 do _nav_tiled.max_slope_deg = 45.0
	if _nav_tiled.next_version == 0 do _nav_tiled.next_version = 1
}

@(private = "file")
_world_to_tile_coord :: #force_inline proc(x, z: f32) -> [2]i32 {
	inv := f32(1.0) / NAV_TILE_SIZE
	return {i32(math.floor(x * inv)), i32(math.floor(z * inv))}
}

@(private = "file")
_tile_world_bounds :: #force_inline proc(coord: [2]i32) -> (min_xz, max_xz: [2]f32) {
	x0 := f32(coord.x) * NAV_TILE_SIZE
	z0 := f32(coord.y) * NAV_TILE_SIZE
	return {x0, z0}, {x0 + NAV_TILE_SIZE, z0 + NAV_TILE_SIZE}
}

@(private = "file")
_ensure_tile :: proc(coord: [2]i32) -> ^_Nav_Tile {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	if _nav_tiled.tiles == nil {
		_nav_tiled.tiles = make(map[[2]i32]_Nav_Tile, 32)
	}
	if coord not_in _nav_tiled.tiles {
		_nav_tiled.tiles[coord] = _Nav_Tile{coord = coord}
	}
	return &_nav_tiled.tiles[coord]
}

// Marks all 16m tiles overlapping `bounds_min..bounds_max` dirty (`Coarse` if not yet
// baked, plus queued `Fine` refinement).
nav_tiled_mark_bounds_dirty :: proc(bounds_min, bounds_max: [3]f32) {
	_nav_tiled_ensure_defaults()
	pad := _nav_tiled.agent_radius + 0.5
	c0 := _world_to_tile_coord(bounds_min.x - pad, bounds_min.z - pad)
	c1 := _world_to_tile_coord(bounds_max.x + pad, bounds_max.z + pad)
	for tz in c0.y ..= c1.y {
		for tx in c0.x ..= c1.x {
			tile := _ensure_tile({tx, tz})
			if !tile.has_coarse && !tile.has_fine {
				tile.pending_coarse = true
			}
			tile.pending_fine = true
		}
	}
}

// Marks ONLY already-existing tiles overlapping `bounds_min..bounds_max` dirty (used by
// dynamic obstacle tracking so moving a prop never spawns unmanaged tiles outside the baked region).
@(private = "file")
_nav_tiled_mark_existing_bounds_dirty :: proc(bounds_min, bounds_max: [3]f32) {
	if _nav_tiled.tiles == nil || len(_nav_tiled.tiles) == 0 do return
	_nav_tiled_ensure_defaults()
	pad := _nav_tiled.agent_radius + 0.5
	c0 := _world_to_tile_coord(bounds_min.x - pad, bounds_min.z - pad)
	c1 := _world_to_tile_coord(bounds_max.x + pad, bounds_max.z + pad)
	for tz in c0.y ..= c1.y {
		for tx in c0.x ..= c1.x {
			if tile, ok := &_nav_tiled.tiles[{tx, tz}]; ok {
				tile.pending_fine = true
			}
		}
	}
}

@(private = "file")
_nav_mr_world_aabb :: proc(mr: ^MeshRenderer) -> (w_min, w_max: [3]f32, xhash: u64, ok: bool) {
	tw := transform_world(mr.owner)
	model := trs_matrix(tw.position, tw.rotation, tw.scale)
	lo := [3]f32{-0.5, -0.5, -0.5}
	hi := [3]f32{ 0.5,  0.5,  0.5}
	_, mf := transform_get_comp(mr.owner, MeshFilter)
	if mf != nil && !asset_guid_is_empty(mf.mesh.guid) {
		if part, pok := mesh_filter_part(mf); pok {
			if m, mok := &mesh_cache[Mesh_Key{mf.mesh.guid, part}]; mok && m.aabb_min != m.aabb_max {
				lo = m.aabb_min
				hi = m.aabb_max
			}
		}
	}
	w_min = { 1e30,  1e30,  1e30}
	w_max = {-1e30, -1e30, -1e30}
	for cz in 0 ..< 2 {
		for cy in 0 ..< 2 {
			for cx in 0 ..< 2 {
				corner := [4]f32{cx == 0 ? lo.x : hi.x, cy == 0 ? lo.y : hi.y, cz == 0 ? lo.z : hi.z, 1.0}
				wp := (model * corner).xyz
				w_min.x = min(w_min.x, wp.x); w_min.y = min(w_min.y, wp.y); w_min.z = min(w_min.z, wp.z)
				w_max.x = max(w_max.x, wp.x); w_max.y = max(w_max.y, wp.y); w_max.z = max(w_max.z, wp.z)
			}
		}
	}
	_qf :: #force_inline proc(v: f32) -> u64 { return u64(i64(math.round(v * 200.0))) }
	h := u64(14695981039346656037)
	h = (h ~ _qf(tw.position.x)) * 1099511628211
	h = (h ~ _qf(tw.position.y)) * 1099511628211
	h = (h ~ _qf(tw.position.z)) * 1099511628211
	h = (h ~ _qf(tw.rotation.x)) * 1099511628211
	h = (h ~ _qf(tw.rotation.y)) * 1099511628211
	h = (h ~ _qf(tw.rotation.z)) * 1099511628211
	h = (h ~ _qf(tw.rotation.w)) * 1099511628211
	h = (h ~ _qf(tw.scale.x)) * 1099511628211
	h = (h ~ _qf(tw.scale.y)) * 1099511628211
	h = (h ~ _qf(tw.scale.z)) * 1099511628211
	return w_min, w_max, h, true
}

// Watches static obstacle transforms (gated by O(1) `transform_mutation_generation()`) and dirties
// BOTH old and new world AABBs on existing NavMesh tiles whenever an obstacle moves, scales, spawns, or hides.
nav_tiled_sync_dynamic_obstacles :: proc(w: ^World, immediate: bool = false) {
	if w == nil || _nav_tiled.tiles == nil || len(_nav_tiled.tiles) == 0 do return
	cur_gen := transform_mutation_generation()
	cur_t_cnt := w.transforms.count
	mr_pool := mesh_renderers(w)
	cur_mr_cnt := mr_pool != nil ? mr_pool.count : 0

	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	if _nav_tiled.obs_world_ptr != rawptr(w) {
		if _nav_tiled.obstacles != nil do clear(&_nav_tiled.obstacles)
		_nav_tiled.obs_world_ptr   = rawptr(w)
		_nav_tiled.obs_last_gen    = 0
		_nav_tiled.obs_pending_gen = 0
		_nav_tiled.obs_last_t_cnt  = -1
		_nav_tiled.obs_last_mr_cnt = -1
		_nav_tiled.obs_poll_tick   = 0
		_nav_tiled.obs_debounce    = 0
		_nav_tiled.obs_seq         = 0
	}

	struct_changed := cur_t_cnt != _nav_tiled.obs_last_t_cnt || cur_mr_cnt != _nav_tiled.obs_last_mr_cnt
	_nav_tiled.obs_poll_tick += 1
	periodic_sweep := (_nav_tiled.obs_poll_tick & 15) == 0 // ~4Hz catch for direct field toggles (`is_active`, `mr.enabled`, `mr.mobility`)

	if !immediate && !struct_changed && !periodic_sweep && _nav_tiled.obs_seq > 0 && cur_gen == _nav_tiled.obs_last_gen && _nav_tiled.obs_debounce == 0 {
		return
	}
	// Debounce rapid gizmo drags (~3 frames), flushing immediately on structural spawn/delete, periodic sweep, or `immediate = true`.
	if !immediate && !struct_changed && _nav_tiled.obs_seq > 0 {
		if cur_gen != _nav_tiled.obs_pending_gen {
			_nav_tiled.obs_pending_gen = cur_gen
			_nav_tiled.obs_debounce    = 3
			return
		}
		if _nav_tiled.obs_debounce > 0 {
			_nav_tiled.obs_debounce -= 1
			if _nav_tiled.obs_debounce > 0 do return
		}
	} else {
		_nav_tiled.obs_debounce = 0
	}

	if _nav_tiled.obstacles == nil {
		_nav_tiled.obstacles = make(map[Transform_Handle]_Nav_Obstacle_Record, 64)
	}
	is_seed := _nav_tiled.obs_seq == 0
	_nav_tiled.obs_seq += 1
	seq := _nav_tiled.obs_seq
	_nav_tiled.obs_last_gen    = cur_gen
	_nav_tiled.obs_pending_gen = cur_gen
	_nav_tiled.obs_last_t_cnt  = cur_t_cnt
	_nav_tiled.obs_last_mr_cnt = cur_mr_cnt

	if mr_pool != nil {
		it := pool_iterator(mr_pool)
		for mr, _ in pool_next(&it) {
			if !mr.enabled || mr.mobility != .Static do continue
			t := pool_get(&w.transforms, Handle(mr.owner))
			if t == nil || !transform_active_in_hierarchy(mr.owner) do continue
			if _, rb_idx := transform_find_comp(t, .Rigidbody); rb_idx >= 0 do continue
			if _, nav_idx := transform_find_comp(t, .NavMeshAgent); nav_idx >= 0 do continue

			wmin, wmax, xhash, ok := _nav_mr_world_aabb(mr)
			if !ok do continue
			if prev, existed := _nav_tiled.obstacles[mr.owner]; existed {
				if !is_seed && prev.xform_hash != xhash {
					_nav_tiled_mark_existing_bounds_dirty(prev.aabb_min, prev.aabb_max)
					_nav_tiled_mark_existing_bounds_dirty(wmin, wmax)
				}
				_nav_tiled.obstacles[mr.owner] = _Nav_Obstacle_Record{
					aabb_min   = wmin,
					aabb_max   = wmax,
					xform_hash = xhash,
					seen_seq   = seq,
				}
			} else {
				if !is_seed {
					_nav_tiled_mark_existing_bounds_dirty(wmin, wmax)
				}
				_nav_tiled.obstacles[mr.owner] = _Nav_Obstacle_Record{
					aabb_min   = wmin,
					aabb_max   = wmax,
					xform_hash = xhash,
					seen_seq   = seq,
				}
			}
		}
	}

	// Detect removed / hidden / deactivated static obstacles and heal their old NavMesh holes!
	stale := make([dynamic]Transform_Handle, 0, 8, context.temp_allocator)
	for h, rec in _nav_tiled.obstacles {
		if rec.seen_seq != seq {
			if !is_seed {
				_nav_tiled_mark_existing_bounds_dirty(rec.aabb_min, rec.aabb_max)
			}
			append(&stale, h)
		}
	}
	for h in stale {
		delete_key(&_nav_tiled.obstacles, h)
	}
}

// Immediately removes walkability in `blast_center..blast_radius` on the active NavMesh
// and quarantines overlapping tiles from Fine rebakes for `settle_sec`.
nav_quarantine_begin :: proc(
	bounds_min:   [3]f32,
	bounds_max:   [3]f32,
	settle_sec:   f32 = 0.45,
	blast_center: [3]f32 = {},
	blast_radius: f32 = 0.0,
) {
	_nav_tiled_ensure_defaults()
	if blast_radius > 0 {
		_ = navmesh_set_sphere_walkable_active(blast_center, blast_radius, false)
		_ = nav3d_clear_sphere(blast_center, blast_radius)
	}

	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	if _nav_tiled.quarantine_until == nil {
		_nav_tiled.quarantine_until = make(map[[2]i32]f32, 16)
	}
	until := _nav_tiled.elapsed + max(settle_sec, f32(0.05))
	pad := _nav_tiled.agent_radius + 0.5
	c0 := _world_to_tile_coord(bounds_min.x - pad, bounds_min.z - pad)
	c1 := _world_to_tile_coord(bounds_max.x + pad, bounds_max.z + pad)
	for tz in c0.y ..= c1.y {
		for tx in c0.x ..= c1.x {
			coord := [2]i32{tx, tz}
			if prev_until, has := _nav_tiled.quarantine_until[coord]; !has || until > prev_until {
				_nav_tiled.quarantine_until[coord] = until
			}
			tile := _ensure_tile(coord)
			tile.pending_fine = true
		}
	}
}

nav_is_tile_quarantined :: proc(coord: [2]i32) -> bool {
	if _nav_tiled.quarantine_until == nil do return false
	if until, ok := _nav_tiled.quarantine_until[coord]; ok {
		return _nav_tiled.elapsed < until
	}
	return false
}

@(private = "file")
_Tri_Gather_Ctx :: struct {
	min_xz: [2]f32,
	max_xz: [2]f32,
	tris:   [dynamic][3][3]f32,
}

@(private = "file")
_nav_emit_tri :: proc(user_data: rawptr, v0, v1, v2: [3]f32) {
	ctx := cast(^_Tri_Gather_Ctx)user_data
	if max(v0.x, max(v1.x, v2.x)) < ctx.min_xz.x || min(v0.x, min(v1.x, v2.x)) > ctx.max_xz.x do return
	if max(v0.z, max(v1.z, v2.z)) < ctx.min_xz.y || min(v0.z, min(v1.z, v2.z)) > ctx.max_xz.y do return
	append(&ctx.tris, [3][3]f32{v0, v1, v2})
}

@(private = "file")
_gather_static_mesh_renderers :: proc(w: ^World, aabb_min, aabb_max: [3]f32, emit: Nav_Geometry_Emit_Proc, emit_user: rawptr) {
	if w == nil || emit == nil do return
	mr_pool := mesh_renderers(w)
	if mr_pool == nil do return
	it := pool_iterator(mr_pool)
	for mr, _ in pool_next(&it) {
		if !mr.enabled || mr.mobility != .Static do continue
		t := pool_get(&w.transforms, Handle(mr.owner))
		if t == nil || !transform_active_in_hierarchy(mr.owner) do continue
		if _, rb_idx := transform_find_comp(t, .Rigidbody); rb_idx >= 0 do continue
		if _, nav_idx := transform_find_comp(t, .NavMeshAgent); nav_idx >= 0 do continue

		_, mf := transform_get_comp(mr.owner, MeshFilter)
		if mf == nil || asset_guid_is_empty(mf.mesh.guid) do continue
		part, pok := mesh_filter_part(mf)
		if !pok do continue

		tw := transform_world(mr.owner)
		model := trs_matrix(tw.position, tw.rotation, tw.scale)

		if len(mesh_cache) > 0 {
			if m, mok := &mesh_cache[Mesh_Key{mf.mesh.guid, part}]; mok {
				lo := m.aabb_min
				hi := m.aabb_max
				if lo != hi {
					w_min := [3]f32{1e30, 1e30, 1e30}
					w_max := [3]f32{-1e30, -1e30, -1e30}
					for cz in 0 ..< 2 {
						for cy in 0 ..< 2 {
							for cx in 0 ..< 2 {
								corner := [4]f32{
									cx == 0 ? lo.x : hi.x,
									cy == 0 ? lo.y : hi.y,
									cz == 0 ? lo.z : hi.z,
									1.0,
								}
								wp := (model * corner).xyz
								w_min.x = min(w_min.x, wp.x); w_min.y = min(w_min.y, wp.y); w_min.z = min(w_min.z, wp.z)
								w_max.x = max(w_max.x, wp.x); w_max.y = max(w_max.y, wp.y); w_max.z = max(w_max.z, wp.z)
							}
						}
					}
					if w_max.x < aabb_min.x || w_min.x > aabb_max.x ||
					   w_max.z < aabb_min.z || w_min.z > aabb_max.z {
						continue
					}
				}
			}
		}

		verts, inds, ok := mesh_read_cpu_geometry(mf, context.temp_allocator)
		if !ok || len(verts) < 3 || len(inds) < 3 do continue
		tri_count := len(inds) / 3
		for ti in 0 ..< tri_count {
			i0 := int(inds[ti * 3 + 0])
			i1 := int(inds[ti * 3 + 1])
			i2 := int(inds[ti * 3 + 2])
			if i0 >= len(verts) || i1 >= len(verts) || i2 >= len(verts) do continue
			p0 := (model * [4]f32{verts[i0].position.x, verts[i0].position.y, verts[i0].position.z, 1.0}).xyz
			p1 := (model * [4]f32{verts[i1].position.x, verts[i1].position.y, verts[i1].position.z, 1.0}).xyz
			p2 := (model * [4]f32{verts[i2].position.x, verts[i2].position.y, verts[i2].position.z, 1.0}).xyz
			emit(emit_user, p0, p1, p2)
		}
	}
}

@(private = "file")
_snapshot_tile_geometry :: proc(w: ^World, coord: [2]i32, res: i32) -> [][3][3]f32 {
	cs := NAV_TILE_SIZE / f32(res)
	apron_m := f32(NAV_APRON) * cs + 0.1
	min_xz, max_xz := _tile_world_bounds(coord)
	q_min := [3]f32{min_xz.x - apron_m, -1e6, min_xz.y - apron_m}
	q_max := [3]f32{max_xz.x + apron_m,  1e6, max_xz.y + apron_m}

	ctx := _Tri_Gather_Ctx{
		min_xz = {q_min.x, q_min.z},
		max_xz = {q_max.x, q_max.z},
		tris   = make([dynamic][3][3]f32, 0, 256, runtime.default_allocator()),
	}
	_gather_static_mesh_renderers(w, q_min, q_max, _nav_emit_tri, &ctx)
	for pi in 0 ..< _nav_providers.count {
		if _nav_providers.procs[pi] != nil {
			_nav_providers.procs[pi](w, q_min, q_max, _nav_emit_tri, &ctx)
		}
	}
	return ctx.tris[:]
}

// `_HF_MAX_SPANS` and `_HF_Cell` are declared in `navigation_contour.odin`.

@(private = "file")
_hf_insert_floor :: proc(cell: ^_HF_Cell, y: f32) {
	n := int(cell.count)
	for i in 0 ..< n {
		if abs(cell.ys[i] - y) <= 0.05 {
			if y > cell.ys[i] do cell.ys[i] = y
			return
		}
	}
	if n < _HF_MAX_SPANS {
		cell.ys[n] = y
		cell.count += 1
		// Keep ascending so index 0 is lowest floor (interior room floors precede roofs).
		for i := n; i > 0 && cell.ys[i] < cell.ys[i - 1]; i -= 1 {
			cell.ys[i], cell.ys[i - 1] = cell.ys[i - 1], cell.ys[i]
		}
	} else if y < cell.ys[_HF_MAX_SPANS - 1] {
		cell.ys[_HF_MAX_SPANS - 1] = y
		for i := _HF_MAX_SPANS - 1; i > 0 && cell.ys[i] < cell.ys[i - 1]; i -= 1 {
			cell.ys[i], cell.ys[i - 1] = cell.ys[i - 1], cell.ys[i]
		}
	}
}

@(private = "file")
_tri_cell_bounds :: proc(a, b, c: [3]f32, orig_x, orig_z, inv_cs: f32, g: int) -> (gx0, gx1, gz0, gz1: int, ok: bool) {
	tx0 := min(a.x, min(b.x, c.x))
	tx1 := max(a.x, max(b.x, c.x))
	tz0 := min(a.z, min(b.z, c.z))
	tz1 := max(a.z, max(b.z, c.z))
	gx0 = int(math.floor((tx0 - orig_x) * inv_cs))
	gx1 = int(math.floor((tx1 - orig_x) * inv_cs))
	gz0 = int(math.floor((tz0 - orig_z) * inv_cs))
	gz1 = int(math.floor((tz1 - orig_z) * inv_cs))
	if gx1 < 0 || gx0 >= g || gz1 < 0 || gz0 >= g do return 0, -1, 0, -1, false
	gx0 = clamp(gx0, 0, g - 1)
	gx1 = clamp(gx1, 0, g - 1)
	gz0 = clamp(gz0, 0, g - 1)
	gz1 = clamp(gz1, 0, g - 1)
	return gx0, gx1, gz0, gz1, true
}

@(private = "file")
_clip_poly_axis :: proc(
	src: [][3]f32,
	dst: ^[8][3]f32,
	axis: int,
	bound: f32,
	keep_ge: bool,
) -> int {
	n := len(src)
	if n == 0 do return 0
	out_n := 0
	prev := src[n - 1]
	d_prev := keep_ge ? (prev[axis] - bound) : (bound - prev[axis])
	for i in 0 ..< n {
		curr := src[i]
		d_curr := keep_ge ? (curr[axis] - bound) : (bound - curr[axis])
		if d_curr >= 0 {
			if d_prev < 0 {
				denom := d_prev - d_curr
				t := abs(denom) > 1e-12 ? (d_prev / denom) : f32(0.0)
				if out_n < len(dst^) {
					dst[out_n] = prev + (curr - prev) * clamp(t, f32(0.0), f32(1.0))
					out_n += 1
				}
			}
			if out_n < len(dst^) {
				dst[out_n] = curr
				out_n += 1
			}
		} else if d_prev >= 0 {
			denom := d_prev - d_curr
			t := abs(denom) > 1e-12 ? (d_prev / denom) : f32(0.0)
			if out_n < len(dst^) {
				dst[out_n] = prev + (curr - prev) * clamp(t, f32(0.0), f32(1.0))
				out_n += 1
			}
		}
		prev = curr
		d_prev = d_curr
	}
	return out_n
}

// Clips a 3D triangle against a vertical XZ cell column [x0, x1] x [z0, z1]
// via Sutherland-Hodgman and returns the exact Y interval inside that column.
@(private = "file")
_tri_cell_y_interval :: proc(a, b, c: [3]f32, x0, x1, z0, z1: f32) -> (ymin, ymax: f32, ok: bool) {
	buf_a: [8][3]f32
	buf_b: [8][3]f32
	buf_a[0] = a
	buf_a[1] = b
	buf_a[2] = c
	n := 3
	n = _clip_poly_axis(buf_a[:n], &buf_b, 0, x0, true)
	if n == 0 do return 0, 0, false
	n = _clip_poly_axis(buf_b[:n], &buf_a, 0, x1, false)
	if n == 0 do return 0, 0, false
	n = _clip_poly_axis(buf_a[:n], &buf_b, 2, z0, true)
	if n == 0 do return 0, 0, false
	n = _clip_poly_axis(buf_b[:n], &buf_a, 2, z1, false)
	if n == 0 do return 0, 0, false

	ymin = buf_a[0].y
	ymax = buf_a[0].y
	for i in 1 ..< n {
		if buf_a[i].y < ymin do ymin = buf_a[i].y
		if buf_a[i].y > ymax do ymax = buf_a[i].y
	}
	return ymin, ymax, true
}

@(private = "file")
_nav_tile_job_worker :: proc(user_data: rawptr) {
	job := cast(^_Nav_Tile_Job)user_data
	if job == nil do return

	defer intrinsics.atomic_store_explicit(&job.done, true, .Release)

	if job.build_3d {
		job.out_chunks_3d = nav3d_rasterize_column_from_tris(
			job.coord,
			job.vol_min_y,
			job.vol_max_y,
			job.tris,
			job.agent_radius,
			runtime.default_allocator(),
		)
	}
	if len(job.tris) == 0 do return

	res := int(job.res)
	apron := int(NAV_APRON)
	g := res + 2 * apron
	cs := NAV_TILE_SIZE / f32(res)
	inv_cs := 1.0 / cs
	min_xz, _ := _tile_world_bounds(job.coord)
	orig_x := min_xz.x - f32(apron) * cs
	orig_z := min_xz.y - f32(apron) * cs

	cells := make([]_HF_Cell, g * g, context.temp_allocator)
	// Pass 1: rasterize upward walkable floor triangles at cell centers.
	for tri in job.tris {
		a, b, c := tri[0], tri[1], tri[2]
		cross_n := linalg.cross(b - a, c - a)
		area2 := linalg.length(cross_n)
		if area2 <= 1e-6 do continue
		ny := cross_n.y / area2
		if ny < job.min_dot_y do continue

		gx0, gx1, gz0, gz1, ok := _tri_cell_bounds(a, b, c, orig_x, orig_z, inv_cs, g)
		if !ok do continue

		v0x := c.x - a.x; v0z := c.z - a.z
		v1x := b.x - a.x; v1z := b.z - a.z
		denom := v0x * v1z - v1x * v0z
		if abs(denom) < 1e-8 do continue
		inv_d := 1.0 / denom

		for gz in gz0 ..= gz1 {
			pz := orig_z + (f32(gz) + 0.5) * cs
			v2z := pz - a.z
			row := gz * g
			for gx in gx0 ..= gx1 {
				px := orig_x + (f32(gx) + 0.5) * cs
				v2x := px - a.x
				u := (v2x * v1z - v1x * v2z) * inv_d
				v := (v0x * v2z - v2x * v0z) * inv_d
				if u >= -0.02 && v >= -0.02 && (u + v) <= 1.04 {
					uc := clamp(u, f32(0.0), f32(1.0))
					vc := clamp(v, f32(0.0), f32(1.0))
					if uc + vc > 1.0 {
						s := 1.0 / (uc + vc)
						uc *= s
						vc *= s
					}
					y := a.y + uc * (c.y - a.y) + vc * (b.y - a.y)
					_hf_insert_floor(&cells[row + gx], y)
				}
			}
		}
	}

	// Pass 2: check headroom/obstacles over every candidate floor span using exact
	// 3D triangle-vs-cell-column clipping so diagonal walls only block the cells
	// they actually touch and walkable ramps do not self-erase.
	blocked_mask := make([]u8, g * g, context.temp_allocator)
	cell_pad := cs * 0.02
	for tri in job.tris {
		a, b, c := tri[0], tri[1], tri[2]
		cross_n := linalg.cross(b - a, c - a)
		area2 := linalg.length(cross_n)
		if area2 <= 1e-6 do continue
		tri_is_walkable := (cross_n.y / area2) >= job.min_dot_y

		tri_ymin := min(a.y, min(b.y, c.y))
		tri_ymax := max(a.y, max(b.y, c.y))
		tx0 := min(a.x, min(b.x, c.x)) - cell_pad
		tx1 := max(a.x, max(b.x, c.x)) + cell_pad
		tz0 := min(a.z, min(b.z, c.z)) - cell_pad
		tz1 := max(a.z, max(b.z, c.z)) + cell_pad
		gx0 := int(math.floor((tx0 - orig_x) * inv_cs))
		gx1 := int(math.floor((tx1 - orig_x) * inv_cs))
		gz0 := int(math.floor((tz0 - orig_z) * inv_cs))
		gz1 := int(math.floor((tz1 - orig_z) * inv_cs))
		if gx1 < 0 || gx0 >= g || gz1 < 0 || gz0 >= g do continue
		gx0 = clamp(gx0, 0, g - 1)
		gx1 = clamp(gx1, 0, g - 1)
		gz0 = clamp(gz0, 0, g - 1)
		gz1 = clamp(gz1, 0, g - 1)

		for gz in gz0 ..= gz1 {
			row := gz * g
			cz0 := orig_z + f32(gz) * cs - cell_pad
			cz1 := orig_z + f32(gz + 1) * cs + cell_pad
			for gx in gx0 ..= gx1 {
				cidx := row + gx
				cell := &cells[cidx]
				if cell.count == 0 do continue

				// Fast coarse Y pre-reject before clipping against cell column.
				any_candidate := false
				bm := blocked_mask[cidx]
				for si in 0 ..< int(cell.count) {
					if (bm & (u8(1) << u32(si))) != 0 do continue
					fy := cell.ys[si]
					if tri_ymax > fy + job.step_height && tri_ymin < fy + job.agent_height {
						any_candidate = true
						break
					}
				}
				if !any_candidate do continue

				cx0 := orig_x + f32(gx) * cs - cell_pad
				cx1 := orig_x + f32(gx + 1) * cs + cell_pad
				ymin_c, ymax_c, hit := _tri_cell_y_interval(a, b, c, cx0, cx1, cz0, cz1)
				if !hit do continue

				for si in 0 ..< int(cell.count) {
					bit := u8(1) << u32(si)
					if (bm & bit) != 0 do continue
					fy := cell.ys[si]
					// A walkable ramp/floor triangle that forms or meets this floor span
					// inside the cell column is the walkable surface itself, not headroom blockage.
					if tri_is_walkable && ymin_c <= fy + 0.05 && ymax_c >= fy - 0.05 {
						continue
					}
					if ymax_c > fy + job.step_height && ymin_c < fy + job.agent_height {
						bm |= bit
					}
				}
				blocked_mask[cidx] = bm
			}
		}
	}

	// Preserve ALL unblocked floor spans per cell (up to _HF_MAX_SPANS) so multi-story
	// buildings, bridges, and balconies keep every walkable layer intact.
	walk_init_mask := make([]u8, g * g, context.temp_allocator)
	for idx in 0 ..< g * g {
		c := cells[idx]
		if c.count == 0 do continue
		bm := blocked_mask[idx]
		wm := u8(0)
		for si in 0 ..< int(c.count) {
			bit := u8(1) << u32(si)
			if (bm & bit) == 0 {
				wm |= bit
			}
		}
		walk_init_mask[idx] = wm
	}

	// Pass 3: iterative 1-cell agent-radius erosion checking true single-step height deltas
	// per hop (so ledges > step_height like 0.5..0.95m pedestals erode crisply instead of
	// being skipped by an inflated `step_height * erode_r` tolerance!).
	erode_r := int(math.ceil(job.agent_radius / cs))
	if job.stage == .Coarse {
		erode_r = min(erode_r, 1)
	} else {
		erode_r = clamp(erode_r, 0, apron)
	}

	walk_final_mask := make([]u8, g * g, context.temp_allocator)
	copy(walk_final_mask, walk_init_mask)
	if erode_r > 0 {
		step_card := job.step_height + 0.05
		step_diag := job.step_height * 1.42 + 0.05
		scratch_mask := make([]u8, g * g, context.temp_allocator)
		for _ in 0 ..< erode_r {
			for gz in 0 ..< g {
				row := gz * g
				for gx in 0 ..< g {
					cidx := row + gx
					cur_m := walk_final_mask[cidx]
					if cur_m == 0 {
						scratch_mask[cidx] = 0
						continue
					}
					if gx == 0 || gx == g - 1 || gz == 0 || gz == g - 1 {
						scratch_mask[cidx] = 0
						continue
					}
					cell := &cells[cidx]
					next_m := u8(0)
					for si in 0 ..< int(cell.count) {
						sbit := u8(1) << u32(si)
						if (cur_m & sbit) == 0 do continue
						cy := cell.ys[si]
						ok := true
						erode_nb: for dz in -1 ..= 1 {
							nrow := (gz + dz) * g
							for dx in -1 ..= 1 {
								if dx == 0 && dz == 0 do continue
								nidx := nrow + (gx + dx)
								nm := walk_final_mask[nidx]
								if nm == 0 {
									ok = false
									break erode_nb
								}
								max_dy := (dx != 0 && dz != 0) ? step_diag : step_card
								ncell := &cells[nidx]
								has_step := false
								for nsi in 0 ..< int(ncell.count) {
									if (nm & (u8(1) << u32(nsi))) == 0 do continue
									if abs(ncell.ys[nsi] - cy) <= max_dy {
										has_step = true
										break
									}
								}
								if !has_step {
									ok = false
									break erode_nb
								}
							}
						}
						if ok {
							next_m |= sbit
						}
					}
					scratch_mask[cidx] = next_m
				}
			}
			copy(walk_final_mask, scratch_mask)
		}
	}

	// Pass 3b: prune tiny isolated walkable islands (box/crate/barricade/pillar caps)
	// that do not touch the outer tile apron boundary.
	min_island_cells := job.stage == .Coarse ? 3 : 20
	min_island_span  := job.stage == .Coarse ? 2 : 3
	_nav_prune_small_islands(cells, walk_final_mask, g, job.step_height, min_island_cells, min_island_span)

	// Pass 4: Recast-style connected contour extraction + Douglas-Peucker simplification +
	// hole bridging + ear-clipping triangulation (eliminates 0.25m rotated-box staircases!).
	job.out_polys = make([dynamic]Nav_Poly, 0, res * 2, runtime.default_allocator())
	_nav_build_contour_polys(
		cells,
		walk_final_mask,
		res,
		apron,
		min_xz,
		cs,
		job.step_height,
		job.stage == .Coarse,
		&job.out_polys,
	)

	// Pre-stitch intra-tile shared edges on worker thread.
	if len(job.out_polys) > 0 {
		_Edge_Ref :: struct {
			poly_idx: i32,
			edge_idx: i32,
		}
		edge_map := make(map[_Edge_Key]_Edge_Ref, len(job.out_polys) * 3, context.temp_allocator)
		for &p, pi in job.out_polys {
			for ei in 0 ..< 3 {
				ek := _make_undirected_edge(p.verts[ei], p.verts[(ei + 1) % 3])
				if other, has := edge_map[ek]; has {
					if other.poly_idx != i32(pi) {
						p.neighbors[ei] = other.poly_idx
						job.out_polys[other.poly_idx].neighbors[other.edge_idx] = i32(pi)
					}
				} else {
					edge_map[ek] = _Edge_Ref{i32(pi), i32(ei)}
				}
			}
		}
	}
}

@(private = "file")
_dispatch_tile_job :: proc(w: ^World, tile: ^_Nav_Tile, stage: _Nav_Bake_Stage) {
	if tile == nil || stage == .None do return
	res := stage == .Coarse ? NAV_COARSE_RES : NAV_FINE_RES
	tris := _snapshot_tile_geometry(w, tile.coord, res)

	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	if _nav_tiled.active_jobs == nil {
		_nav_tiled.active_jobs = make([dynamic]^_Nav_Tile_Job, 0, 8)
	}
	slope_c := clamp(_nav_tiled.max_slope_deg, 1.0, 89.0)
	vmin_y := tile.vol_min_y
	vmax_y := tile.vol_max_y
	if vmax_y <= vmin_y {
		vmin_y = -8.0
		vmax_y = 24.0
	}
	job := new(_Nav_Tile_Job)
	job.coord        = tile.coord
	job.stage        = stage
	job.res          = res
	job.agent_radius = _nav_tiled.agent_radius
	job.agent_height = _nav_tiled.agent_height
	job.step_height  = _nav_tiled.step_height
	job.min_dot_y    = math.cos(math.to_radians(slope_c))
	job.build_3d     = tile.enable_3d && (stage == .Fine || !tile.has_3d)
	job.vol_min_y    = vmin_y
	job.vol_max_y    = vmax_y
	job.tris         = tris

	tile.in_flight = stage
	if stage == .Coarse {
		tile.pending_coarse = false
	} else {
		tile.pending_fine = false
	}
	append(&_nav_tiled.active_jobs, job)
	core.job_dispatch(_nav_tile_job_worker, job, &job.fence, lane = .Background)
}

@(private = "file")
_nav_tiled_harvest_finished :: proc() {
	for i := len(_nav_tiled.active_jobs) - 1; i >= 0; i -= 1 {
		job := _nav_tiled.active_jobs[i]
		if !intrinsics.atomic_load_explicit(&job.done, .Acquire) do continue
		core.job_wait(&job.fence, assist_bg = true)
		ordered_remove(&_nav_tiled.active_jobs, i)

		if _nav_tiled.tiles != nil {
			if tile, ok := &_nav_tiled.tiles[job.coord]; ok {
				if tile.in_flight == job.stage {
					tile.in_flight = .None
				}
				if job.build_3d && job.out_chunks_3d != nil {
					nav3d_commit_column(job.coord, job.out_chunks_3d[:])
					tile.has_3d = true
				}
				if job.stage == .Coarse {
					tile.has_coarse = true
					if !tile.has_fine {
						if tile.polys != nil do delete(tile.polys)
						tile.polys = job.out_polys
						job.out_polys = nil
						_nav_tiled.need_rebuild = true
					}
				} else {
					tile.has_fine = true
					if tile.polys != nil do delete(tile.polys)
					tile.polys = job.out_polys
					job.out_polys = nil
					_nav_tiled.need_rebuild = true
				}
			}
		}

		if job.out_chunks_3d != nil do delete(job.out_chunks_3d)
		if job.out_polys != nil do delete(job.out_polys)
		if job.tris != nil do delete(job.tris, runtime.default_allocator())
		free(job, runtime.default_allocator())
	}
}

@(private = "file")
_nav_tiled_assemble_navmesh :: proc() {
	_nav_tiled_ensure_defaults()
	if _nav_tiled.tiles == nil do return

	total_polys := 0
	for _, &tile in _nav_tiled.tiles {
		total_polys += len(tile.polys)
	}
	if total_polys == 0 {
		_nav_tiled.next_version += 1
		navmesh_clear_active()
		_nav_tiled.need_rebuild = false
		return
	}

	nm := NavMesh{
		max_slope_deg = _nav_tiled.max_slope_deg,
		polys         = make([dynamic]Nav_Poly, 0, total_polys, runtime.default_allocator()),
	}
	for _, &tile in _nav_tiled.tiles {
		if len(tile.polys) == 0 do continue
		base := i32(len(nm.polys))
		for p in tile.polys {
			np := p
			for ni in 0 ..< 3 {
				if np.neighbors[ni] >= 0 {
					np.neighbors[ni] += base
				}
			}
			append(&nm.polys, np)
		}
	}

	_ = navmesh_stitch_seams(&nm, 0.08, max(_nav_tiled.step_height, f32(0.35)))
	navmesh_rebuild_spatial_grid(&nm, runtime.default_allocator())
	_nav_tiled.next_version += 1
	nm.version = _nav_tiled.next_version
	navmesh_set_active(nm)
	_nav_tiled.need_rebuild = false
}

@(private = "file")
_Invoker_Region :: struct {
	pos:     [3]f32,
	gen_r:   f32,
	rem_r:   f32,
	want_3d: bool,
	min_y:   f32,
	max_y:   f32,
}

@(private = "file")
_nav_tiled_sync_invokers :: proc(w: ^World) {
	if w == nil do return

	regions := make([dynamic]_Invoker_Region, 0, 8, context.temp_allocator)
	if ipool := nav_invokers(w); ipool != nil {
		it := pool_iterator(ipool)
		for inv, _ in pool_next(&it) {
			if !inv.enabled || !pool_valid(&w.transforms, Handle(inv.owner)) do continue
			tw := transform_world(inv.owner)
			gr := max(inv.generation_radius, NAV_TILE_SIZE * 0.5)
			rr := max(inv.removal_radius, gr + NAV_TILE_SIZE)
			lo_y := tw.position.y + inv.volume_min_y
			hi_y := tw.position.y + inv.volume_max_y
			if hi_y <= lo_y do hi_y = lo_y + 32.0
			append(&regions, _Invoker_Region{
				pos     = tw.position,
				gen_r   = gr,
				rem_r   = rr,
				want_3d = inv.enable_3d_volume,
				min_y   = lo_y,
				max_y   = hi_y,
			})
		}
	}
	if apool := nav_mesh_agents(w); apool != nil {
		ait := pool_iterator(apool)
		for ag, _ in pool_next(&ait) {
			if !ag.enabled || ag.invoker_radius <= 0 || !pool_valid(&w.transforms, Handle(ag.owner)) do continue
			tw := transform_world(ag.owner)
			gr := ag.invoker_radius
			rr := max(gr * 1.5, gr + NAV_TILE_SIZE)
			append(&regions, _Invoker_Region{
				pos     = tw.position,
				gen_r   = gr,
				rem_r   = rr,
				want_3d = ag.is_flying,
				min_y   = tw.position.y - 8.0,
				max_y   = tw.position.y + 24.0,
			})
		}
	}

	if len(regions) == 0 do return

	for reg in regions {
		c0 := _world_to_tile_coord(reg.pos.x - reg.gen_r, reg.pos.z - reg.gen_r)
		c1 := _world_to_tile_coord(reg.pos.x + reg.gen_r, reg.pos.z + reg.gen_r)
		gen_lim := reg.gen_r + NAV_TILE_SIZE * 0.75
		gen_lim2 := gen_lim * gen_lim

		for tz in c0.y ..= c1.y {
			for tx in c0.x ..= c1.x {
				cx := (f32(tx) + 0.5) * NAV_TILE_SIZE
				cz := (f32(tz) + 0.5) * NAV_TILE_SIZE
				dx := cx - reg.pos.x
				dz := cz - reg.pos.z
				if dx * dx + dz * dz > gen_lim2 do continue

				coord := [2]i32{tx, tz}
				existed := _nav_tiled.tiles != nil && (coord in _nav_tiled.tiles)
				tile := _ensure_tile(coord)
				if !existed {
					tile.invoker_managed = true
				}
				if !tile.has_coarse && !tile.has_fine {
					tile.pending_coarse = true
				}
				if !tile.has_fine {
					tile.pending_fine = true
				}
				if reg.want_3d {
					if !tile.enable_3d {
						tile.enable_3d = true
						tile.vol_min_y = reg.min_y
						tile.vol_max_y = reg.max_y
						if !tile.has_3d {
							tile.pending_fine = true
						}
					} else {
						if reg.min_y < tile.vol_min_y - 4.0 {
							tile.vol_min_y = reg.min_y
							tile.pending_fine = true
						}
						if reg.max_y > tile.vol_max_y + 4.0 {
							tile.vol_max_y = reg.max_y
							tile.pending_fine = true
						}
					}
				}
			}
		}
	}

	if _nav_tiled.tiles != nil && len(_nav_tiled.tiles) > 0 {
		to_evict := make([dynamic][2]i32, 0, 8, context.temp_allocator)
		for coord, &tile in _nav_tiled.tiles {
			if !tile.invoker_managed || tile.in_flight != .None do continue
			cx := (f32(coord.x) + 0.5) * NAV_TILE_SIZE
			cz := (f32(coord.y) + 0.5) * NAV_TILE_SIZE
			keep := false
			for reg in regions {
				rem_lim := reg.rem_r + NAV_TILE_SIZE * 0.75
				dx := cx - reg.pos.x
				dz := cz - reg.pos.z
				if dx * dx + dz * dz <= rem_lim * rem_lim {
					keep = true
					break
				}
			}
			if !keep {
				append(&to_evict, coord)
			}
		}
		for coord in to_evict {
			if tile, ok := &_nav_tiled.tiles[coord]; ok && tile.polys != nil {
				delete(tile.polys)
			}
			delete_key(&_nav_tiled.tiles, coord)
			nav3d_evict_column(coord.x, coord.y)
			_nav_tiled.need_rebuild = true
		}
	}
}

nav_tiled_active_tile_count :: proc() -> int {
	if _nav_tiled.tiles == nil do return 0
	return len(_nav_tiled.tiles)
}

Nav_Tile_Debug_State :: enum u8 {
	Pending     = 0,
	Coarse      = 1,
	Fine        = 2,
	Quarantined = 3,
}

Nav_Tile_Debug_Info :: struct {
	coord:           [2]i32,
	min_xz:          [2]f32,
	max_xz:          [2]f32,
	avg_y:           f32,
	vol_min_y:       f32,
	vol_max_y:       f32,
	poly_count:      i32,
	state:           Nav_Tile_Debug_State,
	in_flight:       bool,
	invoker_managed: bool,
	has_3d:          bool,
	enable_3d:       bool,
}

// Collects a read-only debug snapshot of all active tiled NavMesh tiles for
// viewport visualization and inspection tools.
nav_tiled_collect_debug_info :: proc(allocator := context.temp_allocator) -> []Nav_Tile_Debug_Info {
	if _nav_tiled.tiles == nil || len(_nav_tiled.tiles) == 0 do return nil
	out := make([dynamic]Nav_Tile_Debug_Info, 0, len(_nav_tiled.tiles), allocator)
	for coord, &tile in _nav_tiled.tiles {
		min_xz, max_xz := _tile_world_bounds(coord)
		avg_y := f32(0.0)
		if len(tile.polys) > 0 {
			y_sum := f32(0.0)
			for p in tile.polys {
				y_sum += p.center.y
			}
			avg_y = y_sum / f32(len(tile.polys))
		}
		state := Nav_Tile_Debug_State.Pending
		if nav_is_tile_quarantined(coord) {
			state = .Quarantined
		} else if tile.has_fine {
			state = .Fine
		} else if tile.has_coarse {
			state = .Coarse
		}
		append(&out, Nav_Tile_Debug_Info{
			coord           = coord,
			min_xz          = min_xz,
			max_xz          = max_xz,
			avg_y           = avg_y,
			vol_min_y       = tile.vol_min_y,
			vol_max_y       = tile.vol_max_y,
			poly_count      = i32(len(tile.polys)),
			state           = state,
			in_flight       = tile.in_flight != .None,
			invoker_managed = tile.invoker_managed,
			has_3d          = tile.has_3d,
			enable_3d       = tile.enable_3d,
		})
	}
	return out[:]
}

nav_tiled_in_flight_count :: proc() -> int {
	if _nav_tiled.active_jobs == nil do return 0
	return len(_nav_tiled.active_jobs)
}

nav_tiled_has_pending_work :: proc() -> bool {
	if _nav_tiled.need_rebuild do return true
	if _nav_tiled.obs_debounce > 0 do return true
	if navmesh_has_pending_dirty() do return true
	if _nav_tiled.active_jobs != nil && len(_nav_tiled.active_jobs) > 0 do return true
	if _nav_tiled.tiles == nil do return false
	for coord, &tile in _nav_tiled.tiles {
		if tile.pending_coarse do return true
		if tile.pending_fine && !nav_is_tile_quarantined(coord) do return true
	}
	return false
}

// Pumps non-blocking tile harvests and worker dispatches (used by Edit-Mode preview bake).
nav_tiled_poll_preview :: proc(w: ^World) {
	_nav_tiled_ensure_defaults()
	if _nav_tiled.quarantine_until != nil && len(_nav_tiled.quarantine_until) > 0 {
		_nav_tiled.elapsed += 0.05
		expired := make([dynamic][2]i32, 0, len(_nav_tiled.quarantine_until), context.temp_allocator)
		for coord, until in _nav_tiled.quarantine_until {
			if _nav_tiled.elapsed >= until {
				append(&expired, coord)
			}
		}
		for coord in expired {
			delete_key(&_nav_tiled.quarantine_until, coord)
			tile := _ensure_tile(coord)
			tile.pending_fine = true
		}
	}
	// Consume dirty geometry events (CSG blasts, inspector edits) and track moved static props in Edit Mode too!
	if dirty, bmin, bmax := navmesh_consume_dirty(); dirty {
		nav_tiled_mark_bounds_dirty(bmin, bmax)
	}
	nav_tiled_sync_dynamic_obstacles(w)

	_nav_tiled_harvest_finished()

	if w != nil && _nav_tiled.tiles != nil {
		MAX_DISPATCH_PER_FRAME :: 8
		dispatched := 0
		for _, &tile in _nav_tiled.tiles {
			if dispatched >= MAX_DISPATCH_PER_FRAME do break
			if tile.in_flight != .None || !tile.pending_coarse do continue
			_dispatch_tile_job(w, &tile, .Coarse)
			dispatched += 1
		}
		for coord, &tile in _nav_tiled.tiles {
			if dispatched >= MAX_DISPATCH_PER_FRAME do break
			if tile.in_flight != .None || !tile.pending_fine do continue
			if nav_is_tile_quarantined(coord) do continue
			_dispatch_tile_job(w, &tile, .Fine)
			dispatched += 1
		}
	}

	if _nav_tiled.need_rebuild {
		_nav_tiled_assemble_navmesh()
	}
}

// Queues non-blocking 2.5D preview baking across the ENTIRE playable scene's static geometry bounds
// (clamped to a safe radius around the scene/camera so open-world slabs never explode memory),
// while enabling 3D volumetric chunks near the camera/invokers.
nav_tiled_preview_bake_scene_bounds :: proc(
	w:               ^World,
	fallback_center: [3]f32,
	max_half_extent: f32 = 224.0,
) -> int {
	_nav_tiled_ensure_defaults()
	if w == nil do return 0

	if _nav_tiled.quarantine_until != nil && len(_nav_tiled.quarantine_until) > 0 {
		clear(&_nav_tiled.quarantine_until)
	}

	bmin := [3]f32{ 1e30,  1e30,  1e30}
	bmax := [3]f32{-1e30, -1e30, -1e30}
	found := false

	if mr_pool := mesh_renderers(w); mr_pool != nil {
		it := pool_iterator(mr_pool)
		for mr, _ in pool_next(&it) {
			if !mr.enabled || mr.mobility != .Static do continue
			t := pool_get(&w.transforms, Handle(mr.owner))
			if t == nil || !transform_active_in_hierarchy(mr.owner) do continue
			if _, rb_idx := transform_find_comp(t, .Rigidbody); rb_idx >= 0 do continue
			if _, nav_idx := transform_find_comp(t, .NavMeshAgent); nav_idx >= 0 do continue
			wmin, wmax, _, ok := _nav_mr_world_aabb(mr)
			if !ok do continue
			bmin.x = min(bmin.x, wmin.x); bmin.y = min(bmin.y, wmin.y); bmin.z = min(bmin.z, wmin.z)
			bmax.x = max(bmax.x, wmax.x); bmax.y = max(bmax.y, wmax.y); bmax.z = max(bmax.z, wmax.z)
			found = true
		}
	}
	// Also include static geometry from registered providers (CSGVolume, Physics3D static colliders)
	// so pure-CSG or collider-only scenes bake across their full playable bounds too.
	{
		_Bounds_Acc :: struct {
			bmin, bmax: [3]f32,
			found:      bool,
		}
		acc := _Bounds_Acc{bmin = bmin, bmax = bmax, found = found}
		cap_probe := max(max_half_extent, NAV_TILE_SIZE)
		qmin := [3]f32{fallback_center.x - cap_probe, -512.0, fallback_center.z - cap_probe}
		qmax := [3]f32{fallback_center.x + cap_probe,  512.0, fallback_center.z + cap_probe}
		emit_bounds :: proc(user: rawptr, v0, v1, v2: [3]f32) {
			a := cast(^_Bounds_Acc)user
			for p in ([3][3]f32{v0, v1, v2}) {
				a.bmin.x = min(a.bmin.x, p.x); a.bmin.y = min(a.bmin.y, p.y); a.bmin.z = min(a.bmin.z, p.z)
				a.bmax.x = max(a.bmax.x, p.x); a.bmax.y = max(a.bmax.y, p.y); a.bmax.z = max(a.bmax.z, p.z)
			}
			a.found = true
		}
		for i in 0 ..< _nav_providers.count {
			if p := _nav_providers.procs[i]; p != nil {
				p(w, qmin, qmax, emit_bounds, &acc)
			}
		}
		bmin, bmax, found = acc.bmin, acc.bmax, acc.found
	}
	if !found {
		return nav_tiled_preview_bake_invokers(w, fallback_center, 48.0, true)
	}

	// Clamp to `max_half_extent` centered around geometry midpoint so accidental sky-sized planes stay bounded
	mid_x := (bmin.x + bmax.x) * 0.5
	mid_z := (bmin.z + bmax.z) * 0.5
	cap_r := max(max_half_extent, NAV_TILE_SIZE)
	bmin.x = max(bmin.x, mid_x - cap_r)
	bmax.x = min(bmax.x, mid_x + cap_r)
	bmin.z = max(bmin.z, mid_z - cap_r)
	bmax.z = min(bmax.z, mid_z + cap_r)

	c0 := _world_to_tile_coord(bmin.x, bmin.z)
	c1 := _world_to_tile_coord(bmax.x, bmax.z)
	for tz in c0.y ..= c1.y {
		for tx in c0.x ..= c1.x {
			coord := [2]i32{tx, tz}
			tile := _ensure_tile(coord)
			tile.invoker_managed = false
			if !tile.has_coarse && !tile.has_fine {
				tile.pending_coarse = true
			}
			tile.pending_fine = true
			// Enable 3D volumetric chunks within 48m of camera for fast Edit-Mode EQS preview
			tcx := (f32(tx) + 0.5) * NAV_TILE_SIZE
			tcz := (f32(tz) + 0.5) * NAV_TILE_SIZE
			dx := tcx - fallback_center.x
			dz := tcz - fallback_center.z
			if dx * dx + dz * dz <= 48.0 * 48.0 {
				tile.enable_3d = true
				tile.vol_min_y = min(bmin.y - 2.0, fallback_center.y - 8.0)
				tile.vol_max_y = max(bmax.y + 4.0, fallback_center.y + 16.0)
			}
		}
	}
	// Seed dynamic obstacle snapshot immediately so subsequent gizmo moves dirty old & new tiles!
	nav_tiled_sync_dynamic_obstacles(w, immediate = true)
	nav_tiled_poll_preview(w)
	return nav_tiled_active_tile_count()
}

// Queues non-blocking 2.5D + 3D preview baking around active NavInvokers in Edit Mode,
// or around `fallback_center` when no active invokers exist in the scene.
nav_tiled_preview_bake_invokers :: proc(
	w:                  ^World,
	fallback_center:    [3]f32,
	fallback_radius:    f32 = 24.0,
	enable_3d_fallback: bool = true,
) -> int {
	_nav_tiled_ensure_defaults()
	if w == nil do return 0

	// Clear any stale destruction quarantines before explicit Edit-Mode preview baking.
	if _nav_tiled.quarantine_until != nil && len(_nav_tiled.quarantine_until) > 0 {
		clear(&_nav_tiled.quarantine_until)
	}

	invoker_count := 0
	if ipool := nav_invokers(w); ipool != nil {
		it := pool_iterator(ipool)
		for inv, _ in pool_next(&it) {
			if inv.enabled && pool_valid(&w.transforms, Handle(inv.owner)) {
				invoker_count += 1
			}
		}
	}
	if apool := nav_mesh_agents(w); apool != nil {
		ait := pool_iterator(apool)
		for ag, _ in pool_next(&ait) {
			if ag.enabled && ag.invoker_radius > 0 && pool_valid(&w.transforms, Handle(ag.owner)) {
				invoker_count += 1
			}
		}
	}

	if invoker_count > 0 {
		_nav_tiled_sync_invokers(w)
		if _nav_tiled.tiles != nil {
			for _, &tile in _nav_tiled.tiles {
				tile.pending_fine = true
			}
		}
	} else {
		gr := max(fallback_radius, NAV_TILE_SIZE * 0.5)
		c0 := _world_to_tile_coord(fallback_center.x - gr, fallback_center.z - gr)
		c1 := _world_to_tile_coord(fallback_center.x + gr, fallback_center.z + gr)
		gen_lim := gr + NAV_TILE_SIZE * 0.75
		gen_lim2 := gen_lim * gen_lim
		for tz in c0.y ..= c1.y {
			for tx in c0.x ..= c1.x {
				cx := (f32(tx) + 0.5) * NAV_TILE_SIZE
				cz := (f32(tz) + 0.5) * NAV_TILE_SIZE
				dx := cx - fallback_center.x
				dz := cz - fallback_center.z
				if dx * dx + dz * dz > gen_lim2 do continue
				coord := [2]i32{tx, tz}
				existed := _nav_tiled.tiles != nil && (coord in _nav_tiled.tiles)
				tile := _ensure_tile(coord)
				if !existed {
					tile.invoker_managed = true
				}
				if !tile.has_coarse && !tile.has_fine {
					tile.pending_coarse = true
				}
				tile.pending_fine = true
				if enable_3d_fallback {
					tile.enable_3d = true
					tile.vol_min_y = fallback_center.y - 8.0
					tile.vol_max_y = fallback_center.y + 16.0
				}
			}
		}
	}

	nav_tiled_sync_dynamic_obstacles(w, immediate = true)
	nav_tiled_poll_preview(w)
	return nav_tiled_active_tile_count()
}

// Per-frame tiled NavMesh driver (`order=45`, strictly before `nav_agents_update` at `50`).
@(update={order=45})
nav_tiled_update :: proc(dt: f32) {
	_nav_tiled_ensure_defaults()
	if dt > 0 {
		_nav_tiled.elapsed += dt
	}

	// Expire settled destruction quarantines -> allow queued Fine rebakes.
	if _nav_tiled.quarantine_until != nil && len(_nav_tiled.quarantine_until) > 0 {
		expired := make([dynamic][2]i32, 0, len(_nav_tiled.quarantine_until), context.temp_allocator)
		for coord, until in _nav_tiled.quarantine_until {
			if _nav_tiled.elapsed >= until {
				append(&expired, coord)
			}
		}
		for coord in expired {
			delete_key(&_nav_tiled.quarantine_until, coord)
			tile := _ensure_tile(coord)
			tile.pending_fine = true
		}
	}

	// Harvest dirty geometry events emitted by CSG blast drains / dynamic edits.
	if dirty, bmin, bmax := navmesh_consume_dirty(); dirty {
		nav_tiled_mark_bounds_dirty(bmin, bmax)
	}

	_nav_tiled_harvest_finished()

	w := ctx_world()
	_nav_tiled_sync_invokers(w)
	nav_tiled_sync_dynamic_obstacles(w)

	if w != nil && _nav_tiled.tiles != nil {
		MAX_DISPATCH_PER_FRAME :: 4
		dispatched := 0
		// Priority 1: Coarse passes restore connectivity fastest on newly dirty tiles.
		for _, &tile in _nav_tiled.tiles {
			if dispatched >= MAX_DISPATCH_PER_FRAME do break
			if tile.in_flight != .None || !tile.pending_coarse do continue
			_dispatch_tile_job(w, &tile, .Coarse)
			dispatched += 1
		}
		// Priority 2: Fine passes (suppressed while tile is inside active destruction quarantine).
		for coord, &tile in _nav_tiled.tiles {
			if dispatched >= MAX_DISPATCH_PER_FRAME do break
			if tile.in_flight != .None || !tile.pending_fine do continue
			if nav_is_tile_quarantined(coord) do continue
			_dispatch_tile_job(w, &tile, .Fine)
			dispatched += 1
		}
	}

	if _nav_tiled.need_rebuild {
		_nav_tiled_assemble_navmesh()
	}
}

// Synchronously dispatches and waits on all pending unquarantined tiles and rebuilds
// the active `NavMesh` (for baking tools & unit tests).
nav_tiled_flush_all :: proc() {
	_nav_tiled_ensure_defaults()
	w := ctx_world()
	for {
		for i := len(_nav_tiled.active_jobs) - 1; i >= 0; i -= 1 {
			core.job_wait(&_nav_tiled.active_jobs[i].fence, assist_bg = true)
		}
		_nav_tiled_harvest_finished()

		did_dispatch := false
		if w != nil && _nav_tiled.tiles != nil {
			for coord, &tile in _nav_tiled.tiles {
				if tile.in_flight != .None do continue
				if tile.pending_coarse {
					_dispatch_tile_job(w, &tile, .Coarse)
					did_dispatch = true
				} else if tile.pending_fine && !nav_is_tile_quarantined(coord) {
					_dispatch_tile_job(w, &tile, .Fine)
					did_dispatch = true
				}
			}
		}
		if !did_dispatch && len(_nav_tiled.active_jobs) == 0 do break
	}
	if _nav_tiled.need_rebuild {
		_nav_tiled_assemble_navmesh()
	}
}

// Synchronous helper to bake all tiles intersecting `bounds_min..bounds_max`.
nav_tiled_rebake_bounds_sync :: proc(
	w:             ^World,
	bounds_min:    [3]f32,
	bounds_max:    [3]f32,
	agent_radius:  f32 = 0.35,
	max_slope_deg: f32 = 45.0,
) -> bool {
	if w == nil do return false
	_nav_tiled.agent_radius = max(agent_radius, f32(0.05))
	_nav_tiled.max_slope_deg = clamp(max_slope_deg, 1.0, 89.0)
	_nav_tiled_ensure_defaults()
	nav_tiled_mark_bounds_dirty(bounds_min, bounds_max)
	if _nav_tiled.tiles != nil {
		c0 := _world_to_tile_coord(bounds_min.x - _nav_tiled.agent_radius, bounds_min.z - _nav_tiled.agent_radius)
		c1 := _world_to_tile_coord(bounds_max.x + _nav_tiled.agent_radius, bounds_max.z + _nav_tiled.agent_radius)
		for tz in c0.y ..= c1.y {
			for tx in c0.x ..= c1.x {
				tile := _ensure_tile({tx, tz})
				// Jump straight to Fine for sync rebake calls and enable 3D volumetric rasterization.
				tile.pending_coarse = false
				tile.pending_fine = true
				tile.enable_3d = true
				tile.vol_min_y = min(tile.vol_min_y, bounds_min.y - 2.0)
				tile.vol_max_y = max(tile.vol_max_y, bounds_max.y + 8.0)
			}
		}
	}
	prev_w := _ctx_world_swap(w)
	defer _ = _ctx_world_swap(prev_w)
	nav_tiled_flush_all()
	return navmesh_has_active()
}

@(private = "file")
_ctx_world_swap :: proc(w: ^World) -> ^World {
	uc := ctx_get()
	if uc == nil do return nil
	old := uc.world
	uc.world = w
	return old
}

// Waits for any in-flight tile bake jobs and releases all tiled navmesh allocations.
nav_tiled_reset :: proc() {
	nav_agents_reset_async()

	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	if _nav_tiled.active_jobs != nil {
		for job in _nav_tiled.active_jobs {
			core.job_wait(&job.fence, assist_bg = true)
			if job.out_chunks_3d != nil do delete(job.out_chunks_3d)
			if job.out_polys != nil do delete(job.out_polys)
			if job.tris != nil do delete(job.tris, runtime.default_allocator())
			free(job, runtime.default_allocator())
		}
		delete(_nav_tiled.active_jobs)
		_nav_tiled.active_jobs = nil
	}
	if _nav_tiled.tiles != nil {
		for _, &tile in _nav_tiled.tiles {
			if tile.polys != nil do delete(tile.polys)
		}
		delete(_nav_tiled.tiles)
		_nav_tiled.tiles = nil
	}
	if _nav_tiled.quarantine_until != nil {
		delete(_nav_tiled.quarantine_until)
		_nav_tiled.quarantine_until = nil
	}
	if _nav_tiled.obstacles != nil {
		delete(_nav_tiled.obstacles)
		_nav_tiled.obstacles = nil
	}
	_nav_tiled.obs_world_ptr   = nil
	_nav_tiled.obs_last_gen    = 0
	_nav_tiled.obs_pending_gen = 0
	_nav_tiled.obs_last_t_cnt  = 0
	_nav_tiled.obs_last_mr_cnt = 0
	_nav_tiled.obs_poll_tick   = 0
	_nav_tiled.obs_debounce    = 0
	_nav_tiled.obs_seq         = 0
	_nav_tiled.elapsed = 0
	_nav_tiled.need_rebuild = false
	_nav_tiled.next_version = 1
	_, _, _ = navmesh_consume_dirty()
	navmesh_clear_active()
	nav3d_clear()
}

@(phase={key=ExitingPlayMode})
_nav_tiled_on_exit_play :: proc() {
	nav_tiled_reset()
}

@(phase={key=Shutdown})
_nav_tiled_on_shutdown :: proc() {
	nav_tiled_reset()
}
