package motion_editor

import "base:runtime"
import "core:encoding/uuid"
import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:strings"
import im "haati:external/odin-imgui"
import "haati:engine"
import gfx "haati:engine/gfx"
import "haati:engine_editor/asset_pipeline"
import ce "haati:editor/curve_editor"
import icons "haati:editor/icons"
import "haati:editor/inspector"
import hooks "haati:editor/plugin_hooks"
import "haati:editor/subassets"
import thm "haati:editor/theme"
import "haati:editor/undo"
import widgets "haati:editor/widgets"
import wnd "haati:editor/window"
import motion "haati:packages/motion"

@(private = "file")
_Pending_Action_Kind :: enum u8 {
	None,
	New_Rig_Seq,
	Open_Path,
	Open_Guid,
}

@(private = "file")
_Preview_Bone_TRS :: struct {
	h:   engine.Transform_Handle,
	pos: [3]f32,
	rot: [4]f32,
	scl: [3]f32,
}

@(private = "file")
_Motion_Preview_Snapshot :: struct {
	active:          bool,
	ent:             engine.Transform_Handle,
	has_cf:          bool,
	cf_vals:         [motion.CONTROL_CHANNEL_COUNT]f32,
	has_spine_chest: bool,
	spine_pos:       [3]f32,
	chest_pos:       [3]f32,
	has_mp:          bool,
	mp_time:         f32,
	mp_cf:           motion.Control_Frame,
	bones:           [dynamic]_Preview_Bone_TRS,
}

@(private = "file")
_Motion_Studio_State :: struct {
	initialized:         bool,
	doc:                 Motion_Edit_Doc,
	canvas:              ce.Curve_Editor_State,
	target_entity:       engine.Transform_Handle,
	pin_target:          bool,
	playhead:            f32,
	ping_pong_dir:       i8,
	playing:             bool,
	auto_key:            bool,
	hold_preview:        bool,
	preview_dirty:       bool,
	preview_snap:        _Motion_Preview_Snapshot,
	window_focused:      bool,
	focus_frame:         u64,
	last_save_frame:     i32,
	last_undo_frame:     i32,
	insp_bp_edit:        undo.Edit_Scope,
	insp_bp_edit_active: bool,
	insp_bp_edit_owner:  engine.Transform_Handle,
	ms_bp_edit:          undo.Edit_Scope,
	ms_bp_edit_active:   bool,
	ms_bp_edit_owner:    engine.Transform_Handle,
	filter_buf:          [64]u8,
	new_ev_buf:          [64]u8,
	new_track_buf:       [64]u8,
	new_param_buf:       [64]u8,
	new_param_val:       f32,
	insp_new_param_buf:  [64]u8,
	insp_new_param_val:  f32,
	save_path_buf:       [260]u8,
	left_pane_w:         f32,
	simplify_tol:        f32,
	status_msg:          [128]u8,
	status_timer:        f32,
	pending_action:      _Pending_Action_Kind,
	pending_path:        [260]u8,
	pending_guid:        engine.Asset_GUID,
	pending_target:      engine.Transform_Handle,
	open_unsaved_modal:  bool,
}

@(private = "file")
_studio: _Motion_Studio_State

@(menu_item={path="Window/Motion & Curve Studio", order=-8, shortcut=""})
menu_open_motion_studio :: proc() {
	motion_studio_ensure_init()
	wnd.open("haati_motion_studio")
}

@(private = "file")
_motion_subasset_clip_sampler :: proc(root: engine.Transform_Handle, clip_guid: engine.Asset_GUID, t: f32) -> (length: f32, ok: bool) {
	if root == {} || engine.asset_guid_is_empty(clip_guid) do return 0, false
	clip, cok := motion.motion_clip_load(clip_guid)
	if !cok || clip == nil do return 0, false
	_, _ = motion.motion_player_preview_clip_at_time(engine.ctx_world(), root, clip, t)
	return clip.duration, true
}

@(private = "file")
_motion_subasset_open_clip :: proc(clip_guid: engine.Asset_GUID) {
	_ = motion_studio_open_guid(clip_guid)
}

@(private = "file")
_motion_player_inspector :: proc(ctx: ^inspector.Component_Ctx) {
	inspector.draw(ctx)
	mp := cast(^motion.MotionPlayer)ctx.ptr
	if mp == nil do return

	// 1. Body Harmonics (`rig_eval_proc`) dropdown selector
	im.Separator()
	cur_harm := len(mp.rig_eval_proc) > 0 ? mp.rig_eval_proc : "(None)"
	im.SetNextItemWidth(-1)
	if im.BeginCombo("Body Harmonics##mp_insp_harm", widgets.temp_cstr(cur_harm)) {
		if im.Selectable("(None)##mp_harm_none", len(mp.rig_eval_proc) == 0) && len(mp.rig_eval_proc) > 0 {
			es := undo.edit_inspector_field_begin(&mp.rig_eval_proc, typeid_of(string), "Body Harmonics")
			motion.motion_player_set_rig_eval_proc(mp, "")
			undo.edit_session_end(&es)
			inspector.mark_inspector_changed()
		}
		for pn in motion.motion_list_rig_eval_procs(context.temp_allocator) {
			if im.Selectable(widgets.temp_cstr(pn), mp.rig_eval_proc == pn) && mp.rig_eval_proc != pn {
				es := undo.edit_inspector_field_begin(&mp.rig_eval_proc, typeid_of(string), "Body Harmonics")
				motion.motion_player_set_rig_eval_proc(mp, pn)
				undo.edit_session_end(&es)
				inspector.mark_inspector_changed()
			}
		}
		im.EndCombo()
	}

	// Close any open inspector drag scope if entity changed or tree was collapsed mid-drag.
	if _studio.insp_bp_edit_active && _studio.insp_bp_edit_owner != mp.owner {
		undo.edit_session_end(&_studio.insp_bp_edit)
		_studio.insp_bp_edit_active = false
		_studio.insp_bp_edit_owner = {}
	}

	// 2. Editable serialized Blend Parameters (`move_speed`, `lean`, etc.)
	if im.TreeNodeEx("Blend Parameters##mp_insp_bp", {.DefaultOpen}) {
		rem_idx := -1
		for &bp, bi in mp.blend_params {
			im.PushIDInt(i32(bi))
			pnm := string(bp.name_buf[:min(int(bp.name_len), len(bp.name_buf))])
			if im.SmallButton("X") {
				rem_idx = bi
			}
			im.SameLine()
			im.SetNextItemWidth(max(im.GetContentRegionAvail().x - 10, f32(60)))
			v := bp.value
			v_mod := im.DragFloat(widgets.temp_cstr(pnm), &v, 0.02, -1000.0, 1000.0, "%.3f")
			if im.IsItemActivated() {
				if _studio.insp_bp_edit_active {
					undo.edit_session_end(&_studio.insp_bp_edit)
				}
				_studio.insp_bp_edit = undo.edit_inspector_field_begin(&mp.blend_params, typeid_of([dynamic]motion.Motion_Blend_Param), "Blend Parameter")
				_studio.insp_bp_edit_active = true
				_studio.insp_bp_edit_owner = mp.owner
			}
			if v_mod {
				bp.value = v
				inspector.mark_inspector_changed()
			}
			if im.IsItemDeactivated() && _studio.insp_bp_edit_active {
				undo.edit_session_end(&_studio.insp_bp_edit)
				_studio.insp_bp_edit_active = false
				_studio.insp_bp_edit_owner = {}
			}
			im.PopID()
		}
		if rem_idx >= 0 {
			es := undo.edit_inspector_field_begin(&mp.blend_params, typeid_of([dynamic]motion.Motion_Blend_Param), "Remove Blend Parameter")
			ordered_remove(&mp.blend_params, rem_idx)
			undo.edit_session_end(&es)
			inspector.mark_inspector_changed()
		}
		im.SetNextItemWidth(max(im.GetContentRegionAvail().x - 122, f32(70)))
		widgets.input_text_buf("##mp_new_bp_nm", _studio.insp_new_param_buf[:])
		im.SameLine()
		im.SetNextItemWidth(56)
		im.DragFloat("##mp_new_bp_val", &_studio.insp_new_param_val, 0.05, -100.0, 100.0, "%.2f")
		im.SameLine()
		if im.SmallButton("+ Add##mp_add_bp") {
			nm := strings.trim_space(widgets.buf_str(_studio.insp_new_param_buf[:]))
			if len(nm) > 0 {
				es := undo.edit_inspector_field_begin(&mp.blend_params, typeid_of([dynamic]motion.Motion_Blend_Param), "Add Blend Parameter")
				if motion.motion_player_set_blend_param(mp, nm, _studio.insp_new_param_val) {
					widgets.buf_clear(_studio.insp_new_param_buf[:])
					_studio.insp_new_param_val = 0
					inspector.mark_inspector_changed()
				}
				undo.edit_session_end(&es)
			}
		}
		im.TreePop()
	} else if _studio.insp_bp_edit_active {
		undo.edit_session_end(&_studio.insp_bp_edit)
		_studio.insp_bp_edit_active = false
		_studio.insp_bp_edit_owner = {}
	}

	if im.Button("Open in Motion Studio##mp_open_ms", {-1, 0}) {
		if !engine.asset_guid_is_empty(mp.clip) {
			_ = motion_studio_open_guid(mp.clip, mp.owner)
		} else {
			motion_studio_set_target_entity(mp.owner, true)
			menu_open_motion_studio()
		}
	}
}

