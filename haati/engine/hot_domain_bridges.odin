package engine

// =============================================================================
// V23 GAMEPLAY DOMAIN RUNTIME BRIDGES (`hot_domain_bridges.odin`)
// =============================================================================
// Clean modular home for V23 `Engine_Hot_API` runtime callbacks powering:
//   `scene`, `save`, `cam`, `ui`, `anim`, expanded `audio`, sync `input`/remap,
//   `phys` zero-overhead axis locks, and zero-hardcoding RTTI component fields.

import "base:runtime"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import crash_journal "crash_journal"
import gfx "gfx"
import hot "hot_api"
import input "input"

// -----------------------------------------------------------------------------
// Active Save-Game Slot State (wraps `savegame.odin` zero-JSON `HSVG0001`)
// -----------------------------------------------------------------------------

@(private = "file")
_script_save_mu: sync.Mutex
@(private = "file")
_script_save: Save_Game
@(private = "file")
_script_save_ready: bool

@(private = "file")
_script_save_dir :: proc(allocator := context.temp_allocator) -> string {
	return runtime_user_data_dir("Saves", allocator)
}

@(private = "file")
_script_save_slot_path :: proc(slot_name: string, allocator := context.temp_allocator) -> string {
	clean := sanitize_odin_package_ident(slot_name, context.temp_allocator)
	if clean == "" do clean = "default"
	dir := _script_save_dir(context.temp_allocator)
	_ = os.make_directory_all(dir)
	p, _ := filepath.join({dir, strings.concatenate({clean, ".hsvg"}, context.temp_allocator)}, allocator)
	return p
}

@(private = "file")
_script_save_ensure_locked :: proc() {
	if !_script_save_ready {
		_script_save = savegame_init(runtime.default_allocator())
		_script_save_ready = true
	}
}

script_save_shutdown :: proc() {
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	if _script_save_ready {
		savegame_destroy(&_script_save)
		_script_save_ready = false
	}
}

// -----------------------------------------------------------------------------
// Camera Trauma Shake & Script Cursor Lock Override
// -----------------------------------------------------------------------------

@(private = "file")
_cam_shake: struct {
	trauma:   f32,
	duration: f32,
	elapsed:  f32,
	seed:     f32,
}

@(private = "file")
_cursor_script_override_set: bool
@(private = "file")
_cursor_script_override_locked: bool

camera_add_shake :: proc(trauma: f32, duration: f32 = 0.25) {
	if trauma <= 0 do return
	_cam_shake.trauma = clamp(_cam_shake.trauma + trauma, 0.0, 1.0)
	_cam_shake.duration = max(_cam_shake.duration, max(duration, 0.05))
}

camera_tick_shake :: proc(dt: f32) {
	if _cam_shake.trauma <= 0 do return
	_cam_shake.elapsed += dt
	decay := dt / max(_cam_shake.duration, 0.05)
	_cam_shake.trauma = max(_cam_shake.trauma - decay, 0.0)
	if _cam_shake.trauma <= 0 {
		_cam_shake.duration = 0
		_cam_shake.elapsed = 0
	}
}

camera_current_shake_offset :: proc() -> [3]f32 {
	if _cam_shake.trauma <= 0.0001 do return {}
	amp := _cam_shake.trauma * _cam_shake.trauma * 0.28
	t := _cam_shake.elapsed * 37.0
	return {
		math.sin(t * 1.13 + 0.7) * amp,
		math.cos(t * 1.47 + 1.9) * amp,
		math.sin(t * 0.89 + 3.1) * amp * 0.35,
	}
}

cursor_lock_set_script_override :: proc(locked: bool) {
	_cursor_script_override_set = true
	_cursor_script_override_locked = locked
	input.set_mouse_relative(locked)
}

cursor_lock_clear_script_override :: proc() {
	_cursor_script_override_set = false
	_cursor_script_override_locked = false
}

cursor_lock_get_script_override :: proc() -> (locked: bool, active: bool) {
	return _cursor_script_override_locked, _cursor_script_override_set
}

@(phase={key=Phase.ExitingPlayMode})
_v23_domain_exiting_play_mode :: proc() {
	cursor_lock_clear_script_override()
	_cam_shake = {}
}

@(phase={key=Phase.Shutdown})
_v23_domain_shutdown :: proc() {
	script_save_shutdown()
	cursor_lock_clear_script_override()
	_cam_shake = {}
}

// -----------------------------------------------------------------------------
// Scene / App Runtime Helpers & Callbacks
// -----------------------------------------------------------------------------

script_scene_load :: proc(scene_path: string) -> bool {
	if scene_path == "" do return false
	return scene_load_single_path(scene_path) != nil
}

script_scene_load_additive :: proc(scene_path: string) -> bool {
	if scene_path == "" do return false
	return scene_load_additive_path(scene_path) != nil
}

