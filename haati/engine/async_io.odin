package engine

// Coalescing background file writer for small frequent editor/runtime persistence
// (editor_settings.json, ProjectSettings/*.json, UserSettings/*.json,
// launcher.json, thumbnail disk cache blobs).
//
// Design:
//   - Callers hand a byte slice on the main thread; `async_io_write_file` copies
//     it into an owned `runtime.default_allocator()` buffer and pushes or
//     coalesces by exact path in an in-memory FIFO queue (~microseconds).
//   - A single dedicated sleeping worker thread drains the queue in order using
//     atomic temp-file write + `os.rename` replacement (`0%` CPU while idle).
//   - Repeated writes to the same path while queued collapse into one write with
//     the latest payload, eliminating disk thrash during continuous UI drags.
//   - When the worker has not been started (e.g. headless unit tests or CLI tools)
//     or is shutting down, writes execute synchronously as a safe fallback.

import "base:intrinsics"
import "base:runtime"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

Async_IO_Stats :: struct {
	started:         bool,
	pending:         int,
	enqueued:        u64,
	coalesced:       u64,
	completed:       u64,
	failed:          u64,
	reads_pending:   int,
	reads_enqueued:  u64,
	reads_completed: u64,
	reads_failed:    u64,
}

Async_Read_Callback :: #type proc(path: string, data: []u8, err: os.Error, user_data: rawptr)

Async_Read_State :: enum u32 {
	Pending,
	Ready,
	Failed,
}

Async_Read_Result :: struct {
	state:    u32,      // atomic Async_Read_State
	refs:     i32,      // atomic 2-party refcount (caller + worker) preventing timeout UAF
	cb_state: u32,      // atomic: 0=idle, 1=callback running, 2=abandoned, 3=done
	data:     []u8,     // owned by runtime.default_allocator(); freed when refs hits 0
	err:      os.Error,
}

@(private = "file")
_Async_Write_Op :: struct {
	path:       string,
	norm_key:   string,
	data:       []u8,
	ensure_dir: bool,
	atomic:     bool,
}

@(private = "file")
_Async_Read_Op :: struct {
	path:      string,
	norm_key:  string,
	use_vfs:   bool,
	result:    ^Async_Read_Result,
	callback:  Async_Read_Callback,
	user_data: rawptr,
}

@(private = "file")
_Async_IO_State :: struct {
	mu:              sync.Mutex,
	cv:              sync.Cond,
	flush_cv:          sync.Cond,
	read_cv:           sync.Cond,
	read_done_cv:      sync.Cond,
	shutdown_cv:       sync.Cond,
	started:           bool,
	shutting_down:     bool,
	stop:              bool,
	writing:           bool,
	reading:           bool,
	active_write_key:  string,
	active_write_data: []u8,
	worker:            ^thread.Thread,
	read_worker:       ^thread.Thread,
	queue:             [dynamic]_Async_Write_Op,
	read_queue:        [dynamic]_Async_Read_Op,
	enqueued:          u64,
	coalesced:         u64,
	completed:         u64,
	failed:            u64,
	reads_enqueued:    u64,
	reads_completed:   u64,
	reads_failed:      u64,
}

@(private = "file") _aio: _Async_IO_State

@(private = "file")
_async_io_read_release :: proc(res: ^Async_Read_Result) {
	if res == nil do return
	if intrinsics.atomic_sub_explicit(&res.refs, 1, .Acq_Rel) == 1 {
		alloc := runtime.default_allocator()
		if res.data != nil {
			delete(res.data, alloc)
			res.data = nil
		}
		free(res, alloc)
	}
}

@(private = "file")
_async_io_norm_key :: proc(path: string, alloc := context.temp_allocator) -> string {
	norm, was_alloc := strings.replace_all(path, "\\", "/", alloc)
	trimmed := strings.trim_right(norm, "/")
	when ODIN_OS == .Windows {
		lo := strings.to_lower(trimmed, alloc)
		if was_alloc {
			delete(norm, alloc)
		}
		return lo
	} else {
		if !was_alloc || len(trimmed) != len(norm) {
			res := strings.clone(trimmed, alloc)
			if was_alloc {
				delete(norm, alloc)
			}
			return res
		}
		return norm
	}
}

