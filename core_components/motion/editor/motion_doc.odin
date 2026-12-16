package motion_editor

import "base:runtime"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "haati:engine"
import motion "haati:packages/motion"

MOTION_DOC_MAX_UNDO :: 64

Motion_Edit_Track :: struct {
	name:        string,
	target_kind: motion.Motion_Target_Kind,
	channel_id:  u16,
	target_hash: u64,
	norm_hash:   u64,
	flags:       u8,
	curve:       engine.F_Curve,
	visible:     bool,
	muted:       bool,
	locked:      bool,
	color:       [4]f32,
}

Motion_Edit_Event :: struct {
	name:        string,
	time:        f32,
	payload_f32: f32,
	flags:       u16,
}

Motion_Edit_Doc :: struct {
	allocator:            runtime.Allocator,
	source_path:          string,
	source_guid:          engine.Asset_GUID,
	name:                 string,
	kind:                 motion.Motion_Clip_Kind,
	wrap:                 motion.Motion_Wrap_Mode,
	sample_rate:          f32,
	duration:             f32,
	flags:                u16,
	source_skeleton_hash: u64,
	tracks:               [dynamic]Motion_Edit_Track,
	events:               [dynamic]Motion_Edit_Event,
	undo_stack:           [dynamic][]u8,
	redo_stack:           [dynamic][]u8,
	dirty:                bool,
	revision:             u64,
	loaded:               bool,
}

@(private = "file")
_track_default_color :: proc(name: string, kind: motion.Motion_Target_Kind, ch_id: u16) -> [4]f32 {
	if kind == .Bone_Pos_X || kind == .Bone_Rot_X || kind == .Bone_Scale_X || kind == .Residual_Rot_X {
		return {0.96, 0.38, 0.40, 1.0}
	}
	if kind == .Bone_Pos_Y || kind == .Bone_Rot_Y || kind == .Bone_Scale_Y || kind == .Residual_Rot_Y {
		return {0.32, 0.88, 0.52, 1.0}
	}
	if kind == .Bone_Pos_Z || kind == .Bone_Rot_Z || kind == .Bone_Scale_Z || kind == .Residual_Rot_Z {
		return {0.34, 0.72, 0.98, 1.0}
	}
	if kind == .Bone_Rot_W || kind == .Residual_Rot_W {
		return {0.96, 0.78, 0.30, 1.0}
	}
	if kind == .Control_Float && int(ch_id) < motion.CONTROL_CHANNEL_COUNT {
		cname := motion.control_channel_name(motion.Control_Channel_ID(ch_id))
		if strings.has_suffix(cname, ".x") do return {0.96, 0.38, 0.40, 1.0}
		if strings.has_suffix(cname, ".y") do return {0.32, 0.88, 0.52, 1.0}
		if strings.has_suffix(cname, ".z") do return {0.34, 0.72, 0.98, 1.0}
		if strings.has_suffix(cname, ".w") do return {0.96, 0.78, 0.30, 1.0}
	}
	if strings.has_suffix(name, ".x") do return {0.96, 0.38, 0.40, 1.0}
	if strings.has_suffix(name, ".y") do return {0.32, 0.88, 0.52, 1.0}
	if strings.has_suffix(name, ".z") do return {0.34, 0.72, 0.98, 1.0}
	if strings.has_suffix(name, ".w") do return {0.96, 0.78, 0.30, 1.0}
	return {0.74, 0.56, 0.98, 1.0}
}

@(private = "file")
_clear_history_stack :: proc(stack: ^[dynamic][]u8, alloc: runtime.Allocator) {
	if stack == nil do return
	for blob in stack^ {
		if len(blob) > 0 {
			delete(blob, alloc)
		}
	}
	clear(stack)
}

@(private = "file")
_doc_alloc :: #force_inline proc(doc: ^Motion_Edit_Doc) -> runtime.Allocator {
	if doc != nil && doc.allocator.procedure != nil do return doc.allocator
	return runtime.default_allocator()
}

