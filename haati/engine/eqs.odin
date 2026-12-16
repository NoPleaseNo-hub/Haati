package engine

// =============================================================================
// Generic Async Environment Query System (EQS) — Worker Evaluation + Ring Slab
// =============================================================================
// - Follows Unreal's RunMode + Result model without per-query asset boilerplate:
//     1. Caller submits `Hot_EQS_Query_Desc` (Point/2D/3D generators + composable
//        weighted/filter scorers or custom worker callbacks).
//     2. Heavy candidate generation, Nav2D/Nav3D checks, and thread-safe Physics3D
//        LoS raycasts run in parallel on `core/job_system` worker threads.
//     3. Main thread `@(update={order=-18})` harvests finished queries into a
//        zero-churn pre-allocated ring slab (`EQS_RING_SLAB_BYTES`) and fires
//        `on_complete` callbacks / Blueprint events safely on the main thread.

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sync"
import core "haati:engine/core"
import ai "haati:engine/ai"
import hot "haati:engine/hot_api"

EQS_RING_SLAB_BYTES      :: 512 * 1024
EQS_RESULT_HISTORY       :: 64
EQS_MAX_CANDIDATES       :: 2048
EQS_DEBUG_HISTORY        :: 8
EQS_DEBUG_MAX_CANDIDATES :: 256

EQS_Debug_Candidate :: struct {
	pos:   [3]f32,
	score: f32,
	kept:  bool,
}

EQS_Debug_Query_Record :: struct {
	query_id:        u64,
	generator:       hot.Hot_EQS_Generator_Kind,
	run_mode:        hot.Hot_EQS_Run_Mode,
	status:          hot.Hot_EQS_Status,
	origin:          [3]f32,
	target_pos:      [3]f32,
	radius:          f32,
	best_pos:        [3]f32,
	best_score:      f32,
	has_best:        bool,
	total_generated: i32,
	total_kept:      i32,
	total_filtered:  i32,
	candidates:      [dynamic]EQS_Debug_Candidate,
}

EQS_Physics_Bridge :: struct {
	raycast_threadsafe: proc(origin, dir: [3]f32, max_dist: f32, solid_only: bool) -> (hit: bool, dist: f32, hit_pos: [3]f32, hit_normal: [3]f32),
}

EQS_Custom_Generator_Proc :: #type proc(desc: ^hot.Hot_EQS_Query_Desc, user_data: rawptr, out_points: ^[dynamic][3]f32)
EQS_Custom_Scorer_Proc    :: #type proc(desc: ^hot.Hot_EQS_Query_Desc, pt: [3]f32, user_data: rawptr) -> (score: f32, keep: bool)
EQS_On_Complete_Proc      :: #type proc(res: ^hot.Hot_EQS_Result, user_data: rawptr)

@(private = "file")
_eqs_physics_mu: sync.RW_Mutex

@(private = "file")
_eqs_physics_bridge: EQS_Physics_Bridge

// Registers a worker-thread-safe physics query bridge (from `plugins/physics3d`).
eqs_register_physics_bridge :: proc(bridge: EQS_Physics_Bridge) {
	sync.rw_mutex_lock(&_eqs_physics_mu)
	defer sync.rw_mutex_unlock(&_eqs_physics_mu)
	_eqs_physics_bridge = bridge
}

@(private)
_eqs_raycast_worker_safe :: proc(origin, dir: [3]f32, max_dist: f32, solid_only: bool) -> (hit: bool, dist: f32, has_bridge: bool) {
	sync.rw_mutex_shared_lock(&_eqs_physics_mu)
	defer sync.rw_mutex_shared_unlock(&_eqs_physics_mu)
	if _eqs_physics_bridge.raycast_threadsafe == nil {
		return false, max_dist, false
	}
	h, d, _, _ := _eqs_physics_bridge.raycast_threadsafe(origin, dir, max_dist, solid_only)
	return h, d, true
}

@(private = "file")
_EQS_Job :: struct {
	query_id:              u64,
	desc:                  hot.Hot_EQS_Query_Desc,
	on_complete:           EQS_On_Complete_Proc,
	on_complete_proc_name: string,
	user_data:             rawptr,
	custom_gen:            EQS_Custom_Generator_Proc,
	custom_scorer:         EQS_Custom_Scorer_Proc,
	bp_node_uid:           int,
	out_points:            [dynamic][3]f32,
	out_scores:            [dynamic]f32,
	capture_debug:         bool,
	debug_cands:           [dynamic]EQS_Debug_Candidate,
	debug_total_generated: i32,
	debug_total_kept:      i32,
	debug_total_filtered:  i32,
	status:                hot.Hot_EQS_Status,
	fence:                 core.Job_Fence,
	done:                  bool,
}