@(phase={key=engine.Phase.EditorInit, order=2, mode=Editor})
motion_studio_register_hooks :: proc() {
	motion_studio_ensure_init()
	inspector.add_component_wrapper(typeid_of(motion.MotionPlayer), _motion_player_inspector)
	subassets.clip_sampler = _motion_subasset_clip_sampler
	subassets.clip_open    = _motion_subasset_open_clip
	hooks.motion = hooks.Motion_Editor_Hooks{
		open_clip_path          = proc(path: string) -> bool { return motion_studio_open_path(path, false) },
		open_clip_guid          = proc(guid: engine.Asset_GUID, tgt: engine.Transform_Handle) -> bool { return motion_studio_open_guid(guid, tgt, false) },
		is_auto_key_armed       = motion_studio_is_auto_key_armed,
		record_control_channels = motion_studio_record_control_channels,
		is_focused              = motion_studio_is_focused,
		has_unsaved_changes     = motion_studio_has_unsaved_changes,
		save_active             = motion_studio_save_active,
		undo_active             = motion_studio_undo_active,
		redo_active             = motion_studio_redo_active,
		can_undo                = motion_studio_can_undo,
		can_redo                = motion_studio_can_redo,
		apply_preview           = motion_studio_apply_preview,
		restore_preview         = motion_studio_restore_preview,
		notify_rig_edited       = motion_studio_notify_rig_edited,
		is_preview_active       = proc() -> bool { return _studio.initialized && _studio.preview_snap.active },
	}
}

@(phase={key=engine.Phase.ExitingEditMode, order=10, mode=Editor})
motion_studio_on_exiting_edit_mode :: proc() {
	if !_studio.initialized do return
	if _studio.insp_bp_edit_active {
		undo.edit_session_end(&_studio.insp_bp_edit)
		_studio.insp_bp_edit_active = false
		_studio.insp_bp_edit_owner = {}
	}
	if _studio.ms_bp_edit_active {
		undo.edit_session_end(&_studio.ms_bp_edit)
		_studio.ms_bp_edit_active = false
		_studio.ms_bp_edit_owner = {}
	}
	_studio.playing = false
	_studio.hold_preview = false
	_studio.preview_dirty = false
}

motion_studio_can_undo :: proc() -> bool {
	return _studio.initialized && _studio.doc.loaded && len(_studio.doc.undo_stack) > 0
}

motion_studio_can_redo :: proc() -> bool {
	return _studio.initialized && _studio.doc.loaded && len(_studio.doc.redo_stack) > 0
}

motion_studio_is_focused :: proc() -> bool {
	return _studio.initialized && _studio.window_focused && _studio.focus_frame + 1 >= gfx.frame_index
}

motion_studio_has_unsaved_changes :: proc() -> bool {
	return _studio.initialized && _studio.doc.loaded && _studio.doc.dirty
}

@(private = "file")
_motion_path_inside_dir :: proc(path, dir: string) -> bool {
	if path == "" || dir == "" do return false
	ap, e1 := filepath.abs(path, context.temp_allocator)
	ad, e2 := filepath.abs(dir, context.temp_allocator)
	if e1 != nil || e2 != nil do return false
	np, _ := strings.replace_all(ap, "\\", "/", context.temp_allocator)
	nd, _ := strings.replace_all(ad, "\\", "/", context.temp_allocator)
	np = strings.trim_right(np, "/")
	nd = strings.trim_right(nd, "/")
	when ODIN_OS == .Windows {
		np = strings.to_lower(np, context.temp_allocator)
		nd = strings.to_lower(nd, context.temp_allocator)
	}
	if np == nd do return true
	return len(np) > len(nd) && strings.has_prefix(np, nd) && np[len(nd)] == '/'
}

motion_studio_save_active :: proc() -> bool {
	if !_studio.initialized || !_studio.doc.loaded do return false
	cur_f := im.GetFrameCount()
	if cur_f != 0 && cur_f == _studio.last_save_frame do return true
	_studio.last_save_frame = cur_f

	spath := strings.trim_space(widgets.buf_str(_studio.save_path_buf[:]))
	if len(spath) == 0 do spath = "assets/animations/motion_clip.motion"
	if !strings.has_suffix(strings.to_lower(spath, context.temp_allocator), ".motion") {
		spath = fmt.tprintf("%s.motion", spath)
	}
	// Project save jail: when an external project is open, never write `.motion` outside the project root.
	write_path := spath
	if proj_root := engine.active_project_root(); proj_root != "" {
		if !filepath.is_abs(spath) {
			if joined, jerr := filepath.join({proj_root, spath}, context.temp_allocator); jerr == nil {
				write_path = joined
			}
		}
		if !_motion_path_inside_dir(write_path, proj_root) {
			_set_status("Save blocked: path is outside the active project folder")
			return false
		}
	}
	if motion_doc_save_to_file(&_studio.doc, write_path) {
		widgets.buf_set(_studio.save_path_buf[:], spath)
		_set_status("Saved .motion file")
		return true
	}
	_set_status("Save failed")
	return false
}

motion_studio_undo_active :: proc() -> bool {
	if !_studio.initialized || len(_studio.doc.undo_stack) == 0 do return false
	cur_f := im.GetFrameCount()
	if cur_f != 0 && cur_f == _studio.last_undo_frame do return true
	_studio.last_undo_frame = cur_f
	if motion_doc_undo(&_studio.doc) {
		_sync_canvas_from_doc()
		_studio.preview_dirty = true
		_ = motion_studio_preview_now(engine.ctx_world())
		return true
	}
	return false
}

motion_studio_redo_active :: proc() -> bool {
	if !_studio.initialized || len(_studio.doc.redo_stack) == 0 do return false
	cur_f := im.GetFrameCount()
	if cur_f != 0 && cur_f == _studio.last_undo_frame do return true
	_studio.last_undo_frame = cur_f
	if motion_doc_redo(&_studio.doc) {
		_sync_canvas_from_doc()
		_studio.preview_dirty = true
		_ = motion_studio_preview_now(engine.ctx_world())
		return true
	}
	return false
}

// Runs inside `main.odin` right after `preview.apply_all()` and BEFORE `gizmo_pass()` / `draw_scene_view()`
// so Edit-Mode playback and paused scrubbing stamp `external_palette_frame == gfx.frame_index`
// in the exact frame Scene3D renders (zero 1-frame staleness / frozen rest pose).
// Returns true while actively playing so the editor main loop stays awake at full frame rate.
@(private = "file")
_capture_bones_rec :: proc(w: ^engine.World, h: engine.Transform_Handle, out: ^[dynamic]_Preview_Bone_TRS, seen: ^map[engine.Transform_Handle]bool, include_self := false) {
	t := engine.pool_get(&w.transforms, engine.Handle(h))
	if t == nil do return
	if include_self && !(h in seen) {
		seen[h] = true
		append(out, _Preview_Bone_TRS{h = h, pos = t.position, rot = t.rotation, scl = t.scale})
	}
	for ch in t.children {
		ch_h := engine.Transform_Handle(ch.handle)
		if ch_h in seen do continue
		ct := engine.pool_get(&w.transforms, engine.Handle(ch_h))
		if ct == nil do continue
		seen[ch_h] = true
		append(out, _Preview_Bone_TRS{h = ch_h, pos = ct.position, rot = ct.rotation, scl = ct.scale})
		_capture_bones_rec(w, ch_h, out, seen, false)
	}
}

@(private = "file")
_capture_smr_roots_rec :: proc(w: ^engine.World, cur: engine.Transform_Handle, out: ^[dynamic]_Preview_Bone_TRS, seen: ^map[engine.Transform_Handle]bool, visited_smr: ^map[engine.Transform_Handle]bool) {
	if w == nil || cur == {} || cur in visited_smr^ || !engine.pool_valid(&w.transforms, engine.Handle(cur)) do return
	visited_smr^[cur] = true
	if _, smr := engine.transform_get_comp(cur, engine.SkinnedMeshRenderer); smr != nil && smr.root_bone.handle != {} {
		rb := engine.resolve_ref_local_transform(w, smr.root_bone.handle)
		if rb == {} do rb = engine.Transform_Handle(smr.root_bone.handle)
		if rb != {} && engine.pool_valid(&w.transforms, engine.Handle(rb)) {
			_capture_bones_rec(w, rb, out, seen, true)
		}
	}
	if t := engine.pool_get(&w.transforms, engine.Handle(cur)); t != nil {
		for ch in t.children {
			_capture_smr_roots_rec(w, engine.Transform_Handle(ch.handle), out, seen, visited_smr)
		}
	}
}