script_scene_unload :: proc(scene_path: string) -> bool {
	sm := ctx_scene_manager()
	if sm == nil || scene_path == "" do return false
	needle := strings.to_lower(strings.trim_space(scene_path), context.temp_allocator)
	for i in 0 ..< sm.count {
		s := sm.loaded[i]
		if s == nil do continue
		sp := strings.to_lower(s.path, context.temp_allocator)
		sn := strings.to_lower(filepath.base(s.path), context.temp_allocator)
		if sp == needle || sn == needle || strings.has_suffix(sp, needle) {
			sm_scene_unload(s)
			return true
		}
	}
	return false
}

script_scene_reload_active :: proc() -> bool {
	s := sm_scene_get_active()
	if s == nil || s.path == "" do return false
	p := strings.clone(s.path, context.temp_allocator)
	return scene_load_single_path(p) != nil
}

script_find_entity_by_name :: proc(name: string) -> Transform_Handle {
	w := ctx_world()
	if w == nil || name == "" do return {}
	it := pool_iterator(&w.transforms)
	for tr, h in pool_next(&it) {
		if tr.name == name && transform_active_in_hierarchy(Transform_Handle(h)) {
			return Transform_Handle(h)
		}
	}
	return {}
}

// Optional editor hook for `scene.quit_game()` when running Play Mode inside Editor.
@(private = "file")
_quit_game_editor_hook: proc()

register_quit_game_editor_hook :: proc(fn: proc()) {
	_quit_game_editor_hook = fn
}

script_quit_game :: proc() {
	if application_is_editor() {
		if _quit_game_editor_hook != nil do _quit_game_editor_hook()
	} else {
		gfx.request_quit()
	}
}

// -----------------------------------------------------------------------------
// Save-Game Runtime Helpers
// -----------------------------------------------------------------------------

script_save_begin_slot :: proc(slot_name: string) -> bool {
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	if _script_save_ready {
		savegame_destroy(&_script_save)
		_script_save_ready = false
	}
	p := _script_save_slot_path(slot_name, context.temp_allocator)
	if os.exists(p) {
		if sg, ok := savegame_read_file(p, runtime.default_allocator()); ok {
			_script_save = sg
			_script_save_ready = true
			return true
		}
	}
	_script_save = savegame_init(runtime.default_allocator())
	_script_save_ready = true
	return true
}

script_save_commit_slot :: proc(slot_name: string) -> bool {
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	_script_save_ensure_locked()
	p := _script_save_slot_path(slot_name, context.temp_allocator)
	return savegame_write_atomic(p, &_script_save, context.temp_allocator)
}

script_save_has_slot :: proc(slot_name: string) -> bool {
	p := _script_save_slot_path(slot_name, context.temp_allocator)
	return os.exists(p)
}

script_save_delete_slot :: proc(slot_name: string) -> bool {
	p := _script_save_slot_path(slot_name, context.temp_allocator)
	if !os.exists(p) do return false
	return os.remove(p) == nil
}

script_save_has_key :: proc(key: string) -> bool {
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	if !_script_save_ready do return false
	return key in _script_save.entries
}

script_save_set_int :: proc(key: string, val: i64) {
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	_script_save_ensure_locked()
	_ = savegame_set_i64(&_script_save, key, val)
}

script_save_get_int :: proc(key: string, fallback: i64) -> i64 {
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	if !_script_save_ready do return fallback
	v, ok := savegame_get_i64(&_script_save, key)
	return ok ? v : fallback
}

script_save_set_f32 :: proc(key: string, val: f32) {
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	_script_save_ensure_locked()
	_ = savegame_set_f32(&_script_save, key, val)
}

script_save_get_f32 :: proc(key: string, fallback: f32) -> f32 {
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	if !_script_save_ready do return fallback
	v, ok := savegame_get_f32(&_script_save, key)
	return ok ? v : fallback
}

script_save_set_bool :: proc(key: string, val: bool) {
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	_script_save_ensure_locked()
	_ = savegame_set_bool(&_script_save, key, val)
}

script_save_get_bool :: proc(key: string, fallback: bool) -> bool {
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	if !_script_save_ready do return fallback
	v, ok := savegame_get_bool(&_script_save, key)
	return ok ? v : fallback
}

script_save_set_vec3 :: proc(key: string, val: [3]f32) {
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	_script_save_ensure_locked()
	_ = savegame_set_vec3(&_script_save, key, val)
}

script_save_get_vec3 :: proc(key: string, fallback: [3]f32) -> [3]f32 {
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	if !_script_save_ready do return fallback
	v, ok := savegame_get_vec3(&_script_save, key)
	return ok ? v : fallback
}

script_save_set_string :: proc(key, val: string) {
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	_script_save_ensure_locked()
	_ = savegame_set_string(&_script_save, key, val)
}

