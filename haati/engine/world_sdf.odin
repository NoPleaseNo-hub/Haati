package engine

// =============================================================================
// 2-Cascade World Signed Distance Field Manager (`world_sdf.odin`)
// =============================================================================
// Collects static MeshRenderer OBBs + CSGVolume convex half-space hulls (via plugin
// hook) into CPU/GPU 2-cascade SDFs (`near`: 64^3 @ 0.5m = 32m, `far`: 64^3 @ 2.0m = 128m)
// for soft Distance Field Ambient Occlusion (DFAO) and DDGI probe wall relocation.

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:simd"
import gfx "gfx"

WORLD_SDF_NEAR_STEP :: f32(0.18)
WORLD_SDF_FAR_STEP  :: f32(0.80)

World_SDF_CSG_Collector      :: proc(out_hulls: ^[dynamic]gfx.SDF_Hull, out_planes: ^[dynamic]gfx.SDF_Plane)
World_SDF_CSG_Cut_Collector  :: proc(out_cuts: ^[dynamic]gfx.SDF_Cut_Sphere)
World_SDF_CSG_Hash_Provider  :: proc() -> u64
World_SDF_Physics_Query_Proc :: proc(p: [3]f32) -> (dist: f32, grad: [3]f32, ok: bool)
World_SDF_Dynamic_Filter_Proc:: proc(h: Transform_Handle) -> bool

// Plugin-registered emissive geometry collector (reused by CSG emissives & dynamic GI).
DDGI_Emissive_Sample :: struct {
	owner:  Transform_Handle,
	pos:    [3]f32,
	power:  f32,
	color:  [3]f32,
	radius: f32,
}

DDGI_Emissive_Collector :: proc(cam_pos: [3]f32, out: ^[dynamic]DDGI_Emissive_Sample)

@(private = "file")
_ddgi_emissive_collectors: [dynamic]DDGI_Emissive_Collector

ddgi_register_emissive_collector :: proc(cb: DDGI_Emissive_Collector) {
	if cb == nil do return
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	for existing in _ddgi_emissive_collectors {
		if existing == cb do return
	}
	append(&_ddgi_emissive_collectors, cb)
}

ddgi_unregister_emissive_collector :: proc(cb: DDGI_Emissive_Collector) {
	if cb == nil do return
	for existing, i in _ddgi_emissive_collectors {
		if existing == cb {
			unordered_remove(&_ddgi_emissive_collectors, i)
			return
		}
	}
}

@(private)
_ddgi_run_emissive_collectors :: proc(cam_pos: [3]f32, out: ^[dynamic]DDGI_Emissive_Sample) {
	if out == nil do return
	for cb in _ddgi_emissive_collectors {
		if cb != nil do cb(cam_pos, out)
	}
}

// Lightweight compat stub for legacy Material Studio Shader tests / world queries.
ddgi_collect_emissive_samples :: proc(cam_pos: [3]f32, out: ^[dynamic]DDGI_Emissive_Sample) {
	_ddgi_run_emissive_collectors(cam_pos, out)
}

// 32-byte AVX2-aligned single-slab 8-wide SIMD-padded SoA layout for analytical OBB evaluation on CPU.
@(private = "file")
_SDF_OBB_SoA :: struct {
	slab:              []u8,
	cap_padded:        int,
	count:             int,
	padded_count:      int,
	cx, cy, cz:        []f32,
	ex, ey, ez:        []f32,
	axx, axy, axz, hx: []f32,
	ayx, ayy, ayz, hy: []f32,
	azx, azy, azz, hz: []f32,
	ellipsoid_indices: [dynamic]int,
}

// 32-byte AVX2-aligned single-slab per-plane SoA layout for 8-wide SIMD convex hull evaluation on CPU.
@(private = "file")
_SDF_Plane_SoA :: struct {
	slab:       []u8,
	cap_padded: int,
	count:      int,
	nx, ny, nz, d: []f32,
}

@(private)
_world_sdf: struct {
	csg_collectors:     [dynamic]World_SDF_CSG_Collector,
	csg_cut_collectors: [dynamic]World_SDF_CSG_Cut_Collector,
	csg_hash_providers: [dynamic]World_SDF_CSG_Hash_Provider,
	physics_query:      World_SDF_Physics_Query_Proc,
	dynamic_filter:     World_SDF_Dynamic_Filter_Proc,
	dirty:            bool,
	has_init:         bool,
	has_origins:      [2]bool,
	origins:          [2][3]f32,
	has_rad_hash:     bool,
	last_rad_hash:    u64,
	has_geom_hash:    bool,
	last_geom_hash:   u64,
	obbs:             [dynamic]gfx.SDF_OBB,
	hulls:            [dynamic]gfx.SDF_Hull,
	planes:           [dynamic]gfx.SDF_Plane,
	cuts:             [dynamic]gfx.SDF_Cut_Sphere,
	obb_soa:          _SDF_OBB_SoA,
	plane_soa:        _SDF_Plane_SoA,
	rebuild_gen:          u64,
	last_update_frame:    u64,
	using_test_primitives: bool,
	explicit_dirty:        bool,
	geom_pending_dirty:    bool,
	geom_debounce_frames:  u32,
	burst_pending_dirty:   bool,
	burst_debounce_frames: int,
	has_static_bounds:     bool,
	static_bmin:          [3]f32,
	static_bmax:          [3]f32,
	has_fast_geom_cache:   bool,
	last_xform_mut_gen:    u64,
	last_xform_count:      int,
	last_mr_count:         int,
	last_mesh_cache_len:   int,
	last_csg_collectors_len: int,
	last_csg_hash:         u64,
}

world_sdf_register_csg_collector :: proc(cb: World_SDF_CSG_Collector) {
	if cb == nil do return
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	for existing in _world_sdf.csg_collectors {
		if existing == cb do return
	}
	append(&_world_sdf.csg_collectors, cb)
	_world_sdf.dirty = true
}

world_sdf_register_csg_cut_collector :: proc(cb: World_SDF_CSG_Cut_Collector) {
	if cb == nil do return
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	for existing in _world_sdf.csg_cut_collectors {
		if existing == cb do return
	}
	append(&_world_sdf.csg_cut_collectors, cb)
	_world_sdf.dirty = true
}

world_sdf_register_csg_hash_provider :: proc(cb: World_SDF_CSG_Hash_Provider) {
	if cb == nil do return
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	for existing in _world_sdf.csg_hash_providers {
		if existing == cb do return
	}
	append(&_world_sdf.csg_hash_providers, cb)
	_world_sdf.dirty = true
}

world_sdf_register_physics_query :: proc(cb: World_SDF_Physics_Query_Proc) {
	_world_sdf.physics_query = cb
}

world_sdf_register_dynamic_filter :: proc(cb: World_SDF_Dynamic_Filter_Proc) {
	_world_sdf.dynamic_filter = cb
}

world_sdf_mark_dirty :: proc() {
	_world_sdf.dirty = true
	_world_sdf.explicit_dirty = true
	_world_sdf.has_fast_geom_cache = false
	_world_sdf.geom_pending_dirty = false
	_world_sdf.geom_debounce_frames = 0
	_world_sdf.burst_pending_dirty = false
	_world_sdf.burst_debounce_frames = 0
}

// True when the 2-cascade World SDF has an initial build, dirty/debounced rebuild, or unbaked GPU cascade pending.
world_sdf_has_pending_work :: proc() -> bool {
	sdf_needed := (graphics_settings.world_sdf_enabled && graphics_settings.dfao_intensity > 1e-4) || gi_any_sdf_gi_is_active()
	if !sdf_needed do return false
	gpu_cascades_pending := gfx.device() != nil && (!_world_sdf.has_origins[0] || !_world_sdf.has_origins[1])
	return !_world_sdf.has_init || _world_sdf.dirty || _world_sdf.explicit_dirty || _world_sdf.geom_pending_dirty || _world_sdf.burst_pending_dirty || gpu_cascades_pending
}

world_sdf_mark_dirty_debounced :: proc(delay_frames: int = 12) {
	_world_sdf.burst_pending_dirty = true
	_world_sdf.burst_debounce_frames = max(delay_frames, 1)
}

world_sdf_is_debounced_pending :: proc() -> bool {
	return _world_sdf.burst_pending_dirty
}

world_sdf_burst_debounce_remaining :: proc() -> int {
	return _world_sdf.burst_debounce_frames
}

// Generic extension hooks so optional plugins (e.g., `haati_demos` SDFTestBall)
// can inject dynamic GI emitters and react to `world_sdf_reset()` without
// polluting core `haati/engine` with demo components.
World_SDF_Emitter_Hook :: proc(cam_pos: [3]f32, out: ^[dynamic]gfx.Lumen_Emitter)
World_SDF_Reset_Hook   :: proc()

@(private = "file") _world_sdf_emitter_hooks: [16]World_SDF_Emitter_Hook
@(private = "file") _world_sdf_emitter_hook_count: int
@(private = "file") _world_sdf_reset_hooks: [16]World_SDF_Reset_Hook
@(private = "file") _world_sdf_reset_hook_count: int

world_sdf_register_emitter_hook :: proc(fn: World_SDF_Emitter_Hook) {
	if fn == nil do return
	for i in 0 ..< _world_sdf_emitter_hook_count {
		if _world_sdf_emitter_hooks[i] == fn do return
	}
	if _world_sdf_emitter_hook_count < len(_world_sdf_emitter_hooks) {
		_world_sdf_emitter_hooks[_world_sdf_emitter_hook_count] = fn
		_world_sdf_emitter_hook_count += 1
	}
}