@(private = "file")
_motion_preview_capture_snapshot :: proc(w: ^engine.World, ent: engine.Transform_Handle) {
	if _studio.preview_snap.active || w == nil || ent == {} do return
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	_studio.preview_snap.active = true
	_studio.preview_snap.ent = ent
	_studio.preview_snap.has_cf = hooks.rig_extract_canonical_control_frame(ent, _studio.preview_snap.cf_vals[:]) > 0
	sp_pos, ch_pos, sc_ok := hooks.rig_extract_preview_spine_chest(ent)
	_studio.preview_snap.has_spine_chest = sc_ok
	_studio.preview_snap.spine_pos       = sp_pos
	_studio.preview_snap.chest_pos       = ch_pos
	if _, mp := engine.transform_get_comp(ent, motion.MotionPlayer); mp != nil {
		_studio.preview_snap.has_mp  = true
		_studio.preview_snap.mp_time = mp.time
		_studio.preview_snap.mp_cf   = mp.control_frame
	} else {
		_studio.preview_snap.has_mp = false
	}
	clear(&_studio.preview_snap.bones)
	seen := make(map[engine.Transform_Handle]bool, 64, context.temp_allocator)
	visited_smr := make(map[engine.Transform_Handle]bool, 16, context.temp_allocator)
	_capture_bones_rec(w, ent, &_studio.preview_snap.bones, &seen, false)
	// Also capture sibling Armature roots referenced via any child/self `SkinnedMeshRenderer.root_bone`
	// (resolving Ref_Local_Transform) or `ArmatureDeformedMesh` / `ControlRig` root bone hook.
	_capture_smr_roots_rec(w, ent, &_studio.preview_snap.bones, &seen, &visited_smr)
	if arm_rb := hooks.rig_get_armature_root_bone(ent); arm_rb != {} && arm_rb != ent {
		_capture_bones_rec(w, arm_rb, &_studio.preview_snap.bones, &seen, true)
	}
}

// Called when the user edits a ControlRig gizmo/slider manually with Auto-Key OFF:
// releases the preview hold and immediately restores authored scene state BEFORE Scene Undo records.
motion_studio_notify_rig_edited :: proc() {
	if !_studio.initialized do return
	_studio.playing = false
	_studio.hold_preview = false
	_studio.preview_dirty = false
	if _studio.preview_snap.active {
		motion_studio_restore_preview()
	}
}

// Restores scene ControlRig & descendant bone transforms modified by Edit-Mode Motion Studio preview
// immediately after Scene3D/Game rendering so saves, undo, and inspector always see authored scene state.
motion_studio_restore_preview :: proc() {
	if !_studio.initialized || !_studio.preview_snap.active do return
	defer _studio.preview_snap.active = false
	w := engine.ctx_world()
	if w == nil do return
	ent := _studio.preview_snap.ent
	if ent != {} && engine.pool_valid(&w.transforms, engine.Handle(ent)) {
		if _studio.preview_snap.has_cf {
			_ = hooks.rig_apply_canonical_control_frame(ent, _studio.preview_snap.cf_vals[:])
		}
		if _studio.preview_snap.has_spine_chest {
			hooks.rig_apply_preview_spine_chest(ent, _studio.preview_snap.spine_pos, _studio.preview_snap.chest_pos)
		}
		if _studio.preview_snap.has_mp {
			if _, mp := engine.transform_get_comp(ent, motion.MotionPlayer); mp != nil {
				mp.time = _studio.preview_snap.mp_time
				mp.control_frame = _studio.preview_snap.mp_cf
			}
		}
		for b in _studio.preview_snap.bones {
			if !engine.pool_valid(&w.transforms, engine.Handle(b.h)) do continue
			if t := engine.pool_get(&w.transforms, engine.Handle(b.h)); t != nil {
				t.position = b.pos
				t.rotation = b.rot
				t.scale = b.scl
				engine.wg_mark_transform_dirty(engine.Handle(b.h))
			}
		}
		clear_smr_frames :: proc(w: ^engine.World, h: engine.Transform_Handle) {
			if _, smr := engine.transform_get_comp(h, engine.SkinnedMeshRenderer); smr != nil {
				smr.external_palette_frame = max(u64)
				smr.posed_frame = max(u64)
			}
			t := engine.pool_get(&w.transforms, engine.Handle(h))
			if t == nil do return
			for ch in t.children {
				clear_smr_frames(w, engine.Transform_Handle(ch.handle))
			}
		}
		clear_smr_frames(w, ent)
		motion.motion_invalidate_armature_owner(w, ent)
	}
}

motion_studio_apply_preview :: proc() -> bool {
	if !_studio.initialized || !_studio.doc.loaded || engine.application_is_playing() do return false
	if !wnd.is_open("haati_motion_studio") {
		_studio.playing = false
		_studio.hold_preview = false
		_studio.preview_dirty = false
		return false
	}
	w := engine.ctx_world()
	if w == nil do return false
	if hooks.rig_is_gizmo_dragging() && !motion_studio_is_auto_key_armed() {
		_studio.hold_preview = false
		_studio.playing = false
		return false
	}
	ent := _resolve_studio_target(w)
	if ent == {} do return false

	if _studio.playing {
		dt := clamp(gfx.delta_time(), f32(0.0), f32(0.1))
		if _studio.ping_pong_dir == 0 do _studio.ping_pong_dir = 1
		next_t, _, _, hit_end := motion.motion_advance_clip_clock(_studio.playhead, dt, _studio.doc.duration, _studio.doc.wrap, &_studio.ping_pong_dir)
		_studio.playhead = next_t
		if hit_end do _studio.playing = false
		_studio.canvas.playhead_time = _studio.playhead
		_studio.preview_dirty = false
		_motion_preview_capture_snapshot(w, ent)
		_ = motion_studio_preview_now(w, dt, sync_rig_gizmos = true, mark_hold = false)
		return _studio.playing
	} else if _studio.preview_dirty {
		_studio.preview_dirty = false
		_motion_preview_capture_snapshot(w, ent)
		_ = motion_studio_preview_now(w, 0.0, sync_rig_gizmos = true, mark_hold = false)
	} else if _studio.hold_preview {
		// Re-apply paused/scrubbed preview inside the snapshot/restore bracket for BOTH
		// `.Control_Rig_Sequence` and `.Skeleton_Clip` (supports both SkinnedMeshRenderer and ArmatureDeformedMesh!).
		_motion_preview_capture_snapshot(w, ent)
		_ = motion_studio_preview_now(w, 0.0, sync_rig_gizmos = (_studio.doc.kind == .Control_Rig_Sequence), mark_hold = false)
	}
	return false
}

motion_studio_ensure_init :: proc() {
	if _studio.initialized do return
	motion_doc_init(&_studio.doc, runtime.default_allocator())
	ce.curve_editor_state_init(&_studio.canvas, runtime.default_allocator())
	_studio.left_pane_w = 276.0
	_studio.simplify_tol = 0.005
	_studio.initialized = true
}

@(phase={key=engine.Phase.Shutdown, order=25, mode=Editor})
motion_studio_shutdown :: proc() {
	if !_studio.initialized do return
	motion_studio_on_exiting_edit_mode()
	delete(_studio.preview_snap.bones)
	motion_doc_destroy(&_studio.doc)
	ce.curve_editor_state_destroy(&_studio.canvas)
	_studio = {}
}

@(private = "file")
_set_status :: proc(msg: string) {
	widgets.buf_set(_studio.status_msg[:], msg)
	_studio.status_timer = 3.5
}

@(private = "file")
_on_curve_before_edit :: proc(ud: rawptr) {
	doc := (^Motion_Edit_Doc)(ud)
	if doc != nil {
		motion_doc_push_undo(doc)
	}
}

@(private = "file")
_sync_canvas_from_doc :: proc(frame_curves := false) {
	if !_studio.initialized do return
	_studio.canvas.playhead_time = _studio.playhead
	if frame_curves {
		views := _build_track_views(context.temp_allocator)
		ce.curve_editor_frame_all(&_studio.canvas, views)
	}
}