script_save_get_string :: proc(key, fallback: string, allocator := context.temp_allocator) -> string {
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	if _script_save_ready {
		if v, ok := savegame_get_string(&_script_save, key); ok {
			return strings.clone(v, allocator)
		}
	}
	return strings.clone(fallback, allocator)
}

// -----------------------------------------------------------------------------
// C-ABI V23 Callbacks (wired into `Engine_Hot_API` by `_hot_cartridge_fill_v23_api`)
// -----------------------------------------------------------------------------

@(private = "file")
_cb_scene_load :: proc "c" (scene_path: cstring) -> bool {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	return script_scene_load(string(scene_path))
}

@(private = "file")
_cb_scene_load_additive :: proc "c" (scene_path: cstring) -> bool {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	return script_scene_load_additive(string(scene_path))
}

@(private = "file")
_cb_scene_unload :: proc "c" (scene_path: cstring) -> bool {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	return script_scene_unload(string(scene_path))
}

@(private = "file")
_cb_scene_reload_active :: proc "c" () -> bool {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	return script_scene_reload_active()
}

@(private = "file")
_cb_scene_active_name :: proc "c" (out_buf: [^]u8, out_cap: i32) -> i32 {
	context = _hot_restore_ctx()
	if out_buf == nil || out_cap <= 0 do return 0
	s := sm_scene_get_active()
	if s == nil do return 0
	src := s.path
	n := min(len(src), int(out_cap))
	if n > 0 do copy(out_buf[:n], src[:n])
	return i32(n)
}

@(private = "file")
_cb_scene_find_by_name :: proc "c" (name: cstring) -> hot.Hot_Entity {
	context = _hot_restore_ctx()
	return transform_to_hot_entity(script_find_entity_by_name(string(name)))
}

@(private = "file")
_cb_scene_set_parent :: proc "c" (child, parent: hot.Hot_Entity) -> bool {
	context = _hot_restore_ctx()
	w := ctx_world()
	ch := hot_entity_to_transform(child)
	if w == nil || ch == {} || !pool_valid(&w.transforms, Handle(ch)) do return false
	ph := hot_entity_to_transform(parent)
	if ph != {} && !pool_valid(&w.transforms, Handle(ph)) do return false
	transform_set_parent(ch, ph, -1, keep_world = true)
	return true
}

@(private = "file")
_cb_scene_set_world_pos :: proc "c" (e: hot.Hot_Entity, p: [3]f32) {
	context = _hot_restore_ctx()
	th := hot_entity_to_transform(e)
	if th != {} do transform_set_world_position(th, p)
}

@(private = "file")
_cb_scene_set_world_rot :: proc "c" (e: hot.Hot_Entity, q: [4]f32) {
	context = _hot_restore_ctx()
	th := hot_entity_to_transform(e)
	if th != {} do transform_set_world_rotation(th, q)
}

@(private = "file")
_cb_scene_set_active :: proc "c" (e: hot.Hot_Entity, active: bool) {
	context = _hot_restore_ctx()
	w := ctx_world()
	th := hot_entity_to_transform(e)
	if w == nil || th == {} do return
	if tr := pool_get(&w.transforms, Handle(th)); tr != nil {
		tr.is_active = active
		wg_mark_transform_dirty(Handle(th))
	}
}

@(private = "file")
_cb_app_quit :: proc "c" () {
	context = _hot_restore_ctx()
	script_quit_game()
}

@(private = "file")
_cb_app_set_fullscreen :: proc "c" (enabled: bool) {
	context = _hot_restore_ctx()
	gfx.set_fullscreen(enabled)
}

@(private = "file")
_cb_app_set_window_size :: proc "c" (w, h: i32) {
	context = _hot_restore_ctx()
	gfx.set_window_size(w, h)
}

@(private = "file")
_cb_app_set_vsync :: proc "c" (enabled: bool) {
	context = _hot_restore_ctx()
	gfx.set_user_present_mode(enabled ? .VSync : .Immediate)
}

@(private = "file")
_cb_app_set_present_mode :: proc "c" (mode: u8) {
	context = _hot_restore_ctx()
	pm: gfx.Present_Mode = .VSync
	switch mode {
	case 0: pm = .VSync
	case 1: pm = .Mailbox
	case 2: pm = .Immediate
	}
	gfx.set_user_present_mode(pm)
}

@(private = "file")
_cb_app_is_fullscreen :: proc "c" () -> bool {
	context = _hot_restore_ctx()
	return gfx.is_fullscreen()
}

@(private = "file")
_cb_app_set_borderless :: proc "c" (enabled: bool) {
	context = _hot_restore_ctx()
	gfx.set_borderless(enabled)
}

// --- Save Callbacks ---

@(private = "file")
_cb_save_begin_slot :: proc "c" (slot_name: cstring) -> bool {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	return script_save_begin_slot(string(slot_name))
}

