package engine

// =============================================================================
// SAFE SCRIPT-FACING ASYNC COMPUTE & RAW-BYTE FILE I/O (`hot_async.odin`)
// =============================================================================
// Exposes IronLane (`core/job_system.odin`) and background VFS file I/O
// (`async_io.odin`) safely to `@(hot_proc)` scripts and Blueprints via `hot.async_*`:
//   - `hot.async_for`: synchronous fork/join parallel range loop on POD slices
//   - `hot.async_dispatch`: fire-and-forget `.Background` worker task that emits
//     a main-thread `Hot_Gameplay_Event` on completion (epoch-guarded across Play/Stop)
//   - `hot.async_read_file` / `hot.async_poll_read` / `hot.async_free_read`:
//     non-blocking raw `[]u8` file reads for ANY file format (zero hardcoded types),
//     with automatic leak sweep on `ExitingPlayMode` & `Shutdown`
//   - `hot.async_write_file`: coalescing atomic background file write

import "base:intrinsics"
import "base:runtime"
import "core:os"
import "core:sync"
import "core"
import "crash_journal"
import hot "hot_api"
import "log"

@(private = "file")
_Hot_Async_For_Ctx :: struct {
	fn:      hot.Hot_Async_Range_Fn,
	ud:      rawptr,
	faulted: bool,
}

@(private = "file")
_Hot_Async_For_Call :: struct {
	fn:        hot.Hot_Async_Range_Fn,
	start_idx: i32,
	end_idx:   i32,
	ud:        rawptr,
}

@(private = "file")
_hot_async_for_sandbox_trampoline :: proc "c" (arg: rawptr) {
	call := cast(^_Hot_Async_For_Call)arg
	if call == nil || call.fn == nil do return
	call.fn(call.start_idx, call.end_idx, call.ud)
}

@(private = "file")
_hot_async_for_thunk :: proc(start_idx, end_idx: int, raw: rawptr) {
	c := cast(^_Hot_Async_For_Ctx)raw
	if c == nil || c.fn == nil do return
	if intrinsics.atomic_load_explicit(&c.faulted, .Acquire) do return
	prev_assert := context.assertion_failure_proc
	context.assertion_failure_proc = crash_journal.sandbox_assertion_failure_proc
	defer context.assertion_failure_proc = prev_assert
	call := _Hot_Async_For_Call{fn = c.fn, start_idx = i32(start_idx), end_idx = i32(end_idx), ud = c.ud}
	fault, ok := crash_journal.sandbox_exec(_hot_async_for_sandbox_trampoline, &call)
	if !ok {
		if !intrinsics.atomic_exchange_explicit(&c.faulted, true, .Acq_Rel) {
			log.errorf("[WolfGuard] Isolated fault in hot.async_for worker: %s", string(fault.reason[:fault.reason_len]))
		}
	}
}

@(private = "file")
_Hot_Async_Work_Task :: struct {
	fn:       hot.Hot_Async_Work_Fn,
	ud:       rawptr,
	owner:    Transform_Handle,
	done_tag: Gameplay_Tag,
	epoch:    u64,
}

@(private = "file")
_Hot_Async_Completion :: struct {
	owner:    Transform_Handle,
	done_tag: Gameplay_Tag,
	epoch:    u64,
}

@(private = "file")
_Hot_Async_State :: struct {
	mu:              sync.Mutex,
	initialized:     bool,
	exiting:         bool,
	play_epoch:      u64,
	next_read_id:    u64,
	in_flight_fence: core.Job_Fence,
	completed:       [dynamic]_Hot_Async_Completion,
	reads:           map[hot.Hot_Async_Read_Handle]^Async_Read_Result,
}

@(private = "file")
_ha: _Hot_Async_State

@(private = "file")
_ha_ensure_init_locked :: proc() {
	if _ha.initialized do return
	alloc := runtime.default_allocator()
	_ha.completed    = make([dynamic]_Hot_Async_Completion, 0, 16, alloc)
	_ha.reads        = make(map[hot.Hot_Async_Read_Handle]^Async_Read_Result, 16, alloc)
	_ha.next_read_id = 1
	_ha.initialized  = true
}

@(private = "file")
_Hot_Async_Work_Call :: struct {
	fn: hot.Hot_Async_Work_Fn,
	ud: rawptr,
}

@(private = "file")
_hot_async_work_sandbox_trampoline :: proc "c" (arg: rawptr) {
	call := cast(^_Hot_Async_Work_Call)arg
	if call == nil || call.fn == nil do return
	call.fn(call.ud)
}

