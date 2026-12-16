package core

// Jobs V2 ("IronLane"): Lock-free multi-core work-stealing & frame-priority task engine.
// Features:
//   - Lock-free Chase-Lev per-worker deques (LIFO owner pop, FIFO sibling steal)
//   - Lock-free Vyukov MPMC queues for Frame, Background, and Main-Commit lanes
//   - Win32/OS `sync.Futex` zero-mutex parking & wakeups
//   - 8-slot lock-free concurrent/nested `job_parallel_for` with dynamic chunk stealing
//   - Priority-lane scheduling (`Frame` vs throttled `Background` reserving >= 2 cores)
//   - `Job_Fence` dependencies & lock-free continuation chaining (`job_dispatch_after`)
//   - Main-thread commit queue (`job_commit_main` / `job_drain_commits`) for safe ECS/GPU handoff
//   - Isolated scratch arena for main-thread assist during `job_wait`

import "base:intrinsics"
import "base:runtime"
import "core:sync"
import sysinfo "core:sys/info"
import "core:thread"
import "core:time"

MAX_WORKER_THREADS      :: 64
WS_DEQUE_CAP            :: 512
WS_DEQUE_MASK           :: u64(WS_DEQUE_CAP - 1)
MPMC_FRAME_CAP          :: 4096
MPMC_BG_CAP             :: 2048
MPMC_COMMIT_CAP         :: 2048
PAR_SLOTS               :: 8
MAX_FENCE_CONTINUATIONS :: 4

Job_Lane :: enum u8 {
	Frame      = 0,
	Background = 1,
}

Job_Proc          :: #type proc(user_data: rawptr)
Parallel_For_Proc :: #type proc(start_idx, end_idx: int, user_data: rawptr)

Job_Desc :: struct {
	fn:           Job_Proc,
	user_data:    rawptr,
	fence:        ^Job_Fence,
	ctx_user_ptr: rawptr,
}

Job_Fence :: struct {
	remaining:  i32,
	cont_lock:  i32,
	cont_count: i32,
	cont_lanes: [MAX_FENCE_CONTINUATIONS]Job_Lane,
	conts:      [MAX_FENCE_CONTINUATIONS]Job_Desc,
}

Job_Telemetry_Snapshot :: struct {
	num_workers:        int,
	total_jobs:         u64,
	total_steals:       u64,
	main_assist_jobs:   u64,
	bg_jobs:            u64,
	main_commits:       u64,
	par_slot_fallbacks: u64,
	worker_jobs:        [MAX_WORKER_THREADS]u64,
	worker_tids:        [MAX_WORKER_THREADS]u32,
}

@(private = "file")
_WS_Deque :: struct {
	bottom: i64,
	_pad0:  [56]u8,
	top:    i64,
	_pad1:  [56]u8,
	buf:    [WS_DEQUE_CAP]Job_Desc,
}

@(private = "file")
_MPMC_Cell :: struct {
	seq: u64,
	job: Job_Desc,
}

@(private = "file")
_MPMC_Queue :: struct($N: int) {
	enq_pos: u64,
	_pad0:   [56]u8,
	deq_pos: u64,
	_pad1:   [56]u8,
	cells:   [N]_MPMC_Cell,
}

@(private = "file")
_Par_Slot :: struct {
	owner:          i32,
	active:         i32,
	gen:            u64,
	count:          i64,
	batch:          i64,
	lane:           Job_Lane,
	fn:             Parallel_For_Proc,
	user_data:      rawptr,
	ctx_ptr:        rawptr,
	_pad0:          [64]u8,
	cursor:         i64,
	_pad1:          [64]u8,
	active_workers: i32,
	_pad2:          [64]u8,
}

@(private = "file")
_Job_System_State :: struct {
	lifecycle_mutex:          sync.Mutex,
	initialized:              bool,
	stopping:                 bool,
	num_workers:              int,
	max_bg_workers:           int,
	main_os_tid:              u32,
	workers:                  [MAX_WORKER_THREADS]^thread.Thread,
	wqueues:                  [MAX_WORKER_THREADS]_WS_Deque,
	worker_os_tids:           [MAX_WORKER_THREADS]u32,
	slot_jobs:                [MAX_WORKER_THREADS + 1]u64, // 0 = caller/main, 1..64 = workers

	frame_q:                  _MPMC_Queue(MPMC_FRAME_CAP),
	bg_q:                     _MPMC_Queue(MPMC_BG_CAP),
	commit_q:                 _MPMC_Queue(MPMC_COMMIT_CAP),
	commit_in_flight:         i32,
	commit_overflow_mu:       sync.Mutex,
	commit_overflow:          [dynamic]Job_Desc,

	par_slots:                [PAR_SLOTS]_Par_Slot,
	par_active_mask:          u32,
	par_frame_mask:           u32,
	_pad_par:                 [56]u8,

	wake_epoch:               sync.Futex,
	_pad_wake:                [60]u8,
	sleeping_workers:         i32,
	burst_depth:              i32,
	bg_active_workers:        i32,
	_pad_counters:            [52]u8,

	rr_cursor:                u32,
	total_jobs_executed:      u64,
	total_steals:             u64,
	bg_jobs_executed:         u64,
	main_commits_executed:    u64,
	par_slot_fallbacks:       u64,

	main_assist_scratch:      runtime.Default_Temp_Allocator,
	main_assist_scratch_ready: bool,
}

@(private = "file")
_jobs: _Job_System_State

@(thread_local, private = "file")
_tls_worker_slot: int // 0 on main/external threads, 1..num_workers inside worker threads

job_current_worker_index :: proc() -> int {
	return _tls_worker_slot
}

job_system_worker_count :: proc() -> int {
	return _jobs.num_workers
}

job_system_telemetry :: proc() -> Job_Telemetry_Snapshot {
	snap: Job_Telemetry_Snapshot
	snap.num_workers = _jobs.num_workers
	snap.total_jobs = intrinsics.atomic_load_explicit(&_jobs.total_jobs_executed, .Relaxed)
	snap.total_steals = intrinsics.atomic_load_explicit(&_jobs.total_steals, .Relaxed)
	snap.main_assist_jobs = intrinsics.atomic_load_explicit(&_jobs.slot_jobs[0], .Relaxed)
	snap.bg_jobs = intrinsics.atomic_load_explicit(&_jobs.bg_jobs_executed, .Relaxed)
	snap.main_commits = intrinsics.atomic_load_explicit(&_jobs.main_commits_executed, .Relaxed)
	snap.par_slot_fallbacks = intrinsics.atomic_load_explicit(&_jobs.par_slot_fallbacks, .Relaxed)
	for i in 0 ..< MAX_WORKER_THREADS {
		snap.worker_jobs[i] = intrinsics.atomic_load_explicit(&_jobs.slot_jobs[i + 1], .Relaxed)
		snap.worker_tids[i] = intrinsics.atomic_load_explicit(&_jobs.worker_os_tids[i], .Acquire)
	}
	return snap
}