motion_doc_init :: proc(doc: ^Motion_Edit_Doc, alloc: runtime.Allocator = {}) {
	if doc == nil do return
	eff_alloc := alloc if alloc.procedure != nil else runtime.default_allocator()
	prev_alloc := context.allocator
	context.allocator = eff_alloc
	defer context.allocator = prev_alloc

	doc^ = {
		allocator   = eff_alloc,
		sample_rate = 30.0,
		wrap        = .Loop,
		tracks      = make([dynamic]Motion_Edit_Track, 0, 32, eff_alloc),
		events      = make([dynamic]Motion_Edit_Event, 0, 8, eff_alloc),
		undo_stack  = make([dynamic][]u8, 0, 16, eff_alloc),
		redo_stack  = make([dynamic][]u8, 0, 16, eff_alloc),
	}
}

motion_doc_clear :: proc(doc: ^Motion_Edit_Doc, clear_history := true) {
	if doc == nil do return
	alloc := _doc_alloc(doc)
	prev_alloc := context.allocator
	context.allocator = alloc
	defer context.allocator = prev_alloc

	for &tr in doc.tracks {
		if len(tr.name) > 0 do delete(tr.name, alloc)
		delete(tr.curve.keys)
	}
	clear(&doc.tracks)

	for &ev in doc.events {
		if len(ev.name) > 0 do delete(ev.name, alloc)
	}
	clear(&doc.events)

	if clear_history {
		_clear_history_stack(&doc.undo_stack, alloc)
		_clear_history_stack(&doc.redo_stack, alloc)
		if len(doc.source_path) > 0 {
			delete(doc.source_path, alloc)
			doc.source_path = ""
		}
		if len(doc.name) > 0 {
			delete(doc.name, alloc)
			doc.name = ""
		}
		doc.source_guid = {}
	}
	doc.duration = 0
	doc.sample_rate = 30.0
	doc.flags = 0
	doc.source_skeleton_hash = 0
	doc.dirty = false
	doc.loaded = false
}

motion_doc_destroy :: proc(doc: ^Motion_Edit_Doc) {
	if doc == nil do return
	motion_doc_clear(doc, clear_history = true)
	alloc := _doc_alloc(doc)
	prev_alloc := context.allocator
	context.allocator = alloc
	defer context.allocator = prev_alloc

	delete(doc.tracks)
	delete(doc.events)
	delete(doc.undo_stack)
	delete(doc.redo_stack)
	doc^ = {}
}

motion_doc_recompute_duration :: proc(doc: ^Motion_Edit_Doc) {
	if doc == nil do return
	max_t := f32(0.0)
	for tr in doc.tracks {
		n := len(tr.curve.keys)
		if n > 0 && tr.curve.keys[n - 1].t > max_t {
			max_t = tr.curve.keys[n - 1].t
		}
	}
	for ev in doc.events {
		if ev.time > max_t do max_t = ev.time
	}
	if max_t > doc.duration {
		doc.duration = max_t
	}
}

@(private = "file")
_Track_UI_State :: struct {
	visible: bool,
	muted:   bool,
	locked:  bool,
}

@(private = "file")
_capture_ui_states :: proc(doc: ^Motion_Edit_Doc, alloc := context.temp_allocator) -> (states: []_Track_UI_State, kinds: []motion.Motion_Target_Kind, chs: []u16, names: []string) {
	n := len(doc.tracks)
	states = make([]_Track_UI_State, n, alloc)
	kinds = make([]motion.Motion_Target_Kind, n, alloc)
	chs = make([]u16, n, alloc)
	names = make([]string, n, alloc)
	for tr, i in doc.tracks {
		states[i] = {visible = tr.visible, muted = tr.muted, locked = tr.locked}
		kinds[i] = tr.target_kind
		chs[i] = tr.channel_id
		names[i] = strings.clone(tr.name, alloc)
	}
	return
}

