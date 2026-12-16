package editor

// Editor selection state (Unity model): an ORDERED set plus an implicit
// ACTIVE item — the most recently selected one (last element), which is what
// the inspector shows and single-target actions (rename, gizmo) use.
//
// ONE selection for the whole editor, held in two sets because scene objects
// (Transform_Handles) and project files (paths) are addressed differently.
// Selecting in one set deselects the other (_sel_take_scene,
// _sel_take_project), so the Edit menu always has one thing to act on and
// the history always names one thing. Clearing one set leaves the other.
//
// The two inspectors keep what they last showed when the selection moves to
// the other set. The Project Inspector does that on its own (it loads a file
// and holds it). The Inspector reads sel_scene_inspected, which falls back to
// the objects the project selection took over (_sel_scene_last).
//
// Project selection keeps projectViewData.selectedFile as the ACTIVE path
// (all pre-multiselect code reads it); the set here follows it.
//
// All of it is editor-wide state that outlives the call that changes it, so
// its containers and cloned paths explicitly own `runtime.default_allocator()`
// via `_sel_ensure_init()` instead of mutating `context.allocator`.

import "base:runtime"
import "core:strings"
import engine "../engine"

@(private = "file")
_sel_alloc :: #force_inline proc() -> runtime.Allocator {
	return runtime.default_allocator()
}

@(private = "file")
_sel_ensure_init :: proc() {
	alloc := _sel_alloc()
	if _sel_scene == nil      do _sel_scene      = make([dynamic]engine.Transform_Handle, 0, 16, alloc)
	if _sel_scene_last == nil do _sel_scene_last = make([dynamic]engine.Transform_Handle, 0, 16, alloc)
	if _sel_proj == nil       do _sel_proj       = make([dynamic]Proj_Sel, 0, 16, alloc)
}

// --- Scene selection ---------------------------------------------------------

@(private)
_sel_scene: [dynamic]engine.Transform_Handle // click order; last = active

@(private)
_sel_revision: u64 = 1

sel_revision :: proc() -> u64 {
	return _sel_revision
}

// The scene selection as it was when the project selection took over: what
// the Inspector keeps showing. Empty while the scene set is live.
@(private)
_sel_scene_last: [dynamic]engine.Transform_Handle

// An explicit clear (Escape, a click on empty space, a delete) empties the
// Inspector too.
sel_scene_clear :: proc() {
	if len(_sel_scene) > 0 || len(_sel_scene_last) > 0 do _sel_revision += 1
	clear(&_sel_scene)
	clear(&_sel_scene_last)
}

// Selecting a scene object deselects every project item.
@(private = "file")
_sel_take_scene :: proc() {
	clear(&_sel_scene_last)
	if len(_sel_proj) > 0 || projectViewData.selectedFile != "" {
		sel_proj_clear()
		_project_set_active("")
	}
}

// Selecting a project item deselects every scene object, which the Inspector
// keeps showing.
@(private = "file")
_sel_take_project :: proc() {
	if len(_sel_scene) == 0 do return
	_sel_ensure_init()
	clear(&_sel_scene_last)
	append(&_sel_scene_last, .._sel_scene[:])
	clear(&_sel_scene)
}

// True when the selection lives in the project set: what the Edit menu acts on.
sel_in_project :: proc() -> bool {
	return len(_sel_scene) == 0 && len(_sel_proj) > 0
}

// The objects the Inspector shows: the scene selection, or, while the
// project holds the selection, the objects it took over.
sel_scene_inspected :: proc() -> []engine.Transform_Handle {
	if len(_sel_scene) > 0 do return _sel_scene[:]
	return _sel_scene_last[:]
}

sel_scene_inspected_active :: proc() -> engine.Transform_Handle {
	w := engine.ctx_world()
	if w == nil do return _HANDLE_NONE
	items := sel_scene_inspected()
	for i := len(items) - 1; i >= 0; i -= 1 {
		if engine.pool_valid(&w.transforms, engine.Handle(items[i])) do return items[i]
	}
	return _HANDLE_NONE
}

// Undo restore sets both sets and the Inspector's kept objects exactly as
// recorded (undo.Selection_State), with no cross-set deselect.
@(private)
_sel_restore_begin :: proc() {
	_sel_revision += 1
	clear(&_sel_scene_last)
	clear(&_sel_scene)
	sel_proj_clear()
}