@(private = "file")
_build_track_views :: proc(alloc := context.temp_allocator) -> []ce.Curve_Track_View {
	n := len(_studio.doc.tracks)
	if n == 0 do return nil
	views := make([]ce.Curve_Track_View, n, alloc)
	for &tr, i in _studio.doc.tracks {
		views[i] = ce.Curve_Track_View{
			curve    = &tr.curve,
			label    = tr.name,
			color    = tr.color,
			visible  = tr.visible,
			locked   = tr.locked,
			muted    = tr.muted,
			track_id = u32(i),
		}
	}
	return views
}

@(private = "file")
_resolve_studio_target :: proc(w: ^engine.World) -> engine.Transform_Handle {
	if w == nil do return {}
	if _studio.target_entity != {} && !engine.pool_valid(&w.transforms, engine.Handle(_studio.target_entity)) {
		_studio.target_entity = {}
		_studio.pin_target = false
	}
	if !_studio.pin_target {
		cand := engine.inspector_inspected_selection()
		if cand == {} {
			all_sel := engine.inspector_selection_all()
			if len(all_sel) > 0 do cand = all_sel[0]
		}
		if cand != {} && engine.pool_valid(&w.transforms, engine.Handle(cand)) {
			_, has_mp := engine.transform_get_comp(cand, motion.MotionPlayer)
			_, has_smr := engine.transform_get_comp(cand, engine.SkinnedMeshRenderer)
			has_arm, _ := hooks.rig_has_armature_mesh(cand)
			if has_mp != nil || has_smr != nil || has_arm {
				_studio.target_entity = cand
			}
		}
	}
	return _studio.target_entity
}

motion_studio_doc :: proc() -> ^Motion_Edit_Doc {
	motion_studio_ensure_init()
	return &_studio.doc
}

motion_studio_set_target_entity :: proc(ent: engine.Transform_Handle, pin := true) {
	motion_studio_ensure_init()
	_studio.target_entity = ent
	_studio.pin_target = pin
}

motion_studio_set_auto_key :: proc(armed: bool) {
	motion_studio_ensure_init()
	_studio.auto_key = armed
}

motion_studio_is_auto_key_armed :: proc() -> bool {
	return _studio.initialized && _studio.auto_key && (im.GetCurrentContext() == nil || wnd.is_open("haati_motion_studio"))
}

motion_studio_set_playhead :: proc(t: f32) {
	motion_studio_ensure_init()
	_studio.playhead = max(t, f32(0.0))
	_studio.ping_pong_dir = 1
	_studio.canvas.playhead_time = _studio.playhead
}

motion_studio_get_playhead :: proc() -> f32 {
	return _studio.playhead
}

motion_studio_new_control_rig_sequence :: proc(name: string = "New_Rig_Sequence", duration: f32 = 2.0, sample_rate: f32 = 30.0) {
	motion_studio_ensure_init()
	clear(&_studio.canvas.clipboard)
	motion_doc_new_control_rig_sequence(&_studio.doc, name, duration, sample_rate)
	_studio.playhead = 0
	_studio.ping_pong_dir = 1
	_studio.playing = false
	_studio.hold_preview = true
	_studio.preview_dirty = true
	widgets.buf_set(_studio.save_path_buf[:], "assets/animations/new_rig_sequence.motion")
	_sync_canvas_from_doc(frame_curves = true)
	_ = motion_studio_preview_now(engine.ctx_world())
}

motion_studio_open_path :: proc(path: string, force := false) -> bool {
	motion_studio_ensure_init()
	if !force && _studio.doc.loaded && _studio.doc.dirty {
		_request_new_or_open(.Open_Path, path = path)
		wnd.open("haati_motion_studio")
		return true
	}
	if !motion_doc_load_from_file(&_studio.doc, path) {
		_set_status("Failed to open .motion file")
		return false
	}
	clear(&_studio.canvas.clipboard)
	widgets.buf_set(_studio.save_path_buf[:], path)
	_studio.playhead = 0
	_studio.playing = false
	_studio.hold_preview = true
	_studio.preview_dirty = true
	_sync_canvas_from_doc(frame_curves = true)
	wnd.open("haati_motion_studio")
	_ = motion_studio_preview_now(engine.ctx_world())
	_set_status("Loaded .motion clip")
	return true
}

motion_studio_open_guid :: proc(guid: engine.Asset_GUID, target_entity: engine.Transform_Handle = {}, force := false) -> bool {
	if engine.asset_guid_is_empty(guid) do return false
	motion_studio_ensure_init()
	if !force && _studio.doc.loaded && _studio.doc.dirty {
		_request_new_or_open(.Open_Guid, guid = guid, tgt = target_entity)
		wnd.open("haati_motion_studio")
		return true
	}
	clip, ok := motion.motion_clip_load(guid)
	if !ok || clip == nil do return false

	if target_entity != {} {
		_studio.target_entity = target_entity
		_studio.pin_target = true
	}

	path_str := ""
	name_str := "Clip"
	// Check embedded glTF sub-assets FIRST (`asset_db_get_path` returns the parent `.glb` path!).
	if sub, is_sub := engine.asset_db_get_sub(guid); is_sub {
		for mc in engine.mesh_clips(sub.owner) {
			if mc.guid == guid && len(mc.name) > 0 {
				name_str = mc.name
				break
			}
		}
		if name_str == "Clip" {
			name_str = fmt.tprintf("Clip_%v", sub.id)
		}
	} else if p, p_ok := engine.asset_db_get_path(uuid.Identifier(guid)); p_ok && len(p) > 0 {
		path_str = p
		name_str = filepath.base(p)
	}

	if !motion_doc_load_from_clip(&_studio.doc, clip, name_str, guid, path_str, clear_history = true) {
		return false
	}
	clear(&_studio.canvas.clipboard)
	if len(path_str) > 0 {
		widgets.buf_set(_studio.save_path_buf[:], path_str)
	} else {
		safe_name := engine.sanitize_filename_segment(name_str, "clip", context.temp_allocator)
		widgets.buf_set(_studio.save_path_buf[:], fmt.tprintf("assets/animations/%s.motion", safe_name))
	}
	_studio.playhead = 0
	_studio.playing = false
	_studio.hold_preview = true
	_studio.preview_dirty = true
	_sync_canvas_from_doc(frame_curves = true)
	wnd.open("haati_motion_studio")
	_ = motion_studio_preview_now(engine.ctx_world())
	return true
}

motion_studio_preview_now :: proc(w: ^engine.World, dt: f32 = 0.0, sync_rig_gizmos := true, mark_hold := true) -> bool {
	if !_studio.initialized || !_studio.doc.loaded || w == nil do return false
	if mark_hold {
		_studio.hold_preview = true
		_studio.preview_dirty = true
	}
	ent := _resolve_studio_target(w)
	if ent == {} do return false

	// Outside the capture/restore preview bracket (e.g. UI scrub/key/edit callbacks during `wnd.draw_all()`),
	// NEVER write preview poses directly to live scene bone transforms or `MotionPlayer` fields — defer to
	// `motion_studio_apply_preview()` on the next frame so authored scene state stays 100% intact.
	// Headless unit tests (`im.GetCurrentContext() == nil`) evaluate immediately.
	if !_studio.preview_snap.active && im.GetCurrentContext() != nil {
		_studio.hold_preview = true
		_studio.preview_dirty = true
		return true
	}

	tmp_clip, tok := motion_doc_build_temp_clip(&_studio.doc, context.temp_allocator, include_muted = false)
	if !tok do return false

	ok, cf := motion.motion_player_preview_clip_at_time(w, ent, &tmp_clip, _studio.playhead, dt)
	if !ok do return false

	if sync_rig_gizmos && _studio.doc.kind == .Control_Rig_Sequence {
		cf_vals: [motion.CONTROL_CHANNEL_COUNT]f32
		for i in 0 ..< motion.CONTROL_CHANNEL_COUNT {
			cf_vals[i] = motion.control_frame_get_channel(&cf, motion.Control_Channel_ID(i))
		}
		_ = hooks.rig_apply_canonical_control_frame(ent, cf_vals[:])
	}
	return true
}

motion_studio_record_control_channels :: proc(
	owner:       engine.Transform_Handle,
	channel_ids: []u16,
	values:      []f32,
) -> int {
	if !_studio.initialized || !_studio.auto_key do return 0
	if len(channel_ids) == 0 || len(channel_ids) != len(values) do return 0
	w := engine.ctx_world()
	target := _resolve_studio_target(w)
	if owner != {} && target != {} && target != owner do return 0
	if owner != {} && target == {} {
		_studio.target_entity = owner
	}

	rec := motion_doc_record_control_channels(&_studio.doc, _studio.playhead, channel_ids, values, push_undo = true)
	if rec > 0 {
		_sync_canvas_from_doc(frame_curves = false)
		_ = motion_studio_preview_now(w)
	}
	return rec
}