motion_doc_load_from_clip :: proc(
	doc:           ^Motion_Edit_Doc,
	clip:          ^motion.Motion_Clip,
	name:          string,
	guid:          engine.Asset_GUID = {},
	path:          string = "",
	clear_history := true,
) -> bool {
	if doc == nil || clip == nil do return false
	alloc := _doc_alloc(doc)
	prev_alloc := context.allocator
	context.allocator = alloc
	defer context.allocator = prev_alloc

	motion_doc_clear(doc, clear_history)
	if clear_history {
		doc.source_guid = guid
		if len(path) > 0 do doc.source_path = strings.clone(path, alloc)
		if len(name) > 0 do doc.name = strings.clone(name, alloc)
	} else if len(doc.name) == 0 && len(name) > 0 {
		doc.name = strings.clone(name, alloc)
	}

	doc.kind = clip.kind
	doc.wrap = clip.wrap
	doc.sample_rate = clip.sample_rate > 0 ? clip.sample_rate : 30.0
	doc.duration = clip.duration
	doc.flags = clip.flags
	doc.source_skeleton_hash = clip.source_skeleton_hash

	for tr, ti in clip.tracks {
		tname := motion.motion_clip_track_name(clip, tr)
		if len(tname) == 0 && tr.target_kind == .Control_Float && int(tr.channel_id) < motion.CONTROL_CHANNEL_COUNT {
			tname = motion.control_channel_name(motion.Control_Channel_ID(tr.channel_id))
		}
		k_slice := clip.keys[int(tr.first_key):int(tr.first_key) + int(tr.key_count)]
		keys_dyn := make([dynamic]engine.F_Curve_Key, len(k_slice), alloc)
		if len(k_slice) > 0 {
			copy(keys_dyn[:], k_slice)
		}
		def_vis := ti < 6
		append(&doc.tracks, Motion_Edit_Track{
			name        = strings.clone(tname, alloc),
			target_kind = tr.target_kind,
			channel_id  = tr.channel_id,
			target_hash = tr.target_hash,
			norm_hash   = tr.norm_hash,
			flags       = tr.flags,
			curve       = engine.F_Curve{
				keys        = keys_dyn,
				pre_extrap  = tr.pre_extrap,
				post_extrap = tr.post_extrap,
			},
			visible = def_vis,
			color   = _track_default_color(tname, tr.target_kind, tr.channel_id),
		})
	}

	for ev in clip.events {
		ename := motion.motion_clip_event_name(clip, ev)
		if len(ename) == 0 do continue
		append(&doc.events, Motion_Edit_Event{
			name        = strings.clone(ename, alloc),
			time        = ev.time,
			payload_f32 = ev.payload_f32,
			flags       = ev.flags,
		})
	}

	doc.loaded = true
	doc.revision += 1
	return true
}

motion_doc_load_from_bytes :: proc(
	doc:           ^Motion_Edit_Doc,
	raw_htmot:     []u8,
	name:          string,
	guid:          engine.Asset_GUID = {},
	path:          string = "",
	clear_history := true,
) -> bool {
	if doc == nil || len(raw_htmot) == 0 do return false
	alloc := _doc_alloc(doc)
	prev_alloc := context.allocator
	context.allocator = alloc
	defer context.allocator = prev_alloc

	clip, ok := motion.motion_clip_decode(raw_htmot, context.temp_allocator)
	if !ok do return false
	defer motion.motion_clip_destroy(&clip)

	return motion_doc_load_from_clip(doc, &clip, name, guid, path, clear_history)
}

motion_doc_load_from_file :: proc(doc: ^Motion_Edit_Doc, path: string) -> bool {
	if doc == nil || len(path) == 0 do return false
	raw, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(raw) == 0 do return false

	guid := engine.Asset_GUID{}
	if g, g_ok := engine.asset_db_get_guid(path); g_ok {
		guid = engine.Asset_GUID(g)
	}
	base_name := filepath.base(path)
	return motion_doc_load_from_bytes(doc, raw, base_name, guid, path, clear_history = true)
}