job_system_reset_telemetry :: proc() {
	intrinsics.atomic_store_explicit(&_jobs.total_jobs_executed, 0, .Relaxed)
	intrinsics.atomic_store_explicit(&_jobs.total_steals, 0, .Relaxed)
	intrinsics.atomic_store_explicit(&_jobs.bg_jobs_executed, 0, .Relaxed)
	intrinsics.atomic_store_explicit(&_jobs.main_commits_executed, 0, .Relaxed)
	intrinsics.atomic_store_explicit(&_jobs.par_slot_fallbacks, 0, .Relaxed)
	for i in 0 ..< MAX_WORKER_THREADS + 1 {
		intrinsics.atomic_store_explicit(&_jobs.slot_jobs[i], 0, .Relaxed)
	}
}

// -----------------------------------------------------------------------------
// Chase-Lev Lock-Free Work-Stealing Deque
// -----------------------------------------------------------------------------

@(private = "file")
_ws_reset :: proc(dq: ^_WS_Deque) {
	intrinsics.atomic_store_explicit(&dq.bottom, 0, .Relaxed)
	intrinsics.atomic_store_explicit(&dq.top, 0, .Relaxed)
}

@(private = "file")
_ws_push :: proc(dq: ^_WS_Deque, job: Job_Desc) -> bool {
	b := intrinsics.atomic_load_explicit(&dq.bottom, .Relaxed)
	t := intrinsics.atomic_load_explicit(&dq.top, .Acquire)
	if b - t >= WS_DEQUE_CAP do return false
	dq.buf[u64(b) & WS_DEQUE_MASK] = job
	intrinsics.atomic_thread_fence(.Release)
	intrinsics.atomic_store_explicit(&dq.bottom, b + 1, .Relaxed)
	return true
}

@(private = "file")
_ws_pop :: proc(dq: ^_WS_Deque) -> (job: Job_Desc, ok: bool) {
	b := intrinsics.atomic_load_explicit(&dq.bottom, .Relaxed) - 1
	intrinsics.atomic_store_explicit(&dq.bottom, b, .Relaxed)
	intrinsics.atomic_thread_fence(.Seq_Cst)
	t := intrinsics.atomic_load_explicit(&dq.top, .Relaxed)
	if t <= b {
		job = dq.buf[u64(b) & WS_DEQUE_MASK]
		if t == b {
			if _, ok_cas := intrinsics.atomic_compare_exchange_strong_explicit(&dq.top, t, t + 1, .Seq_Cst, .Relaxed); !ok_cas {
				intrinsics.atomic_store_explicit(&dq.bottom, b + 1, .Relaxed)
				return {}, false
			}
			intrinsics.atomic_store_explicit(&dq.bottom, b + 1, .Relaxed)
		}
		return job, true
	}
	intrinsics.atomic_store_explicit(&dq.bottom, b + 1, .Relaxed)
	return {}, false
}

@(private = "file")
_ws_steal :: proc(dq: ^_WS_Deque) -> (job: Job_Desc, ok: bool) {
	t := intrinsics.atomic_load_explicit(&dq.top, .Acquire)
	intrinsics.atomic_thread_fence(.Seq_Cst)
	b := intrinsics.atomic_load_explicit(&dq.bottom, .Acquire)
	if t < b {
		job = dq.buf[u64(t) & WS_DEQUE_MASK]
		if _, ok_cas := intrinsics.atomic_compare_exchange_strong_explicit(&dq.top, t, t + 1, .Seq_Cst, .Relaxed); !ok_cas {
			return {}, false
		}
		return job, true
	}
	return {}, false
}

@(private = "file")
_ws_nonempty :: #force_inline proc(dq: ^_WS_Deque) -> bool {
	b := intrinsics.atomic_load_explicit(&dq.bottom, .Seq_Cst)
	t := intrinsics.atomic_load_explicit(&dq.top, .Seq_Cst)
	return b > t
}

// -----------------------------------------------------------------------------
// Vyukov Bounded Lock-Free MPMC Ring
// -----------------------------------------------------------------------------

@(private = "file")
_mpmc_init :: proc(q: ^_MPMC_Queue($N)) {
	intrinsics.atomic_store_explicit(&q.enq_pos, 0, .Relaxed)
	intrinsics.atomic_store_explicit(&q.deq_pos, 0, .Relaxed)
	for i in 0 ..< N {
		intrinsics.atomic_store_explicit(&q.cells[i].seq, u64(i), .Relaxed)
		q.cells[i].job = {}
	}
}

@(private = "file")
_mpmc_push :: proc(q: ^_MPMC_Queue($N), job: Job_Desc) -> bool {
	mask :: u64(N - 1)
	pos := intrinsics.atomic_load_explicit(&q.enq_pos, .Relaxed)
	for {
		cell := &q.cells[pos & mask]
		seq := intrinsics.atomic_load_explicit(&cell.seq, .Acquire)
		dif := i64(seq) - i64(pos)
		if dif == 0 {
			if _, ok_cas := intrinsics.atomic_compare_exchange_weak_explicit(&q.enq_pos, pos, pos + 1, .Relaxed, .Relaxed); ok_cas {
				cell.job = job
				intrinsics.atomic_store_explicit(&cell.seq, pos + 1, .Release)
				return true
			}
		} else if dif < 0 {
			return false
		} else {
			pos = intrinsics.atomic_load_explicit(&q.enq_pos, .Relaxed)
		}
	}
}

@(private = "file")
_mpmc_pop :: proc(q: ^_MPMC_Queue($N)) -> (job: Job_Desc, ok: bool) {
	mask :: u64(N - 1)
	pos := intrinsics.atomic_load_explicit(&q.deq_pos, .Relaxed)
	for {
		cell := &q.cells[pos & mask]
		seq := intrinsics.atomic_load_explicit(&cell.seq, .Acquire)
		dif := i64(seq) - i64(pos + 1)
		if dif == 0 {
			if _, ok_cas := intrinsics.atomic_compare_exchange_weak_explicit(&q.deq_pos, pos, pos + 1, .Relaxed, .Relaxed); ok_cas {
				job = cell.job
				cell.job = {}
				intrinsics.atomic_store_explicit(&cell.seq, pos + u64(N), .Release)
				return job, true
			}
		} else if dif < 0 {
			return {}, false
		} else {
			pos = intrinsics.atomic_load_explicit(&q.deq_pos, .Relaxed)
		}
	}
}

@(private = "file")
_mpmc_has_items :: #force_inline proc(q: ^_MPMC_Queue($N)) -> bool {
	mask :: u64(N - 1)
	pos := intrinsics.atomic_load_explicit(&q.deq_pos, .Seq_Cst)
	cell := &q.cells[pos & mask]
	seq := intrinsics.atomic_load_explicit(&cell.seq, .Seq_Cst)
	if i64(seq) - i64(pos + 1) >= 0 do return true
	return intrinsics.atomic_load_explicit(&q.enq_pos, .Seq_Cst) != pos
}