@(private = "file")
_eqs: struct {
	active_jobs:    [dynamic]^_EQS_Job,
	next_id:        u64,
	reset_gen:      u64,
	ring_slab:      []u8,
	ring_cursor:    int,
	ring_results:   [EQS_RESULT_HISTORY]hot.Hot_EQS_Result,
	ring_spans:     [EQS_RESULT_HISTORY][2]int, // [start, end) byte range inside `ring_slab` for overlap eviction
	ring_idx:       u64,
	debug_capture:  bool,
	debug_ring:     [EQS_DEBUG_HISTORY]EQS_Debug_Query_Record,
	debug_ring_idx: u64,
}

@(private = "file")
_eqs_splitmix32 :: #force_inline proc(x: u32) -> u32 {
	z := x + 0x9e3779b9
	z = (z ~ (z >> 16)) * 0x85ebca6b
	z = (z ~ (z >> 13)) * 0xc2b2ae35
	return z ~ (z >> 16)
}

@(private = "file")
_eqs_generate_candidates :: proc(job: ^_EQS_Job, out: ^[dynamic][3]f32) {
	desc := &job.desc
	switch desc.generator {
	case .Custom_Proc:
		if job.custom_gen != nil {
			job.custom_gen(desc, job.user_data, out)
		}
		return

	case .Nav2D_Grid, .Nav2D_Donut:
		rad := (!math.is_nan(desc.radius) && !math.is_inf(desc.radius)) ? clamp(desc.radius, f32(1.0), f32(4096.0)) : f32(16.0)
		in_r := desc.generator == .Nav2D_Donut && !math.is_nan(desc.inner_radius) && !math.is_inf(desc.inner_radius) ? clamp(desc.inner_radius, f32(0.0), rad * 0.95) : f32(0.0)
		in_r2 := in_r * in_r
		rad2 := rad * rad
		step := (!math.is_nan(desc.step_size) && !math.is_inf(desc.step_size)) ? max(desc.step_size, f32(0.5)) : f32(1.0)
		est_n_f := math.ceil((rad * 2.0) / step) + 1.0
		if est_n_f > f32(EQS_MAX_CANDIDATES) || est_n_f * est_n_f > f32(EQS_MAX_CANDIDATES) {
			max_side := math.floor(math.sqrt(f32(EQS_MAX_CANDIDATES)))
			step = max((rad * 2.0) / max(max_side - 1.0, f32(1.0)), step)
		}
		n := clamp(int(math.floor(rad / step)), 0, EQS_MAX_CANDIDATES)
		snap_tol := max(step * 0.85, f32(1.25))

		nm := navmesh_read_lock()
		defer navmesh_read_unlock()

		for iz in -n ..= n {
			dz := f32(iz) * step
			for ix in -n ..= n {
				if len(out) >= EQS_MAX_CANDIDATES do break
				dx := f32(ix) * step
				d2 := dx * dx + dz * dz
				if desc.generator == .Nav2D_Donut {
					if d2 < in_r2 || d2 > rad2 do continue
				} else if d2 > rad2 {
					continue
				}
				probe := [3]f32{desc.origin.x + dx, desc.origin.y, desc.origin.z + dz}
				if nm != nil && len(nm.polys) > 0 {
					pi, cp, ok := navmesh_find_nearest_point(nm, probe)
					if !ok || pi < 0 do continue
					ex := cp.x - probe.x
					ez := cp.z - probe.z
					if ex * ex + ez * ez > snap_tol * snap_tol do continue
					append(out, cp)
				} else {
					append(out, probe)
				}
			}
		}

	case .Air3D_Grid, .Air3D_Donut:
		rad := (!math.is_nan(desc.radius) && !math.is_inf(desc.radius)) ? clamp(desc.radius, f32(1.0), f32(4096.0)) : f32(16.0)
		in_r := desc.generator == .Air3D_Donut && !math.is_nan(desc.inner_radius) && !math.is_inf(desc.inner_radius) ? clamp(desc.inner_radius, f32(0.0), rad * 0.95) : f32(0.0)
		in_r2 := in_r * in_r
		rad2 := rad * rad
		step := (!math.is_nan(desc.step_size) && !math.is_inf(desc.step_size)) ? max(desc.step_size, f32(0.5)) : f32(1.0)
		vspan := (!math.is_nan(desc.vertical_span) && !math.is_inf(desc.vertical_span)) && desc.vertical_span >= 0 ? min(desc.vertical_span, f32(1024.0)) : f32(4.0)
		vstep := (!math.is_nan(desc.vertical_step) && !math.is_inf(desc.vertical_step)) ? max(desc.vertical_step, step) : step

		nx_f := math.floor((rad * 2.0) / step) + 1.0
		ny_f := math.floor((vspan * 2.0) / vstep) + 1.0
		total_f := nx_f * nx_f * ny_f
		if math.is_nan(total_f) || math.is_inf(total_f) || total_f > f32(EQS_MAX_CANDIDATES) {
			scale := math.pow(max(total_f, f32(EQS_MAX_CANDIDATES)) / f32(EQS_MAX_CANDIDATES), f32(1.0) / f32(3.0))
			step *= scale
			vstep *= scale
		}

		n_xz := clamp(int(math.floor(rad / step)), 0, EQS_MAX_CANDIDATES)
		n_y := clamp(int(math.floor(vspan / vstep)), 0, EQS_MAX_CANDIDATES)

		for iy in -n_y ..= n_y {
			dy := f32(iy) * vstep
			for iz in -n_xz ..= n_xz {
				dz := f32(iz) * step
				for ix in -n_xz ..= n_xz {
					if len(out) >= EQS_MAX_CANDIDATES do break
					dx := f32(ix) * step
					d2 := dx * dx + dz * dz
					if desc.generator == .Air3D_Donut {
						if d2 < in_r2 || d2 > rad2 do continue
					} else if d2 > rad2 {
						continue
					}
					pt := [3]f32{desc.origin.x + dx, desc.origin.y + dy, desc.origin.z + dz}
					if !nav3d_is_point_free(pt) do continue
					append(out, pt)
				}
			}
		}
	}
}