@(private = "file")
_key_full_rig_pose_at_playhead :: proc(w: ^engine.World, ent: engine.Transform_Handle) -> bool {
	if w == nil || ent == {} do return false
	cf_vals: [motion.CONTROL_CHANNEL_COUNT]f32
	n := hooks.rig_extract_canonical_control_frame(ent, cf_vals[:])
	if n <= 0 do return false

	// When paused/scrubbed with preview held, `motion_studio_restore_preview` has already reverted
	// scene ControlRig to authored state — overlay the active clip's evaluated channels at `_studio.playhead`
	// so "Key Pose (K)" keys the visible preview pose (preserving unkeyed ControlRig channels).
	if _studio.hold_preview && _studio.doc.loaded && _studio.doc.kind == .Control_Rig_Sequence {
		for &tr in _studio.doc.tracks {
			if tr.muted || tr.target_kind != .Control_Float || len(tr.curve.keys) == 0 do continue
			ch := int(tr.channel_id)
			if ch >= 0 && ch < n {
				cf_vals[ch] = engine.fcurve_eval(&tr.curve, _studio.playhead)
			}
		}
	}

	ids := make([]u16, n, context.temp_allocator)
	for i in 0 ..< n {
		ids[i] = u16(i)
	}
	rec := motion_doc_record_control_channels(&_studio.doc, _studio.playhead, ids, cf_vals[:n], push_undo = true)
	if rec > 0 {
		_studio.hold_preview = true
		_sync_canvas_from_doc(frame_curves = false)
		_ = motion_studio_preview_now(w)
		_set_status(fmt.tprintf("Keyed %d rig channels @ %.3fs", rec, _studio.playhead))
		return true
	}
	return false
}

@(private = "file")
_convert_doc_to_rig_sequence :: proc(ent: engine.Transform_Handle) -> bool {
	if !_studio.doc.loaded || _studio.doc.kind != .Skeleton_Clip || ent == {} do return false
	raw := motion_doc_encode(&_studio.doc, context.temp_allocator, include_muted = true)
	if len(raw) == 0 do return false

	inv_blob, ok := hooks.rig_invert_clip_blob_for_entity(ent, raw, context.temp_allocator)
	if !ok || len(inv_blob) == 0 {
		_set_status("Conversion failed: attach valid rigged skeleton")
		return false
	}

	motion_doc_push_undo(&_studio.doc)
	name_copy := strings.clone(_studio.doc.name, context.temp_allocator)
	if !motion_doc_load_from_bytes(&_studio.doc, inv_blob, name_copy, _studio.doc.source_guid, _studio.doc.source_path, clear_history = false) {
		return false
	}
	_studio.doc.dirty = true
	_sync_canvas_from_doc(frame_curves = true)
	_ = motion_studio_preview_now(engine.ctx_world())
	_set_status("Converted clip -> Control Rig Sequence")
	return true
}

@(private = "file")
_step_to_neighbor_key :: proc(forward: bool) {
	if !_studio.doc.loaded do return
	best_t := _studio.playhead
	found := false
	EPS :: f32(1e-4)
	for tr in _studio.doc.tracks {
		if !tr.visible do continue
		for k in tr.curve.keys {
			if forward {
				if k.t > _studio.playhead + EPS && (!found || k.t < best_t) {
					best_t = k.t
					found = true
				}
			} else {
				if k.t < _studio.playhead - EPS && (!found || k.t > best_t) {
					best_t = k.t
					found = true
				}
			}
		}
	}
	if found {
		_studio.playhead = max(best_t, f32(0.0))
		_studio.canvas.playhead_time = _studio.playhead
		_ = motion_studio_preview_now(engine.ctx_world())
	}
}

@(private = "file")
_group_label_for_track :: proc(doc: ^Motion_Edit_Doc, tr: Motion_Edit_Track) -> string {
	if doc.kind == .Control_Rig_Sequence && tr.target_kind == .Control_Float && int(tr.channel_id) < motion.CONTROL_CHANNEL_COUNT {
		grp := motion.control_channel_group(motion.Control_Channel_ID(tr.channel_id))
		return fmt.tprint(grp)
	}
	if dot_idx := strings.index_byte(tr.name, '.'); dot_idx > 0 {
		return tr.name[:dot_idx]
	}
	if tr.target_kind == .Residual_Rot_X || tr.target_kind == .Residual_Rot_Y || tr.target_kind == .Residual_Rot_Z || tr.target_kind == .Residual_Rot_W {
		return "Residuals"
	}
	if tr.target_kind == .User_Curve do return "User Curves"
	return "Tracks"
}

@(private = "file")
_rot_quad_base_channel :: proc(cid: motion.Control_Channel_ID) -> (base: motion.Control_Channel_ID, ok: bool) {
	QUAT_BASES := [8]motion.Control_Channel_ID{
		.Pelvis_Rot_X, .Spine_Rot_X, .Chest_Rot_X, .Head_Rot_X,
		.Left_Foot_Rot_X, .Right_Foot_Rot_X, .Left_Hand_Rot_X, .Right_Hand_Rot_X,
	}
	for b in QUAT_BASES {
		if int(cid) >= int(b) && int(cid) < int(b) + 4 do return b, true
	}
	return .Pelvis_Pos_X, false
}