// -----------------------------------------------------------------------------
// Helpers: Scratch Isolation, Futex Wake, BG Throttle, Steal, Fence
// -----------------------------------------------------------------------------

@(private = "file")
_scratch_assist_alloc_proc :: proc(
	allocator_data: rawptr,
	mode:           runtime.Allocator_Mode,
	size, alignment: int,
	old_memory:     rawptr,
	old_size:       int,
	loc := #caller_location,
) -> (data: []byte, err: runtime.Allocator_Error) {
	arena := cast(^runtime.Arena)allocator_data
	if mode == .Free_All && arena.temp_count > 0 {
		return nil, nil
	}
	return runtime.arena_allocator_proc(arena, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
_begin_main_assist_scratch :: proc(slot_idx: int, prev_temp: runtime.Allocator) -> (alloc: runtime.Allocator, snap: runtime.Arena_Temp, active: bool) {
	main_tid := intrinsics.atomic_load_explicit(&_jobs.main_os_tid, .Acquire)
	if slot_idx == 0 && _jobs.main_assist_scratch_ready && main_tid != 0 && u32(sync.current_thread_id()) == main_tid {
		return runtime.Allocator{
			procedure = _scratch_assist_alloc_proc,
			data      = &_jobs.main_assist_scratch.arena,
		}, runtime.arena_temp_begin(&_jobs.main_assist_scratch.arena), true
	}
	return prev_temp, {}, false
}

@(private = "file")
_end_main_assist_scratch :: proc(snap: runtime.Arena_Temp, active: bool) {
	if active {
		runtime.arena_temp_end(snap)
	}
}

@(private = "file")
_wake_workers :: proc(count_hint: int) {
	intrinsics.atomic_thread_fence(.Seq_Cst)
	if intrinsics.atomic_load_explicit(&_jobs.sleeping_workers, .Seq_Cst) <= 0 do return
	intrinsics.atomic_add_explicit(cast(^u32)&_jobs.wake_epoch, 1, .Seq_Cst)
	if count_hint <= 1 {
		sync.futex_signal(&_jobs.wake_epoch)
	} else {
		sync.futex_broadcast(&_jobs.wake_epoch)
	}
}

@(private = "file")
_try_acquire_bg_slot :: proc() -> bool {
	max_bg := _jobs.max_bg_workers
	if max_bg <= 0 do max_bg = 1
	for {
		cur := intrinsics.atomic_load_explicit(&_jobs.bg_active_workers, .Acquire)
		if int(cur) >= max_bg do return false
		if _, ok_cas := intrinsics.atomic_compare_exchange_weak_explicit(&_jobs.bg_active_workers, cur, cur + 1, .Acq_Rel, .Acquire); ok_cas {
			return true
		}
	}
}

@(private = "file")
_release_bg_slot :: proc() {
	intrinsics.atomic_sub_explicit(&_jobs.bg_active_workers, 1, .Seq_Cst)
	// Wake a parked worker if background work was throttled while all BG slots were busy.
	if _mpmc_has_items(&_jobs.bg_q) {
		_wake_workers(1)
		return
	}
	act := intrinsics.atomic_load_explicit(&_jobs.par_active_mask, .Seq_Cst)
	if act != 0 {
		fmask := intrinsics.atomic_load_explicit(&_jobs.par_frame_mask, .Seq_Cst)
		if (act & ~fmask) != 0 {
			_wake_workers(1)
		}
	}
}

@(private = "file")
_fence_lock :: #force_inline proc(f: ^Job_Fence) {
	for intrinsics.atomic_exchange_explicit(&f.cont_lock, 1, .Acquire) != 0 {
		intrinsics.cpu_relax()
	}
}

@(private = "file")
_fence_unlock :: #force_inline proc(f: ^Job_Fence) {
	intrinsics.atomic_store_explicit(&f.cont_lock, 0, .Release)
}

@(private = "file")
_fence_complete_one :: proc(f: ^Job_Fence) {
	if f == nil do return
	for {
		cur := intrinsics.atomic_load_explicit(&f.remaining, .Acquire)
		if cur > 1 {
			if _, ok := intrinsics.atomic_compare_exchange_weak_explicit(&f.remaining, cur, cur - 1, .Acq_Rel, .Acquire); ok {
				return
			}
			continue
		}
		if cur <= 0 do return
		// Hold `_fence_lock` across the final `1 -> 0` transition so waiters on stack-allocated
		// fences (`job_wait` / `job_fence_is_done`) cannot return and reuse the stack frame
		// until `_fence_unlock` completes (our final touch of `f`).
		_fence_lock(f)
		if _, ok := intrinsics.atomic_compare_exchange_strong_explicit(&f.remaining, 1, 0, .Seq_Cst, .Seq_Cst); !ok {
			_fence_unlock(f)
			continue
		}
		n := f.cont_count
		conts := f.conts
		lanes := f.cont_lanes
		f.cont_count = 0
		_fence_unlock(f)

		for i in 0 ..< int(n) {
			_enqueue_job_desc(conts[i], lanes[i], pre_counted = true)
		}
		return
	}
}

@(private = "file")
_execute_job_desc :: proc(job: Job_Desc, slot_idx: int, is_bg: bool = false) {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	// Isolate `context.temp_allocator` when caller/main thread assists so assisted jobs
	// never corrupt or `free_all` the caller's live frame scratch arena.
	// Note: assign `context.temp_allocator` at proc scope — Odin scopes `context` changes inside `if` blocks to that block.
	prev_temp := context.temp_allocator
	assist_temp, assist_snap, used_assist_scratch := _begin_main_assist_scratch(slot_idx, prev_temp)
	context.temp_allocator = assist_temp
	defer {
		context.temp_allocator = prev_temp
		_end_main_assist_scratch(assist_snap, used_assist_scratch)
	}

	prev_user := context.user_ptr
	context.user_ptr = job.ctx_user_ptr
	if job.fn != nil {
		job.fn(job.user_data)
	}
	context.user_ptr = prev_user

	intrinsics.atomic_add_explicit(&_jobs.total_jobs_executed, 1, .Relaxed)
	if is_bg {
		intrinsics.atomic_add_explicit(&_jobs.bg_jobs_executed, 1, .Relaxed)
	}
	if slot_idx >= 0 && slot_idx <= MAX_WORKER_THREADS {
		intrinsics.atomic_add_explicit(&_jobs.slot_jobs[slot_idx], 1, .Relaxed)
	}

	_fence_complete_one(job.fence)
}