@(private = "file")
_eqs_eval_one_scorer :: proc(job: ^_EQS_Job, spec: ^hot.Hot_EQS_Scorer_Spec, pt: [3]f32, is_2d: bool) -> (norm_score: f32, keep: bool) {
	desc := &job.desc
	switch spec.kind {
	case .Distance_To_Origin, .Distance_To_Target:
		ref := spec.kind == .Distance_To_Origin ? desc.origin : desc.target_pos
		d := linalg.distance(pt, ref)
		if spec.filter_only {
			inside := (spec.min_val <= 0 || d >= spec.min_val) && (spec.max_val <= 0 || d <= spec.max_val)
			return inside ? f32(1.0) : f32(0.0), spec.invert ? !inside : inside
		}
		if spec.ideal_val > 0 {
			half_span := max(spec.max_val - spec.min_val, max(desc.radius * 0.5, f32(2.0)))
			s := clamp(1.0 - abs(d - spec.ideal_val) / half_span, f32(0.0), f32(1.0))
			return spec.invert ? (1.0 - s) : s, true
		}
		hi := spec.max_val > spec.min_val ? spec.max_val : max(desc.radius * 2.0, f32(4.0))
		t := clamp((d - spec.min_val) / max(hi - spec.min_val, f32(0.01)), f32(0.0), f32(1.0))
		// Default favors closer points; `invert = true` favors distant points (kiting / sniping).
		return spec.invert ? t : (1.0 - t), true

	case .Wall_Clearance_3D:
		clr := nav3d_point_clearance(pt, 4)
		if spec.filter_only {
			min_req := max(spec.min_val, f32(0.25))
			ok := clr > 0.01 && (spec.invert ? clr <= min_req : clr >= min_req)
			return ok ? f32(1.0) : f32(0.0), ok
		}
		if clr <= 0.01 do return 0.0, false
		norm := clamp(clr / max(spec.max_val > 0 ? spec.max_val : f32(4.0), f32(0.25)), f32(0.0), f32(1.0))
		return spec.invert ? (1.0 - norm) : norm, true

	case .Nav2D_Path_Reachable:
		nm := navmesh_read_lock()
		defer navmesh_read_unlock()
		if nm == nil {
			ok := !spec.filter_only
			return spec.invert ? f32(1.0) : f32(0.0), ok
		}
		// Route context.temp_allocator into an isolated scratch arena so 2048 A* calls
		// inside parallel_for workers never blow up worker temp_allocator memory.
		path_arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&path_arena, runtime.default_allocator(), runtime.default_allocator())
		defer mem.dynamic_arena_destroy(&path_arena)
		pa := mem.dynamic_arena_allocator(&path_arena)
		prev_ta := context.temp_allocator
		context.temp_allocator = pa
		path, ok := navmesh_find_path(nm, desc.origin, pt, pa, 0.0)
		context.temp_allocator = prev_ta
		reachable := ok && len(path) > 0
		pass := spec.invert ? !reachable : reachable
		if spec.filter_only && !pass do return 0.0, false
		return pass ? f32(1.0) : f32(0.0), pass || !spec.filter_only

	case .Physics_Line_Of_Sight:
		lift := is_2d ? [3]f32{0, 0.5, 0} : [3]f32{}
		ray_a := pt + lift
		ray_b := desc.target_pos + lift
		delta := ray_b - ray_a
		dist := linalg.length(delta)
		has_los := true
		if dist > 0.2 {
			hit, hit_dist, has_bridge := _eqs_raycast_worker_safe(ray_a, delta / dist, max(dist - 0.15, f32(0.05)), true)
			if has_bridge {
				has_los = !hit || hit_dist >= (dist - 0.25)
			} else {
				has_los = nav3d_line_clear(ray_a, ray_b)
			}
		}
		pass := spec.invert ? !has_los : has_los
		if spec.filter_only && !pass do return 0.0, false
		return pass ? f32(1.0) : f32(0.0), true

	case .Dot_Facing:
		fwd := linalg.normalize0(desc.forward_dir)
		if linalg.length2(fwd) < 1e-6 do fwd = {0, 0, 1}
		dir := linalg.normalize0(pt - desc.origin)
		if linalg.length2(dir) < 1e-6 do return 0.5, true
		d := linalg.dot(fwd, dir)
		if spec.filter_only {
			ok := spec.invert ? (d <= spec.min_val) : (d >= spec.min_val)
			return ok ? f32(1.0) : f32(0.0), ok
		}
		norm := clamp((d + 1.0) * 0.5, f32(0.0), f32(1.0))
		return spec.invert ? (1.0 - norm) : norm, true

	case .Custom_Proc:
		if job.custom_scorer != nil {
			return job.custom_scorer(desc, pt, job.user_data)
		}
		return 1.0, true
	}
	return 1.0, true
}