@(private = "file")
_cb_save_commit_slot :: proc "c" (slot_name: cstring) -> bool {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	return script_save_commit_slot(string(slot_name))
}

@(private = "file")
_cb_save_has_slot :: proc "c" (slot_name: cstring) -> bool {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	return script_save_has_slot(string(slot_name))
}

@(private = "file")
_cb_save_delete_slot :: proc "c" (slot_name: cstring) -> bool {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	return script_save_delete_slot(string(slot_name))
}

@(private = "file")
_cb_save_has_key :: proc "c" (key: cstring) -> bool {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	if !_script_save_ready do return false
	return string(key) in _script_save.entries
}

@(private = "file")
_cb_save_set_int :: proc "c" (key: cstring, val: i64) {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	_script_save_ensure_locked()
	_ = savegame_set_i64(&_script_save, string(key), val)
}

@(private = "file")
_cb_save_get_int :: proc "c" (key: cstring, fallback: i64) -> i64 {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	if !_script_save_ready do return fallback
	v, ok := savegame_get_i64(&_script_save, string(key))
	return ok ? v : fallback
}

@(private = "file")
_cb_save_set_f32 :: proc "c" (key: cstring, val: f32) {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	_script_save_ensure_locked()
	_ = savegame_set_f32(&_script_save, string(key), val)
}

@(private = "file")
_cb_save_get_f32 :: proc "c" (key: cstring, fallback: f32) -> f32 {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	if !_script_save_ready do return fallback
	v, ok := savegame_get_f32(&_script_save, string(key))
	return ok ? v : fallback
}

@(private = "file")
_cb_save_set_bool :: proc "c" (key: cstring, val: bool) {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	_script_save_ensure_locked()
	_ = savegame_set_bool(&_script_save, string(key), val)
}

@(private = "file")
_cb_save_get_bool :: proc "c" (key: cstring, fallback: bool) -> bool {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	if !_script_save_ready do return fallback
	v, ok := savegame_get_bool(&_script_save, string(key))
	return ok ? v : fallback
}

@(private = "file")
_cb_save_set_vec3 :: proc "c" (key: cstring, val: [3]f32) {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	_script_save_ensure_locked()
	_ = savegame_set_vec3(&_script_save, string(key), val)
}

@(private = "file")
_cb_save_get_vec3 :: proc "c" (key: cstring, fallback: [3]f32) -> [3]f32 {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	if !_script_save_ready do return fallback
	v, ok := savegame_get_vec3(&_script_save, string(key))
	return ok ? v : fallback
}

@(private = "file")
_cb_save_set_string :: proc "c" (key: cstring, val: cstring) {
	context = _hot_restore_ctx()
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	_script_save_ensure_locked()
	_ = savegame_set_string(&_script_save, string(key), string(val))
}

@(private = "file")
_cb_save_get_string :: proc "c" (key: cstring, out_buf: [^]u8, out_cap: i32, fallback: cstring) -> i32 {
	context = _hot_restore_ctx()
	if out_buf == nil || out_cap <= 0 do return 0
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	sync.mutex_lock(&_script_save_mu)
	defer sync.mutex_unlock(&_script_save_mu)
	src := string(fallback)
	if _script_save_ready {
		if v, ok := savegame_get_string(&_script_save, string(key)); ok {
			src = v
		}
	}
	n := min(len(src), int(out_cap))
	if n > 0 do copy(out_buf[:n], src[:n])
	return i32(n)
}

// --- Camera & Cursor Callbacks ---

@(private = "file")
_cb_cam_active :: proc "c" () -> hot.Hot_Entity {
	context = _hot_restore_ctx()
	cam := camera_active()
	if cam == nil do return {}
	return transform_to_hot_entity(cam.owner)
}

@(private = "file")
_cb_cam_set_active :: proc "c" (target: hot.Hot_Entity) -> bool {
	context = _hot_restore_ctx()
	w := ctx_world()
	th := hot_entity_to_transform(target)
	if w == nil || th == {} do return false
	_, tgt_cam := transform_get_comp(th, Camera)
	if tgt_cam == nil do return false
	max_ord: i32 = 0
	it := pool_iterator(cameras(w))
	for c, _ in pool_next(&it) {
		if c != tgt_cam && c.order >= max_ord do max_ord = c.order + 1
	}
	tgt_cam.enabled = true
	tgt_cam.order = max_ord
	return true
}

@(private = "file")
_cb_cam_set_fov :: proc "c" (target: hot.Hot_Entity, fov_deg: f32) {
	context = _hot_restore_ctx()
	cam: ^Camera
	if th := hot_entity_to_transform(target); th != {} {
		_, cam = transform_get_comp(th, Camera)
	} else {
		cam = camera_active()
	}
	if cam != nil do cam.fov = clamp(fov_deg, 1.0, 179.0)
}