@(private)
_sel_restore_kept :: proc(tH: engine.Transform_Handle) {
	if tH == _HANDLE_NONE do return
	_sel_ensure_init()
	for h in _sel_scene_last do if h == tH do return
	append(&_sel_scene_last, tH)
	_sel_revision += 1
}

@(private)
_sel_restore_scene :: proc(tH: engine.Transform_Handle) {
	if tH == _HANDLE_NONE || sel_scene_is(tH) do return
	_sel_ensure_init()
	append(&_sel_scene, tH)
	_sel_revision += 1
}

@(private)
_sel_restore_proj :: proc(path: string, sub_id: engine.Local_ID) {
	if path == "" do return
	_sel_ensure_init()
	append(&_sel_proj, Proj_Sel{path = strings.clone(path, _sel_alloc()), sub_id = sub_id})
	_sel_revision += 1
}

sel_scene_is :: proc(tH: engine.Transform_Handle) -> bool {
	for h in _sel_scene {
		if h == tH do return true
	}
	return false
}

sel_scene_only :: proc(tH: engine.Transform_Handle) {
	clear(&_sel_scene)
	_sel_revision += 1
	if tH == _HANDLE_NONE {
		clear(&_sel_scene_last)
		return
	}
	_sel_ensure_init()
	_sel_take_scene()
	append(&_sel_scene, tH)
}

sel_scene_set :: proc(handles: []engine.Transform_Handle) {
	clear(&_sel_scene)
	_sel_revision += 1
	if len(handles) == 0 {
		clear(&_sel_scene_last)
		return
	}
	_sel_ensure_init()
	_sel_take_scene()
	for h in handles {
		if h != _HANDLE_NONE && !sel_scene_is(h) {
			append(&_sel_scene, h)
		}
	}
}

// Add if absent, MOVE to the end (= make active) if present.
sel_scene_add :: proc(tH: engine.Transform_Handle) {
	if tH == _HANDLE_NONE do return
	_sel_ensure_init()
	_sel_take_scene()
	for h, i in _sel_scene {
		if h == tH {
			ordered_remove(&_sel_scene, i)
			break
		}
	}
	append(&_sel_scene, tH)
	_sel_revision += 1
}

sel_scene_remove :: proc(tH: engine.Transform_Handle) {
	for h, i in _sel_scene {
		if h == tH {
			ordered_remove(&_sel_scene, i)
			_sel_revision += 1
			return
		}
	}
}

// Cmd/ctrl-click: in → out, out → in (and active).
sel_scene_toggle :: proc(tH: engine.Transform_Handle) {
	if sel_scene_is(tH) {
		sel_scene_remove(tH)
	} else {
		sel_scene_add(tH)
	}
}

// Drop handles whose objects no longer exist (deleted, scene unloaded).
// Views call this once per frame before reading the selection.
sel_scene_prune :: proc() {
	w := engine.ctx_world()
	if w == nil {
		if len(_sel_scene) > 0 || len(_sel_scene_last) > 0 do _sel_revision += 1
		clear(&_sel_scene)
		clear(&_sel_scene_last)
		return
	}
	for i := 0; i < len(_sel_scene); {
		if !engine.pool_valid(&w.transforms, engine.Handle(_sel_scene[i])) {
			ordered_remove(&_sel_scene, i)
			_sel_revision += 1
			continue
		}
		i += 1
	}
	for i := 0; i < len(_sel_scene_last); {
		if !engine.pool_valid(&w.transforms, engine.Handle(_sel_scene_last[i])) {
			ordered_remove(&_sel_scene_last, i)
			_sel_revision += 1
			continue
		}
		i += 1
	}
}

sel_scene_active :: proc() -> engine.Transform_Handle {
	w := engine.ctx_world()
	if w == nil do return _HANDLE_NONE
	// Walk from the back so a stale (deleted) most-recent entry falls through
	// to the previous still-valid one without requiring a prune first.
	for i := len(_sel_scene) - 1; i >= 0; i -= 1 {
		if engine.pool_valid(&w.transforms, engine.Handle(_sel_scene[i])) {
			return _sel_scene[i]
		}
	}
	return _HANDLE_NONE
}

sel_scene_items :: proc() -> []engine.Transform_Handle {
	return _sel_scene[:]
}