@(private = "file")
_EQS_Score_Ctx :: struct {
	job:    ^_EQS_Job,
	cands:  [][3]f32,
	scores: []f32,
	keeps:  []bool,
	is_2d:  bool,
}

@(private = "file")
_eqs_score_batch_worker :: proc(start_idx, end_idx: int, user_data: rawptr) {
	sc := cast(^_EQS_Score_Ctx)user_data
	job := sc.job
	n_scorers := clamp(int(job.desc.scorer_count), 0, hot.HOT_EQS_MAX_SCORERS)

	for i in start_idx ..< end_idx {
		pt := sc.cands[i]
		keep := true
		weighted_sum := f32(0.0)
		weight_total := f32(0.0)

		ran_custom := false
		for si in 0 ..< n_scorers {
			spec := &job.desc.scorers[si]
			if spec.kind == .Custom_Proc do ran_custom = true
			s, ok := _eqs_eval_one_scorer(job, spec, pt, sc.is_2d)
			if !ok {
				keep = false
				break
			}
			if !spec.filter_only {
				w := spec.weight > 0 ? spec.weight : f32(1.0)
				weighted_sum += s * w
				weight_total += w
			}
		}

		if keep && !ran_custom && job.custom_scorer != nil {
			cs, cok := job.custom_scorer(&job.desc, pt, job.user_data)
			if !cok {
				keep = false
			} else {
				weighted_sum += cs
				weight_total += 1.0
			}
		}

		if !keep {
			sc.keeps[i] = false
			sc.scores[i] = 0
			continue
		}

		sc.keeps[i] = true
		sc.scores[i] = weight_total > 0 ? (weighted_sum / weight_total) : f32(1.0)
	}
}