@(private = "file")
_cb_cam_get_fov :: proc "c" (target: hot.Hot_Entity) -> f32 {
	context = _hot_restore_ctx()
	cam: ^Camera
	if th := hot_entity_to_transform(target); th != {} {
		_, cam = transform_get_comp(th, Camera)
	} else {
		cam = camera_active()
	}
	return cam != nil ? cam.fov : 60.0
}

@(private = "file")
_cb_cam_add_shake :: proc "c" (trauma, duration: f32) {
	context = _hot_restore_ctx()
	camera_add_shake(trauma, duration)
}

@(private = "file")
_cb_cam_screen_to_world_ray :: proc "c" (screen_px: [2]f32, out_origin, out_dir: ^[3]f32) -> bool {
	context = _hot_restore_ctx()
	cam := camera_active()
	if cam == nil do return false
	vp := canvas_game_viewport()
	if vp.x <= 0 || vp.y <= 0 do vp = {1280, 720}
	r := camera_screen_ray(cam, screen_px, vp)
	if out_origin != nil do out_origin^ = r.origin
	if out_dir != nil do out_dir^ = r.direction
	return true
}

@(private = "file")
_cb_cam_world_to_screen :: proc "c" (world_pos: [3]f32, out_screen: ^[2]f32) -> bool {
	context = _hot_restore_ctx()
	cam := camera_active()
	if cam == nil do return false
	vp := canvas_game_viewport()
	if vp.x <= 0 || vp.y <= 0 do vp = {1280, 720}
	view := camera_render_view(cam, vp.x, vp.y)
	clip := view.view_proj * [4]f32{world_pos.x, world_pos.y, world_pos.z, 1.0}
	if clip.w <= 1e-5 do return false
	ndc := clip.xyz / clip.w
	if out_screen != nil {
		out_screen^ = {
			(ndc.x * 0.5 + 0.5) * vp.x,
			(0.5 - ndc.y * 0.5) * vp.y,
		}
	}
	return ndc.z >= 0.0 && ndc.z <= 1.0
}

@(private = "file")
_cb_cam_set_cursor_locked :: proc "c" (locked: bool) {
	context = _hot_restore_ctx()
	cursor_lock_set_script_override(locked)
}

@(private = "file")
_cb_cam_is_cursor_locked :: proc "c" () -> bool {
	context = _hot_restore_ctx()
	return input.is_mouse_relative()
}

// --- UI Callbacks ---

@(private = "file")
_cb_ui_set_text :: proc "c" (target: hot.Hot_Entity, text: cstring) {
	context = _hot_restore_ctx()
	if _vs_ui_bridge.set_text != nil {
		_vs_ui_bridge.set_text(hot_entity_to_transform(target), string(text))
	}
}

@(private = "file")
_cb_ui_set_color :: proc "c" (target: hot.Hot_Entity, rgba: [4]f32) {
	context = _hot_restore_ctx()
	th := hot_entity_to_transform(target)
	if th == {} do return
	if _, g, _, ok := node_graphic(th); ok && g != nil {
		g.color = rgba
		return
	}
	if _vs_ui_bridge.set_color != nil {
		_vs_ui_bridge.set_color(th, rgba)
		return
	}
	if _, cr := transform_get_comp(th, CanvasRenderer); cr != nil {
		cr.tint = rgba
		cr.tinted = true
	}
}

@(private = "file")
_cb_ui_set_fill :: proc "c" (target: hot.Hot_Entity, amount: f32) {
	context = _hot_restore_ctx()
	if _vs_ui_bridge.set_fill != nil {
		_vs_ui_bridge.set_fill(hot_entity_to_transform(target), clamp(amount, 0.0, 1.0))
	}
}

@(private = "file")
_cb_ui_set_visible :: proc "c" (target: hot.Hot_Entity, visible: bool) {
	_cb_scene_set_active(target, visible)
}

@(private = "file")
_cb_ui_bind_on_click :: proc "c" (target: hot.Hot_Entity, target_proc: cstring) {
	context = _hot_restore_ctx()
	if _vs_ui_bridge.bind_on_click != nil {
		_vs_ui_bridge.bind_on_click(hot_entity_to_transform(target), string(target_proc))
	}
}

@(private = "file")
_cb_ui_unbind_on_click :: proc "c" (target: hot.Hot_Entity) {
	context = _hot_restore_ctx()
	if _vs_ui_bridge.unbind_on_click != nil {
		_vs_ui_bridge.unbind_on_click(hot_entity_to_transform(target))
	}
}

@(private = "file")
_cb_ui_is_pointer_over :: proc "c" () -> bool {
	context = _hot_restore_ctx()
	return ui_is_pointer_over_ui()
}