@(private = "file")
_draw_channel_tree :: proc(w: ^engine.World, mp_handle: engine.Handle, mp: ^motion.MotionPlayer) {
	p := thm.palette()
	im.SetNextItemWidth(max(im.GetContentRegionAvail().x - 122, f32(70)))
	widgets.input_text_buf("##filter_ch", _studio.filter_buf[:])
	im.SameLine()
	if im.SmallButton("All") {
		for &tr in _studio.doc.tracks do tr.visible = true
	}
	im.SameLine()
	if im.SmallButton("None") {
		for &tr in _studio.doc.tracks do tr.visible = false
	}
	im.SameLine()
	if im.SmallButton("+ Trk") {
		im.OpenPopup("##ms_add_track")
	}
	if im.BeginPopup("##ms_add_track") {
		im.TextDisabled("Add User Curve")
		im.SetNextItemWidth(160)
		widgets.input_text_buf("##new_utrk", _studio.new_track_buf[:])
		im.SameLine()
		if im.SmallButton("Add##utrk_add") {
			if ti := motion_doc_add_user_track(&_studio.doc, widgets.buf_str(_studio.new_track_buf[:])); ti >= 0 {
				_studio.canvas.active_track = ti
				widgets.buf_clear(_studio.new_track_buf[:])
				im.CloseCurrentPopup()
			}
		}
		if _studio.doc.kind == .Control_Rig_Sequence {
			im.Separator()
			im.TextDisabled("Add Control Rig Channel")
			if im.BeginChild("##ctrl_add_list", {220, 180}, {}) {
				for ci in 0 ..< motion.CONTROL_CHANNEL_COUNT {
					ch := motion.Control_Channel_ID(ci)
					if im.Selectable(widgets.temp_cstr(motion.control_channel_name(ch)), false) {
						if ti := motion_doc_add_control_track(&_studio.doc, ch); ti >= 0 {
							_studio.canvas.active_track = ti
							_ = motion_studio_preview_now(w)
						}
						im.CloseCurrentPopup()
					}
				}
			}
			im.EndChild()
		}
		im.EndPopup()
	}

	flt := strings.to_lower(strings.trim_space(widgets.buf_str(_studio.filter_buf[:])), context.temp_allocator)
	n_tracks := len(_studio.doc.tracks)
	drawn := make([]bool, n_tracks, context.temp_allocator)
	remove_track_idx := -1

	for gi in 0 ..< n_tracks {
		if drawn[gi] do continue
		grp_name := _group_label_for_track(&_studio.doc, _studio.doc.tracks[gi])

		any_match := false
		for ti in gi ..< n_tracks {
			if drawn[ti] do continue
			if _group_label_for_track(&_studio.doc, _studio.doc.tracks[ti]) != grp_name do continue
			if len(flt) == 0 || strings.contains(strings.to_lower(_studio.doc.tracks[ti].name, context.temp_allocator), flt) {
				any_match = true
				break
			}
		}
		if !any_match {
			for ti in gi ..< n_tracks {
				if _group_label_for_track(&_studio.doc, _studio.doc.tracks[ti]) == grp_name do drawn[ti] = true
			}
			continue
		}

		hdr_open := im.TreeNodeEx(widgets.temp_cstr(grp_name), {.DefaultOpen})
		for ti in gi ..< n_tracks {
			if drawn[ti] do continue
			if _group_label_for_track(&_studio.doc, _studio.doc.tracks[ti]) != grp_name do continue
			drawn[ti] = true
			if !hdr_open do continue

			tr := &_studio.doc.tracks[ti]
			if len(flt) > 0 && !strings.contains(strings.to_lower(tr.name, context.temp_allocator), flt) {
				continue
			}

			im.PushIDInt(i32(ti))
			dl := im.GetWindowDrawList()
			cp := im.GetCursorScreenPos()
			fh := im.GetFrameHeight()
			im.DrawList_AddRectFilled(dl, {cp.x, cp.y + 4}, {cp.x + 5, cp.y + fh - 4}, im.GetColorU32ImVec4(tr.color), 2.0)
			im.SetCursorScreenPos({cp.x + 8, cp.y})

			if widgets.small_toggle_button("V", tr.visible, p.accent) {
				tr.visible = !tr.visible
				_studio.canvas.active_track = ti
			}
			im.SameLine()
			if widgets.small_toggle_button("M", tr.muted, p.status_warning) {
				tr.muted = !tr.muted
				_ = motion_studio_preview_now(w)
			}
			im.SameLine()
			if widgets.small_toggle_button("L", tr.locked, p.status_error) {
				tr.locked = !tr.locked
			}
			im.SameLine()
			if im.SmallButton("X") {
				remove_track_idx = ti
			}
			im.SameLine()

			val_now := engine.fcurve_eval(&tr.curve, _studio.playhead)
			lbl := fmt.ctprintf("%s (%.2f)", tr.name, val_now)
			if im.Selectable(lbl, _studio.canvas.active_track == ti) {
				_studio.canvas.active_track = ti
				if !tr.visible do tr.visible = true
			}
			im.PopID()
		}
		if hdr_open do im.TreePop()
	}
	if remove_track_idx >= 0 {
		if motion_doc_remove_track(&_studio.doc, remove_track_idx) {
			if _studio.canvas.active_track >= len(_studio.doc.tracks) {
				_studio.canvas.active_track = len(_studio.doc.tracks) - 1
			}
			_ = motion_studio_preview_now(w)
		}
	}

	// Euler XYZ (degrees) inspector for the active quaternion rotation track group!
	if _studio.canvas.active_track >= 0 && _studio.canvas.active_track < len(_studio.doc.tracks) {
		act_tr := _studio.doc.tracks[_studio.canvas.active_track]
		if act_tr.target_kind == .Control_Float && int(act_tr.channel_id) < motion.CONTROL_CHANNEL_COUNT {
			if q_base, is_rot := _rot_quad_base_channel(motion.Control_Channel_ID(act_tr.channel_id)); is_rot {
				im.Separator()
				q_cur := engine.QUAT_IDENTITY
				for ci in 0 ..< 4 {
					ch_u16 := u16(int(q_base) + ci)
					for &tr in _studio.doc.tracks {
						if tr.target_kind == .Control_Float && tr.channel_id == ch_u16 {
							q_cur[ci] = engine.fcurve_eval(&tr.curve, _studio.playhead)
							break
						}
					}
				}
				euler := engine.quat_to_euler_xyz(motion.quat_normalize_xyzw(q_cur))
				widgets.text_disabled("Rotation Euler (deg) @ playhead:")
				im.SetNextItemWidth(-1)
				e_mod := im.DragFloat3("##ms_euler_deg", &euler, 0.5, -180.0, 180.0, "%.1f")
				if im.IsItemActivated() {
					motion_doc_push_undo(&_studio.doc)
				}
				if e_mod {
					nq := engine.quat_from_euler_xyz(euler.x, euler.y, euler.z)
					ids := [4]u16{u16(int(q_base)), u16(int(q_base) + 1), u16(int(q_base) + 2), u16(int(q_base) + 3)}
					vals := [4]f32{nq.x, nq.y, nq.z, nq.w}
					_ = motion_doc_record_control_channels(&_studio.doc, _studio.playhead, ids[:], vals[:], push_undo = false)
					_ = motion_studio_preview_now(w)
				}
			}
		}
	}

	// Live Body Harmonics Blend Parameter test sliders when a harmonics evaluator is active.
	if _studio.ms_bp_edit_active && (mp == nil || len(mp.rig_eval_proc) == 0 || _studio.ms_bp_edit_owner != mp.owner) {
		undo.edit_session_end(&_studio.ms_bp_edit)
		_studio.ms_bp_edit_active = false
		_studio.ms_bp_edit_owner = {}
	}
	if mp != nil && len(mp.rig_eval_proc) > 0 {
		im.Separator()
		if im.CollapsingHeader("Harmonics Parameters", {.DefaultOpen}) {
			rem_bp := -1
			for &bp, bi in mp.blend_params {
				im.PushIDInt(i32(bi + 10000))
				pnm := string(bp.name_buf[:min(int(bp.name_len), len(bp.name_buf))])
				if im.SmallButton("X") do rem_bp = bi
				im.SameLine()
				im.SetNextItemWidth(max(im.GetContentRegionAvail().x - 10, f32(60)))
				v := bp.value
				v_mod := im.DragFloat(widgets.temp_cstr(pnm), &v, 0.02, -100.0, 100.0, "%.2f")
				if im.IsItemActivated() {
					if _studio.ms_bp_edit_active {
						undo.edit_session_end(&_studio.ms_bp_edit)
					}
					undo.push_component_owner(mp_handle)
					_studio.ms_bp_edit = undo.edit_inspector_field_begin(&mp.blend_params, typeid_of([dynamic]motion.Motion_Blend_Param), "Blend Parameter")
					undo.pop_owner()
					_studio.ms_bp_edit_active = true
					_studio.ms_bp_edit_owner = mp.owner
				}
				if v_mod {
					bp.value = v
					inspector.mark_inspector_changed()
					_ = motion_studio_preview_now(w)
				}
				if im.IsItemDeactivated() && _studio.ms_bp_edit_active {
					undo.edit_session_end(&_studio.ms_bp_edit)
					_studio.ms_bp_edit_active = false
					_studio.ms_bp_edit_owner = {}
				}
				im.PopID()
			}
			if rem_bp >= 0 {
				undo.push_component_owner(mp_handle)
				es := undo.edit_inspector_field_begin(&mp.blend_params, typeid_of([dynamic]motion.Motion_Blend_Param), "Remove Blend Parameter")
				undo.pop_owner()
				ordered_remove(&mp.blend_params, rem_bp)
				undo.edit_session_end(&es)
				inspector.mark_inspector_changed()
				_ = motion_studio_preview_now(w)
			}
			im.SetNextItemWidth(max(im.GetContentRegionAvail().x - 118, f32(60)))
			widgets.input_text_buf("##ms_new_bp", _studio.new_param_buf[:])
			im.SameLine()
			im.SetNextItemWidth(50)
			im.DragFloat("##ms_new_bpv", &_studio.new_param_val, 0.05, -100.0, 100.0, "%.2f")
			im.SameLine()
			if im.SmallButton("+##ms_add_bp") {
				nm := strings.trim_space(widgets.buf_str(_studio.new_param_buf[:]))
				if len(nm) > 0 {
					undo.push_component_owner(mp_handle)
					es := undo.edit_inspector_field_begin(&mp.blend_params, typeid_of([dynamic]motion.Motion_Blend_Param), "Add Blend Parameter")
					undo.pop_owner()
					if motion.motion_player_set_blend_param(mp, nm, _studio.new_param_val) {
						widgets.buf_clear(_studio.new_param_buf[:])
						_studio.new_param_val = 0
						inspector.mark_inspector_changed()
						_ = motion_studio_preview_now(w)
					}
					undo.edit_session_end(&es)
				}
			}
		} else if _studio.ms_bp_edit_active {
			undo.edit_session_end(&_studio.ms_bp_edit)
			_studio.ms_bp_edit_active = false
			_studio.ms_bp_edit_owner = {}
		}
	}

	im.Separator()
	if im.CollapsingHeader("Events & Gameplay Tags", {.DefaultOpen}) {
		im.SetNextItemWidth(max(im.GetContentRegionAvail().x - 62, f32(60)))
		widgets.input_text_buf("##new_ev_tag", _studio.new_ev_buf[:])
		im.SameLine()
		if im.SmallButton("+ Tag") {
			if motion_doc_add_event(&_studio.doc, widgets.buf_str(_studio.new_ev_buf[:]), _studio.playhead) {
				widgets.buf_clear(_studio.new_ev_buf[:])
			}
		}
		remove_ev := -1
		for &ev, ei in _studio.doc.events {
			im.PushIDInt(i32(ei))
			if im.SmallButton("X") {
				remove_ev = ei
			}
			im.SameLine()
			im.SetNextItemWidth(54)
			et := ev.time
			t_ch := im.DragFloat("##ev_t", &et, 0.01, 0.0, max(_studio.doc.duration, f32(60.0)), "%.2fs")
			if im.IsItemActivated() do motion_doc_push_undo(&_studio.doc)
			if t_ch {
				ev.time = max(et, f32(0.0))
				motion_doc_recompute_duration(&_studio.doc)
				_studio.doc.dirty = true
				_studio.doc.revision += 1
			}
			im.SameLine()
			im.SetNextItemWidth(44)
			ep := ev.payload_f32
			p_ch := im.DragFloat("##ev_p", &ep, 0.05, -1e4, 1e4, "%.1f")
			if im.IsItemActivated() do motion_doc_push_undo(&_studio.doc)
			if p_ch {
				ev.payload_f32 = ep
				_studio.doc.dirty = true
				_studio.doc.revision += 1
			}
			im.SameLine()
			if im.Selectable(widgets.temp_cstr(ev.name), false) {
				_studio.playhead = ev.time
				_studio.canvas.playhead_time = ev.time
				_ = motion_studio_preview_now(w)
			}
			im.PopID()
		}
		if remove_ev >= 0 {
			_ = motion_doc_remove_event(&_studio.doc, remove_ev)
		}
	}
}