@(private = "file")
_eqs_job_worker :: proc(user_data: rawptr) {
	job := cast(^_EQS_Job)user_data
	if job == nil do return
	defer intrinsics.atomic_store_explicit(&job.done, true, .Release)

	cands := make([dynamic][3]f32, 0, 128, context.temp_allocator)
	_eqs_generate_candidates(job, &cands)
	if len(cands) == 0 {
		job.status = .No_Result
		return
	}

	scores := make([]f32, len(cands), context.temp_allocator)
	keeps  := make([]bool, len(cands), context.temp_allocator)
	sctx := _EQS_Score_Ctx{
		job    = job,
		cands  = cands[:],
		scores = scores,
		keeps  = keeps,
		is_2d  = job.desc.generator == .Nav2D_Grid || job.desc.generator == .Nav2D_Donut,
	}

	if len(cands) >= 64 {
		core.job_parallel_for(len(cands), 32, _eqs_score_batch_worker, &sctx, lane = .Background)
	} else {
		_eqs_score_batch_worker(0, len(cands), &sctx)
	}

	_EQS_Ranked :: struct {
		pos:   [3]f32,
		score: f32,
		idx:   int,
	}
	ranked := make([dynamic]_EQS_Ranked, 0, len(cands), context.temp_allocator)
	for i in 0 ..< len(cands) {
		if keeps[i] {
			sc := scores[i]
			if math.is_nan(sc) || math.is_inf(sc) do continue // reject NaN/Inf scores so slice.sort_by keeps strict weak ordering
			append(&ranked, _EQS_Ranked{pos = cands[i], score = sc, idx = i})
		}
	}
	if len(ranked) > 1 {
		slice.sort_by(ranked[:], proc(a, b: _EQS_Ranked) -> bool {
			if a.score != b.score do return a.score > b.score
			return a.idx < b.idx
		})
	}

	if job.capture_debug {
		dalloc := runtime.default_allocator()
		kept_n := len(ranked)
		filt_n := len(cands) - kept_n
		job.debug_total_generated = i32(len(cands))
		job.debug_total_kept      = i32(kept_n)
		job.debug_total_filtered  = i32(filt_n)

		cap_n := min(len(cands), EQS_DEBUG_MAX_CANDIDATES)
		job.debug_cands = make([dynamic]EQS_Debug_Candidate, 0, cap_n, dalloc)
		if len(cands) <= EQS_DEBUG_MAX_CANDIDATES {
			for i in 0 ..< len(cands) {
				append(&job.debug_cands, EQS_Debug_Candidate{pos = cands[i], score = scores[i], kept = keeps[i]})
			}
		} else {
			keep_budget := filt_n == 0 ? EQS_DEBUG_MAX_CANDIDATES : min(kept_n, (EQS_DEBUG_MAX_CANDIDATES * 3) / 4)
			if keep_budget > 0 {
				k_stride := max(kept_n / keep_budget, 1)
				for k := 0; k < kept_n && len(job.debug_cands) < keep_budget; k += k_stride {
					append(&job.debug_cands, EQS_Debug_Candidate{pos = ranked[k].pos, score = ranked[k].score, kept = true})
				}
			}
			rem_budget := EQS_DEBUG_MAX_CANDIDATES - len(job.debug_cands)
			if rem_budget > 0 && filt_n > 0 {
				f_stride := max(filt_n / rem_budget, 1)
				seen_f := 0
				for i in 0 ..< len(cands) {
					if keeps[i] do continue
					if seen_f % f_stride == 0 {
						append(&job.debug_cands, EQS_Debug_Candidate{pos = cands[i], score = scores[i], kept = false})
						if len(job.debug_cands) >= EQS_DEBUG_MAX_CANDIDATES do break
					}
					seen_f += 1
				}
			}
		}
	}

	if len(ranked) == 0 {
		job.status = .No_Result
		return
	}

	out_alloc := runtime.default_allocator()
	out_count := len(ranked)
	switch job.desc.run_mode {
	case .Single_Best:
		out_count = 1
		job.out_points = make([dynamic][3]f32, 1, 1, out_alloc)
		job.out_scores = make([dynamic]f32, 1, 1, out_alloc)
		job.out_points[0] = ranked[0].pos
		job.out_scores[0] = ranked[0].score

	case .Random_Best_5Pct, .Random_Best_25Pct:
		pct := job.desc.run_mode == .Random_Best_5Pct ? f32(0.05) : f32(0.25)
		pool_n := clamp(int(math.ceil(f32(len(ranked)) * pct)), 1, len(ranked))
		rng_seed := job.desc.seed != 0 ? job.desc.seed : u32(job.query_id)
		pick := int(_eqs_splitmix32(rng_seed) % u32(pool_n))
		job.out_points = make([dynamic][3]f32, 1, 1, out_alloc)
		job.out_scores = make([dynamic]f32, 1, 1, out_alloc)
		job.out_points[0] = ranked[pick].pos
		job.out_scores[0] = ranked[pick].score

	case .All_Sorted:
		if job.desc.max_results > 0 {
			out_count = min(out_count, int(job.desc.max_results))
		}
		out_count = min(out_count, EQS_MAX_CANDIDATES)
		job.out_points = make([dynamic][3]f32, out_count, out_count, out_alloc)
		job.out_scores = make([dynamic]f32, out_count, out_count, out_alloc)
		for i in 0 ..< out_count {
			job.out_points[i] = ranked[i].pos
			job.out_scores[i] = ranked[i].score
		}
	}

	job.status = .Success
}