@(private = "file")
_cb_ui_set_selected :: proc "c" (target: hot.Hot_Entity) {
	context = _hot_restore_ctx()
	ui_set_selected(hot_entity_to_transform(target))
}

// --- Animation & Sequencer Callbacks ---

@(private = "file")
_cb_anim_play :: proc "c" (target: hot.Hot_Entity, clip_or_state: cstring, fade_sec: f32, layer: i32) -> bool {
	context = _hot_restore_ctx()
	if _vs_anim_bridge.play == nil do return false
	return _vs_anim_bridge.play(hot_entity_to_transform(target), string(clip_or_state), fade_sec, layer)
}

@(private = "file")
_cb_anim_stop :: proc "c" (target: hot.Hot_Entity, layer: i32) {
	context = _hot_restore_ctx()
	if _vs_anim_bridge.stop != nil {
		_vs_anim_bridge.stop(hot_entity_to_transform(target), layer)
	}
}

@(private = "file")
_cb_anim_set_speed :: proc "c" (target: hot.Hot_Entity, speed: f32) {
	context = _hot_restore_ctx()
	if _vs_anim_bridge.set_speed != nil {
		_vs_anim_bridge.set_speed(hot_entity_to_transform(target), speed)
	}
}

@(private = "file")
_cb_anim_set_blend_param :: proc "c" (target: hot.Hot_Entity, entry_name: cstring, value: f32) -> bool {
	context = _hot_restore_ctx()
	if _vs_anim_bridge.set_blend_param == nil do return false
	return _vs_anim_bridge.set_blend_param(hot_entity_to_transform(target), string(entry_name), value)
}

@(private = "file")
_cb_anim_is_playing :: proc "c" (target: hot.Hot_Entity) -> bool {
	context = _hot_restore_ctx()
	if _vs_anim_bridge.is_playing == nil do return false
	return _vs_anim_bridge.is_playing(hot_entity_to_transform(target))
}

@(private = "file")
_cb_anim_get_time :: proc "c" (target: hot.Hot_Entity) -> f32 {
	context = _hot_restore_ctx()
	if _vs_anim_bridge.get_time == nil do return 0
	return _vs_anim_bridge.get_time(hot_entity_to_transform(target))
}

@(private = "file")
_cb_anim_play_sequence :: proc "c" (target: hot.Hot_Entity) -> bool {
	context = _hot_restore_ctx()
	if _vs_anim_bridge.play_sequence == nil do return false
	return _vs_anim_bridge.play_sequence(hot_entity_to_transform(target))
}

@(private = "file")
_cb_anim_stop_sequence :: proc "c" (target: hot.Hot_Entity) {
	context = _hot_restore_ctx()
	if _vs_anim_bridge.stop_sequence != nil {
		_vs_anim_bridge.stop_sequence(hot_entity_to_transform(target))
	}
}

// --- Expanded Audio Voice Callbacks ---

@(private = "file")
_cb_audio_play_2d :: proc "c" (cue_str: cstring, volume, pitch: f32, bus_name: cstring, loop: bool) -> u32 {
	context = _hot_restore_ctx()
	if _vs_audio_bridge.play_2d == nil do return 0
	return _vs_audio_bridge.play_2d(string(cue_str), volume, pitch, string(bus_name), loop)
}

@(private = "file")
_cb_audio_play_3d_handle :: proc "c" (cue_str: cstring, world_pos: [3]f32, volume, pitch: f32, bus_name: cstring, loop: bool) -> u32 {
	context = _hot_restore_ctx()
	if _vs_audio_bridge.play_3d_handle == nil do return 0
	return _vs_audio_bridge.play_3d_handle(string(cue_str), world_pos, volume, pitch, string(bus_name), loop)
}

@(private = "file")
_cb_audio_stop_voice :: proc "c" (voice_id: u32, fade_ms: i32) {
	context = _hot_restore_ctx()
	if _vs_audio_bridge.stop_voice != nil do _vs_audio_bridge.stop_voice(voice_id, fade_ms)
}

@(private = "file")
_cb_audio_pause_voice :: proc "c" (voice_id: u32, paused: bool) {
	context = _hot_restore_ctx()
	if _vs_audio_bridge.pause_voice != nil do _vs_audio_bridge.pause_voice(voice_id, paused)
}

@(private = "file")
_cb_audio_set_voice_pos :: proc "c" (voice_id: u32, world_pos: [3]f32) {
	context = _hot_restore_ctx()
	if _vs_audio_bridge.set_voice_pos != nil do _vs_audio_bridge.set_voice_pos(voice_id, world_pos)
}

@(private = "file")
_cb_audio_set_voice_vol_pitch :: proc "c" (voice_id: u32, volume, pitch: f32) {
	context = _hot_restore_ctx()
	if _vs_audio_bridge.set_voice_vol_pitch != nil do _vs_audio_bridge.set_voice_vol_pitch(voice_id, volume, pitch)
}