@(private = "file")
_try_steal_any_worker :: proc(self_worker_idx: int, n_workers: int) -> (job: Job_Desc, ok: bool) {
	if n_workers <= 0 do return {}, false
	start := self_worker_idx >= 0 ? self_worker_idx : int(intrinsics.atomic_add_explicit(&_jobs.rr_cursor, 1, .Relaxed)) % n_workers
	for off in 0 ..< n_workers {
		target := (start + off) % n_workers
		if target == self_worker_idx do continue
		if j, got := _ws_steal(&_jobs.wqueues[target]); got {
			return j, true
		}
	}
	return {}, false
}

@(private = "file")
_any_wqueue_nonempty :: proc(n_workers: int) -> bool {
	for i in 0 ..< n_workers {
		if _ws_nonempty(&_jobs.wqueues[i]) do return true
	}
	return false
}

// -----------------------------------------------------------------------------
// Lock-Free 8-Slot Parallel-For Execution
// -----------------------------------------------------------------------------

@(private = "file")
_try_run_par_slot :: proc(slot_idx: int, k: int, last_gen: ^u64, want_bg: bool) -> bool {
	s := &_jobs.par_slots[k]
	gen := intrinsics.atomic_load_explicit(&s.gen, .Acquire)
	if gen == last_gen^ do return false
	if intrinsics.atomic_load_explicit(&s.active, .Acquire) == 0 do return false

	acquired_bg := false
	if want_bg {
		if !_try_acquire_bg_slot() do return false
		acquired_bg = true
	}
	defer if acquired_bg do _release_bg_slot()

	intrinsics.atomic_add_explicit(&s.active_workers, 1, .Seq_Cst)
	defer intrinsics.atomic_sub_explicit(&s.active_workers, 1, .Seq_Cst)

	cur_gen := intrinsics.atomic_load_explicit(&s.gen, .Seq_Cst)
	if cur_gen != gen do return false
	if intrinsics.atomic_load_explicit(&s.active, .Seq_Cst) == 0 do return false
	if (s.lane == .Background) != want_bg do return false
	last_gen^ = gen

	fn := s.fn
	ud := s.user_data
	cnt := s.count
	bsz := s.batch
	ctx_p := s.ctx_ptr
	lane := s.lane
	if fn == nil || bsz <= 0 || cnt <= 0 do return false

	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	prev_temp := context.temp_allocator
	assist_temp, assist_snap, used_assist_scratch := _begin_main_assist_scratch(slot_idx, prev_temp)
	context.temp_allocator = assist_temp
	defer {
		context.temp_allocator = prev_temp
		_end_main_assist_scratch(assist_snap, used_assist_scratch)
	}

	prev_user := context.user_ptr
	context.user_ptr = ctx_p
	defer context.user_ptr = prev_user

	ran := false
	for {
		idx := intrinsics.atomic_add_explicit(&s.cursor, bsz, .Relaxed)
		if idx < 0 || idx >= cnt do break
		e := min(idx + bsz, cnt)
		fn(int(idx), int(e), ud)
		ran = true
	}
	if ran {
		intrinsics.atomic_add_explicit(&_jobs.total_jobs_executed, 1, .Relaxed)
		if lane == .Background {
			intrinsics.atomic_add_explicit(&_jobs.bg_jobs_executed, 1, .Relaxed)
		}
		if slot_idx >= 0 && slot_idx <= MAX_WORKER_THREADS {
			intrinsics.atomic_add_explicit(&_jobs.slot_jobs[slot_idx], 1, .Relaxed)
		}
	}
	return ran
}

@(private = "file")
_try_run_par_mask :: proc(slot_idx: int, last_gens: ^[PAR_SLOTS]u64, want_bg: bool, skip_k: int = -1) -> bool {
	act := intrinsics.atomic_load_explicit(&_jobs.par_active_mask, .Acquire)
	if act == 0 do return false
	fmask := intrinsics.atomic_load_explicit(&_jobs.par_frame_mask, .Acquire)
	mask := (act & ~fmask) if want_bg else (act & fmask)
	if skip_k >= 0 && skip_k < PAR_SLOTS {
		mask &= ~u32(1 << u32(skip_k))
	}
	for mask != 0 {
		k := int(intrinsics.count_trailing_zeros(mask))
		mask &= mask - 1
		if _try_run_par_slot(slot_idx, k, &last_gens[k], want_bg) {
			return true
		}
	}
	return false
}

@(private = "file")
_has_runnable_par_slot :: proc(last_gens: ^[PAR_SLOTS]u64) -> bool {
	act := intrinsics.atomic_load_explicit(&_jobs.par_active_mask, .Seq_Cst)
	if act == 0 do return false
	fmask := intrinsics.atomic_load_explicit(&_jobs.par_frame_mask, .Seq_Cst)
	can_bg := intrinsics.atomic_load_explicit(&_jobs.bg_active_workers, .Seq_Cst) < i32(_jobs.max_bg_workers)
	mask := act if can_bg else (act & fmask)
	for mask != 0 {
		k := int(intrinsics.count_trailing_zeros(mask))
		mask &= mask - 1
		s := &_jobs.par_slots[k]
		if intrinsics.atomic_load_explicit(&s.active, .Seq_Cst) != 0 &&
		   intrinsics.atomic_load_explicit(&s.gen, .Seq_Cst) != last_gens[k] {
			return true
		}
	}
	return false
}

// -----------------------------------------------------------------------------
// Worker Thread Loop (Strict Lane Priority + Futex Parking)
// -----------------------------------------------------------------------------

@(private = "file")
_worker_try_one_frame :: proc(slot: int, w_idx: int, n_workers: int, last_gens: ^[PAR_SLOTS]u64) -> bool {
	if _try_run_par_mask(slot, last_gens, false) do return true

	if job, ok := _ws_pop(&_jobs.wqueues[w_idx]); ok {
		_execute_job_desc(job, slot, false)
		return true
	}

	if job, ok := _mpmc_pop(&_jobs.frame_q); ok {
		_execute_job_desc(job, slot, false)
		return true
	}

	if job, ok := _try_steal_any_worker(w_idx, n_workers); ok {
		intrinsics.atomic_add_explicit(&_jobs.total_steals, 1, .Relaxed)
		_execute_job_desc(job, slot, false)
		return true
	}

	return false
}

@(private = "file")
_worker_try_one_bg :: proc(slot: int, last_gens: ^[PAR_SLOTS]u64) -> bool {
	if _try_run_par_mask(slot, last_gens, true) do return true

	if _try_acquire_bg_slot() {
		defer _release_bg_slot()
		if job, ok := _mpmc_pop(&_jobs.bg_q); ok {
			_execute_job_desc(job, slot, true)
			return true
		}
	}
	return false
}