@(private = "file")
_align16 :: #force_inline proc(v: int) -> int {
	return (v + 15) & ~int(15)
}

// Allocates one contiguous 16-byte-aligned block from the ring slab and evicts any older
// `ring_results` entries whose byte range overlaps `[start, end)` so wrap-around NEVER corrupts live results.
@(private = "file")
_eqs_ring_alloc :: proc(bytes: int) -> (ptr: rawptr, start, end: int) {
	if bytes <= 0 do return nil, 0, 0
	if _eqs.ring_slab == nil {
		_eqs.ring_slab = make([]u8, EQS_RING_SLAB_BYTES, runtime.default_allocator())
		_eqs.ring_cursor = 0
	}
	aligned := _align16(bytes)
	if aligned > len(_eqs.ring_slab) do return nil, 0, 0
	off := _align16(_eqs.ring_cursor)
	if off + aligned > len(_eqs.ring_slab) {
		off = 0
	}
	end = off + aligned
	for k in 0 ..< EQS_RESULT_HISTORY {
		sp := _eqs.ring_spans[k]
		if sp[1] > sp[0] && off < sp[1] && end > sp[0] {
			_eqs.ring_results[k] = {}
			_eqs.ring_spans[k]   = {}
		}
	}
	_eqs.ring_cursor = end
	return &_eqs.ring_slab[off], off, end
}

// Submits an async EQS query to run on worker threads and notify on the main thread.
eqs_submit_query :: proc(
	desc:          hot.Hot_EQS_Query_Desc,
	on_complete:   EQS_On_Complete_Proc = nil,
	user_data:     rawptr = nil,
	custom_gen:    EQS_Custom_Generator_Proc = nil,
	custom_scorer: EQS_Custom_Scorer_Proc = nil,
	bp_node_uid:   int = 0,
) -> u64 {
	alloc := runtime.default_allocator()
	if _eqs.active_jobs == nil {
		_eqs.active_jobs = make([dynamic]^_EQS_Job, 0, 16, alloc)
	}
	_eqs.next_id += 1
	qid := _eqs.next_id

	job := new(_EQS_Job, alloc)
	job.query_id      = qid
	job.desc          = desc
	job.on_complete   = on_complete
	job.user_data     = user_data
	job.custom_gen    = custom_gen
	job.custom_scorer = custom_scorer
	job.bp_node_uid   = bp_node_uid
	job.capture_debug = eqs_debug_capture_enabled() || desc.debug_draw
	job.status        = .Pending
	if desc.on_complete_proc != nil {
		s := string(desc.on_complete_proc)
		if s != "" {
			job.on_complete_proc_name = strings.clone(s, alloc)
		}
	}
	job.desc.on_complete_proc = nil

	append(&_eqs.active_jobs, job)
	core.job_dispatch(_eqs_job_worker, job, &job.fence, lane = .Background)
	return qid
}