motion_doc_new_control_rig_sequence :: proc(
	doc:         ^Motion_Edit_Doc,
	name:        string = "New_Rig_Sequence",
	duration:    f32 = 2.0,
	sample_rate: f32 = 30.0,
) {
	if doc == nil do return
	alloc := _doc_alloc(doc)
	prev_alloc := context.allocator
	context.allocator = alloc
	defer context.allocator = prev_alloc

	motion_doc_clear(doc, clear_history = true)
	doc.name = strings.clone(name, alloc)
	doc.kind = .Control_Rig_Sequence
	doc.wrap = .Loop
	doc.sample_rate = sample_rate > 0 ? sample_rate : 30.0
	doc.duration = max(duration, f32(0.1))

	seed_channels := [?]motion.Control_Channel_ID{
		.Pelvis_Pos_X, .Pelvis_Pos_Y, .Pelvis_Pos_Z,
		.Left_Foot_Pos_X, .Left_Foot_Pos_Y, .Left_Foot_Pos_Z,
		.Right_Foot_Pos_X, .Right_Foot_Pos_Y, .Right_Foot_Pos_Z,
		.Left_Hand_Pos_X, .Left_Hand_Pos_Y, .Left_Hand_Pos_Z,
		.Right_Hand_Pos_X, .Right_Hand_Pos_Y, .Right_Hand_Pos_Z,
	}
	def_cf := motion.control_frame_default()
	for ch, idx in seed_channels {
		cname := motion.control_channel_name(ch)
		v0 := motion.control_frame_get_channel(&def_cf, ch)
		keys := make([dynamic]engine.F_Curve_Key, 1, alloc)
		keys[0] = engine.F_Curve_Key{
			t           = 0,
			value       = v0,
			interp      = .Bezier,
			handle_mode = .Auto_Clamped,
		}
		engine.fcurve_recompute_handles(keys[:])
		append(&doc.tracks, Motion_Edit_Track{
			name        = strings.clone(cname, alloc),
			target_kind = .Control_Float,
			channel_id  = u16(ch),
			target_hash = u64(ch),
			norm_hash   = u64(motion.control_channel_group(ch)),
			curve       = engine.F_Curve{keys = keys},
			visible     = idx < 3,
			color       = _track_default_color(cname, .Control_Float, u16(ch)),
		})
	}

	doc.loaded = true
	doc.dirty = true
	doc.revision += 1
}

motion_doc_encode :: proc(doc: ^Motion_Edit_Doc, alloc := context.temp_allocator, include_muted := true) -> []u8 {
	if doc == nil || !doc.loaded do return nil
	builder: motion.Motion_Clip_Builder
	motion.motion_clip_builder_init(
		&builder,
		kind                 = doc.kind,
		wrap                 = doc.wrap,
		sample_rate          = doc.sample_rate > 0 ? doc.sample_rate : 30.0,
		source_skeleton_hash = doc.source_skeleton_hash,
		alloc                = context.temp_allocator,
	)
	defer motion.motion_clip_builder_destroy(&builder)
	builder.duration = max(doc.duration, f32(0.0))
	builder.flags = doc.flags

	for &tr in doc.tracks {
		if !include_muted && tr.muted do continue
		if len(tr.curve.keys) == 0 do continue
		engine.fcurve_sort_keys(tr.curve.keys[:])
		motion.motion_clip_builder_add_track(
			&builder,
			tr.name,
			tr.target_kind,
			tr.curve.keys[:],
			channel_id  = tr.channel_id,
			target_hash = tr.target_hash,
			norm_hash   = tr.norm_hash,
			pre_extrap  = tr.curve.pre_extrap,
			post_extrap = tr.curve.post_extrap,
			flags       = tr.flags,
		)
	}
	for ev in doc.events {
		if len(ev.name) > 0 {
			motion.motion_clip_builder_add_event(&builder, ev.name, ev.time, ev.payload_f32, ev.flags)
		}
	}
	if doc.duration > builder.duration {
		builder.duration = doc.duration
	}
	return motion.motion_clip_encode(&builder, alloc)
}

motion_doc_save_to_file :: proc(doc: ^Motion_Edit_Doc, out_path: string) -> bool {
	if doc == nil || !doc.loaded || len(out_path) == 0 do return false
	if !engine.path_is_writable_in_active_project(out_path) do return false
	blob := motion_doc_encode(doc, context.temp_allocator, include_muted = true)
	if len(blob) == 0 do return false
	if !engine.os_write_file_atomic(out_path, blob) do return false

	alloc := _doc_alloc(doc)
	prev_alloc := context.allocator
	context.allocator = alloc
	defer context.allocator = prev_alloc

	path_changed := !engine.paths_equal(doc.source_path, out_path)
	if path_changed {
		if len(doc.source_path) > 0 do delete(doc.source_path, alloc)
		doc.source_path = strings.clone(out_path, alloc)
		base := filepath.base(out_path)
		if len(doc.name) > 0 do delete(doc.name, alloc)
		doc.name = strings.clone(base, alloc)
		// Clear stale GUID (e.g. embedded glTF sub-clip or previous file) before re-resolving new path.
		doc.source_guid = {}
	}
	doc.dirty = false
	engine.asset_db_request_refresh()
	_ = engine.asset_pipeline_request_import(out_path, force = true)
	if g, g_ok := engine.asset_db_get_guid(out_path); g_ok {
		doc.source_guid = engine.Asset_GUID(g)
	}
	if !engine.asset_guid_is_empty(doc.source_guid) {
		motion.motion_clip_reimported(doc.source_guid)
	}
	return true
}