async_io_init :: proc() {
	sync.mutex_lock(&_aio.mu)
	for _aio.shutting_down {
		sync.cond_wait(&_aio.shutdown_cv, &_aio.mu)
	}
	if _aio.started {
		sync.mutex_unlock(&_aio.mu)
		return
	}
	def_alloc := runtime.default_allocator()
	_aio.queue = make([dynamic]_Async_Write_Op, def_alloc)
	_aio.read_queue = make([dynamic]_Async_Read_Op, def_alloc)
	_aio.stop = false
	_aio.writing = false
	_aio.reading = false
	{
		prev_alloc := context.allocator
		context.allocator = def_alloc
		_aio.worker = thread.create(_async_io_worker)
		_aio.read_worker = thread.create(_async_io_read_worker)
		context.allocator = prev_alloc
	}
	if _aio.worker != nil && _aio.read_worker != nil {
		_aio.started = true
		// Start both workers BEFORE unlocking `_aio.mu` so a concurrent `async_io_shutdown`
		// cannot nil/destroy `_aio.worker`/`_aio.read_worker` ahead of `thread.start`
		// (both workers lock `_aio.mu` at loop entry, so starting under lock cannot deadlock).
		thread.start(_aio.worker)
		thread.start(_aio.read_worker)
		sync.mutex_unlock(&_aio.mu)
		return
	}
	if _aio.worker != nil {
		prev_alloc := context.allocator
		context.allocator = def_alloc
		thread.destroy(_aio.worker)
		context.allocator = prev_alloc
		_aio.worker = nil
	}
	if _aio.read_worker != nil {
		prev_alloc := context.allocator
		context.allocator = def_alloc
		thread.destroy(_aio.read_worker)
		context.allocator = prev_alloc
		_aio.read_worker = nil
	}
	delete(_aio.queue)
	delete(_aio.read_queue)
	_aio.queue = nil
	_aio.read_queue = nil
	sync.mutex_unlock(&_aio.mu)
}

async_io_shutdown :: proc() {
	sync.mutex_lock(&_aio.mu)
	for _aio.shutting_down {
		sync.cond_wait(&_aio.shutdown_cv, &_aio.mu)
	}
	if !_aio.started {
		sync.mutex_unlock(&_aio.mu)
		return
	}
	// Atomically detach workers and mark shutting_down so concurrent shutdown callers
	// never double-join threads and fallback writes wait until queued writes finish.
	_aio.started = false
	_aio.stop = true
	_aio.shutting_down = true
	w := _aio.worker
	rw := _aio.read_worker
	_aio.worker = nil
	_aio.read_worker = nil
	sync.cond_broadcast(&_aio.cv)
	sync.cond_broadcast(&_aio.read_cv)
	sync.mutex_unlock(&_aio.mu)

	def_alloc := runtime.default_allocator()
	if w != nil {
		thread.join(w)
		prev_alloc := context.allocator
		context.allocator = def_alloc
		thread.destroy(w)
		context.allocator = prev_alloc
	}
	if rw != nil {
		thread.join(rw)
		prev_alloc := context.allocator
		context.allocator = def_alloc
		thread.destroy(rw)
		context.allocator = prev_alloc
	}

	sync.mutex_lock(&_aio.mu)
	for op in _aio.queue {
		if op.data != nil do delete(op.data, def_alloc)
		if op.path != "" do delete(op.path, def_alloc)
		if op.norm_key != "" do delete(op.norm_key, def_alloc)
	}
	for rop in _aio.read_queue {
		if rop.path != "" do delete(rop.path, def_alloc)
		if rop.norm_key != "" do delete(rop.norm_key, def_alloc)
		if rop.result != nil {
			rop.result.err = .Closed
			intrinsics.atomic_store_explicit(&rop.result.state, u32(Async_Read_State.Failed), .Release)
			_async_io_read_release(rop.result)
		}
	}
	delete(_aio.queue)
	delete(_aio.read_queue)
	_aio.queue = nil
	_aio.read_queue = nil
	_aio.stop = false
	_aio.writing = false
	_aio.reading = false
	_aio.active_write_key = ""
	_aio.active_write_data = nil
	_aio.shutting_down = false
	sync.cond_broadcast(&_aio.flush_cv)
	sync.cond_broadcast(&_aio.read_done_cv)
	sync.cond_broadcast(&_aio.shutdown_cv)
	sync.mutex_unlock(&_aio.mu)
}