@(private = "file")
_has_any_runnable_work :: proc(last_gens: ^[PAR_SLOTS]u64) -> bool {
	if _has_runnable_par_slot(last_gens) do return true
	if _any_wqueue_nonempty(_jobs.num_workers) do return true
	if _mpmc_has_items(&_jobs.frame_q) do return true
	if intrinsics.atomic_load_explicit(&_jobs.bg_active_workers, .Seq_Cst) < i32(_jobs.max_bg_workers) {
		if _mpmc_has_items(&_jobs.bg_q) do return true
	}
	return false
}

@(private = "file")
_worker_proc :: proc(t: ^thread.Thread) {
	context = runtime.default_context()
	slot := t.user_index
	if slot < 1 || slot > MAX_WORKER_THREADS do slot = 1
	_tls_worker_slot = slot
	w_idx := slot - 1
	intrinsics.atomic_store_explicit(&_jobs.worker_os_tids[w_idx], u32(sync.current_thread_id()), .Release)
	last_gens: [PAR_SLOTS]u64

	for {
		n_workers := _jobs.num_workers

		if _worker_try_one_frame(slot, w_idx, n_workers, &last_gens) {
			free_all(context.temp_allocator)
			continue
		}

		if _worker_try_one_bg(slot, &last_gens) {
			free_all(context.temp_allocator)
			continue
		}

		// Brief burst spin-poll before kernel futex park
		spun := false
		in_burst := intrinsics.atomic_load_explicit(&_jobs.burst_depth, .Relaxed) > 0
		spin_iters := 16384 if in_burst else 64
		for spin_i in 0 ..< spin_iters {
			if intrinsics.atomic_load_explicit(&_jobs.stopping, .Relaxed) do break
			if intrinsics.atomic_load_explicit(&_jobs.par_active_mask, .Acquire) != 0 {
				if _try_run_par_mask(slot, &last_gens, false) || _try_run_par_mask(slot, &last_gens, true) {
					free_all(context.temp_allocator)
					spun = true
					break
				}
			}
			if in_burst && intrinsics.atomic_load_explicit(&_jobs.burst_depth, .Relaxed) <= 0 {
				break
			}
			if _ws_nonempty(&_jobs.wqueues[w_idx]) {
				if job, ok := _ws_pop(&_jobs.wqueues[w_idx]); ok {
					_execute_job_desc(job, slot, false)
					free_all(context.temp_allocator)
					spun = true
					break
				}
			}
			if _mpmc_has_items(&_jobs.frame_q) {
				if job, ok := _mpmc_pop(&_jobs.frame_q); ok {
					_execute_job_desc(job, slot, false)
					free_all(context.temp_allocator)
					spun = true
					break
				}
			}
			if (spin_i & 31) == 31 {
				if job, ok := _try_steal_any_worker(w_idx, n_workers); ok {
					intrinsics.atomic_add_explicit(&_jobs.total_steals, 1, .Relaxed)
					_execute_job_desc(job, slot, false)
					free_all(context.temp_allocator)
					spun = true
					break
				}
				if _worker_try_one_bg(slot, &last_gens) {
					free_all(context.temp_allocator)
					spun = true
					break
				}
			}
			intrinsics.cpu_relax()
		}
		if spun do continue

		if intrinsics.atomic_load_explicit(&_jobs.stopping, .Seq_Cst) &&
		   !_any_wqueue_nonempty(n_workers) &&
		   !_mpmc_has_items(&_jobs.frame_q) &&
		   !_mpmc_has_items(&_jobs.bg_q) {
			break
		}

		// Zero-mutex Futex park with SeqCst sleeping_workers check
		epoch := intrinsics.atomic_load_explicit(cast(^u32)&_jobs.wake_epoch, .Seq_Cst)
		intrinsics.atomic_add_explicit(&_jobs.sleeping_workers, 1, .Seq_Cst)
		if !intrinsics.atomic_load_explicit(&_jobs.stopping, .Seq_Cst) && !_has_any_runnable_work(&last_gens) {
			sync.futex_wait(&_jobs.wake_epoch, epoch)
		}
		intrinsics.atomic_sub_explicit(&_jobs.sleeping_workers, 1, .Seq_Cst)

		if intrinsics.atomic_load_explicit(&_jobs.stopping, .Seq_Cst) &&
		   !_any_wqueue_nonempty(n_workers) &&
		   !_mpmc_has_items(&_jobs.frame_q) &&
		   !_mpmc_has_items(&_jobs.bg_q) {
			break
		}
	}

	_tls_worker_slot = 0
}

// -----------------------------------------------------------------------------
// Lifecycle: Init & Shutdown
// -----------------------------------------------------------------------------

cpu_logical_core_count :: proc() -> int {
	_, logical, ok := sysinfo.cpu_core_count()
	if ok && logical > 0 do return logical
	return 4
}

job_system_init :: proc(requested_workers: int = 0) {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	sync.mutex_lock(&_jobs.lifecycle_mutex)
	defer sync.mutex_unlock(&_jobs.lifecycle_mutex)

	if intrinsics.atomic_load_explicit(&_jobs.initialized, .Acquire) {
		return
	}

	_jobs.stopping = false
	intrinsics.atomic_store_explicit(&_jobs.sleeping_workers, 0, .Relaxed)
	intrinsics.atomic_store_explicit(&_jobs.burst_depth, 0, .Relaxed)
	intrinsics.atomic_store_explicit(&_jobs.bg_active_workers, 0, .Relaxed)
	intrinsics.atomic_store_explicit(&_jobs.par_active_mask, 0, .Relaxed)
	intrinsics.atomic_store_explicit(&_jobs.par_frame_mask, 0, .Relaxed)
	intrinsics.atomic_store_explicit(cast(^u32)&_jobs.wake_epoch, 0, .Relaxed)
	intrinsics.atomic_store_explicit(&_jobs.main_os_tid, u32(sync.current_thread_id()), .Release)

	_mpmc_init(&_jobs.frame_q)
	_mpmc_init(&_jobs.bg_q)
	_mpmc_init(&_jobs.commit_q)

	for i in 0 ..< MAX_WORKER_THREADS {
		_ws_reset(&_jobs.wqueues[i])
		intrinsics.atomic_store_explicit(&_jobs.worker_os_tids[i], 0, .Relaxed)
	}
	for i in 0 ..< PAR_SLOTS {
		_jobs.par_slots[i] = {}
	}

	runtime.default_temp_allocator_init(&_jobs.main_assist_scratch, 256 * 1024, runtime.default_allocator())
	_jobs.main_assist_scratch_ready = true

	n := requested_workers
	if n <= 0 {
		n = clamp(cpu_logical_core_count() - 1, 2, MAX_WORKER_THREADS)
	} else {
		n = clamp(n, 1, MAX_WORKER_THREADS)
	}
	_jobs.num_workers = n
	_jobs.max_bg_workers = max(n - 2, 1)
	intrinsics.atomic_store_explicit(&_jobs.initialized, true, .Release)

	for i in 0 ..< n {
		t := thread.create(_worker_proc)
		_jobs.workers[i] = t
		if t != nil {
			t.user_index = i + 1
			thread.start(t)
		}
	}
}