world_sdf_unregister_emitter_hook :: proc(fn: World_SDF_Emitter_Hook) {
	if fn == nil do return
	for i in 0 ..< _world_sdf_emitter_hook_count {
		if _world_sdf_emitter_hooks[i] == fn {
			_world_sdf_emitter_hook_count -= 1
			_world_sdf_emitter_hooks[i] = _world_sdf_emitter_hooks[_world_sdf_emitter_hook_count]
			_world_sdf_emitter_hooks[_world_sdf_emitter_hook_count] = nil
			return
		}
	}
}

world_sdf_register_reset_hook :: proc(fn: World_SDF_Reset_Hook) {
	if fn == nil do return
	for i in 0 ..< _world_sdf_reset_hook_count {
		if _world_sdf_reset_hooks[i] == fn do return
	}
	if _world_sdf_reset_hook_count < len(_world_sdf_reset_hooks) {
		_world_sdf_reset_hooks[_world_sdf_reset_hook_count] = fn
		_world_sdf_reset_hook_count += 1
	}
}

world_sdf_unregister_reset_hook :: proc(fn: World_SDF_Reset_Hook) {
	if fn == nil do return
	for i in 0 ..< _world_sdf_reset_hook_count {
		if _world_sdf_reset_hooks[i] == fn {
			_world_sdf_reset_hook_count -= 1
			_world_sdf_reset_hooks[i] = _world_sdf_reset_hooks[_world_sdf_reset_hook_count]
			_world_sdf_reset_hooks[_world_sdf_reset_hook_count] = nil
			return
		}
	}
}

world_sdf_reset :: proc() {
	for hi in 0 ..< _world_sdf_reset_hook_count {
		if fn := _world_sdf_reset_hooks[hi]; fn != nil {
			fn()
		}
	}
	alloc := runtime.default_allocator()
	delete(_world_sdf.obbs)
	delete(_world_sdf.hulls)
	delete(_world_sdf.planes)
	delete(_world_sdf.cuts)
	_world_sdf_destroy_simd_soa()
	_world_sdf.obbs = nil
	_world_sdf.hulls = nil
	_world_sdf.planes = nil
	_world_sdf.cuts = nil
	_world_sdf.dirty = true
	_world_sdf.has_init = false
	_world_sdf.burst_pending_dirty = false
	_world_sdf.burst_debounce_frames = 0
	_world_sdf.has_origins = {}
	_world_sdf.has_rad_hash = false
	_world_sdf.rebuild_gen = 0
	_world_sdf.has_geom_hash = false
	_world_sdf.has_fast_geom_cache = false
	_world_sdf.using_test_primitives = false
	_world_sdf.explicit_dirty = false
	_world_sdf.geom_pending_dirty = false
	_world_sdf.geom_debounce_frames = 0
	_world_sdf.has_static_bounds = false
	_world_sdf.static_bmin = {}
	_world_sdf.static_bmax = {}
	_ = alloc
	gfx.set_world_sdf_uniforms(nil)
	gfx.sdf_reset_gpu_state()
	world_brickmap_reset()
	gfx.sdfgi_reset_gpu_state()
}

// Analytical signed distance + outward unit gradient to one oriented primitive
// (`center_pad.w > 0.5` = ellipsoid/sphere, otherwise oriented box).
world_sdf_eval_obb_grad :: proc(p: [3]f32, obb: gfx.SDF_OBB) -> (dist: f32, grad: [3]f32) {
	rel := p - obb.center_pad.xyz
	ax := obb.axis_x_hx.xyz
	ay := obb.axis_y_hy.xyz
	az := obb.axis_z_hz.xyz
	q := [3]f32{linalg.dot(rel, ax), linalg.dot(rel, ay), linalg.dot(rel, az)}
	he := [3]f32{
		max(obb.axis_x_hx.w, f32(0.02)),
		max(obb.axis_y_hy.w, f32(0.02)),
		max(obb.axis_z_hz.w, f32(0.02)),
	}
	if obb.center_pad.w > 0.5 {
		if abs(he.x - he.y) < 1e-3 && abs(he.x - he.z) < 1e-3 {
			ql := linalg.length(q)
			ln := ql > 1e-6 ? (q / ql) : [3]f32{0, 1, 0}
			wn := ax * ln.x + ay * ln.y + az * ln.z
			grad = linalg.length2(wn) > 1e-8 ? linalg.normalize0(wn) : [3]f32{0, 1, 0}
			dist = ql - he.x
			return
		}
		qn := [3]f32{q.x / he.x, q.y / he.y, q.z / he.z}
		qg := [3]f32{qn.x / he.x, qn.y / he.y, qn.z / he.z}
		k0 := linalg.length(qn)
		k1 := linalg.length(qg)
		if k0 <= 1e-6 || k1 <= 1e-6 {
			return -min(he.x, min(he.y, he.z)), [3]f32{0, 1, 0}
		}
		ln := qg / k1
		wn := ax * ln.x + ay * ln.y + az * ln.z
		grad = linalg.length2(wn) > 1e-8 ? linalg.normalize0(wn) : [3]f32{0, 1, 0}
		dist = k0 * (k0 - 1.0) / k1
		return
	}
	d := [3]f32{abs(q.x) - he.x, abs(q.y) - he.y, abs(q.z) - he.z}
	max_d := max(d.x, max(d.y, d.z))
	ln: [3]f32
	if max_d > 0.0 {
		sx: f32 = 1.0 if q.x >= 0.0 else -1.0
		sy: f32 = 1.0 if q.y >= 0.0 else -1.0
		sz: f32 = 1.0 if q.z >= 0.0 else -1.0
		ln = {max(d.x, f32(0)) * sx, max(d.y, f32(0)) * sy, max(d.z, f32(0)) * sz}
	} else if d.x >= d.y && d.x >= d.z {
		ln = {1.0 if q.x >= 0.0 else -1.0, 0, 0}
	} else if d.y >= d.z {
		ln = {0, 1.0 if q.y >= 0.0 else -1.0, 0}
	} else {
		ln = {0, 0, 1.0 if q.z >= 0.0 else -1.0}
	}
	wn := ax * ln.x + ay * ln.y + az * ln.z
	grad = linalg.length2(wn) > 1e-8 ? linalg.normalize0(wn) : [3]f32{0, 1, 0}
	out_vec := [3]f32{max(d.x, f32(0)), max(d.y, f32(0)), max(d.z, f32(0))}
	dist = linalg.length(out_vec) + min(max_d, f32(0))
	return
}

// Analytical signed distance to one oriented primitive (`< 0` inside).
world_sdf_eval_obb :: proc(p: [3]f32, obb: gfx.SDF_OBB) -> f32 {
	rel := p - obb.center_pad.xyz
	q := [3]f32{
		linalg.dot(rel, obb.axis_x_hx.xyz),
		linalg.dot(rel, obb.axis_y_hy.xyz),
		linalg.dot(rel, obb.axis_z_hz.xyz),
	}
	he := [3]f32{
		max(obb.axis_x_hx.w, f32(0.02)),
		max(obb.axis_y_hy.w, f32(0.02)),
		max(obb.axis_z_hz.w, f32(0.02)),
	}
	if obb.center_pad.w > 0.5 {
		if abs(he.x - he.y) < 1e-3 && abs(he.x - he.z) < 1e-3 {
			return linalg.length(q) - he.x
		}
		qn := [3]f32{q.x / he.x, q.y / he.y, q.z / he.z}
		qg := [3]f32{qn.x / he.x, qn.y / he.y, qn.z / he.z}
		k0 := linalg.length(qn)
		k1 := linalg.length(qg)
		if k0 <= 1e-6 || k1 <= 1e-6 {
			return -min(he.x, min(he.y, he.z))
		}
		return k0 * (k0 - 1.0) / k1
	}
	d := [3]f32{abs(q.x) - he.x, abs(q.y) - he.y, abs(q.z) - he.z}
	out_vec := [3]f32{max(d.x, f32(0)), max(d.y, f32(0)), max(d.z, f32(0))}
	return linalg.length(out_vec) + min(max(d.x, max(d.y, d.z)), f32(0))
}

// Analytical signed distance + outward unit gradient to a convex polyhedron hull.
world_sdf_eval_hull_grad :: proc(p: [3]f32, hull: gfx.SDF_Hull, planes: []gfx.SDF_Plane) -> (dist: f32, grad: [3]f32) {
	first := int(max(hull.aabb_min_first.w + 0.5, f32(0)))
	cnt   := int(max(hull.aabb_max_count.w + 0.5, f32(0)))
	if cnt <= 0 || first < 0 || first + cnt > len(planes) do return 1e6, {0, 1, 0}
	best := f32(-1e6)
	best_n := [3]f32{0, 1, 0}
	for i in 0 ..< cnt {
		pl := planes[first + i]
		d := pl.x * p.x + pl.y * p.y + pl.z * p.z + pl.w
		if d > best {
			best = d
			best_n = {pl.x, pl.y, pl.z}
		}
	}
	gl2 := linalg.length2(best_n)
	grad = gl2 > 1e-8 ? best_n / math.sqrt(gl2) : [3]f32{0, 1, 0}
	dist = best
	return
}