// Builds a direct in-RAM `Motion_Clip` view on `alloc` (typically `context.temp_allocator`)
// for real-time curve-drag / scrub preview without HTMOT001 binary encode/checksum/decode.
motion_doc_build_temp_clip :: proc(
	doc:           ^Motion_Edit_Doc,
	alloc := context.temp_allocator,
	include_muted := false,
) -> (clip: motion.Motion_Clip, ok: bool) {
	if doc == nil || !doc.loaded do return {}, false
	active_tracks := 0
	total_keys := 0
	for &tr in doc.tracks {
		if !include_muted && tr.muted do continue
		if len(tr.curve.keys) == 0 do continue
		active_tracks += 1
		total_keys += len(tr.curve.keys)
	}
	tracks := make([]motion.Motion_Track_Desc, active_tracks, alloc)
	keys := make([]engine.F_Curve_Key, total_keys, alloc)
	ti := 0
	ki := 0
	for &tr in doc.tracks {
		if !include_muted && tr.muted do continue
		nk := len(tr.curve.keys)
		if nk == 0 do continue
		engine.fcurve_sort_keys(tr.curve.keys[:])
		copy(keys[ki:ki + nk], tr.curve.keys[:])
		tracks[ti] = motion.Motion_Track_Desc{
			target_hash = tr.target_hash,
			norm_hash   = tr.norm_hash,
			first_key   = u32(ki),
			key_count   = u32(nk),
			target_kind = tr.target_kind,
			pre_extrap  = tr.curve.pre_extrap,
			post_extrap = tr.curve.post_extrap,
			flags       = tr.flags,
			channel_id  = tr.channel_id,
		}
		ti += 1
		ki += nk
	}
	return motion.Motion_Clip{
		tracks               = tracks,
		keys                 = keys,
		duration             = max(doc.duration, f32(0.0)),
		sample_rate          = doc.sample_rate > 0 ? doc.sample_rate : 30.0,
		kind                 = doc.kind,
		wrap                 = doc.wrap,
		flags                = doc.flags,
		source_skeleton_hash = doc.source_skeleton_hash,
	}, true
}

motion_doc_push_undo :: proc(doc: ^Motion_Edit_Doc) {
	if doc == nil || !doc.loaded do return
	alloc := _doc_alloc(doc)
	prev_alloc := context.allocator
	context.allocator = alloc
	defer context.allocator = prev_alloc

	snap := motion_doc_encode(doc, alloc, include_muted = true)
	if len(snap) == 0 do return
	_clear_history_stack(&doc.redo_stack, alloc)
	if len(doc.undo_stack) >= MOTION_DOC_MAX_UNDO {
		delete(doc.undo_stack[0], alloc)
		ordered_remove(&doc.undo_stack, 0)
	}
	append(&doc.undo_stack, snap)
}

@(private = "file")
_apply_history_snapshot :: proc(doc: ^Motion_Edit_Doc, raw: []u8) -> bool {
	alloc := _doc_alloc(doc)
	prev_alloc := context.allocator
	context.allocator = alloc
	defer context.allocator = prev_alloc

	ui_states, ui_kinds, ui_chs, ui_names := _capture_ui_states(doc, context.temp_allocator)
	kept_name := strings.clone(doc.name, context.temp_allocator)

	ok := motion_doc_load_from_bytes(doc, raw, kept_name, doc.source_guid, doc.source_path, clear_history = false)
	if !ok do return false

	for &tr in doc.tracks {
		for st, si in ui_states {
			if ui_kinds[si] == tr.target_kind && ui_chs[si] == tr.channel_id && ui_names[si] == tr.name {
				tr.visible = st.visible
				tr.muted = st.muted
				tr.locked = st.locked
				break
			}
		}
	}
	doc.dirty = true
	return true
}