job_system_shutdown :: proc() {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	sync.mutex_lock(&_jobs.lifecycle_mutex)
	defer sync.mutex_unlock(&_jobs.lifecycle_mutex)

	if !intrinsics.atomic_load_explicit(&_jobs.initialized, .Acquire) {
		return
	}

	intrinsics.atomic_store_explicit(&_jobs.stopping, true, .Seq_Cst)
	intrinsics.atomic_add_explicit(cast(^u32)&_jobs.wake_epoch, 1, .Seq_Cst)
	sync.futex_broadcast(&_jobs.wake_epoch)

	n := _jobs.num_workers
	for i in 0 ..< n {
		if _jobs.workers[i] != nil {
			thread.destroy(_jobs.workers[i])
			_jobs.workers[i] = nil
		}
	}

	// Stop accepting new commits BEFORE draining so late external threads (e.g. OS dialogs)
	// can never push into `commit_q` or reallocate `commit_overflow` after teardown drain.
	sync.mutex_lock(&_jobs.commit_overflow_mu)
	intrinsics.atomic_store_explicit(&_jobs.initialized, false, .Seq_Cst)
	sync.mutex_unlock(&_jobs.commit_overflow_mu)
	for intrinsics.atomic_load_explicit(&_jobs.commit_in_flight, .Acquire) > 0 {
		sync.cpu_relax()
	}

	// Drain any straggler commits (ring + overflow) cleanly before freeing scratch
	for {
		if job, ok := _pop_commit_job(); ok {
			if job.fn != nil do _execute_job_desc(job, 0, false)
			continue
		}
		break
	}
	sync.mutex_lock(&_jobs.commit_overflow_mu)
	delete(_jobs.commit_overflow)
	_jobs.commit_overflow = nil
	sync.mutex_unlock(&_jobs.commit_overflow_mu)

	if _jobs.main_assist_scratch_ready {
		runtime.default_temp_allocator_destroy(&_jobs.main_assist_scratch)
		_jobs.main_assist_scratch_ready = false
	}

	_jobs.num_workers = 0
	_jobs.max_bg_workers = 0
	intrinsics.atomic_store_explicit(&_jobs.sleeping_workers, 0, .Relaxed)
	intrinsics.atomic_store_explicit(&_jobs.burst_depth, 0, .Relaxed)
	intrinsics.atomic_store_explicit(&_jobs.bg_active_workers, 0, .Relaxed)
	intrinsics.atomic_store_explicit(&_jobs.par_active_mask, 0, .Relaxed)
	intrinsics.atomic_store_explicit(&_jobs.par_frame_mask, 0, .Relaxed)
	for i in 0 ..< MAX_WORKER_THREADS {
		_ws_reset(&_jobs.wqueues[i])
		intrinsics.atomic_store_explicit(&_jobs.worker_os_tids[i], 0, .Relaxed)
	}
}

// -----------------------------------------------------------------------------
// Dispatch, Wait, Dependencies & Continuations
// -----------------------------------------------------------------------------

@(private = "file")
_enqueue_job_desc :: proc(job: Job_Desc, lane: Job_Lane, pre_counted: bool = false, wake: bool = true) {
	if job.fn == nil {
		if pre_counted && job.fence != nil {
			_fence_complete_one(job.fence)
		}
		return
	}
	if !intrinsics.atomic_load_explicit(&_jobs.initialized, .Acquire) {
		job_system_init()
	}
	if !pre_counted && job.fence != nil {
		intrinsics.atomic_add_explicit(&job.fence.remaining, 1, .Acq_Rel)
	}

	n_workers := _jobs.num_workers
	if n_workers > 0 && !intrinsics.atomic_load_explicit(&_jobs.stopping, .Acquire) {
		enqueued := false
		if lane == .Frame {
			// Chase-Lev push is strictly single-producer (owner worker thread only!)
			if _tls_worker_slot >= 1 && _tls_worker_slot <= n_workers {
				enqueued = _ws_push(&_jobs.wqueues[_tls_worker_slot - 1], job)
			}
			if !enqueued {
				enqueued = _mpmc_push(&_jobs.frame_q, job)
			}
		} else {
			enqueued = _mpmc_push(&_jobs.bg_q, job)
		}

		if enqueued {
			if wake do _wake_workers(1)
			return
		}
	}

	// Queue saturated or shutting down: execute inline safely
	_execute_job_desc(job, _tls_worker_slot, lane == .Background)
}

job_dispatch :: proc(fn: Job_Proc, user_data: rawptr = nil, fence: ^Job_Fence = nil, lane: Job_Lane = .Frame, pre_counted: bool = false) {
	if fn == nil {
		if pre_counted && fence != nil {
			_fence_complete_one(fence)
		}
		return
	}
	desc := Job_Desc{
		fn           = fn,
		user_data    = user_data,
		fence        = fence,
		ctx_user_ptr = context.user_ptr,
	}
	_enqueue_job_desc(desc, lane, pre_counted = pre_counted, wake = true)
}

job_system_is_running :: proc() -> bool {
	return intrinsics.atomic_load_explicit(&_jobs.initialized, .Acquire) &&
	       !intrinsics.atomic_load_explicit(&_jobs.stopping, .Acquire)
}

job_dispatch_after :: proc(
	dep:       ^Job_Fence,
	fn:        Job_Proc,
	user_data: rawptr = nil,
	out_fence: ^Job_Fence = nil,
	lane:      Job_Lane = .Frame,
) {
	if fn == nil do return
	if !intrinsics.atomic_load_explicit(&_jobs.initialized, .Acquire) {
		job_system_init()
	}
	if out_fence != nil {
		intrinsics.atomic_add_explicit(&out_fence.remaining, 1, .Acq_Rel)
	}
	desc := Job_Desc{
		fn           = fn,
		user_data    = user_data,
		fence        = out_fence,
		ctx_user_ptr = context.user_ptr,
	}
	if dep == nil {
		_enqueue_job_desc(desc, lane, pre_counted = true, wake = true)
		return
	}

	_fence_lock(dep)
	if intrinsics.atomic_load_explicit(&dep.remaining, .Seq_Cst) <= 0 {
		_fence_unlock(dep)
		_enqueue_job_desc(desc, lane, pre_counted = true, wake = true)
		return
	}
	if dep.cont_count < MAX_FENCE_CONTINUATIONS {
		idx := dep.cont_count
		dep.conts[idx] = desc
		dep.cont_lanes[idx] = lane
		dep.cont_count = idx + 1
		_fence_unlock(dep)
		return
	}
	_fence_unlock(dep)

	// Rare continuation array overflow: assist/wait for `dep`, then enqueue directly
	job_wait(dep, assist_bg = (lane == .Background))
	_enqueue_job_desc(desc, lane, pre_counted = true, wake = true)
}