sel_scene_count :: proc() -> int {
	return len(_sel_scene)
}

// The selection minus items that have a selected ancestor — what set-wide
// structural actions (delete, duplicate) operate on, so a parent and its
// child being both selected doesn't delete/duplicate the child twice.
// Temp-allocated.
sel_scene_top_level :: proc() -> []engine.Transform_Handle {
	out := make([dynamic]engine.Transform_Handle, 0, len(_sel_scene), context.temp_allocator)
	outer: for h in _sel_scene {
		for other in _sel_scene {
			if other != h && _is_ancestor(other, h) do continue outer
		}
		append(&out, h)
	}
	return out[:]
}

// --- Project selection --------------------------------------------------------

// One selected project item: the asset (sub_id 0) or one of its sub-assets
// (a sprite slice — sub_id is the slice's persistent id). Undo snapshots
// the pair as PPtr{guid, sub_id}.
Proj_Sel :: struct {
	path:   string, // owned clone
	sub_id: engine.Local_ID,
}

@(private)
_sel_proj: [dynamic]Proj_Sel // click order; last = active

sel_proj_clear :: proc() {
	if len(_sel_proj) > 0 do _sel_revision += 1
	alloc := _sel_alloc()
	for e in _sel_proj do delete(e.path, alloc)
	clear(&_sel_proj)
}

// The asset row's selected state — a selected SUB-asset does not light the
// asset's own row.
sel_proj_is :: proc(path: string) -> bool {
	for e in _sel_proj {
		if e.sub_id == 0 && e.path == path do return true
	}
	return false
}

sel_proj_is_sub :: proc(path: string, sub_id: engine.Local_ID) -> bool {
	for e in _sel_proj {
		if e.sub_id == sub_id && e.path == path do return true
	}
	return false
}

// Select-only. Callers go through _project_set_selected (which keeps
// projectViewData.selectedFile — the active path — in sync).
sel_proj_only :: proc(path: string, sub_id: engine.Local_ID = 0) {
	sel_proj_clear()
	if path == "" do return
	_sel_ensure_init()
	_sel_take_project()
	append(&_sel_proj, Proj_Sel{path = strings.clone(path, _sel_alloc()), sub_id = sub_id})
	_sel_revision += 1
}

// Add if absent, move to the end (= active) if present.
sel_proj_add :: proc(path: string, sub_id: engine.Local_ID = 0) {
	if path == "" do return
	_sel_ensure_init()
	_sel_take_project()
	for e, i in _sel_proj {
		if e.path == path && e.sub_id == sub_id {
			ordered_remove(&_sel_proj, i)
			append(&_sel_proj, e) // keep the existing clone
			_sel_revision += 1
			return
		}
	}
	append(&_sel_proj, Proj_Sel{path = strings.clone(path, _sel_alloc()), sub_id = sub_id})
	_sel_revision += 1
}

sel_proj_remove :: proc(path: string, sub_id: engine.Local_ID = 0) {
	alloc := _sel_alloc()
	for e, i in _sel_proj {
		if e.path == path && e.sub_id == sub_id {
			delete(e.path, alloc)
			ordered_remove(&_sel_proj, i)
			_sel_revision += 1
			return
		}
	}
}

// ASSET paths only (sub_id 0) — what file operations (delete, cut, context
// menu) act on; sub-assets are not files. Temp-allocated.
sel_proj_items :: proc() -> []string {
	out := make([dynamic]string, 0, len(_sel_proj), context.temp_allocator)
	for e in _sel_proj {
		if e.sub_id == 0 do append(&out, e.path)
	}
	return out[:]
}

// The full selection, sub-assets included (undo capture, views).
sel_proj_entries :: proc() -> []Proj_Sel {
	return _sel_proj[:]
}

sel_proj_count :: proc() -> int {
	return len(_sel_proj)
}

// The most recent still-selected path, for re-pointing the active file after
// a toggle-off ("" when the set is empty).
sel_proj_last :: proc() -> string {
	if len(_sel_proj) == 0 do return ""
	return _sel_proj[len(_sel_proj) - 1].path
}

selection_shutdown :: proc() {
	delete(_sel_scene)
	_sel_scene = nil
	delete(_sel_scene_last)
	_sel_scene_last = nil
	sel_proj_clear()
	delete(_sel_proj)
	_sel_proj = nil
}