motion_doc_undo :: proc(doc: ^Motion_Edit_Doc) -> bool {
	if doc == nil || len(doc.undo_stack) == 0 do return false
	alloc := _doc_alloc(doc)
	prev_alloc := context.allocator
	context.allocator = alloc
	defer context.allocator = prev_alloc

	cur_snap := motion_doc_encode(doc, alloc, include_muted = true)
	idx := len(doc.undo_stack) - 1
	target_snap := doc.undo_stack[idx]
	ordered_remove(&doc.undo_stack, idx)
	defer delete(target_snap, alloc)

	if !_apply_history_snapshot(doc, target_snap) {
		if len(cur_snap) > 0 do delete(cur_snap, alloc)
		return false
	}
	if len(cur_snap) > 0 do append(&doc.redo_stack, cur_snap)
	return true
}

motion_doc_redo :: proc(doc: ^Motion_Edit_Doc) -> bool {
	if doc == nil || len(doc.redo_stack) == 0 do return false
	alloc := _doc_alloc(doc)
	prev_alloc := context.allocator
	context.allocator = alloc
	defer context.allocator = prev_alloc

	cur_snap := motion_doc_encode(doc, alloc, include_muted = true)
	idx := len(doc.redo_stack) - 1
	target_snap := doc.redo_stack[idx]
	ordered_remove(&doc.redo_stack, idx)
	defer delete(target_snap, alloc)

	if !_apply_history_snapshot(doc, target_snap) {
		if len(cur_snap) > 0 do delete(cur_snap, alloc)
		return false
	}
	if len(cur_snap) > 0 do append(&doc.undo_stack, cur_snap)
	return true
}

@(private = "file")
_find_or_add_control_track :: proc(doc: ^Motion_Edit_Doc, ch: motion.Control_Channel_ID) -> int {
	ch_u16 := u16(ch)
	for tr, i in doc.tracks {
		if tr.target_kind == .Control_Float && tr.channel_id == ch_u16 {
			return i
		}
	}
	alloc := _doc_alloc(doc)
	cname := motion.control_channel_name(ch)
	append(&doc.tracks, Motion_Edit_Track{
		name        = strings.clone(cname, alloc),
		target_kind = .Control_Float,
		channel_id  = ch_u16,
		target_hash = u64(ch_u16),
		norm_hash   = u64(motion.control_channel_group(ch)),
		curve       = engine.F_Curve{keys = make([dynamic]engine.F_Curve_Key, 0, 8, alloc)},
		visible     = true,
		color       = _track_default_color(cname, .Control_Float, ch_u16),
	})
	return len(doc.tracks) - 1
}

@(private = "file")
_quat_channel_group :: proc(id: motion.Control_Channel_ID) -> (x_id: motion.Control_Channel_ID, comp_idx: int, ok: bool) {
	#partial switch id {
	case .Pelvis_Rot_X ..= .Pelvis_Rot_W:
		return .Pelvis_Rot_X, int(id) - int(motion.Control_Channel_ID.Pelvis_Rot_X), true
	case .Spine_Rot_X ..= .Spine_Rot_W:
		return .Spine_Rot_X, int(id) - int(motion.Control_Channel_ID.Spine_Rot_X), true
	case .Chest_Rot_X ..= .Chest_Rot_W:
		return .Chest_Rot_X, int(id) - int(motion.Control_Channel_ID.Chest_Rot_X), true
	case .Head_Rot_X ..= .Head_Rot_W:
		return .Head_Rot_X, int(id) - int(motion.Control_Channel_ID.Head_Rot_X), true
	case .Left_Foot_Rot_X ..= .Left_Foot_Rot_W:
		return .Left_Foot_Rot_X, int(id) - int(motion.Control_Channel_ID.Left_Foot_Rot_X), true
	case .Right_Foot_Rot_X ..= .Right_Foot_Rot_W:
		return .Right_Foot_Rot_X, int(id) - int(motion.Control_Channel_ID.Right_Foot_Rot_X), true
	case .Left_Hand_Rot_X ..= .Left_Hand_Rot_W:
		return .Left_Hand_Rot_X, int(id) - int(motion.Control_Channel_ID.Left_Hand_Rot_X), true
	case .Right_Hand_Rot_X ..= .Right_Hand_Rot_W:
		return .Right_Hand_Rot_X, int(id) - int(motion.Control_Channel_ID.Right_Hand_Rot_X), true
	}
	return .Pelvis_Rot_X, 0, false
}