job_fence_is_done :: proc(fence: ^Job_Fence) -> bool {
	if fence == nil do return true
	return intrinsics.atomic_load_explicit(&fence.remaining, .Acquire) <= 0 &&
	       intrinsics.atomic_load_explicit(&fence.cont_lock, .Acquire) == 0
}

@(private = "file")
_try_assist_one_job :: proc(assist_bg: bool) -> bool {
	slot := _tls_worker_slot
	n_workers := _jobs.num_workers

	if slot >= 1 && slot <= MAX_WORKER_THREADS {
		if job, ok := _ws_pop(&_jobs.wqueues[slot - 1]); ok {
			_execute_job_desc(job, slot, false)
			return true
		}
	}

	if job, ok := _mpmc_pop(&_jobs.frame_q); ok {
		_execute_job_desc(job, slot, false)
		return true
	}

	self_w := slot >= 1 ? (slot - 1) : -1
	if job, ok := _try_steal_any_worker(self_w, n_workers); ok {
		if slot >= 1 {
			intrinsics.atomic_add_explicit(&_jobs.total_steals, 1, .Relaxed)
		}
		_execute_job_desc(job, slot, false)
		return true
	}

	if assist_bg {
		if job, ok := _mpmc_pop(&_jobs.bg_q); ok {
			_execute_job_desc(job, slot, true)
			return true
		}
	}

	return false
}

job_wait :: proc(fence: ^Job_Fence, assist_bg: bool = false) {
	if fence == nil do return
	spin := 0
	for intrinsics.atomic_load_explicit(&fence.remaining, .Acquire) > 0 {
		if _try_assist_one_job(assist_bg) {
			spin = 0
			continue
		}
		if spin < 32 {
			intrinsics.cpu_relax()
			spin += 1
		} else {
			spin = 0
			thread.yield()
		}
	}
	// Ensure the completing worker has released `cont_lock` before returning so
	// stack-allocated fences are never torn down while `_fence_complete_one` unlocks.
	for intrinsics.atomic_load_explicit(&fence.cont_lock, .Acquire) != 0 {
		intrinsics.cpu_relax()
	}
}

// -----------------------------------------------------------------------------
// Burst Control & 8-Slot Lock-Free Parallel-For
// -----------------------------------------------------------------------------

job_burst_begin :: proc() {
	if !intrinsics.atomic_load_explicit(&_jobs.initialized, .Acquire) {
		job_system_init()
	}
	intrinsics.atomic_add_explicit(&_jobs.burst_depth, 1, .Acq_Rel)
}

job_burst_end :: proc() {
	prev := intrinsics.atomic_sub_explicit(&_jobs.burst_depth, 1, .Acq_Rel)
	if prev <= 0 {
		for {
			cur := intrinsics.atomic_load_explicit(&_jobs.burst_depth, .Acquire)
			if cur >= 0 do break
			if _, swapped := intrinsics.atomic_compare_exchange_weak_explicit(&_jobs.burst_depth, cur, 0, .Acq_Rel, .Acquire); swapped do break
		}
	}
}

@(private = "file")
_Par_Fallback_Item :: struct {
	fn:        Parallel_For_Proc,
	user_data: rawptr,
	start_idx: int,
	end_idx:   int,
}

@(private = "file")
_par_fallback_thunk :: proc(raw: rawptr) {
	item := cast(^_Par_Fallback_Item)raw
	if item != nil && item.fn != nil {
		item.fn(item.start_idx, item.end_idx, item.user_data)
	}
}

job_parallel_for :: proc(
	count:     int,
	min_batch: int,
	fn:        Parallel_For_Proc,
	user_data: rawptr = nil,
	lane:      Job_Lane = .Frame,
) {
	if count <= 0 || fn == nil do return
	eff_min := max(min_batch, 1)
	if count <= eff_min {
		fn(0, count, user_data)
		return
	}
	if !intrinsics.atomic_load_explicit(&_jobs.initialized, .Acquire) {
		job_system_init()
	}
	if _jobs.num_workers <= 0 {
		fn(0, count, user_data)
		return
	}

	target_chunks := max((_jobs.num_workers + 1) * 4, 4)
	bsz := max((count + target_chunks - 1) / target_chunks, eff_min)
	num_chunks := (count + bsz - 1) / bsz
	if num_chunks <= 1 {
		fn(0, count, user_data)
		return
	}

	// Claim one of PAR_SLOTS lock-free dynamic parallel-for slots
	slot_k := -1
	for k in 0 ..< PAR_SLOTS {
		if intrinsics.atomic_load_explicit(&_jobs.par_slots[k].owner, .Relaxed) == 0 {
			if _, ok_cas := intrinsics.atomic_compare_exchange_strong_explicit(&_jobs.par_slots[k].owner, 0, 1, .Acq_Rel, .Acquire); ok_cas {
				slot_k = k
				break
			}
		}
	}

	caller_slot := _tls_worker_slot

	if slot_k >= 0 {
		ps := &_jobs.par_slots[slot_k]
		ps.fn = fn
		ps.user_data = user_data
		ps.ctx_ptr = context.user_ptr
		ps.count = i64(count)
		ps.batch = i64(bsz)
		ps.lane = lane
		intrinsics.atomic_store_explicit(&ps.cursor, 0, .Relaxed)
		intrinsics.atomic_add_explicit(&ps.gen, 1, .Seq_Cst)
		intrinsics.atomic_store_explicit(&ps.active, 1, .Seq_Cst)

		bit := u32(1) << u32(slot_k)
		if lane == .Frame {
			intrinsics.atomic_or_explicit(&_jobs.par_frame_mask, bit, .Seq_Cst)
		} else {
			intrinsics.atomic_and_explicit(&_jobs.par_frame_mask, ~bit, .Seq_Cst)
		}
		intrinsics.atomic_or_explicit(&_jobs.par_active_mask, bit, .Seq_Cst)

		_wake_workers(num_chunks - 1)

		for {
			s := intrinsics.atomic_add_explicit(&ps.cursor, i64(bsz), .Relaxed)
			if s < 0 || s >= i64(count) do break
			e := min(s + i64(bsz), i64(count))
			fn(int(s), int(e), user_data)
		}

		intrinsics.atomic_add_explicit(&_jobs.total_jobs_executed, 1, .Relaxed)
		if lane == .Background {
			intrinsics.atomic_add_explicit(&_jobs.bg_jobs_executed, 1, .Relaxed)
		}
		if caller_slot >= 0 && caller_slot <= MAX_WORKER_THREADS {
			intrinsics.atomic_add_explicit(&_jobs.slot_jobs[caller_slot], 1, .Relaxed)
		}

		// Dekker-safe teardown before releasing slot ownership
		intrinsics.atomic_and_explicit(&_jobs.par_active_mask, ~bit, .Seq_Cst)
		intrinsics.atomic_and_explicit(&_jobs.par_frame_mask, ~bit, .Seq_Cst)
		intrinsics.atomic_store_explicit(&ps.active, 0, .Seq_Cst)

		wait_spins := 0
		assist_gens: [PAR_SLOTS]u64
		for intrinsics.atomic_load_explicit(&ps.active_workers, .Seq_Cst) > 0 {
			if wait_spins < 256 {
				intrinsics.cpu_relax()
				wait_spins += 1
				continue
			}
			if _try_run_par_mask(caller_slot, &assist_gens, false, slot_k) do continue
			if _try_assist_one_job(lane == .Background) do continue
			thread.yield()
		}

		intrinsics.atomic_store_explicit(&ps.owner, 0, .Release)
		return
	}

	// Overflow fallback if > PAR_SLOTS concurrent `job_parallel_for` calls are active simultaneously
	intrinsics.atomic_add_explicit(&_jobs.par_slot_fallbacks, 1, .Relaxed)
	MAX_FB :: 64
	fb_batches := clamp(_jobs.num_workers + 1, 1, MAX_FB)
	fb_bsz := max((count + fb_batches - 1) / fb_batches, eff_min)
	fb_num := (count + fb_bsz - 1) / fb_bsz
	if fb_num <= 1 {
		fn(0, count, user_data)
		return
	}

	items: [MAX_FB]_Par_Fallback_Item
	fence: Job_Fence
	dispatched := fb_num - 1
	intrinsics.atomic_add_explicit(&fence.remaining, i32(dispatched), .Acq_Rel)
	for b in 0 ..< dispatched {
		s := b * fb_bsz
		e := min(s + fb_bsz, count)
		items[b] = _Par_Fallback_Item{
			fn        = fn,
			user_data = user_data,
			start_idx = s,
			end_idx   = e,
		}
		desc := Job_Desc{
			fn           = _par_fallback_thunk,
			user_data    = &items[b],
			fence        = &fence,
			ctx_user_ptr = context.user_ptr,
		}
		_enqueue_job_desc(desc, lane, pre_counted = true, wake = false)
	}
	_wake_workers(dispatched)

	last_s := (fb_num - 1) * fb_bsz
	fn(last_s, count, user_data)
	intrinsics.atomic_add_explicit(&_jobs.total_jobs_executed, 1, .Relaxed)
	if lane == .Background {
		intrinsics.atomic_add_explicit(&_jobs.bg_jobs_executed, 1, .Relaxed)
	}
	if caller_slot >= 0 && caller_slot <= MAX_WORKER_THREADS {
		intrinsics.atomic_add_explicit(&_jobs.slot_jobs[caller_slot], 1, .Relaxed)
	}

	job_wait(&fence, assist_bg = (lane == .Background))
}