async_io_write_file :: proc(path: string, data: []u8, ensure_dir := true, atomic := true) -> bool {
	if path == "" do return false

	alloc := runtime.default_allocator()

	sync.mutex_lock(&_aio.mu)
	for _aio.shutting_down {
		sync.cond_wait(&_aio.shutdown_cv, &_aio.mu)
	}
	if !_aio.started || _aio.stop {
		sync.mutex_unlock(&_aio.mu)
		ok := _async_io_perform_write(path, data, ensure_dir, atomic)
		sync.mutex_lock(&_aio.mu)
		_aio.enqueued += 1
		if ok {
			_aio.completed += 1
		} else {
			_aio.failed += 1
		}
		sync.mutex_unlock(&_aio.mu)
		return ok
	}

	norm_key := _async_io_norm_key(path, alloc)
	buf := make([]u8, len(data), alloc)
	if len(data) > 0 {
		copy(buf, data)
	}

	for i in 0 ..< len(_aio.queue) {
		if _aio.queue[i].norm_key == norm_key {
			delete(norm_key, alloc)
			if _aio.queue[i].data != nil {
				delete(_aio.queue[i].data, alloc)
			}
			_aio.queue[i].data = buf
			_aio.queue[i].ensure_dir = _aio.queue[i].ensure_dir || ensure_dir
			_aio.queue[i].atomic = atomic
			_aio.enqueued += 1
			_aio.coalesced += 1
			sync.cond_signal(&_aio.cv)
			sync.mutex_unlock(&_aio.mu)
			return true
		}
	}

	path_copy, cerr := strings.clone(path, alloc)
	if cerr != nil {
		delete(norm_key, alloc)
		delete(buf, alloc)
		sync.mutex_unlock(&_aio.mu)
		return false
	}
	append(&_aio.queue, _Async_Write_Op{
		path       = path_copy,
		norm_key   = norm_key,
		data       = buf,
		ensure_dir = ensure_dir,
		atomic     = atomic,
	})
	_aio.enqueued += 1
	sync.cond_signal(&_aio.cv)
	sync.mutex_unlock(&_aio.mu)
	return true
}

// Non-blocking VFS-aware background file read. Returns a heap-owned handle
// (freed via `async_io_read_free`) whose atomic `state` transitions from
// `.Pending` to `.Ready` or `.Failed`. Guarantees read-your-own-writes
// consistency against pending entries in the coalescing write queue.
async_io_read_file :: proc(
	path: string,
	callback: Async_Read_Callback = nil,
	user_data: rawptr = nil,
	use_vfs := true,
) -> ^Async_Read_Result {
	alloc := runtime.default_allocator()
	res := new(Async_Read_Result, alloc)
	res.refs = 1
	if path == "" {
		res.err = .Invalid_Path
		intrinsics.atomic_store_explicit(&res.state, u32(Async_Read_State.Failed), .Release)
		if callback != nil do callback(path, nil, .Invalid_Path, user_data)
		return res
	}

	norm_key := _async_io_norm_key(path, alloc)

	sync.mutex_lock(&_aio.mu)
	for _aio.shutting_down {
		sync.cond_wait(&_aio.shutdown_cv, &_aio.mu)
	}
	// Read-your-own-writes: if a newer write for this normalized path is still
	// queued in RAM or currently in-flight on the write worker, serve an owned
	// copy immediately without racing the disk rename.
	for i := len(_aio.queue) - 1; i >= 0; i -= 1 {
		if _aio.queue[i].norm_key == norm_key {
			buf := make([]u8, len(_aio.queue[i].data), alloc)
			if len(buf) > 0 do copy(buf, _aio.queue[i].data)
			_aio.reads_enqueued += 1
			_aio.reads_completed += 1
			sync.mutex_unlock(&_aio.mu)
			delete(norm_key, alloc)
			res.data = buf
			res.err = nil
			intrinsics.atomic_store_explicit(&res.state, u32(Async_Read_State.Ready), .Release)
			if callback != nil do callback(path, res.data, nil, user_data)
			return res
		}
	}
	if _aio.writing && _aio.active_write_key == norm_key {
		buf := make([]u8, len(_aio.active_write_data), alloc)
		if len(buf) > 0 do copy(buf, _aio.active_write_data)
		_aio.reads_enqueued += 1
		_aio.reads_completed += 1
		sync.mutex_unlock(&_aio.mu)
		delete(norm_key, alloc)
		res.data = buf
		res.err = nil
		intrinsics.atomic_store_explicit(&res.state, u32(Async_Read_State.Ready), .Release)
		if callback != nil do callback(path, res.data, nil, user_data)
		return res
	}

	if !_aio.started || _aio.stop {
		sync.mutex_unlock(&_aio.mu)
		delete(norm_key, alloc)
		data: []u8
		rerr: os.Error
		if use_vfs {
			data, rerr = vfs_read_entire_file(path, alloc)
		} else {
			data, rerr = os.read_entire_file(path, alloc)
		}
		res.data = data
		res.err = rerr
		st := Async_Read_State.Ready if rerr == nil else Async_Read_State.Failed
		intrinsics.atomic_store_explicit(&res.state, u32(st), .Release)
		sync.mutex_lock(&_aio.mu)
		_aio.reads_enqueued += 1
		if rerr == nil {
			_aio.reads_completed += 1
		} else {
			_aio.reads_failed += 1
		}
		sync.mutex_unlock(&_aio.mu)
		if callback != nil do callback(path, res.data, rerr, user_data)
		return res
	}

	path_copy, cerr := strings.clone(path, alloc)
	if cerr != nil {
		sync.mutex_unlock(&_aio.mu)
		delete(norm_key, alloc)
		res.err = .Out_Of_Memory
		intrinsics.atomic_store_explicit(&res.state, u32(Async_Read_State.Failed), .Release)
		if callback != nil do callback(path, nil, .Out_Of_Memory, user_data)
		return res
	}
	// Worker shares ownership of `res` (refcount = 2) so slow reads that outlive
	// `async_io_read_free`'s wait timeout never UAF `res`.
	intrinsics.atomic_store_explicit(&res.refs, 2, .Release)
	append(&_aio.read_queue, _Async_Read_Op{
		path      = path_copy,
		norm_key  = norm_key,
		use_vfs   = use_vfs,
		result    = res,
		callback  = callback,
		user_data = user_data,
	})
	_aio.reads_enqueued += 1
	sync.cond_signal(&_aio.read_cv)
	sync.mutex_unlock(&_aio.mu)
	return res
}