// Analytical signed distance to a convex polyhedron defined by planes (`dot(n, p) + d <= 0`).
world_sdf_eval_hull :: proc(p: [3]f32, hull: gfx.SDF_Hull, planes: []gfx.SDF_Plane) -> f32 {
	first := int(max(hull.aabb_min_first.w + 0.5, f32(0)))
	cnt   := int(max(hull.aabb_max_count.w + 0.5, f32(0)))
	if cnt <= 0 || first < 0 || first + cnt > len(planes) do return 1e6
	best := f32(-1e6)
	for i in 0 ..< cnt {
		pl := planes[first + i]
		d := pl.x * p.x + pl.y * p.y + pl.z * p.z + pl.w
		if d > best do best = d
	}
	return best
}

@(private = "file")
_world_sdf_destroy_simd_soa :: proc() {
	s := &_world_sdf.obb_soa
	if len(s.slab) > 0 {
		mem.free_bytes(s.slab, runtime.default_allocator())
	}
	if s.ellipsoid_indices != nil {
		delete(s.ellipsoid_indices)
	}
	s^ = {}
	ps := &_world_sdf.plane_soa
	if len(ps.slab) > 0 {
		mem.free_bytes(ps.slab, runtime.default_allocator())
	}
	ps^ = {}
}

@(private = "file")
_world_sdf_sync_simd_soa :: proc() {
	def_a := runtime.default_allocator()

	s := &_world_sdf.obb_soa
	n := len(_world_sdf.obbs)
	s.count = n
	padded := ((n + 7) / 8) * 8
	s.padded_count = padded
	if padded > 0 {
		if padded > s.cap_padded {
			new_cap := max(padded, max(s.cap_padded * 2, 64))
			new_cap = ((new_cap + 7) / 8) * 8
			if len(s.slab) > 0 {
				mem.free_bytes(s.slab, def_a)
			}
			slab, err := mem.alloc_bytes(18 * new_cap * size_of(f32), 32, def_a)
			if err != nil {
				s^ = {}
				return
			}
			s.slab = slab
			s.cap_padded = new_cap
		}
		fp := ([^]f32)(raw_data(s.slab))
		st := s.cap_padded
		s.cx  = fp[0  * st : 0  * st + padded]; s.cy  = fp[1  * st : 1  * st + padded]; s.cz  = fp[2  * st : 2  * st + padded]
		s.ex  = fp[3  * st : 3  * st + padded]; s.ey  = fp[4  * st : 4  * st + padded]; s.ez  = fp[5  * st : 5  * st + padded]
		s.axx = fp[6  * st : 6  * st + padded]; s.axy = fp[7  * st : 7  * st + padded]; s.axz = fp[8  * st : 8  * st + padded]; s.hx = fp[9  * st : 9  * st + padded]
		s.ayx = fp[10 * st : 10 * st + padded]; s.ayy = fp[11 * st : 11 * st + padded]; s.ayz = fp[12 * st : 12 * st + padded]; s.hy = fp[13 * st : 13 * st + padded]
		s.azx = fp[14 * st : 14 * st + padded]; s.azy = fp[15 * st : 15 * st + padded]; s.azz = fp[16 * st : 16 * st + padded]; s.hz = fp[17 * st : 17 * st + padded]
		clear(&s.ellipsoid_indices)
		for i in 0 ..< n {
			b := _world_sdf.obbs[i]
			hx := max(b.axis_x_hx.w, f32(0.02))
			hy := max(b.axis_y_hy.w, f32(0.02))
			hz := max(b.axis_z_hz.w, f32(0.02))
			s.ex[i]  = abs(b.axis_x_hx.x) * b.axis_x_hx.w + abs(b.axis_y_hy.x) * b.axis_y_hy.w + abs(b.axis_z_hz.x) * b.axis_z_hz.w
			s.ey[i]  = abs(b.axis_x_hx.y) * b.axis_x_hx.w + abs(b.axis_y_hy.y) * b.axis_y_hy.w + abs(b.axis_z_hz.y) * b.axis_z_hz.w
			s.ez[i]  = abs(b.axis_x_hx.z) * b.axis_x_hx.w + abs(b.axis_y_hy.z) * b.axis_y_hy.w + abs(b.axis_z_hz.z) * b.axis_z_hz.w
			if b.center_pad.w > 0.5 {
				// Ellipsoid/sphere primitives are evaluated analytically in `world_sdf_eval_obbs_simd8`;
				// park the box SIMD lane at infinity so box corners never pollute the distance field.
				if s.ellipsoid_indices == nil {
					s.ellipsoid_indices = make([dynamic]int, 0, 8, def_a)
				}
				append(&s.ellipsoid_indices, i)
				s.cx[i]  = 1e9; s.cy[i]  = 1e9; s.cz[i]  = 1e9
				s.axx[i] = 1;   s.axy[i] = 0;   s.axz[i] = 0; s.hx[i] = 0.02
				s.ayx[i] = 0;   s.ayy[i] = 1;   s.ayz[i] = 0; s.hy[i] = 0.02
				s.azx[i] = 0;   s.azy[i] = 0;   s.azz[i] = 1; s.hz[i] = 0.02
			} else {
				s.cx[i]  = b.center_pad.x; s.cy[i]  = b.center_pad.y; s.cz[i]  = b.center_pad.z
				s.axx[i] = b.axis_x_hx.x;  s.axy[i] = b.axis_x_hx.y;  s.axz[i] = b.axis_x_hx.z; s.hx[i] = hx
				s.ayx[i] = b.axis_y_hy.x;  s.ayy[i] = b.axis_y_hy.y;  s.ayz[i] = b.axis_y_hy.z; s.hy[i] = hy
				s.azx[i] = b.axis_z_hz.x;  s.azy[i] = b.axis_z_hz.y;  s.azz[i] = b.axis_z_hz.z; s.hz[i] = hz
			}
		}
		for i in n ..< padded {
			s.cx[i]  = 1e9; s.cy[i]  = 1e9; s.cz[i]  = 1e9
			s.ex[i]  = 0.02; s.ey[i] = 0.02; s.ez[i] = 0.02
			s.axx[i] = 1;   s.axy[i] = 0;   s.axz[i] = 0; s.hx[i] = 0.02
			s.ayx[i] = 0;   s.ayy[i] = 1;   s.ayz[i] = 0; s.hy[i] = 0.02
			s.azx[i] = 0;   s.azy[i] = 0;   s.azz[i] = 1; s.hz[i] = 0.02
		}
	}

	ps := &_world_sdf.plane_soa
	np := len(_world_sdf.planes)
	ps.count = np
	if np > 0 {
		np_pad := ((np + 7) / 8) * 8
		if np_pad > ps.cap_padded {
			new_cap := max(np_pad, max(ps.cap_padded * 2, 64))
			new_cap = ((new_cap + 7) / 8) * 8
			if len(ps.slab) > 0 {
				mem.free_bytes(ps.slab, def_a)
			}
			slab, err := mem.alloc_bytes(4 * new_cap * size_of(f32), 32, def_a)
			if err != nil {
				ps^ = {}
				return
			}
			ps.slab = slab
			ps.cap_padded = new_cap
		}
		pfp := ([^]f32)(raw_data(ps.slab))
		pst := ps.cap_padded
		ps.nx = pfp[0 * pst : 0 * pst + np]
		ps.ny = pfp[1 * pst : 1 * pst + np]
		ps.nz = pfp[2 * pst : 2 * pst + np]
		ps.d  = pfp[3 * pst : 3 * pst + np]
		for i in 0 ..< np {
			pl := _world_sdf.planes[i]
			ps.nx[i] = pl.x; ps.ny[i] = pl.y; ps.nz[i] = pl.z; ps.d[i] = pl.w
		}
	}
}

@(private = "file")
_f32x8 :: #force_inline proc "contextless" (v: f32) -> #simd[8]f32 {
	return {v, v, v, v, v, v, v, v}
}