@(private = "file")
_hot_async_work_worker :: proc(raw: rawptr) {
	task := cast(^_Hot_Async_Work_Task)raw
	if task == nil do return
	fn := task.fn
	ud := task.ud
	owner := task.owner
	done_tag := task.done_tag
	epoch := task.epoch
	free(task, runtime.default_allocator())

	worker_ok := true
	if fn != nil {
		prev_assert := context.assertion_failure_proc
		context.assertion_failure_proc = crash_journal.sandbox_assertion_failure_proc
		defer context.assertion_failure_proc = prev_assert
		call := _Hot_Async_Work_Call{fn = fn, ud = ud}
		fault, ok := crash_journal.sandbox_exec(_hot_async_work_sandbox_trampoline, &call)
		if !ok {
			worker_ok = false
			log.errorf("[WolfGuard] Isolated fault in hot.async_dispatch worker: %s", string(fault.reason[:fault.reason_len]))
		}
	}
	if worker_ok && done_tag != GAMEPLAY_TAG_NONE {
		sync.mutex_lock(&_ha.mu)
		if _ha.initialized && epoch == intrinsics.atomic_load_explicit(&_ha.play_epoch, .Acquire) {
			append(&_ha.completed, _Hot_Async_Completion{
				owner    = owner,
				done_tag = done_tag,
				epoch    = epoch,
			})
		}
		sync.mutex_unlock(&_ha.mu)
	}
}

// Synchronous fork/join parallel range execution over `[0, count)` on IronLane workers.
// Safe for any POD slice owned by the caller; never invoke main-thread ECS/GPU mutations inside `worker_proc`.
hot_async_for :: proc(count: i32, batch_size: i32, user_data: rawptr, worker_proc: hot.Hot_Async_Range_Fn) {
	if count <= 0 || worker_proc == nil do return
	ctx := _Hot_Async_For_Ctx{fn = worker_proc, ud = user_data}
	core.job_parallel_for(int(count), max(int(batch_size), 1), _hot_async_for_thunk, &ctx, lane = .Frame)
}

// Dispatches `worker_proc(user_data)` onto IronLane's throttled `.Background` lane.
// If `done_event_tag` is non-empty, queues a main-thread `Hot_Gameplay_Event` targeting `self`
// (`flags = 1`) once the worker finishes, delivered on the next `gameplay_event_pump`.
hot_async_dispatch :: proc(
	self:           Transform_Handle,
	user_data:      rawptr,
	worker_proc:    hot.Hot_Async_Work_Fn,
	done_event_tag: string = "",
) {
	if worker_proc == nil do return
	// Intern completion tag on the calling thread BEFORE worker execution so the tag registry stays main-thread-safe.
	done_tag := done_event_tag != "" ? gameplay_tag_make(done_event_tag) : GAMEPLAY_TAG_NONE

	sync.mutex_lock(&_ha.mu)
	if _ha.exiting {
		sync.mutex_unlock(&_ha.mu)
		return
	}
	_ha_ensure_init_locked()
	epoch := intrinsics.atomic_load_explicit(&_ha.play_epoch, .Acquire)

	task := new(_Hot_Async_Work_Task, runtime.default_allocator())
	task^ = _Hot_Async_Work_Task{
		fn       = worker_proc,
		ud       = user_data,
		owner    = self,
		done_tag = done_tag,
		epoch    = epoch,
	}
	// Pre-increment `in_flight_fence` while holding `_ha.mu` so `hot_async_exiting_play_mode`
	// cannot finish `job_wait` before the task is counted, then UNLOCK before dispatching so
	// inline fallback execution (when bg_q is saturated or stopping) never self-deadlocks `_ha.mu`!
	intrinsics.atomic_add_explicit(&_ha.in_flight_fence.remaining, 1, .Acq_Rel)
	sync.mutex_unlock(&_ha.mu)
	core.job_dispatch(_hot_async_work_worker, task, &_ha.in_flight_fence, lane = .Background, pre_counted = true)
}

// Drains completed `hot.async_dispatch` notifications into the main-thread gameplay event bus.
// Invoked automatically by `gameplay_event_pump` before swapping the double-buffered event bus.
hot_async_drain_events :: proc() {
	sync.mutex_lock(&_ha.mu)
	if !_ha.initialized || len(_ha.completed) == 0 {
		sync.mutex_unlock(&_ha.mu)
		return
	}
	cur_epoch := intrinsics.atomic_load_explicit(&_ha.play_epoch, .Acquire)
	items := make([]_Hot_Async_Completion, len(_ha.completed), context.temp_allocator)
	copy(items, _ha.completed[:])
	clear(&_ha.completed)
	sync.mutex_unlock(&_ha.mu)

	for item in items {
		if item.epoch != cur_epoch || item.done_tag == GAMEPLAY_TAG_NONE do continue
		gameplay_event_emit_tag(item.done_tag, {}, item.owner, {}, 1)
	}
}