@(private = "file")
_cb_audio_is_voice_playing :: proc "c" (voice_id: u32) -> bool {
	context = _hot_restore_ctx()
	if _vs_audio_bridge.is_voice_playing == nil do return false
	return _vs_audio_bridge.is_voice_playing(voice_id)
}

// --- Synchronous Input & Runtime Remap Callbacks ---

@(private = "file")
_cb_input_is_action_down :: proc "c" (action_name: cstring) -> bool {
	context = _hot_restore_ctx()
	id, ok := input_action_find_by_name(string(action_name))
	if !ok do return false
	return input_action_is_down(id)
}

@(private = "file")
_cb_input_is_action_pressed :: proc "c" (action_name: cstring) -> bool {
	context = _hot_restore_ctx()
	id, ok := input_action_find_by_name(string(action_name))
	if !ok do return false
	return input_action_is_pressed(id)
}

@(private = "file")
_cb_input_is_action_released :: proc "c" (action_name: cstring) -> bool {
	context = _hot_restore_ctx()
	id, ok := input_action_find_by_name(string(action_name))
	if !ok do return false
	return input_action_is_released(id)
}

@(private = "file")
_cb_input_get_move_vector :: proc "c" () -> [2]f32 {
	context = _hot_restore_ctx()
	return input_action_movement_vector()
}

@(private = "file")
_cb_input_get_look_vector :: proc "c" () -> [2]f32 {
	context = _hot_restore_ctx()
	return input_action_look_vector(unscaled_dt())
}

@(private = "file")
_cb_input_rebind_action_key :: proc "c" (action_name: cstring, key_code: i32) -> bool {
	context = _hot_restore_ctx()
	if key_code < 0 || key_code > 65535 do return false
	return input_action_rebind_runtime(string(action_name), Input_Chord{code = u16(key_code), kind = .Key}, slot = 0)
}

@(private = "file")
_cb_input_rebind_action_chord :: proc "c" (action_name: cstring, slot: i32, kind: u8, code: u16, mods: u8) -> bool {
	context = _hot_restore_ctx()
	if kind > u8(Input_Source_Kind.Gamepad_Axis_Neg) do return false
	ch := Input_Chord{
		code = code,
		kind = Input_Source_Kind(kind),
		mods = transmute(Input_Mods)(mods & 0x07),
	}
	return input_action_rebind_runtime(string(action_name), ch, int(slot))
}

// --- Physics Axis Locks & Generic RTTI Component Field Callbacks ---

@(private = "file")
_cb_physics_set_axis_locks :: proc "c" (target: hot.Hot_Entity, lock_bits: u8) {
	context = _hot_restore_ctx()
	if _vs_physics_bridge.set_axis_locks != nil {
		_vs_physics_bridge.set_axis_locks(hot_entity_to_transform(target), lock_bits)
	}
}

@(private = "file")
_cb_physics_get_axis_locks :: proc "c" (target: hot.Hot_Entity) -> u8 {
	context = _hot_restore_ctx()
	if _vs_physics_bridge.get_axis_locks == nil do return 0
	return _vs_physics_bridge.get_axis_locks(hot_entity_to_transform(target))
}

@(private = "file")
_cb_comp_has_by_name :: proc "c" (target: hot.Hot_Entity, comp_name: cstring) -> bool {
	context = _hot_restore_ctx()
	return component_has_by_name(hot_entity_to_transform(target), string(comp_name))
}

@(private = "file")
_cb_comp_get_field_slot :: proc "c" (target: hot.Hot_Entity, comp_name, field_name: cstring, out_slot: ^hot.Hot_Slot) -> bool {
	context = _hot_restore_ctx()
	s, ok := component_get_field_slot(hot_entity_to_transform(target), string(comp_name), string(field_name))
	if ok && out_slot != nil do out_slot^ = s
	return ok
}

@(private = "file")
_cb_comp_set_field_slot :: proc "c" (target: hot.Hot_Entity, comp_name, field_name: cstring, val: ^hot.Hot_Slot) -> bool {
	context = _hot_restore_ctx()
	return component_set_field_slot(hot_entity_to_transform(target), string(comp_name), string(field_name), val)
}

@(private = "file")
_cb_invoke_hot_proc :: proc "c" (proc_name: cstring, self: hot.Hot_Entity, dt: f32, frame: ^hot.Hot_Call_Frame) -> bool {
	context = _hot_restore_ctx()
	if proc_name == nil do return false
	return hot_proc_invoke(string(proc_name), hot_entity_to_transform(self), dt, frame)
}