async_io_read_state :: proc(res: ^Async_Read_Result) -> Async_Read_State {
	if res == nil do return .Failed
	return Async_Read_State(intrinsics.atomic_load_explicit(&res.state, .Acquire))
}

async_io_read_wait :: proc(res: ^Async_Read_Result, timeout := 5 * time.Second) -> bool {
	if res == nil do return false
	if async_io_read_state(res) != .Pending do return true
	start := time.tick_now()
	sync.mutex_lock(&_aio.mu)
	defer sync.mutex_unlock(&_aio.mu)
	for async_io_read_state(res) == .Pending {
		elapsed := time.tick_since(start)
		if elapsed >= timeout do return false
		rem := timeout - elapsed
		if rem > 50 * time.Millisecond do rem = 50 * time.Millisecond
		_ = sync.cond_wait_with_timeout(&_aio.read_done_cv, &_aio.mu, rem)
	}
	return true
}

async_io_read_free :: proc(res: ^Async_Read_Result) {
	if res == nil do return
	_ = async_io_read_wait(res, 5 * time.Second)
	prev, exchanged := intrinsics.atomic_compare_exchange_strong_explicit(&res.cb_state, 0, 2, .Acq_Rel, .Acquire)
	if !exchanged && prev == 1 {
		// Callback is actively executing on the read worker — wait until it returns so user_data never UAFs.
		for intrinsics.atomic_load_explicit(&res.cb_state, .Acquire) == 1 {
			time.sleep(100 * time.Microsecond)
		}
	}
	_async_io_read_release(res)
}

async_io_stats :: proc() -> Async_IO_Stats {
	sync.mutex_lock(&_aio.mu)
	defer sync.mutex_unlock(&_aio.mu)
	return Async_IO_Stats{
		started         = _aio.started,
		pending         = len(_aio.queue) + (1 if _aio.writing else 0),
		enqueued        = _aio.enqueued,
		coalesced       = _aio.coalesced,
		completed       = _aio.completed,
		failed          = _aio.failed,
		reads_pending   = len(_aio.read_queue) + (1 if _aio.reading else 0),
		reads_enqueued  = _aio.reads_enqueued,
		reads_completed = _aio.reads_completed,
		reads_failed    = _aio.reads_failed,
	}
}

async_io_flush :: proc(timeout := 5 * time.Second) -> bool {
	start := time.tick_now()
	sync.mutex_lock(&_aio.mu)
	defer sync.mutex_unlock(&_aio.mu)

	for _aio.shutting_down {
		elapsed := time.tick_since(start)
		if elapsed >= timeout {
			return false
		}
		rem := timeout - elapsed
		if rem > 50 * time.Millisecond {
			rem = 50 * time.Millisecond
		}
		_ = sync.cond_wait_with_timeout(&_aio.shutdown_cv, &_aio.mu, rem)
	}
	for _aio.started && (len(_aio.queue) > 0 || _aio.writing) {
		elapsed := time.tick_since(start)
		if elapsed >= timeout {
			return false
		}
		rem := timeout - elapsed
		if rem > 50 * time.Millisecond {
			rem = 50 * time.Millisecond
		}
		_ = sync.cond_wait_with_timeout(&_aio.flush_cv, &_aio.mu, rem)
	}
	return true
}