// Evaluates all resident SDF_OBBs in parallel using Odin 8-wide SIMD (#simd[8]f32) over SoA lanes.
world_sdf_eval_obbs_simd8 :: proc(p: [3]f32) -> f32 {
	s := &_world_sdf.obb_soa
	if s.padded_count <= 0 do return 100.0

	px_v := _f32x8(p.x)
	py_v := _f32x8(p.y)
	pz_v := _f32x8(p.z)
	zero := _f32x8(0.0)
	best_out_sq := _f32x8(100.0 * 100.0)
	best_in     := zero

	for i := 0; i < s.padded_count; i += 8 {
		rx := px_v - simd.from_slice(#simd[8]f32, s.cx[i:i + 8])
		ry := py_v - simd.from_slice(#simd[8]f32, s.cy[i:i + 8])
		rz := pz_v - simd.from_slice(#simd[8]f32, s.cz[i:i + 8])

		qx := rx * simd.from_slice(#simd[8]f32, s.axx[i:i + 8]) + ry * simd.from_slice(#simd[8]f32, s.axy[i:i + 8]) + rz * simd.from_slice(#simd[8]f32, s.axz[i:i + 8])
		qy := rx * simd.from_slice(#simd[8]f32, s.ayx[i:i + 8]) + ry * simd.from_slice(#simd[8]f32, s.ayy[i:i + 8]) + rz * simd.from_slice(#simd[8]f32, s.ayz[i:i + 8])
		qz := rx * simd.from_slice(#simd[8]f32, s.azx[i:i + 8]) + ry * simd.from_slice(#simd[8]f32, s.azy[i:i + 8]) + rz * simd.from_slice(#simd[8]f32, s.azz[i:i + 8])

		dx := simd.abs(qx) - simd.from_slice(#simd[8]f32, s.hx[i:i + 8])
		dy := simd.abs(qy) - simd.from_slice(#simd[8]f32, s.hy[i:i + 8])
		dz := simd.abs(qz) - simd.from_slice(#simd[8]f32, s.hz[i:i + 8])

		ox := simd.max(dx, zero)
		oy := simd.max(dy, zero)
		oz := simd.max(dz, zero)
		out_sq := ox * ox + oy * oy + oz * oz
		inside := simd.min(simd.max(dx, simd.max(dy, dz)), zero)

		best_out_sq = simd.min(best_out_sq, out_sq)
		best_in     = simd.min(best_in, inside)
	}

	in_min := simd.reduce_min(best_in)
	best_box := in_min < 0.0 ? in_min : min(f32(100.0), math.sqrt(max(simd.reduce_min(best_out_sq), f32(0.0))))
	if len(s.ellipsoid_indices) > 0 {
		for ei in s.ellipsoid_indices {
			if ei >= 0 && ei < len(_world_sdf.obbs) {
				ed := world_sdf_eval_obb(p, _world_sdf.obbs[ei])
				if ed < best_box do best_box = ed
			}
		}
	}
	return best_box
}

// Evaluates a convex polyhedron hull across 8-wide SIMD plane slices from `_world_sdf.plane_soa`.
world_sdf_eval_hull_simd8 :: proc(p: [3]f32, hull: gfx.SDF_Hull) -> f32 {
	ps := &_world_sdf.plane_soa
	first := int(max(hull.aabb_min_first.w + 0.5, f32(0)))
	cnt   := int(max(hull.aabb_max_count.w + 0.5, f32(0)))
	if cnt <= 0 || first < 0 || first + cnt > ps.count do return 1e6

	end := first + cnt
	i := first
	best := f32(-1e6)
	if cnt >= 8 {
		px_v := _f32x8(p.x)
		py_v := _f32x8(p.y)
		pz_v := _f32x8(p.z)
		best_v := _f32x8(-1e6)
		for ; i + 8 <= end; i += 8 {
			dv := px_v * simd.from_slice(#simd[8]f32, ps.nx[i:i + 8]) +
			      py_v * simd.from_slice(#simd[8]f32, ps.ny[i:i + 8]) +
			      pz_v * simd.from_slice(#simd[8]f32, ps.nz[i:i + 8]) +
			      simd.from_slice(#simd[8]f32, ps.d[i:i + 8])
			best_v = simd.max(best_v, dv)
		}
		best = simd.reduce_max(best_v)
	}
	for ; i < end; i += 1 {
		d := ps.nx[i] * p.x + ps.ny[i] * p.y + ps.nz[i] * p.z + ps.d[i]
		if d > best do best = d
	}
	return best
}

// Analytical minimum signed distance across primitive slices (auto-dispatches SIMD8 when backed by resident SoA).
world_sdf_eval_primitives :: proc(p: [3]f32, obbs: []gfx.SDF_OBB, hulls: []gfx.SDF_Hull, planes: []gfx.SDF_Plane, cuts: []gfx.SDF_Cut_Sphere = nil) -> f32 {
	best := f32(100.0)
	if len(obbs) > 0 && raw_data(obbs) == raw_data(_world_sdf.obbs) && _world_sdf.obb_soa.count == len(obbs) {
		d := world_sdf_eval_obbs_simd8(p)
		if d < best do best = d
	} else {
		for obb in obbs {
			d := world_sdf_eval_obb(p, obb)
			if d < best do best = d
		}
	}
	use_plane_simd := len(planes) > 0 && raw_data(planes) == raw_data(_world_sdf.planes) && _world_sdf.plane_soa.count == len(planes)
	for hull in hulls {
		bmin := hull.aabb_min_first.xyz
		bmax := hull.aabb_max_count.xyz
		c := (bmin + bmax) * 0.5
		h := [3]f32{max((bmax.x - bmin.x) * 0.5, f32(0.01)), max((bmax.y - bmin.y) * 0.5, f32(0.01)), max((bmax.z - bmin.z) * 0.5, f32(0.01))}
		ad := [3]f32{abs(p.x - c.x) - h.x, abs(p.y - c.y) - h.y, abs(p.z - c.z) - h.z}
		aabb_d := linalg.length([3]f32{max(ad.x, f32(0)), max(ad.y, f32(0)), max(ad.z, f32(0))}) + min(max(ad.x, max(ad.y, ad.z)), f32(0))
		if aabb_d >= best do continue
		hd := use_plane_simd ? world_sdf_eval_hull_simd8(p, hull) : world_sdf_eval_hull(p, hull, planes)
		if hd < best do best = hd
	}
	for cut in cuts {
		carve_d := cut.w - linalg.length(p - cut.xyz)
		if carve_d > best do best = carve_d
	}
	return best
}

world_sdf_generation :: proc() -> u64 {
	return _world_sdf.rebuild_gen
}

// Single-query analytical SDF distance without central-difference gradient evaluations.
world_sdf_query_distance :: proc(p: [3]f32) -> f32 {
	if !_world_sdf.using_test_primitives && _world_sdf.physics_query != nil {
		if pd, _, ok := _world_sdf.physics_query(p); ok {
			return pd
		}
	}
	if len(_world_sdf.obbs) == 0 && len(_world_sdf.hulls) == 0 {
		return 100.0
	}
	return world_sdf_eval_primitives(p, _world_sdf.obbs[:], _world_sdf.hulls[:], _world_sdf.planes[:], _world_sdf.cuts[:])
}

// Single-pass analytical minimum signed distance + outward unit gradient across primitives.
world_sdf_eval_primitives_analytical :: proc(
	p:      [3]f32,
	obbs:   []gfx.SDF_OBB,
	hulls:  []gfx.SDF_Hull,
	planes: []gfx.SDF_Plane,
	cuts:   []gfx.SDF_Cut_Sphere = nil,
) -> (best: f32, grad: [3]f32) {
	best = f32(100.0)
	grad = {0, 1, 0}
	use_precomp_ext := len(obbs) > 0 && raw_data(obbs) == raw_data(_world_sdf.obbs) && _world_sdf.obb_soa.count == len(obbs)
	soa := &_world_sdf.obb_soa
	for obb, oi in obbs {
		c := obb.center_pad.xyz
		ex, ey, ez: f32
		if use_precomp_ext {
			ex, ey, ez = soa.ex[oi], soa.ey[oi], soa.ez[oi]
		} else {
			ex = abs(obb.axis_x_hx.x) * obb.axis_x_hx.w + abs(obb.axis_y_hy.x) * obb.axis_y_hy.w + abs(obb.axis_z_hz.x) * obb.axis_z_hz.w
			ey = abs(obb.axis_x_hx.y) * obb.axis_x_hx.w + abs(obb.axis_y_hy.y) * obb.axis_y_hy.w + abs(obb.axis_z_hz.y) * obb.axis_z_hz.w
			ez = abs(obb.axis_x_hx.z) * obb.axis_x_hx.w + abs(obb.axis_y_hy.z) * obb.axis_y_hy.w + abs(obb.axis_z_hz.z) * obb.axis_z_hz.w
		}
		ad := [3]f32{abs(p.x - c.x) - ex, abs(p.y - c.y) - ey, abs(p.z - c.z) - ez}
		if max(ad.x, max(ad.y, ad.z)) >= best {
			out_v := [3]f32{max(ad.x, f32(0)), max(ad.y, f32(0)), max(ad.z, f32(0))}
			if best <= 0 || linalg.dot(out_v, out_v) >= best * best do continue
		}
		od, og := world_sdf_eval_obb_grad(p, obb)
		if od < best {
			best = od
			grad = og
		}
	}
	for hull in hulls {
		bmin := hull.aabb_min_first.xyz
		bmax := hull.aabb_max_count.xyz
		c := (bmin + bmax) * 0.5
		h := [3]f32{max((bmax.x - bmin.x) * 0.5, f32(0.01)), max((bmax.y - bmin.y) * 0.5, f32(0.01)), max((bmax.z - bmin.z) * 0.5, f32(0.01))}
		ad := [3]f32{abs(p.x - c.x) - h.x, abs(p.y - c.y) - h.y, abs(p.z - c.z) - h.z}
		aabb_d := linalg.length([3]f32{max(ad.x, f32(0)), max(ad.y, f32(0)), max(ad.z, f32(0))}) + min(max(ad.x, max(ad.y, ad.z)), f32(0))
		if aabb_d >= best do continue
		hd, hg := world_sdf_eval_hull_grad(p, hull, planes)
		if hd < best {
			best = hd
			grad = hg
		}
	}
	for cut in cuts {
		dvec := p - cut.xyz
		dlen := linalg.length(dvec)
		carve_d := cut.w - dlen
		if carve_d > best {
			best = carve_d
			grad = dlen > 1e-4 ? -(dvec / dlen) : [3]f32{0, 1, 0}
		}
	}
	return
}

// Filters resident World_SDF primitives to those overlapping a local sphere `(center, radius)`.
world_sdf_gather_local_primitives :: proc(
	center:    [3]f32,
	radius:    f32,
	out_obbs:  ^[dynamic]gfx.SDF_OBB,
	out_hulls: ^[dynamic]gfx.SDF_Hull,
	out_cuts:  ^[dynamic]gfx.SDF_Cut_Sphere,
) -> (use_physics: bool, planes: []gfx.SDF_Plane) {
	if !_world_sdf.using_test_primitives && _world_sdf.physics_query != nil {
		return true, nil
	}
	r := max(radius, f32(0.05))
	for &obb in _world_sdf.obbs {
		c := obb.center_pad.xyz
		ex := abs(obb.axis_x_hx.x) * obb.axis_x_hx.w + abs(obb.axis_y_hy.x) * obb.axis_y_hy.w + abs(obb.axis_z_hz.x) * obb.axis_z_hz.w + r
		ey := abs(obb.axis_x_hx.y) * obb.axis_x_hx.w + abs(obb.axis_y_hy.y) * obb.axis_y_hy.w + abs(obb.axis_z_hz.y) * obb.axis_z_hz.w + r
		ez := abs(obb.axis_x_hx.z) * obb.axis_x_hx.w + abs(obb.axis_y_hy.z) * obb.axis_y_hy.w + abs(obb.axis_z_hz.z) * obb.axis_z_hz.w + r
		if abs(center.x - c.x) <= ex && abs(center.y - c.y) <= ey && abs(center.z - c.z) <= ez {
			append(out_obbs, obb)
		}
	}
	for &hull in _world_sdf.hulls {
		bmin := hull.aabb_min_first.xyz
		bmax := hull.aabb_max_count.xyz
		if center.x + r >= bmin.x && center.x - r <= bmax.x &&
		   center.y + r >= bmin.y && center.y - r <= bmax.y &&
		   center.z + r >= bmin.z && center.z - r <= bmax.z {
			append(out_hulls, hull)
		}
	}
	for &cut in _world_sdf.cuts {
		lim := r + cut.w
		if linalg.length2(center - cut.xyz) <= lim * lim {
			append(out_cuts, cut)
		}
	}
	return false, _world_sdf.planes[:]
}

// Analytical SDF distance + unit gradient from current resident CPU primitives.
world_sdf_query_distance_and_grad :: proc(p: [3]f32) -> (dist: f32, grad: [3]f32) {
	if !_world_sdf.using_test_primitives && _world_sdf.physics_query != nil {
		if pd, pg, ok := _world_sdf.physics_query(p); ok {
			return pd, pg
		}
	}
	if len(_world_sdf.obbs) == 0 && len(_world_sdf.hulls) == 0 {
		return 100.0, {0, 1, 0}
	}
	return world_sdf_eval_primitives_analytical(p, _world_sdf.obbs[:], _world_sdf.hulls[:], _world_sdf.planes[:], _world_sdf.cuts[:])
}

// Explicitly injects primitive arrays (used by headless unit tests without a GPU).
world_sdf_set_test_primitives :: proc(obbs: []gfx.SDF_OBB, hulls: []gfx.SDF_Hull = nil, planes: []gfx.SDF_Plane = nil, cuts: []gfx.SDF_Cut_Sphere = nil) {
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a

	if _world_sdf.obbs == nil do _world_sdf.obbs = make([dynamic]gfx.SDF_OBB, 0, len(obbs))
	if _world_sdf.hulls == nil do _world_sdf.hulls = make([dynamic]gfx.SDF_Hull, 0, len(hulls))
	if _world_sdf.planes == nil do _world_sdf.planes = make([dynamic]gfx.SDF_Plane, 0, len(planes))
	if _world_sdf.cuts == nil do _world_sdf.cuts = make([dynamic]gfx.SDF_Cut_Sphere, 0, len(cuts))
	clear(&_world_sdf.obbs)
	clear(&_world_sdf.hulls)
	clear(&_world_sdf.planes)
	clear(&_world_sdf.cuts)
	append(&_world_sdf.obbs, ..obbs)
	append(&_world_sdf.hulls, ..hulls)
	append(&_world_sdf.planes, ..planes)
	append(&_world_sdf.cuts, ..cuts)
	_world_sdf.using_test_primitives = true
	_world_sdf_sync_simd_soa()
	_world_sdf_recompute_static_bounds()
	_world_sdf.rebuild_gen += 1
}

@(private = "file")
_world_sdf_recompute_static_bounds :: proc() {
	bmin := [3]f32{ 1e30,  1e30,  1e30}
	bmax := [3]f32{-1e30, -1e30, -1e30}
	any := false
	for &b in _world_sdf.obbs {
		c  := b.center_pad.xyz
		ax := b.axis_x_hx.xyz
		ay := b.axis_y_hy.xyz
		az := b.axis_z_hz.xyz
		hx := max(b.axis_x_hx.w, f32(0.02))
		hy := max(b.axis_y_hy.w, f32(0.02))
		hz := max(b.axis_z_hz.w, f32(0.02))
		ex := abs(ax.x) * hx + abs(ay.x) * hy + abs(az.x) * hz
		ey := abs(ax.y) * hx + abs(ay.y) * hy + abs(az.y) * hz
		ez := abs(ax.z) * hx + abs(ay.z) * hy + abs(az.z) * hz
		bmin = linalg.min(bmin, c - [3]f32{ex, ey, ez})
		bmax = linalg.max(bmax, c + [3]f32{ex, ey, ez})
		any = true
	}
	for &h in _world_sdf.hulls {
		bmin = linalg.min(bmin, h.aabb_min_first.xyz)
		bmax = linalg.max(bmax, h.aabb_max_count.xyz)
		any = true
	}
	_world_sdf.static_bmin = bmin
	_world_sdf.static_bmax = bmax
	_world_sdf.has_static_bounds = any
}

@(private = "file")
_sdf_material_radiance :: proc(materials: []Asset_GUID) -> (albedo_rough: [4]f32, emissive_pow: [4]f32) {
	albedo_rough = {0.65, 0.65, 0.65, 0.75}
	emissive_pow = {0.0, 0.0, 0.0, 0.0}
	if !_material_cache_ready || len(materials) == 0 do return
	for mg in materials {
		if mg == {} do continue
		if m, ok := &material_cache[mg]; ok {
			albedo_lin := srgb_to_linear_rgb(m.color.rgb)
			albedo_rough = {
				albedo_lin.x,
				albedo_lin.y,
				albedo_lin.z,
				clamp(m.roughness, 0.04, 1.0),
			}
			if m.emission_intensity > 0.01 {
				ec := m.emission_color
				if ec == {0, 0, 0} do ec = {m.color.r, m.color.g, m.color.b}
				em_lin := srgb_to_linear_rgb(ec) * (m.emission_intensity * 2.0)
				emissive_pow = {
					em_lin.x,
					em_lin.y,
					em_lin.z,
					1.0,
				}
			}
			return
		}
	}
	return
}

@(private = "file")
_world_sdf_lookup_mesh :: proc(mf: ^MeshFilter) -> (^Mesh, bool) {
	if mf == nil || mf.mesh.guid == {} || len(mesh_cache) == 0 do return nil, false
	part, pok := mesh_filter_part(mf)
	if pok {
		if m, ok := &mesh_cache[Mesh_Key{mf.mesh.guid, part}]; ok do return m, true
	}
	if part != 0 {
		if m, ok := &mesh_cache[Mesh_Key{mf.mesh.guid, 0}]; ok do return m, true
	}
	return nil, false
}

@(private = "file")
_world_sdf_rebuild_primitives :: proc() {
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a

	if _world_sdf.obbs == nil do _world_sdf.obbs = make([dynamic]gfx.SDF_OBB, 0, 64)
	if _world_sdf.hulls == nil do _world_sdf.hulls = make([dynamic]gfx.SDF_Hull, 0, 64)
	if _world_sdf.planes == nil do _world_sdf.planes = make([dynamic]gfx.SDF_Plane, 0, 256)
	if _world_sdf.cuts == nil do _world_sdf.cuts = make([dynamic]gfx.SDF_Cut_Sphere, 0, 32)
	clear(&_world_sdf.obbs)
	clear(&_world_sdf.hulls)
	clear(&_world_sdf.planes)
	clear(&_world_sdf.cuts)
	_world_sdf.using_test_primitives = false

	w := ctx_world()
	if w != nil {
		it := pool_iterator(mesh_renderers(w))
		for mr, _ in pool_next(&it) {
			if !mr.enabled do continue
			if mr.mobility != .Static do continue
			if !transform_active_in_hierarchy(mr.owner) do continue
			if _, nav := transform_get_comp(mr.owner, NavMeshAgent); nav != nil do continue
			if _world_sdf.dynamic_filter != nil && _world_sdf.dynamic_filter(mr.owner) do continue
			_, mf := transform_get_comp(mr.owner, MeshFilter)
			if m, mok := _world_sdf_lookup_mesh(mf); mok && m.aabb_max != m.aabb_min {
				tw := transform_world(mr.owner)
				lc := (m.aabb_min + m.aabb_max) * 0.5
				le := (m.aabb_max - m.aabb_min) * 0.5
				rot := quat_to_matrix3(tw.rotation)
				ax := linalg.normalize0([3]f32{rot[0, 0], rot[1, 0], rot[2, 0]})
				ay := linalg.normalize0([3]f32{rot[0, 1], rot[1, 1], rot[2, 1]})
				az := linalg.normalize0([3]f32{rot[0, 2], rot[1, 2], rot[2, 2]})
				model := trs_matrix(tw.position, tw.rotation, tw.scale)
				wc := (model * [4]f32{lc.x, lc.y, lc.z, 1.0}).xyz
				hx := max(abs(le.x * tw.scale.x), f32(0.02))
				hy := max(abs(le.y * tw.scale.y), f32(0.02))
				hz := max(abs(le.z * tw.scale.z), f32(0.02))
				alb, em := _sdf_material_radiance(mr.materials[:])
				if len(_world_sdf.obbs) < gfx.WORLD_SDF_MAX_OBBS {
					shape_kind: f32 = m.sdf_is_ellipsoid ? 1.0 : 0.0
					append(&_world_sdf.obbs, gfx.SDF_OBB{
						center_pad   = {wc.x, wc.y, wc.z, shape_kind},
						axis_x_hx    = {ax.x, ax.y, ax.z, hx},
						axis_y_hy    = {ay.x, ay.y, ay.z, hy},
						axis_z_hz    = {az.x, az.y, az.z, hz},
						albedo_rough = alb,
						emissive_pow = em,
					})
				}
			}
		}
	}

	for cb in _world_sdf.csg_collectors {
		if cb != nil {
			cb(&_world_sdf.hulls, &_world_sdf.planes)
		}
	}
	for cb in _world_sdf.csg_cut_collectors {
		if cb != nil {
			cb(&_world_sdf.cuts)
		}
	}
	_world_sdf_sync_simd_soa()
	_world_sdf_recompute_static_bounds()
	_world_sdf.rebuild_gen += 1
}

world_sdf_test_obbs :: proc() -> []gfx.SDF_OBB {
	return _world_sdf.obbs[:]
}

world_sdf_test_planes :: proc() -> []gfx.SDF_Plane {
	return _world_sdf.planes[:]
}

world_sdf_stats :: proc() -> (obbs, hulls: int) {
	return len(_world_sdf.obbs), len(_world_sdf.hulls)
}

@(private = "file")
_lumen_void_sky_params_from_sun :: proc(has_sun: bool, view_kind: View_Kind = .Game) -> (sky_top: [3]f32, sky_horizon: [3]f32, void_mode: i32) {
	sky_top = _srgb_to_linear_rgb(gi_probe_settings.sky_top_color)
	sky_horizon = _srgb_to_linear_rgb(gi_probe_settings.sky_horizon_color)
	switch gi_probe_settings.void_mode {
	case .Void_Black:
		void_mode = 0
		fill := f32(view_kind == .SceneView ? 0.015 : 0.0)
		sky_top = {fill, fill, fill * 1.1}
		sky_horizon = sky_top
	case .Auto_From_Sun:
		void_mode = has_sun ? 1 : 0
		if !has_sun {
			fill := f32(view_kind == .SceneView ? 0.015 : 0.0)
			sky_top = {fill, fill, fill * 1.1}
			sky_horizon = sky_top
		}
	case .Procedural_Sky:
		void_mode = 1
	case .Solid_Color:
		void_mode = 2
		sky_top = _srgb_to_linear_rgb(gi_probe_settings.void_solid_color)
		sky_horizon = sky_top
	case .Skybox_HDRI:
		void_mode = 0
		sky_top = {0.02, 0.02, 0.025}
		sky_horizon = sky_top
	}
	return
}

lumen_void_sky_params :: proc(view_kind: View_Kind = .Game) -> (sky_top: [3]f32, sky_horizon: [3]f32, void_mode: i32) {
	mode := render_effective_scene_lighting_mode()
	ls, _ := scene_collect_lights_cached()
	has_sun := false
	for l in ls {
		if l.kind == .Directional && l.intensity > 0.01 {
			has_sun = true
			break
		}
	}
	if !has_sun && view_kind == .SceneView && mode == .FakeLight {
		has_sun = true
	}
	return _lumen_void_sky_params_from_sun(has_sun, view_kind)
}

// Collects active emissive meshes, CSG emissive blocks (via plugin collectors), and Point/Spot
// lights within 48m across the full 360-degree sphere around `cam_pos` (ignoring camera frustum culling).
lumen_collect_dynamic_emitters :: proc(cam_pos: [3]f32, out: ^[dynamic]gfx.Lumen_Emitter) {
	if out == nil do return
	w := ctx_world()
	if w == nil do return

	// 1. Point lights within 48m (tight indirect bounce; Spots excluded from omnidirectional GI to prevent ceiling back-leaks)
	ls, _ := scene_collect_lights_cached()
	for l in ls {
		if len(out^) >= gfx.LUMEN_MAX_EMITTERS do break
		if l.kind != .Point do continue
		if l.intensity <= 0.01 || l.range <= 0.1 do continue
		if linalg.length2(l.position - cam_pos) > 48.0 * 48.0 do continue
		append(out, gfx.Lumen_Emitter{
			pos_radius = {l.position.x, l.position.y, l.position.z, max(l.range, 1.0)},
			rad_kind   = {l.color.x * l.intensity * 0.22, l.color.y * l.intensity * 0.22, l.color.z * l.intensity * 0.22, 0.15},
		})
	}

	_Emissive_Piece :: struct {
		owner:     Transform_Handle,
		pos:       [3]f32,
		rad:       [3]f32,
		eff_rad:   f32,
		surf_area: f32,
		bmin:      [3]f32,
		bmax:      [3]f32,
	}
	pieces := make([dynamic]_Emissive_Piece, 0, 32, context.temp_allocator)

	// 2. Active emissive MeshRenderers within 48m (collected with area-weighted radiance)
	if _material_cache_ready {
		_Emissive_Cand :: struct {
			owner:     Transform_Handle,
			materials: []Asset_GUID,
			tw:        Transform_World,
			mesh_sz:   [3]f32,
		}
		cands := make([dynamic]_Emissive_Cand, 0, 32, context.temp_allocator)
		it := pool_iterator(mesh_renderers(w))
		for mr, _ in pool_next(&it) {
			if !mr.enabled || len(mr.materials) == 0 do continue
			has_em := false
			for mg in mr.materials {
				if mg == {} do continue
				if m, ok := &material_cache[mg]; ok {
					has_em = m.emission_intensity > 0.01
					if has_em do break
				}
			}
			if !has_em do continue
			if !transform_active_in_hierarchy(mr.owner) do continue
			tw := transform_world(mr.owner)
			if linalg.length2(tw.position - cam_pos) > 48.0 * 48.0 do continue
			// Resolve mesh AABB on the main thread before parallel evaluation so worker threads
			// never touch the unsynchronized global `_mesh_parts` map via `_world_sdf_lookup_mesh`.
			mesh_sz := [3]f32{1, 1, 1}
			if _, mf := transform_get_comp(mr.owner, MeshFilter); mf != nil && mf.mesh.guid != {} {
				if m, mok := _world_sdf_lookup_mesh(mf); mok && m.aabb_max != m.aabb_min {
					mesh_sz = linalg.max(m.aabb_max - m.aabb_min, [3]f32{0.02, 0.02, 0.02})
				}
			}
			append(&cands, _Emissive_Cand{
				owner     = mr.owner,
				materials = mr.materials[:],
				tw        = tw,
				mesh_sz   = mesh_sz,
			})
		}

		eval_emissive_cand :: proc(c: _Emissive_Cand) -> (_Emissive_Piece, bool) {
			_, em := _sdf_material_radiance(c.materials)
			if em.r + em.g + em.b <= 0.05 do return {}, false
			full_sz := linalg.max(c.mesh_sz * [3]f32{abs(c.tw.scale.x), abs(c.tw.scale.y), abs(c.tw.scale.z)}, [3]f32{0.02, 0.02, 0.02})
			epos := c.tw.position
			surf_area := 2.0 * (full_sz.x * full_sz.y + full_sz.y * full_sz.z + full_sz.z * full_sz.x)
			area_scale := surf_area > 2.5 ? clamp(math.sqrt(surf_area / 2.5), 1.0, 2.2) : clamp(surf_area / 2.5, 0.002, 1.0)
			scaled_em := [3]f32{em.r, em.g, em.b} * area_scale
			if scaled_em.r + scaled_em.g + scaled_em.b <= 0.02 do return {}, false
			eff_rad := clamp(math.sqrt(surf_area / (4.0 * math.PI)), 0.04, 6.0)
			he := full_sz * 0.5
			return _Emissive_Piece{
				owner     = c.owner,
				pos       = epos,
				rad       = scaled_em,
				eff_rad   = eff_rad,
				surf_area = surf_area,
				bmin      = epos - he,
				bmax      = epos + he,
			}, true
		}

		if len(cands) >= 16 && job_system_worker_count() > 1 {
			_Lumen_Piece_Ctx :: struct {
				cands:     []_Emissive_Cand,
				eval_fn:   proc(c: _Emissive_Cand) -> (_Emissive_Piece, bool),
				out_piece: []_Emissive_Piece,
				out_valid: []u8,
			}
			out_pieces := make([]_Emissive_Piece, len(cands), context.temp_allocator)
			out_valid  := make([]u8, len(cands), context.temp_allocator)
			lctx := _Lumen_Piece_Ctx{
				cands     = cands[:],
				eval_fn   = eval_emissive_cand,
				out_piece = out_pieces,
				out_valid = out_valid,
			}
			job_parallel_for(len(cands), 8, proc(start_idx, end_idx: int, ud: rawptr) {
				ctx := (^_Lumen_Piece_Ctx)(ud)
				for i in start_idx ..< end_idx {
					if piece, ok := ctx.eval_fn(ctx.cands[i]); ok {
						ctx.out_piece[i] = piece
						ctx.out_valid[i] = 1
					}
				}
			}, &lctx)
			for v, i in out_valid {
				if v != 0 do append(&pieces, out_pieces[i])
			}
		} else {
			for c in cands {
				if piece, ok := eval_emissive_cand(c); ok {
					append(&pieces, piece)
				}
			}
		}
	}

	// 3. Plugin emissive collectors (e.g. CAD/CSG glowing geometry)
	extra := make([dynamic]DDGI_Emissive_Sample, 0, 16, context.temp_allocator)
	_ddgi_run_emissive_collectors(cam_pos, &extra)
	for s in extra {
		if s.power <= 0.015 do continue
		if linalg.length2(s.pos - cam_pos) > 48.0 * 48.0 do continue
		col := s.color
		if col == {} {
			col = {s.power * 2.0, s.power * 2.0, s.power * 2.0}
		}
		if col.r + col.g + col.b <= 0.02 do continue
		rad := s.radius > 0.02 ? s.radius : 0.25
		surf_area := max(4.0 * math.PI * rad * rad, 0.01)
		h := math.sqrt(surf_area / 6.0) * 0.5
		piece := _Emissive_Piece{
			owner     = s.owner,
			pos       = s.pos,
			rad       = col,
			eff_rad   = rad,
			surf_area = surf_area,
			bmin      = s.pos - [3]f32{h, h, h},
			bmax      = s.pos + [3]f32{h, h, h},
		}
		// Deduplicate if both MeshRenderer & CAD/CSG reported the exact same entity (prefer tighter CSG sample)
		replaced := false
		if s.owner != {} {
			for &ep in pieces {
				if ep.owner == s.owner {
					ep = piece
					replaced = true
					break
				}
			}
		}
		if !replaced {
			append(&pieces, piece)
		}
	}

	// 3b. Flux-conserving spatial clustering: shards from sliced meshes share one merged envelope
	// and never multiply brightness above the cluster's physical surface area (`env_area * 1.15`).
	if len(pieces) > 0 {
		_Emissive_Cluster :: struct {
			pos_w_sum: [3]f32,
			weight_sum: f32,
			rad_sum:   [3]f32,
			area_sum:  f32,
			bmin:      [3]f32,
			bmax:      [3]f32,
			eff_rad:   f32,
			pos:       [3]f32,
			score:     f32,
		}
		clusters := make([dynamic]_Emissive_Cluster, 0, len(pieces), context.temp_allocator)
		for p in pieces {
			w := max(p.rad.r * 0.2126 + p.rad.g * 0.7152 + p.rad.b * 0.0722, 0.01)
			merged := false
			for &cl in clusters {
				merge_dist := max(0.85, (cl.eff_rad + p.eff_rad) * 0.90)
				if linalg.length2(cl.pos - p.pos) <= merge_dist * merge_dist {
					cl.pos_w_sum += p.pos * w
					cl.weight_sum += w
					cl.pos = cl.pos_w_sum / cl.weight_sum
					cl.rad_sum += p.rad
					cl.area_sum += p.surf_area
					cl.bmin = linalg.min(cl.bmin, p.bmin)
					cl.bmax = linalg.max(cl.bmax, p.bmax)
					env_sz := linalg.max(cl.bmax - cl.bmin, [3]f32{0.02, 0.02, 0.02})
					env_area := 2.0 * (env_sz.x * env_sz.y + env_sz.y * env_sz.z + env_sz.z * env_sz.x)
					cl.eff_rad = clamp(math.sqrt(env_area / (4.0 * math.PI)), 0.06, 6.0)
					merged = true
					break
				}
			}
			if !merged {
				append(&clusters, _Emissive_Cluster{
					pos_w_sum  = p.pos * w,
					weight_sum = w,
					rad_sum    = p.rad,
					area_sum   = p.surf_area,
					bmin       = p.bmin,
					bmax       = p.bmax,
					eff_rad    = clamp(p.eff_rad, 0.04, 6.0),
					pos        = p.pos,
				})
			}
		}

		// Apply flux conservation + camera-importance score before emitting up to LUMEN_MAX_EMITTERS
		for &cl in clusters {
			env_sz := linalg.max(cl.bmax - cl.bmin, [3]f32{0.02, 0.02, 0.02})
			env_area := 2.0 * (env_sz.x * env_sz.y + env_sz.y * env_sz.z + env_sz.z * env_sz.x)
			flux_cap := f32(1.0)
			if cl.area_sum > env_area * 1.15 {
				flux_cap = (env_area * 1.15) / max(cl.area_sum, 1e-4)
			}
			cl.rad_sum *= flux_cap
			luma := cl.rad_sum.r * 0.2126 + cl.rad_sum.g * 0.7152 + cl.rad_sum.b * 0.0722
			dist2 := linalg.length2(cl.pos - cam_pos)
			cl.score = luma / (1.0 + dist2 * 0.04)
		}
		// Partial selection / insertion sort by score descending
		for i in 1 ..< len(clusters) {
			key := clusters[i]
			j := i - 1
			for j >= 0 && clusters[j].score < key.score {
				clusters[j + 1] = clusters[j]
				j -= 1
			}
			clusters[j + 1] = key
		}
		for cl in clusters {
			if len(out^) >= gfx.LUMEN_MAX_EMITTERS do break
			if cl.rad_sum.r + cl.rad_sum.g + cl.rad_sum.b <= 0.02 do continue
			inf_range := cl.eff_rad >= 0.25 ? max(cl.eff_rad * 7.5 + 8.0, 12.0) : max(cl.eff_rad * 7.5 + 3.0, 2.5)
			append(out, gfx.Lumen_Emitter{
				pos_radius = {cl.pos.x, cl.pos.y, cl.pos.z, inf_range},
				rad_kind   = {cl.rad_sum.x, cl.rad_sum.y, cl.rad_sum.z, cl.eff_rad},
			})
		}
	}

	// 4. Optional plugin dynamic emitters (e.g., haati_demos SDFTestBall)
	for hi in 0 ..< _world_sdf_emitter_hook_count {
		if fn := _world_sdf_emitter_hooks[hi]; fn != nil {
			fn(cam_pos, out)
		}
	}
}

world_sdf_update :: proc(cam_pos: [3]f32, view_kind: View_Kind = .Game) {
	_ = view_kind
	sdf_needed := (graphics_settings.world_sdf_enabled && graphics_settings.dfao_intensity > 1e-4) || gi_any_sdf_gi_is_active()
	if !sdf_needed {
		gfx.set_world_sdf_uniforms(nil)
		return
	}

	// World_SDF + World_Brickmap are shared world-space caches across Scene3D and Game views.
	// Guard to at most once per GPU frame so dual-viewport rendering never double-walks or ping-pongs!
	cur_frame := u64(gfx.frame_index)
	if _world_sdf.has_init && !_world_sdf.dirty && !_world_sdf.explicit_dirty &&
	   !_world_sdf.geom_pending_dirty && !_world_sdf.burst_pending_dirty &&
	   cur_frame != 0 && _world_sdf.last_update_frame == cur_frame {
		has_prims := len(_world_sdf.obbs) > 0 || len(_world_sdf.hulls) > 0
		u := gfx.World_SDF_Uniform_Data{
			sdf_info = {
				has_prims ? 1.0 : 0.0,
				graphics_settings.world_sdf_enabled ? clamp(graphics_settings.dfao_intensity, 0.0, 1.5) : 0.0,
				1.0 / (WORLD_SDF_NEAR_STEP * f32(gfx.WORLD_SDF_DIM)),
				1.0 / (WORLD_SDF_FAR_STEP * f32(gfx.WORLD_SDF_DIM)),
			},
			sdf_near_origin_step = {_world_sdf.origins[0].x, _world_sdf.origins[0].y, _world_sdf.origins[0].z, WORLD_SDF_NEAR_STEP},
			sdf_far_origin_step  = {_world_sdf.origins[1].x, _world_sdf.origins[1].y, _world_sdf.origins[1].z, WORLD_SDF_FAR_STEP},
		}
		gfx.set_world_sdf_uniforms(&u)
		return
	}
	_world_sdf.last_update_frame = cur_frame

	// Gather canonical world directional sun + ambient + sky hash (never camera-headlight FakeLight
	// or SceneView's 0.015 void fill, which previously caused every-frame brickmap rebuild ping-pong!).
	ls, amb := scene_collect_lights_cached()
	sun_dir := linalg.normalize0([3]f32{0.42, 0.84, 0.34})
	sun_col := [3]f32{1, 1, 1}
	has_sun := false
	for l in ls {
		if l.kind == .Directional && l.intensity > 0.01 {
			sun_dir = -linalg.normalize0(l.direction)
			sun_col = l.color * l.intensity
			has_sun = true
			break
		}
	}
	sky_top, _, _ := _lumen_void_sky_params_from_sun(has_sun, .Game)

	q_hash :: #force_inline proc(v: f32) -> u64 {
		return u64(i64(math.round(v * 20.0)))
	}
	rhash := u64(has_sun ? 1 : 0)
	rhash = rhash * 1315423911 + q_hash(sun_dir.x) * 31 + q_hash(sun_dir.y) * 17 + q_hash(sun_dir.z)
	rhash = rhash * 1315423911 + q_hash(sun_col.x) * 31 + q_hash(sun_col.y) * 17 + q_hash(sun_col.z)
	rhash = rhash * 1315423911 + q_hash(amb) + q_hash(sky_top.x) * 31 + q_hash(sky_top.y) * 17 + q_hash(sky_top.z)
	if _world_sdf.has_rad_hash && _world_sdf.last_rad_hash != rhash {
		// Lighting-only change: re-bake GPU SDF radiance cascades & refresh SDFGI slices WITHOUT rebuilding CPU geometry/brickmap!
		_world_sdf.has_origins = {}
		gfx.sdfgi_notify_world_changed()
	}
	_world_sdf.last_rad_hash = rhash
	_world_sdf.has_rad_hash = true

	// Fast O(1) skip of the O(N) mesh_renderers pool walk when transforms, component counts, mesh cache, and CSG state are unchanged.
	csg_hash := u64(0)
	for hcb in _world_sdf.csg_hash_providers {
		if hcb != nil {
			csg_hash = csg_hash * 1315423911 ~ hcb()
		}
	}
	w := ctx_world()
	xform_gen := transform_mutation_generation()
	xform_cnt := w != nil ? w.transforms.count : 0
	mr_cnt    := w != nil ? mesh_renderers(w).count : 0

	geom_changed_now := false
	if _world_sdf.has_fast_geom_cache &&
	   _world_sdf.has_geom_hash &&
	   !_world_sdf.dirty &&
	   !_world_sdf.explicit_dirty &&
	   xform_gen == _world_sdf.last_xform_mut_gen &&
	   xform_cnt == _world_sdf.last_xform_count &&
	   mr_cnt == _world_sdf.last_mr_count &&
	   len(mesh_cache) == _world_sdf.last_mesh_cache_len &&
	   len(_world_sdf.csg_collectors) == _world_sdf.last_csg_collectors_len &&
	   csg_hash == _world_sdf.last_csg_hash {
		geom_changed_now = false
	} else {
		// Lightweight geometry fingerprint: catches lazy mesh loads, transform drags/scales, and CSG additions/compiles.
		ghash := u64(len(mesh_cache)) * 1315423911 + u64(len(_world_sdf.csg_collectors)) * 2654435761
		if w != nil {
			it_m := pool_iterator(mesh_renderers(w))
			for mr, _ in pool_next(&it_m) {
				if !mr.enabled || mr.mobility != .Static || !transform_active_in_hierarchy(mr.owner) do continue
				if _, nav := transform_get_comp(mr.owner, NavMeshAgent); nav != nil do continue
				if _world_sdf.dynamic_filter != nil && _world_sdf.dynamic_filter(mr.owner) do continue
				_, mf := transform_get_comp(mr.owner, MeshFilter)
				m, mok := _world_sdf_lookup_mesh(mf)
				if !mok || m.aabb_max == m.aabb_min do continue
				tw := transform_world(mr.owner)
				ghash = ghash * 1315423911 + u64(mr.owner.index) * 31 + u64(mr.owner.generation)
				ghash ~= q_hash(tw.position.x) * 73856093
				ghash ~= q_hash(tw.position.y) * 19349663
				ghash ~= q_hash(tw.position.z) * 83492791
				ghash ~= q_hash(tw.rotation.x) * 2654435761 ~ q_hash(tw.rotation.y) * 2246822519
				ghash ~= q_hash(tw.rotation.z) * 3266489917 ~ q_hash(tw.rotation.w) * 668265263
				ghash ~= q_hash(tw.scale.x) * 31 + q_hash(tw.scale.y) * 17 + q_hash(tw.scale.z) * 13
			}
		}
		ghash = ghash * 1315423911 ~ csg_hash
		geom_changed_now = _world_sdf.has_geom_hash && _world_sdf.last_geom_hash != ghash
		_world_sdf.last_geom_hash = ghash
		_world_sdf.has_geom_hash = true
		_world_sdf.last_xform_mut_gen = transform_mutation_generation()
		_world_sdf.last_xform_count = w != nil ? w.transforms.count : 0
		_world_sdf.last_mr_count = mr_cnt
		_world_sdf.last_mesh_cache_len = len(mesh_cache)
		_world_sdf.last_csg_collectors_len = len(_world_sdf.csg_collectors)
		_world_sdf.last_csg_hash = csg_hash
		_world_sdf.has_fast_geom_cache = true
	}

	// Debounce continuous gizmo/transform drags on Static objects (once every 4 frames while dragging,
	// flush immediately on the first stationary frame); explicit world_sdf_mark_dirty() always bypasses.
	if geom_changed_now {
		if !_world_sdf.has_init || _world_sdf.explicit_dirty {
			_world_sdf.dirty = true
		} else if !_world_sdf.geom_pending_dirty && _world_sdf.geom_debounce_frames == 0 {
			_world_sdf.dirty = true
			_world_sdf.geom_debounce_frames = 4
		} else {
			_world_sdf.geom_pending_dirty = true
		}
	} else if _world_sdf.geom_pending_dirty {
		_world_sdf.dirty = true
		_world_sdf.geom_pending_dirty = false
		_world_sdf.geom_debounce_frames = 0
	}
	if _world_sdf.geom_debounce_frames > 0 {
		_world_sdf.geom_debounce_frames -= 1
		if _world_sdf.geom_pending_dirty && _world_sdf.geom_debounce_frames == 0 {
			_world_sdf.dirty = true
			_world_sdf.geom_pending_dirty = false
		}
	}

	if _world_sdf.burst_pending_dirty {
		if _world_sdf.burst_debounce_frames > 0 {
			_world_sdf.burst_debounce_frames -= 1
		}
		if _world_sdf.burst_debounce_frames <= 0 {
			_world_sdf.dirty = true
			_world_sdf.burst_pending_dirty = false
			_world_sdf.burst_debounce_frames = 0
		}
	}

	if !_world_sdf.has_init || _world_sdf.dirty {
		_world_sdf_rebuild_primitives()
		_world_sdf.has_init = true
		_world_sdf.dirty = false
		_world_sdf.explicit_dirty = false
		_world_sdf.geom_pending_dirty = false
		_world_sdf.burst_pending_dirty = false
		_world_sdf.burst_debounce_frames = 0
		_world_sdf.has_origins = {}
		gfx.sdfgi_notify_world_changed()
	}

	if gfx.pass_is_active() {
		return
	}

	bm_rebuilt := world_brickmap_update(cam_pos, sun_dir, sun_col, has_sun, amb, sky_top)

	if gfx.command_buffer() == nil {
		return
	}

	steps := [2]f32{WORLD_SDF_NEAR_STEP, WORLD_SDF_FAR_STEP}
	baked_any := bm_rebuilt
	for c in 0 ..< 2 {
		if baked_any do break
		sp := steps[c]
		span := sp * f32(gfx.WORLD_SDF_DIM)
		half_span := span * 0.5
		snap := sp * 8.0
		target_org := [3]f32{
			math.floor((cam_pos.x - half_span) / snap) * snap,
			math.floor((cam_pos.y - half_span) / snap) * snap,
			math.floor((cam_pos.z - half_span) / snap) * snap,
		}
		if _world_sdf.has_static_bounds {
			for a in 0 ..< 3 {
				lo_snap := math.floor((_world_sdf.static_bmin[a] - sp * 4.0) / snap) * snap
				hi_snap := math.ceil((_world_sdf.static_bmax[a]  + sp * 4.0) / snap) * snap
				ext_snap := hi_snap - lo_snap
				if ext_snap <= span {
					total_cells := int(math.round(span / snap))
					used_cells  := int(math.round(ext_snap / snap))
					slack_cells := max((total_cells - used_cells) / 2, 0)
					target_org[a] = lo_snap - f32(slack_cells) * snap
				} else {
					target_org[a] = clamp(target_org[a], lo_snap, hi_snap - span)
				}
			}
		}
		need_bake := !_world_sdf.has_origins[c]
		if !need_bake {
			delta := target_org - _world_sdf.origins[c]
			if max(abs(delta.x), max(abs(delta.y), abs(delta.z))) >= sp * 16.0 {
				need_bake = true
			}
		}
		if need_bake {
			_world_sdf.origins[c] = target_org
			_world_sdf.has_origins[c] = true
			gfx.sdf_bake_cascade(c, target_org, sp, _world_sdf.obbs[:], _world_sdf.hulls[:], _world_sdf.planes[:],
				sun_dir, sun_col, has_sun, amb, sky_top, _world_sdf.cuts[:], _world_sdf.rebuild_gen)
			baked_any = true
		}
	}

	has_prims := len(_world_sdf.obbs) > 0 || len(_world_sdf.hulls) > 0
	u := gfx.World_SDF_Uniform_Data{
		sdf_info = {
			has_prims ? 1.0 : 0.0,
			graphics_settings.world_sdf_enabled ? clamp(graphics_settings.dfao_intensity, 0.0, 1.5) : 0.0,
			1.0 / (WORLD_SDF_NEAR_STEP * f32(gfx.WORLD_SDF_DIM)),
			1.0 / (WORLD_SDF_FAR_STEP * f32(gfx.WORLD_SDF_DIM)),
		},
		sdf_near_origin_step = {_world_sdf.origins[0].x, _world_sdf.origins[0].y, _world_sdf.origins[0].z, WORLD_SDF_NEAR_STEP},
		sdf_far_origin_step  = {_world_sdf.origins[1].x, _world_sdf.origins[1].y, _world_sdf.origins[1].z, WORLD_SDF_FAR_STEP},
	}
	gfx.set_world_sdf_uniforms(&u)
}