// Waits for all in-flight `hot.async_dispatch` background jobs and drains their completion events.
hot_async_flush :: proc() {
	core.job_wait(&_ha.in_flight_fence, assist_bg = true)
	hot_async_drain_events()
}

// Starts a non-blocking VFS-aware raw-byte read for ANY file type (`hot.async_read_file`).
// Callers poll with `hot_async_poll_read` and release with `hot_async_free_read`.
hot_async_read_file :: proc(path: string) -> hot.Hot_Async_Read_Handle {
	if path == "" do return 0
	res := async_io_read_file(path, nil, nil, use_vfs = true)
	if res == nil do return 0

	sync.mutex_lock(&_ha.mu)
	_ha_ensure_init_locked()
	id := hot.Hot_Async_Read_Handle(_ha.next_read_id)
	_ha.next_read_id += 1
	if _ha.next_read_id == 0 do _ha.next_read_id = 1
	_ha.reads[id] = res
	sync.mutex_unlock(&_ha.mu)
	return id
}

// Polls an in-flight raw-byte file read handle. Returns `(bytes, done, ok)`.
// `bytes` remains valid until `hot_async_free_read(handle)` (or play mode exit).
hot_async_poll_read :: proc(handle: hot.Hot_Async_Read_Handle) -> (bytes: []u8, done: bool, ok: bool) {
	if handle == 0 do return nil, true, false
	sync.mutex_lock(&_ha.mu)
	defer sync.mutex_unlock(&_ha.mu)
	if !_ha.initialized {
		return nil, true, false
	}
	res, found := _ha.reads[handle]
	if !found || res == nil do return nil, true, false

	// Keep `_ha.mu` held across atomic `async_io_read_state` + `res.data` slice read
	// so concurrent `hot_async_free_read` / `ExitingPlayMode` cannot UAF `res` mid-poll.
	switch async_io_read_state(res) {
	case .Pending:
		return nil, false, false
	case .Ready:
		return res.data, true, true
	case .Failed:
		return nil, true, false
	}
	return nil, true, false
}

// Releases a raw-byte file read handle and its owned buffer (safe to call even if still pending).
hot_async_free_read :: proc(handle: hot.Hot_Async_Read_Handle) {
	if handle == 0 do return
	res: ^Async_Read_Result
	found: bool
	sync.mutex_lock(&_ha.mu)
	if _ha.initialized {
		res, found = _ha.reads[handle]
		if found {
			delete_key(&_ha.reads, handle)
		}
	}
	sync.mutex_unlock(&_ha.mu)
	if found && res != nil {
		async_io_read_free(res)
	}
}

// Enqueues a coalescing atomic background write for ANY raw byte payload.
// Strictly jailed inside the active project root (or CWD in standalone mode without an active project).
hot_async_write_file :: proc(path: string, data: []u8) -> bool {
	if path == "" || is_project_hub_startup() do return false
	if has_active_project() {
		if !path_is_writable_in_active_project(path) do return false
	} else {
		cwd, cerr := os.get_working_directory(context.temp_allocator)
		if cerr != nil || !path_is_writable_within_root(path, cwd, deny_engine_root = false, allow_leaf_symlink = false) {
			return false
		}
	}
	return async_io_write_file(path, data, ensure_dir = true, atomic = true)
}

@(phase={key=Phase.ExitingPlayMode})
hot_async_exiting_play_mode :: proc() {
	sync.mutex_lock(&_ha.mu)
	_ha.exiting = true
	intrinsics.atomic_add_explicit(&_ha.play_epoch, 1, .Seq_Cst)
	sync.mutex_unlock(&_ha.mu)

	core.job_wait(&_ha.in_flight_fence, assist_bg = true)

	leaked := make([dynamic]^Async_Read_Result, 0, 8, context.temp_allocator)
	sync.mutex_lock(&_ha.mu)
	if _ha.initialized {
		clear(&_ha.completed)
		for _, res in _ha.reads {
			if res != nil do append(&leaked, res)
		}
		clear(&_ha.reads)
	}
	_ha.exiting = false
	sync.mutex_unlock(&_ha.mu)

	for res in leaked {
		async_io_read_free(res)
	}
}

@(phase={key=Phase.Shutdown})
hot_async_shutdown :: proc() {
	hot_async_exiting_play_mode()
	sync.mutex_lock(&_ha.mu)
	if _ha.initialized {
		delete(_ha.completed)
		_ha.completed = nil
		delete(_ha.reads)
		_ha.reads = nil
		_ha.initialized = false
	}
	sync.mutex_unlock(&_ha.mu)
}