@(private = "file")
_execute_pending_action :: proc() {
	act := _studio.pending_action
	_studio.pending_action = .None
	switch act {
	case .None:
	case .New_Rig_Seq:
		motion_studio_new_control_rig_sequence()
	case .Open_Path:
		_ = motion_studio_open_path(widgets.buf_str(_studio.pending_path[:]), force = true)
	case .Open_Guid:
		_ = motion_studio_open_guid(_studio.pending_guid, _studio.pending_target, force = true)
	}
}

@(private = "file")
_request_new_or_open :: proc(kind: _Pending_Action_Kind, path: string = "", guid: engine.Asset_GUID = {}, tgt: engine.Transform_Handle = {}) {
	if _studio.doc.loaded && _studio.doc.dirty {
		_studio.pending_action = kind
		widgets.buf_set(_studio.pending_path[:], path)
		_studio.pending_guid = guid
		_studio.pending_target = tgt
		_studio.open_unsaved_modal = true
		return
	}
	_studio.pending_action = kind
	widgets.buf_set(_studio.pending_path[:], path)
	_studio.pending_guid = guid
	_studio.pending_target = tgt
	_execute_pending_action()
}

@(editor_window={id="haati_motion_studio", title="Motion & Curve Studio", icon="ANIMATION", width=1180, height=540})
motion_studio_window_draw :: proc() {
	motion_studio_ensure_init()
	p := thm.palette()
	io := im.GetIO()
	w := engine.ctx_world()
	ent := _resolve_studio_target(w)

	if _studio.status_timer > 0 {
		_studio.status_timer = max(_studio.status_timer - io.DeltaTime, f32(0.0))
	}

	// Row 1: Document, Target, Auto-Key, Inversion, Save, Assign
	win_focused := im.IsWindowFocused(im.FocusedFlags_RootAndChildWindows)
	_studio.window_focused = win_focused
	_studio.focus_frame = gfx.frame_index

	im.PushStyleVarImVec2(.ItemSpacing, {5, 4})
	if im.SmallButton("New Rig Seq") {
		_request_new_or_open(.New_Rig_Seq)
	}

	mp_handle: engine.Handle
	mp: ^motion.MotionPlayer
	if ent != {} {
		h, ptr := engine.transform_get_comp(ent, motion.MotionPlayer)
		mp_handle = h.handle
		mp = ptr
	}
	has_mp_clip := mp != nil && !engine.asset_guid_is_empty(mp.clip)
	im.SameLine()
	im.BeginDisabled(!has_mp_clip)
	if im.SmallButton("Load Entity Clip") && mp != nil {
		_request_new_or_open(.Open_Guid, guid = mp.clip, tgt = ent)
	}
	im.EndDisabled()

	im.SameLine()
	im.SetNextItemWidth(200)
	widgets.input_text_buf("##save_path", _studio.save_path_buf[:])
	im.SameLine()
	save_lbl: cstring = "Save*" if _studio.doc.dirty else "Save"
	im.BeginDisabled(!_studio.doc.loaded)
	if im.SmallButton(save_lbl) && _studio.doc.loaded {
		_ = motion_studio_save_active()
	}
	im.SameLine()
	im.BeginDisabled(mp == nil)
	if im.SmallButton("Assign -> Entity") && mp != nil && _studio.doc.loaded {
		if _studio.doc.dirty || engine.asset_guid_is_empty(_studio.doc.source_guid) {
			if motion_studio_save_active() {
				asset_pipeline.asset_db_refresh()
				if g, g_ok := engine.asset_db_get_guid(_studio.doc.source_path); g_ok {
					_studio.doc.source_guid = engine.Asset_GUID(g)
				}
			}
		}
		if !engine.asset_guid_is_empty(_studio.doc.source_guid) {
			undo.push_component_owner(mp_handle)
			es := undo.edit_inspector_field_begin(&mp.clip, typeid_of(engine.Asset_GUID), "Assign Motion Clip")
			undo.pop_owner()
			mp.clip = _studio.doc.source_guid
			undo.edit_session_end(&es)
			inspector.mark_inspector_changed()
			_set_status("Assigned clip to MotionPlayer")
		} else {
			_set_status("Save inside project assets/ to assign")
		}
	}
	im.EndDisabled()
	im.SameLine()
	im.BeginDisabled(len(_studio.doc.undo_stack) == 0)
	if im.SmallButton("Undo") && len(_studio.doc.undo_stack) > 0 {
		_ = motion_studio_undo_active()
	}
	im.EndDisabled()

	im.SameLine()
	im.BeginDisabled(len(_studio.doc.redo_stack) == 0)
	if im.SmallButton("Redo") && len(_studio.doc.redo_stack) > 0 {
		_ = motion_studio_redo_active()
	}
	im.EndDisabled()
	im.EndDisabled()

	im.SameLine()
	auto_col := p.status_error if _studio.auto_key else im.Vec4{}
	if widgets.small_toggle_button(fmt.ctprintf("%s Auto-Key", icons.ICON_MD_RECORD), _studio.auto_key, auto_col) {
		_studio.auto_key = !_studio.auto_key
	}
	widgets.tooltip("Record keyframes automatically when dragging ControlRig gizmos at playhead")

	im.SameLine()
	im.BeginDisabled(ent == {})
	no_popup_or_mod := !im.IsPopupOpen("", im.PopupFlags_AnyPopupId) && !io.KeyCtrl && !io.KeyAlt
	if (im.SmallButton("Key Pose (K)") || (win_focused && !io.WantTextInput && no_popup_or_mod && im.IsKeyPressed(.K, false))) && ent != {} {
		_ = _key_full_rig_pose_at_playhead(w, ent)
	}
	im.EndDisabled()

	if _studio.doc.loaded && _studio.doc.kind == .Skeleton_Clip {
		im.SameLine()
		im.BeginDisabled(ent == {})
		if im.SmallButton("Convert -> Rig Seq") {
			_ = _convert_doc_to_rig_sequence(ent)
		}
		im.EndDisabled()
	}

	im.SameLine()
	im.BeginDisabled(!_studio.doc.loaded)
	if im.SmallButton("Simplify RDP") {
		motion_doc_push_undo(&_studio.doc)
		views := _build_track_views(context.temp_allocator)
		if ce.curve_editor_simplify_tracks(views, _studio.doc.sample_rate, _studio.simplify_tol) > 0 {
			_studio.doc.dirty = true
			_studio.doc.revision += 1
			_ = motion_studio_preview_now(w)
		}
	}
	im.EndDisabled()

	im.SameLine()
	if ent != {} {
		t_ent := engine.pool_get(&w.transforms, engine.Handle(ent))
		ename := t_ent != nil ? t_ent.name : "Entity"
		widgets.text_disabledf("Target: %s", ename)
		im.SameLine()
		if widgets.small_toggle_button("Pin", _studio.pin_target, p.accent) {
			_studio.pin_target = !_studio.pin_target
		}
	} else {
		widgets.text_disabled("No Rigged Target Selected")
	}

	if mp != nil {
		im.SameLine()
		cur_harm := len(mp.rig_eval_proc) > 0 ? mp.rig_eval_proc : "(None)"
		im.SetNextItemWidth(175)
		if im.BeginCombo("Harmonics##rig_eval_sel", strings.clone_to_cstring(cur_harm, context.temp_allocator)) {
			if im.Selectable("(None)##harm_none", len(mp.rig_eval_proc) == 0) && len(mp.rig_eval_proc) > 0 {
				undo.push_component_owner(mp_handle)
				es := undo.edit_inspector_field_begin(&mp.rig_eval_proc, typeid_of(string), "Body Harmonics")
				undo.pop_owner()
				motion.motion_player_set_rig_eval_proc(mp, "")
				undo.edit_session_end(&es)
				inspector.mark_inspector_changed()
				_ = motion_studio_preview_now(w)
			}
			rig_procs := motion.motion_list_rig_eval_procs(context.temp_allocator)
			for pn in rig_procs {
				sel := mp.rig_eval_proc == pn
				if im.Selectable(strings.clone_to_cstring(pn, context.temp_allocator), sel) && !sel {
					undo.push_component_owner(mp_handle)
					es := undo.edit_inspector_field_begin(&mp.rig_eval_proc, typeid_of(string), "Body Harmonics")
					undo.pop_owner()
					motion.motion_player_set_rig_eval_proc(mp, pn)
					undo.edit_session_end(&es)
					inspector.mark_inspector_changed()
					_ = motion_studio_preview_now(w)
				}
			}
			im.EndCombo()
		}
		widgets.tooltip("Assign a native Body Harmonics `@(event = \"rig_eval:...\")` evaluator to this MotionPlayer")
	}

	// Row 2: Transport & Clip Header
	if im.SmallButton("|<") {
		_studio.playhead = 0
		_studio.ping_pong_dir = 1
		_studio.canvas.playhead_time = 0
		_ = motion_studio_preview_now(w)
	}
	im.SameLine()
	if im.SmallButton("<") {
		_step_to_neighbor_key(false)
	}
	im.SameLine()
	if im.SmallButton("-1f") && _studio.doc.loaded {
		fps := _studio.doc.sample_rate > 1e-3 ? _studio.doc.sample_rate : f32(30.0)
		_studio.playhead = max(_studio.playhead - 1.0 / fps, f32(0.0))
		_studio.canvas.playhead_time = _studio.playhead
		_ = motion_studio_preview_now(w)
	}
	im.SameLine()
	play_lbl: cstring = "Pause" if _studio.playing else "Play"
	if widgets.small_toggle_button(play_lbl, _studio.playing, p.sim_running) || (win_focused && !io.WantTextInput && no_popup_or_mod && im.IsKeyPressed(.Space, false)) {
		if _studio.doc.loaded {
			_studio.playing = !_studio.playing
			_studio.hold_preview = true
		}
	}
	im.SameLine()
	if im.SmallButton("+1f") && _studio.doc.loaded {
		fps := _studio.doc.sample_rate > 1e-3 ? _studio.doc.sample_rate : f32(30.0)
		_studio.playhead, _, _, _ = motion.motion_advance_clip_clock(
			_studio.playhead,
			1.0 / fps,
			_studio.doc.duration,
			_studio.doc.wrap,
			&_studio.ping_pong_dir,
		)
		_studio.canvas.playhead_time = _studio.playhead
		_ = motion_studio_preview_now(w)
	}
	im.SameLine()
	if im.SmallButton(">") {
		_step_to_neighbor_key(true)
	}

	if _studio.doc.loaded {
		im.SameLine()
		im.SetNextItemWidth(92)
		wrap_lbl: cstring = "Clamp"
		switch _studio.doc.wrap {
		case .Clamp:     wrap_lbl = "Clamp"
		case .Loop:      wrap_lbl = "Loop"
		case .Ping_Pong: wrap_lbl = "Ping-Pong"
		}
		if im.BeginCombo("##wrap", wrap_lbl) {
			for wm in motion.Motion_Wrap_Mode {
				lbl: cstring = "Clamp"
				switch wm {
				case .Clamp:     lbl = "Clamp"
				case .Loop:      lbl = "Loop"
				case .Ping_Pong: lbl = "Ping-Pong"
				}
				if im.Selectable(lbl, _studio.doc.wrap == wm) {
					motion_doc_push_undo(&_studio.doc)
					_studio.doc.wrap = wm
					_studio.doc.dirty = true
					_studio.doc.revision += 1
				}
			}
			im.EndCombo()
		}

		im.SameLine()
		im.SetNextItemWidth(62)
		fps := _studio.doc.sample_rate
		fps_ch := im.DragFloat("FPS##ms_fps", &fps, 1.0, 1.0, 240.0, "%.0f")
		if im.IsItemActivated() do motion_doc_push_undo(&_studio.doc)
		if fps_ch {
			_studio.doc.sample_rate = clamp(fps, f32(1.0), f32(240.0))
			_studio.doc.dirty = true
			_studio.doc.revision += 1
		}

		im.SameLine()
		im.SetNextItemWidth(70)
		dur := _studio.doc.duration
		dur_ch := im.DragFloat("Dur##ms_dur", &dur, 0.02, 0.05, 600.0, "%.2fs")
		if im.IsItemActivated() do motion_doc_push_undo(&_studio.doc)
		if dur_ch {
			_studio.doc.duration = max(dur, f32(0.05))
			_studio.doc.dirty = true
			_studio.doc.revision += 1
		}

		im.SameLine()
		cur_frame := int(math.round(_studio.playhead * _studio.doc.sample_rate))
		kind_lbl: cstring = "RigSeq" if _studio.doc.kind == .Control_Rig_Sequence else "SkelClip"
		im.TextUnformatted(fmt.ctprintf("%s  t=%.3fs (f%d)", kind_lbl, _studio.playhead, cur_frame))
	}

	if _studio.status_timer > 0 {
		im.SameLine()
		widgets.text_colored(p.accent, widgets.buf_str(_studio.status_msg[:]))
	}
	im.PopStyleVar()

	if _studio.open_unsaved_modal {
		im.OpenPopup("Unsaved Motion Clip##ms_unsaved")
		_studio.open_unsaved_modal = false
	}
	if im.BeginPopupModal("Unsaved Motion Clip##ms_unsaved", nil, {.AlwaysAutoResize}) {
		im.TextUnformatted("Save changes to the current .motion clip before continuing?")
		im.Separator()
		if im.Button("Save & Continue") {
			if motion_studio_save_active() {
				im.CloseCurrentPopup()
				_execute_pending_action()
			}
		}
		im.SameLine()
		if im.Button("Discard Changes") {
			im.CloseCurrentPopup()
			_execute_pending_action()
		}
		im.SameLine()
		if im.Button("Cancel") {
			_studio.pending_action = .None
			im.CloseCurrentPopup()
		}
		im.EndPopup()
	}

	im.Separator()

	if !_studio.doc.loaded {
		im.Spacing()
		widgets.text_disabled("Double-click any .motion file in File Explorer, click 'Load Entity Clip', or click 'New Rig Seq' to author Control Rig animations.")
		return
	}

	// Playback advance & pre-render palette submission run in `motion_studio_apply_preview()`
	// BEFORE `draw_scene_view()`; here we only mark `preview_dirty` on interactive curve/scrub edits.

	// Split pane: Channel Tree (left) | Curve Graph Canvas (right)
	avail := im.GetContentRegionAvail()
	left_w := clamp(_studio.left_pane_w, f32(180.0), max(avail.x - 300.0, f32(200.0)))
	right_w := max(avail.x - left_w - widgets.SPLITTER_SIZE, f32(280.0))

	if im.BeginChild("##ms_channels", {left_w, avail.y}, {.Borders}) {
		_draw_channel_tree(w, mp_handle, mp)
	}
	im.EndChild()

	im.SameLine(0, 0)
	_ = widgets.splitter("##ms_split", true, &left_w, &right_w, 180.0, 280.0)
	_studio.left_pane_w = left_w
	im.SameLine(0, 0)

	if im.BeginChild("##ms_canvas", {right_w, avail.y}, {}) {
		views := _build_track_views(context.temp_allocator)
		ev_markers := make([]ce.Curve_Event_Marker, len(_studio.doc.events), context.temp_allocator)
		for ev, ei in _studio.doc.events {
			ev_markers[ei] = ce.Curve_Event_Marker{
				time  = ev.time,
				label = ev.name,
				color = p.status_warning,
			}
		}

		cfg := ce.DEFAULT_CURVE_EDITOR_CONFIG
		cfg.sample_rate = _studio.doc.sample_rate > 1e-3 ? _studio.doc.sample_rate : 30.0
		cfg.clamp_min_t = true
		cfg.min_t = 0.0
		cfg.height = max(im.GetContentRegionAvail().y, f32(180.0))
		cfg.on_before_edit = _on_curve_before_edit
		cfg.on_before_edit_ud = &_studio.doc

		_studio.canvas.playhead_time = _studio.playhead
		res := ce.curve_editor_draw("motion_curve_canvas", &_studio.canvas, views, cfg, ev_markers)
		if res.changed {
			motion_doc_recompute_duration(&_studio.doc)
			_studio.doc.dirty = true
			_studio.doc.revision += 1
			_studio.hold_preview = true
			_studio.preview_dirty = true
			_ = motion_studio_preview_now(w, 0.0, sync_rig_gizmos = false)
		}
		if res.playhead_scrubbed {
			_studio.playing = false
			_studio.playhead = max(res.playhead_time, f32(0.0))
			_studio.hold_preview = true
			_studio.preview_dirty = true
			_ = motion_studio_preview_now(w, 0.0, sync_rig_gizmos = false)
		}
	}
	im.EndChild()
}