// Harvests finished worker EQS jobs on the main thread (`order=-18`, before VisualScript ticks).
@(update={order=-18})
eqs_update :: proc(dt: f32) {
	_ = dt
	if _eqs.active_jobs == nil do return

	for i := 0; i < len(_eqs.active_jobs); {
		job := _eqs.active_jobs[i]
		if !intrinsics.atomic_load_explicit(&job.done, .Acquire) {
			i += 1
			continue
		}
		core.job_wait(&job.fence, assist_bg = true)
		ordered_remove(&_eqs.active_jobs, i)

		n := len(job.out_points)
		res := hot.Hot_EQS_Result{
			query_id  = job.query_id,
			status    = job.status,
			kind      = .Point_Vec3,
			elem_size = u32(size_of([3]f32)),
			type_tag  = hot.type_tag_hash("[3]f32"),
			count     = i32(n),
		}

		res_span: [2]int
		if n > 0 && job.status == .Success {
			pts_bytes := _align16(n * size_of([3]f32))
			scr_bytes := _align16(n * size_of(f32))
			max_fit := len(_eqs.ring_slab) > 0 ? len(_eqs.ring_slab) : EQS_RING_SLAB_BYTES
			if pts_bytes + scr_bytes > max_fit {
				n = min(n, max_fit / (size_of([3]f32) + size_of(f32) + 16))
				res.count = i32(n)
				pts_bytes = _align16(n * size_of([3]f32))
				scr_bytes = _align16(n * size_of(f32))
			}
			// Single contiguous allocation guarantees points + scores never straddle a slab wrap boundary.
			raw_blk, blk_s, blk_e := _eqs_ring_alloc(pts_bytes + scr_bytes)
			if raw_blk != nil {
				blk_u8  := cast([^]u8)raw_blk
				pts_dst := cast([^][3]f32)blk_u8
				scr_dst := cast([^]f32)(blk_u8[pts_bytes:])
				for k in 0 ..< n {
					pts_dst[k] = job.out_points[k]
					scr_dst[k] = job.out_scores[k]
				}
				res.items_ptr  = pts_dst
				res.scores_ptr = scr_dst
				res.best_pos   = job.out_points[0]
				res.best_score = job.out_scores[0]
				res_span       = {blk_s, blk_e}
			} else {
				res.status = .Failed
				res.count  = 0
			}
		}

		slot := int(_eqs.ring_idx % EQS_RESULT_HISTORY)
		_eqs.ring_results[slot] = res
		_eqs.ring_spans[slot]   = res_span
		_eqs.ring_idx += 1

		if job.capture_debug {
			// Retain the newest `EQS_DEBUG_HISTORY` query_ids even if workers finish out of submission order.
			dslot := 0
			best_replace := _eqs.debug_ring[0].query_id
			if best_replace != 0 {
				for si in 1 ..< EQS_DEBUG_HISTORY {
					q := _eqs.debug_ring[si].query_id
					if q == 0 {
						dslot = si
						best_replace = 0
						break
					}
					if q < best_replace {
						best_replace = q
						dslot = si
					}
				}
			}
			prev_rec := &_eqs.debug_ring[dslot]
			if prev_rec.query_id != 0 && job.query_id < prev_rec.query_id {
				// Current job is strictly older than all `EQS_DEBUG_HISTORY` already-recorded queries; skip overwriting.
			} else {
				if prev_rec.candidates != nil {
					delete(prev_rec.candidates)
				}
				_eqs.debug_ring[dslot] = EQS_Debug_Query_Record{
					query_id        = job.query_id,
					generator       = job.desc.generator,
					run_mode        = job.desc.run_mode,
					status          = res.status,
					origin          = job.desc.origin,
					target_pos      = job.desc.target_pos,
					radius          = job.desc.radius,
					best_pos        = res.best_pos,
					best_score      = res.best_score,
					has_best        = res.status == .Success && res.count > 0,
					total_generated = job.debug_total_generated,
					total_kept      = job.debug_total_kept,
					total_filtered  = job.debug_total_filtered,
					candidates      = job.debug_cands,
				}
				job.debug_cands = nil
				_eqs.debug_ring_idx += 1
			}
		}

		if job.desc.debug_draw && res.status == .Success && res.count > 0 {
			draw_n := min(int(res.count), 16)
			pts := ai.eqs_result_points(&res)
			scs := ai.eqs_result_scores(&res)
			for k in 0 ..< draw_n {
				col := k == 0 ? [3]u8{51, 255, 89} : [3]u8{255, 217, 64}
				lbl := fmt.tprintf("#%d: %.2f", k, scs[k])
				print_world_3d(lbl, pts[k], 1.5, col, k == 0 ? 1.15 : 0.9, 0, false)
			}
		}

		pre_reset_gen := _eqs.reset_gen
		if job.on_complete != nil {
			job.on_complete(&res, job.user_data)
		}
		// Guard against re-entrant `eqs_reset()` inside `on_complete` freeing `_eqs.ring_slab`!
		if _eqs.reset_gen == pre_reset_gen && (job.on_complete_proc_name != "" || job.bp_node_uid > 0) {
			visual_script_dispatch_eqs_complete(
				hot_entity_to_transform(job.desc.owner),
				job.on_complete_proc_name,
				job.bp_node_uid,
				&res,
			)
		}

		if job.debug_cands != nil {
			delete(job.debug_cands)
		}
		if job.out_points != nil do delete(job.out_points)
		if job.out_scores != nil do delete(job.out_scores)
		if job.on_complete_proc_name != "" do delete(job.on_complete_proc_name, runtime.default_allocator())
		free(job, runtime.default_allocator())
	}
}