// -----------------------------------------------------------------------------
// Main-Thread Commit Ring (Safe Lock-Free Worker -> Main ECS/GPU Handoff)
// -----------------------------------------------------------------------------

@(private = "file")
_pop_commit_job :: proc() -> (job: Job_Desc, ok: bool) {
	if j, qok := _mpmc_pop(&_jobs.commit_q); qok {
		return j, true
	}
	sync.mutex_lock(&_jobs.commit_overflow_mu)
	if len(_jobs.commit_overflow) > 0 {
		job = _jobs.commit_overflow[0]
		ordered_remove(&_jobs.commit_overflow, 0)
		ok = true
	}
	sync.mutex_unlock(&_jobs.commit_overflow_mu)
	return
}

job_commit_main :: proc(fn: Job_Proc, user_data: rawptr = nil) {
	if fn == nil do return
	desc := Job_Desc{
		fn           = fn,
		user_data    = user_data,
		fence        = nil,
		ctx_user_ptr = context.user_ptr,
	}
	intrinsics.atomic_add_explicit(&_jobs.commit_in_flight, 1, .Seq_Cst)
	if !intrinsics.atomic_load_explicit(&_jobs.initialized, .Seq_Cst) {
		intrinsics.atomic_sub_explicit(&_jobs.commit_in_flight, 1, .Release)
		_execute_job_desc(desc, 0, false)
		return
	}
	// Fast path: lock-free MPMC ring.
	if _mpmc_push(&_jobs.commit_q, desc) {
		intrinsics.atomic_sub_explicit(&_jobs.commit_in_flight, 1, .Release)
		return
	}
	intrinsics.atomic_sub_explicit(&_jobs.commit_in_flight, 1, .Release)
	// If main thread saturated the ring, run inline immediately.
	if u32(sync.current_thread_id()) == intrinsics.atomic_load_explicit(&_jobs.main_os_tid, .Acquire) {
		_execute_job_desc(desc, 0, false)
		return
	}
	// Spill into mutex-backed overflow queue instead of spinning forever or dropping `user_data`.
	sync.mutex_lock(&_jobs.commit_overflow_mu)
	if !intrinsics.atomic_load_explicit(&_jobs.initialized, .Acquire) {
		sync.mutex_unlock(&_jobs.commit_overflow_mu)
		_execute_job_desc(desc, 0, false)
		return
	}
	if _jobs.commit_overflow == nil {
		_jobs.commit_overflow = make([dynamic]Job_Desc, 0, 64, runtime.default_allocator())
	}
	append(&_jobs.commit_overflow, desc)
	sync.mutex_unlock(&_jobs.commit_overflow_mu)
}

job_drain_commits :: proc(max_ms: f64 = 2.0) -> int {
	if !intrinsics.atomic_load_explicit(&_jobs.initialized, .Acquire) do return 0
	// `job_drain_commits` is strictly main-thread; refresh `main_os_tid` in case a worker lazily triggered init.
	intrinsics.atomic_store_explicit(&_jobs.main_os_tid, u32(sync.current_thread_id()), .Release)
	t0 := time.tick_now()
	executed := 0
	for {
		job, ok := _pop_commit_job()
		if !ok do break

		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()

		prev_temp := context.temp_allocator
		assist_temp, assist_snap, used_assist_scratch := _begin_main_assist_scratch(0, prev_temp)
		context.temp_allocator = assist_temp

		prev_user := context.user_ptr
		context.user_ptr = job.ctx_user_ptr
		if job.fn != nil {
			job.fn(job.user_data)
		}
		context.user_ptr = prev_user

		context.temp_allocator = prev_temp
		_end_main_assist_scratch(assist_snap, used_assist_scratch)
		context.allocator = prev_alloc

		intrinsics.atomic_add_explicit(&_jobs.main_commits_executed, 1, .Relaxed)
		executed += 1

		if max_ms > 0.0 && time.duration_milliseconds(time.tick_since(t0)) >= max_ms {
			break
		}
	}
	return executed
}

job_flush_commits :: proc() -> int {
	return job_drain_commits(0.0)
}