@(private = "file")
_async_io_worker :: proc(t: ^thread.Thread) {
	context = runtime.default_context()
	_ = t
	def_alloc := runtime.default_allocator()

	for {
		sync.mutex_lock(&_aio.mu)
		for len(_aio.queue) == 0 && !_aio.stop {
			sync.cond_wait(&_aio.cv, &_aio.mu)
		}
		if len(_aio.queue) == 0 && _aio.stop {
			sync.mutex_unlock(&_aio.mu)
			break
		}

		op := _aio.queue[0]
		ordered_remove(&_aio.queue, 0)
		_aio.writing = true
		_aio.active_write_key = op.norm_key
		_aio.active_write_data = op.data
		sync.mutex_unlock(&_aio.mu)

		ok := _async_io_perform_write(op.path, op.data, op.ensure_dir, op.atomic)

		sync.mutex_lock(&_aio.mu)
		_aio.writing = false
		_aio.active_write_key = ""
		_aio.active_write_data = nil
		if ok {
			_aio.completed += 1
		} else {
			_aio.failed += 1
		}
		if len(_aio.queue) == 0 {
			sync.cond_broadcast(&_aio.flush_cv)
		}
		sync.mutex_unlock(&_aio.mu)

		if op.data != nil do delete(op.data, def_alloc)
		if op.path != "" do delete(op.path, def_alloc)
		if op.norm_key != "" do delete(op.norm_key, def_alloc)
		free_all(context.temp_allocator)
	}
}

@(private = "file")
_async_io_read_worker :: proc(t: ^thread.Thread) {
	context = runtime.default_context()
	_ = t
	def_alloc := runtime.default_allocator()

	for {
		sync.mutex_lock(&_aio.mu)
		for len(_aio.read_queue) == 0 && !_aio.stop {
			sync.cond_wait(&_aio.read_cv, &_aio.mu)
		}
		if len(_aio.read_queue) == 0 && _aio.stop {
			sync.mutex_unlock(&_aio.mu)
			break
		}

		op := _aio.read_queue[0]
		ordered_remove(&_aio.read_queue, 0)
		_aio.reading = true
		sync.mutex_unlock(&_aio.mu)

		data: []u8
		rerr: os.Error
		if op.use_vfs {
			data, rerr = vfs_read_entire_file(op.path, def_alloc)
		} else {
			data, rerr = os.read_entire_file(op.path, def_alloc)
		}
		if op.result != nil {
			op.result.data = data
			op.result.err = rerr
		}
		// Run callback BEFORE publishing terminal state so callers waiting via
		// async_io_read_wait/async_io_read_free never UAF `res` or `user_data`.
		// Atomically claim callback execution (0 -> 1) so `async_io_read_free` either
		// cancels it (0 -> 2) before it runs or waits for completion (1 -> 3).
		if op.callback != nil {
			run_cb := true
			if op.result != nil {
				_, ok_claim := intrinsics.atomic_compare_exchange_strong_explicit(&op.result.cb_state, 0, 1, .Acq_Rel, .Acquire)
				run_cb = ok_claim
			}
			if run_cb {
				op.callback(op.path, data, rerr, op.user_data)
				if op.result != nil {
					intrinsics.atomic_store_explicit(&op.result.cb_state, 3, .Release)
				}
			}
		}
		if op.result != nil {
			st := Async_Read_State.Ready if rerr == nil else Async_Read_State.Failed
			intrinsics.atomic_store_explicit(&op.result.state, u32(st), .Release)
		} else if data != nil {
			delete(data, def_alloc)
		}
		if op.path != "" do delete(op.path, def_alloc)
		if op.norm_key != "" do delete(op.norm_key, def_alloc)
		free_all(context.temp_allocator)

		sync.mutex_lock(&_aio.mu)
		_aio.reading = false
		if rerr == nil {
			_aio.reads_completed += 1
		} else {
			_aio.reads_failed += 1
		}
		sync.cond_broadcast(&_aio.read_done_cv)
		sync.mutex_unlock(&_aio.mu)

		if op.result != nil {
			_async_io_read_release(op.result)
		}
	}
}

@(private = "file")
_async_io_perform_write :: proc(path: string, data: []u8, ensure_dir: bool, atomic: bool) -> bool {
	if path == "" do return false
	if ensure_dir {
		dir := filepath.dir(path)
		if dir != "" && dir != "." {
			_ = os.make_directory_all(dir)
		}
	}
	if atomic {
		// Reuse the canonical PID+seq-scoped atomic writer (`savegame.odin`: `os.sync` + retry rename).
		return os_write_file_atomic(path, data, context.temp_allocator)
	}
	return os.write_entire_file(path, data) == nil
}