// Records canonical Control_Channel_ID keyframes at `time`, preserving quaternion
// double-cover hemisphere continuity across X/Y/Z/W batches.
motion_doc_record_control_channels :: proc(
	doc:         ^Motion_Edit_Doc,
	time:        f32,
	channel_ids: []u16,
	values:      []f32,
	push_undo := true,
) -> int {
	if doc == nil || len(channel_ids) == 0 || len(channel_ids) != len(values) do return 0
	alloc := _doc_alloc(doc)
	prev_alloc := context.allocator
	context.allocator = alloc
	defer context.allocator = prev_alloc

	if !doc.loaded {
		motion_doc_new_control_rig_sequence(doc)
	}
	if push_undo {
		motion_doc_push_undo(doc)
	}
	doc.kind = .Control_Rig_Sequence

	rec_t := max(time, f32(0.0))
	adj_vals := make([]f32, len(values), context.temp_allocator)
	copy(adj_vals, values)

	// Maintain quaternion hemisphere continuity when all 4 channels (X,Y,Z,W) are written together.
	bases := [8]motion.Control_Channel_ID{
		.Pelvis_Rot_X, .Spine_Rot_X, .Chest_Rot_X, .Head_Rot_X,
		.Left_Foot_Rot_X, .Right_Foot_Rot_X, .Left_Hand_Rot_X, .Right_Hand_Rot_X,
	}
	for b in bases {
		slots := [4]int{-1, -1, -1, -1}
		for cid, idx in channel_ids {
			if int(cid) >= motion.CONTROL_CHANNEL_COUNT do continue
			qb, comp, is_q := _quat_channel_group(motion.Control_Channel_ID(cid))
			if is_q && qb == b {
				slots[comp] = idx
			}
		}
		if slots[0] >= 0 && slots[1] >= 0 && slots[2] >= 0 && slots[3] >= 0 {
			new_q := [4]f32{adj_vals[slots[0]], adj_vals[slots[1]], adj_vals[slots[2]], adj_vals[slots[3]]}
			prev_q := [4]f32{0, 0, 0, 1}
			has_prev := false
			for ci in 0 ..< 4 {
				ch_u16 := u16(int(b) + ci)
				for tr in doc.tracks {
					if tr.target_kind == .Control_Float && tr.channel_id == ch_u16 && len(tr.curve.keys) > 0 {
						ref_t := rec_t - 1e-3
						if rec_t <= tr.curve.keys[0].t {
							ref_t = tr.curve.keys[0].t
						}
						prev_q[ci] = engine.fcurve_eval_slice(tr.curve.keys[:], ref_t, tr.curve.pre_extrap, tr.curve.post_extrap)
						has_prev = true
						break
					}
				}
			}
			if has_prev {
				dot := new_q.x * prev_q.x + new_q.y * prev_q.y + new_q.z * prev_q.z + new_q.w * prev_q.w
				if dot < 0 {
					for s_idx in slots {
						adj_vals[s_idx] = -adj_vals[s_idx]
					}
				}
			}
		}
	}

	recorded := 0
	for cid, idx in channel_ids {
		if int(cid) >= motion.CONTROL_CHANNEL_COUNT do continue
		v := adj_vals[idx]
		if math.is_nan(v) || math.is_inf(v, 0) do continue
		ti := _find_or_add_control_track(doc, motion.Control_Channel_ID(cid))
		k := engine.F_Curve_Key{
			t           = rec_t,
			value       = v,
			interp      = .Bezier,
			handle_mode = .Auto_Clamped,
		}
		_ = engine.fcurve_insert_key(&doc.tracks[ti].curve, k, merge_eps = 1e-3)
		recorded += 1
	}

	if recorded > 0 {
		motion_doc_recompute_duration(doc)
		doc.dirty = true
		doc.revision += 1
	}
	return recorded
}