@(private = "package")
_hot_cartridge_fill_v23_api :: proc(api: ^hot.Engine_Hot_API) {
	if api == nil do return
	api.scene_load                = _cb_scene_load
	api.scene_load_additive       = _cb_scene_load_additive
	api.scene_unload              = _cb_scene_unload
	api.scene_reload_active       = _cb_scene_reload_active
	api.scene_active_name         = _cb_scene_active_name
	api.scene_find_by_name        = _cb_scene_find_by_name
	api.scene_set_parent          = _cb_scene_set_parent
	api.scene_set_world_pos       = _cb_scene_set_world_pos
	api.scene_set_world_rot       = _cb_scene_set_world_rot
	api.scene_set_active          = _cb_scene_set_active
	api.app_quit                  = _cb_app_quit
	api.app_set_fullscreen        = _cb_app_set_fullscreen
	api.app_set_window_size       = _cb_app_set_window_size
	api.app_set_vsync             = _cb_app_set_vsync
	api.app_set_present_mode      = _cb_app_set_present_mode
	api.app_is_fullscreen         = _cb_app_is_fullscreen
	api.app_set_borderless        = _cb_app_set_borderless

	api.save_begin_slot           = _cb_save_begin_slot
	api.save_commit_slot          = _cb_save_commit_slot
	api.save_has_slot             = _cb_save_has_slot
	api.save_delete_slot          = _cb_save_delete_slot
	api.save_has_key              = _cb_save_has_key
	api.save_set_int              = _cb_save_set_int
	api.save_get_int              = _cb_save_get_int
	api.save_set_f32              = _cb_save_set_f32
	api.save_get_f32              = _cb_save_get_f32
	api.save_set_bool             = _cb_save_set_bool
	api.save_get_bool             = _cb_save_get_bool
	api.save_set_vec3             = _cb_save_set_vec3
	api.save_get_vec3             = _cb_save_get_vec3
	api.save_set_string           = _cb_save_set_string
	api.save_get_string           = _cb_save_get_string

	api.cam_active                = _cb_cam_active
	api.cam_set_active            = _cb_cam_set_active
	api.cam_set_fov               = _cb_cam_set_fov
	api.cam_get_fov               = _cb_cam_get_fov
	api.cam_add_shake             = _cb_cam_add_shake
	api.cam_screen_to_world_ray   = _cb_cam_screen_to_world_ray
	api.cam_world_to_screen       = _cb_cam_world_to_screen
	api.cam_set_cursor_locked     = _cb_cam_set_cursor_locked
	api.cam_is_cursor_locked      = _cb_cam_is_cursor_locked

	api.ui_set_text               = _cb_ui_set_text
	api.ui_set_color              = _cb_ui_set_color
	api.ui_set_fill               = _cb_ui_set_fill
	api.ui_set_visible            = _cb_ui_set_visible
	api.ui_bind_on_click          = _cb_ui_bind_on_click
	api.ui_unbind_on_click        = _cb_ui_unbind_on_click
	api.ui_is_pointer_over        = _cb_ui_is_pointer_over
	api.ui_set_selected           = _cb_ui_set_selected

	api.anim_play                 = _cb_anim_play
	api.anim_stop                 = _cb_anim_stop
	api.anim_set_speed            = _cb_anim_set_speed
	api.anim_set_blend_param      = _cb_anim_set_blend_param
	api.anim_is_playing           = _cb_anim_is_playing
	api.anim_get_time             = _cb_anim_get_time
	api.anim_play_sequence        = _cb_anim_play_sequence
	api.anim_stop_sequence        = _cb_anim_stop_sequence

	api.audio_play_2d             = _cb_audio_play_2d
	api.audio_play_3d_handle      = _cb_audio_play_3d_handle
	api.audio_stop_voice          = _cb_audio_stop_voice
	api.audio_pause_voice         = _cb_audio_pause_voice
	api.audio_set_voice_pos       = _cb_audio_set_voice_pos
	api.audio_set_voice_vol_pitch = _cb_audio_set_voice_vol_pitch
	api.audio_is_voice_playing    = _cb_audio_is_voice_playing

	api.input_is_action_down      = _cb_input_is_action_down
	api.input_is_action_pressed   = _cb_input_is_action_pressed
	api.input_is_action_released  = _cb_input_is_action_released
	api.input_get_move_vector     = _cb_input_get_move_vector
	api.input_get_look_vector     = _cb_input_get_look_vector
	api.input_rebind_action_key   = _cb_input_rebind_action_key
	api.input_rebind_action_chord = _cb_input_rebind_action_chord

	api.physics_set_axis_locks    = _cb_physics_set_axis_locks
	api.physics_get_axis_locks    = _cb_physics_get_axis_locks

	api.comp_has_by_name          = _cb_comp_has_by_name
	api.comp_get_field_slot       = _cb_comp_get_field_slot
	api.comp_set_field_slot       = _cb_comp_set_field_slot
	api.invoke_hot_proc           = _cb_invoke_hot_proc
}
