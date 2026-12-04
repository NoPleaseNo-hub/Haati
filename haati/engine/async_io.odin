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
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

Async_IO_Stats :: struct {
	started:   bool,
	pending:   int,
	enqueued:  u64,
	coalesced: u64,
	completed: u64,
	failed:    u64,
}

@(private = "file")
_Async_Write_Op :: struct {
	path:       string,
	data:       []u8,
	ensure_dir: bool,
	atomic:     bool,
}

@(private = "file")
_Async_IO_State :: struct {
	mu:        sync.Mutex,
	cv:        sync.Cond,
	flush_cv:  sync.Cond,
	started:   bool,
	stop:      bool,
	writing:   bool,
	worker:    ^thread.Thread,
	queue:     [dynamic]_Async_Write_Op,
	enqueued:  u64,
	coalesced: u64,
	completed: u64,
	failed:    u64,
}

@(private = "file") _aio: _Async_IO_State
@(private = "file") _aio_tmp_seq: u64

async_io_init :: proc() {
	sync.mutex_lock(&_aio.mu)
	if _aio.started {
		sync.mutex_unlock(&_aio.mu)
		return
	}
	_aio.queue = make([dynamic]_Async_Write_Op, runtime.default_allocator())
	_aio.stop = false
	_aio.writing = false
	{
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		_aio.worker = thread.create(_async_io_worker)
		context.allocator = prev_alloc
	}
	if _aio.worker != nil {
		_aio.started = true
		sync.mutex_unlock(&_aio.mu)
		thread.start(_aio.worker)
		return
	}
	delete(_aio.queue)
	_aio.queue = nil
	sync.mutex_unlock(&_aio.mu)
}

async_io_shutdown :: proc() {
	sync.mutex_lock(&_aio.mu)
	if !_aio.started {
		sync.mutex_unlock(&_aio.mu)
		return
	}
	_aio.stop = true
	w := _aio.worker
	sync.cond_broadcast(&_aio.cv)
	sync.mutex_unlock(&_aio.mu)

	if w != nil {
		thread.join(w)
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		thread.destroy(w)
		context.allocator = prev_alloc
	}

	sync.mutex_lock(&_aio.mu)
	for op in _aio.queue {
		if op.data != nil do delete(op.data, runtime.default_allocator())
		if op.path != "" do delete(op.path, runtime.default_allocator())
	}
	delete(_aio.queue)
	_aio.queue = nil
	_aio.worker = nil
	_aio.started = false
	_aio.stop = false
	_aio.writing = false
	sync.cond_broadcast(&_aio.flush_cv)
	sync.mutex_unlock(&_aio.mu)
}

async_io_write_file :: proc(path: string, data: []u8, ensure_dir := true, atomic := true) -> bool {
	if path == "" do return false

	alloc := runtime.default_allocator()

	sync.mutex_lock(&_aio.mu)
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

	buf := make([]u8, len(data), alloc)
	if len(data) > 0 {
		copy(buf, data)
	}

	for i in 0 ..< len(_aio.queue) {
		if _aio.queue[i].path == path {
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
		delete(buf, alloc)
		sync.mutex_unlock(&_aio.mu)
		return false
	}
	append(&_aio.queue, _Async_Write_Op{
		path       = path_copy,
		data       = buf,
		ensure_dir = ensure_dir,
		atomic     = atomic,
	})
	_aio.enqueued += 1
	sync.cond_signal(&_aio.cv)
	sync.mutex_unlock(&_aio.mu)
	return true
}

async_io_stats :: proc() -> Async_IO_Stats {
	sync.mutex_lock(&_aio.mu)
	defer sync.mutex_unlock(&_aio.mu)
	return Async_IO_Stats{
		started   = _aio.started,
		pending   = len(_aio.queue) + (1 if _aio.writing else 0),
		enqueued  = _aio.enqueued,
		coalesced = _aio.coalesced,
		completed = _aio.completed,
		failed    = _aio.failed,
	}
}

async_io_flush :: proc(timeout := 5 * time.Second) -> bool {
	start := time.now()
	sync.mutex_lock(&_aio.mu)
	defer sync.mutex_unlock(&_aio.mu)

	for _aio.started && (len(_aio.queue) > 0 || _aio.writing) {
		elapsed := time.since(start)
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
		sync.mutex_unlock(&_aio.mu)

		ok := _async_io_perform_write(op.path, op.data, op.ensure_dir, op.atomic)
		if op.data != nil do delete(op.data, runtime.default_allocator())
		if op.path != "" do delete(op.path, runtime.default_allocator())
		free_all(context.temp_allocator)

		sync.mutex_lock(&_aio.mu)
		_aio.writing = false
		if ok {
			_aio.completed += 1
		} else {
			_aio.failed += 1
		}
		if len(_aio.queue) == 0 {
			sync.cond_broadcast(&_aio.flush_cv)
		}
		sync.mutex_unlock(&_aio.mu)
	}
}

@(private = "file")
_async_io_perform_write :: proc(path: string, data: []u8, ensure_dir: bool, atomic: bool) -> bool {
	if path == "" do return false
	if ensure_dir {
		dir: string
		{
			context.allocator = context.temp_allocator
			dir = filepath.dir(path)
		}
		if dir != "" && dir != "." {
			_ = os.make_directory_all(dir)
		}
	}

	if !atomic {
		return os.write_entire_file(path, data) == nil
	}

	seq := intrinsics.atomic_add_explicit(&_aio_tmp_seq, 1, .Relaxed)
	tmp_path := fmt.tprintf("%s.%d.aio_tmp", path, seq)
	if werr := os.write_entire_file(tmp_path, data); werr != nil {
		_ = os.remove(tmp_path)
		return os.write_entire_file(path, data) == nil
	}

	for attempt in 0 ..< 3 {
		if rerr := os.rename(tmp_path, path); rerr == nil {
			return true
		}
		if attempt < 2 {
			time.sleep(2 * time.Millisecond)
		}
	}
	_ = os.remove(tmp_path)
	return os.write_entire_file(path, data) == nil
}