motion_doc_add_event :: proc(doc: ^Motion_Edit_Doc, name: string, time: f32, payload_f32: f32 = 0, push_undo := true) -> bool {
	if doc == nil || !doc.loaded do return false
	trimmed := strings.trim_space(name)
	if len(trimmed) == 0 do return false

	alloc := _doc_alloc(doc)
	prev_alloc := context.allocator
	context.allocator = alloc
	defer context.allocator = prev_alloc

	if push_undo do motion_doc_push_undo(doc)
	append(&doc.events, Motion_Edit_Event{
		name        = strings.clone(trimmed, alloc),
		time        = max(time, f32(0.0)),
		payload_f32 = payload_f32,
	})
	motion_doc_recompute_duration(doc)
	doc.dirty = true
	doc.revision += 1
	return true
}

motion_doc_remove_event :: proc(doc: ^Motion_Edit_Doc, idx: int, push_undo := true) -> bool {
	if doc == nil || idx < 0 || idx >= len(doc.events) do return false
	alloc := _doc_alloc(doc)
	prev_alloc := context.allocator
	context.allocator = alloc
	defer context.allocator = prev_alloc

	if push_undo do motion_doc_push_undo(doc)
	if len(doc.events[idx].name) > 0 {
		delete(doc.events[idx].name, alloc)
	}
	ordered_remove(&doc.events, idx)
	doc.dirty = true
	doc.revision += 1
	return true
}

motion_doc_add_control_track :: proc(doc: ^Motion_Edit_Doc, ch: motion.Control_Channel_ID, push_undo := true) -> int {
	if doc == nil || !doc.loaded do return -1
	for &tr, idx in doc.tracks {
		if tr.target_kind == .Control_Float && tr.channel_id == u16(ch) {
			tr.visible = true
			return idx
		}
	}
	if push_undo do motion_doc_push_undo(doc)
	idx := _find_or_add_control_track(doc, ch)
	if idx >= 0 && idx < len(doc.tracks) {
		alloc := _doc_alloc(doc)
		prev_alloc := context.allocator
		context.allocator = alloc
		defer context.allocator = prev_alloc
		def_cf := motion.control_frame_default()
		v0 := motion.control_frame_get_channel(&def_cf, ch)
		_ = engine.fcurve_insert_key(&doc.tracks[idx].curve, engine.F_Curve_Key{
			t           = 0,
			value       = v0,
			interp      = .Bezier,
			handle_mode = .Auto_Clamped,
		})
		doc.tracks[idx].visible = true
		doc.dirty = true
		doc.revision += 1
	}
	return idx
}

motion_doc_add_user_track :: proc(doc: ^Motion_Edit_Doc, name: string, push_undo := true) -> int {
	if doc == nil || !doc.loaded do return -1
	trimmed := strings.trim_space(name)
	if len(trimmed) == 0 do return -1
	alloc := _doc_alloc(doc)
	prev_alloc := context.allocator
	context.allocator = alloc
	defer context.allocator = prev_alloc

	if push_undo do motion_doc_push_undo(doc)
	keys := make([dynamic]engine.F_Curve_Key, 1, alloc)
	keys[0] = engine.F_Curve_Key{t = 0, value = 0, interp = .Bezier, handle_mode = .Auto_Clamped}
	engine.fcurve_recompute_handles(keys[:])
	append(&doc.tracks, Motion_Edit_Track{
		name        = strings.clone(trimmed, alloc),
		target_kind = .User_Curve,
		target_hash = engine.mesh_hash_lower_fnv1a64(trimmed),
		curve       = engine.F_Curve{keys = keys},
		visible     = true,
		color       = _track_default_color(trimmed, .User_Curve, 0),
	})
	doc.dirty = true
	doc.revision += 1
	return len(doc.tracks) - 1
}

motion_doc_remove_track :: proc(doc: ^Motion_Edit_Doc, idx: int, push_undo := true) -> bool {
	if doc == nil || !doc.loaded || idx < 0 || idx >= len(doc.tracks) do return false
	alloc := _doc_alloc(doc)
	prev_alloc := context.allocator
	context.allocator = alloc
	defer context.allocator = prev_alloc

	if push_undo do motion_doc_push_undo(doc)
	if len(doc.tracks[idx].name) > 0 do delete(doc.tracks[idx].name, alloc)
	delete(doc.tracks[idx].curve.keys)
	ordered_remove(&doc.tracks, idx)
	motion_doc_recompute_duration(doc)
	doc.dirty = true
	doc.revision += 1
	return true
}