eqs_set_debug_capture :: proc(enabled: bool) {
	intrinsics.atomic_store_explicit(&_eqs.debug_capture, enabled, .Release)
}

eqs_debug_capture_enabled :: proc() -> bool {
	return intrinsics.atomic_load_explicit(&_eqs.debug_capture, .Acquire)
}

eqs_pending_count :: proc() -> int {
	if _eqs.active_jobs == nil do return 0
	return len(_eqs.active_jobs)
}

eqs_clear_debug_history :: proc() {
	for &rec in _eqs.debug_ring {
		if rec.candidates != nil {
			delete(rec.candidates)
		}
		rec = {}
	}
	_eqs.debug_ring_idx = 0
}

// Returns captured EQS debug records ordered newest-first (`query_id` descending).
eqs_debug_records :: proc(allocator := context.temp_allocator) -> []EQS_Debug_Query_Record {
	out := make([dynamic]EQS_Debug_Query_Record, 0, EQS_DEBUG_HISTORY, allocator)
	for rec in _eqs.debug_ring {
		if rec.query_id != 0 {
			append(&out, rec)
		}
	}
	if len(out) > 1 {
		slice.sort_by(out[:], proc(a, b: EQS_Debug_Query_Record) -> bool {
			return a.query_id > b.query_id
		})
	}
	return out[:]
}

eqs_get_result :: proc(query_id: u64) -> (res: hot.Hot_EQS_Result, ok: bool) {
	if query_id == 0 do return {}, false
	for &r in _eqs.ring_results {
		if r.query_id == query_id {
			return r, true
		}
	}
	return {}, false
}

// Synchronously waits for all in-flight EQS queries and runs main-thread harvest + callbacks.
eqs_flush_all :: proc() {
	if _eqs.active_jobs == nil do return
	for len(_eqs.active_jobs) > 0 {
		for job in _eqs.active_jobs {
			core.job_wait(&job.fence, assist_bg = true)
		}
		eqs_update(0)
	}
}

eqs_reset :: proc() {
	_eqs.reset_gen += 1
	if _eqs.active_jobs != nil {
		for job in _eqs.active_jobs {
			core.job_wait(&job.fence, assist_bg = true)
			if job.debug_cands != nil do delete(job.debug_cands)
			if job.out_points != nil do delete(job.out_points)
			if job.out_scores != nil do delete(job.out_scores)
			if job.on_complete_proc_name != "" do delete(job.on_complete_proc_name, runtime.default_allocator())
			free(job, runtime.default_allocator())
		}
		delete(_eqs.active_jobs)
		_eqs.active_jobs = nil
	}
	if _eqs.ring_slab != nil {
		delete(_eqs.ring_slab, runtime.default_allocator())
		_eqs.ring_slab = nil
	}
	_eqs.ring_cursor = 0
	_eqs.ring_idx = 0
	_eqs.next_id = 0
	for &r in _eqs.ring_results {
		r = {}
	}
	for &sp in _eqs.ring_spans {
		sp = {}
	}
	eqs_clear_debug_history()
	eqs_set_debug_capture(false)
}

@(phase={key=ExitingPlayMode})
_eqs_on_exit_play :: proc() {
	eqs_reset()
}

@(phase={key=Shutdown})
_eqs_on_shutdown :: proc() {
	eqs_reset()
}
