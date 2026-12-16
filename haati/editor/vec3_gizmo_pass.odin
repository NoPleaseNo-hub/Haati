package editor

// Scene 3D Viewport interactive pass for Inspector-pinned `[3]f32` vector diamond gizmos.
// Any `[3]f32` vector field (on a component OR exposed in a Blueprint) can be toggled into
// the Scene 3D Viewport as a clickable 3D diamond handle with a dedicated translate gizmo,
// full Undo support, and prefab/Blueprint override tracking.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"
import "haati:editor/handles"
import "haati:editor/inspector"
import vs "haati:editor/visual_script"
import "haati:engine"
import "haati:engine/gizmos"
import hot "haati:engine/hot_api"
import "undo"

@(private = "file")
_vec3_gizmo_edit: undo.Edit_Session

@(private = "file")
_vec3_gizmo_dragging: bool

@(private = "file")
_Vec3_Free_Drag_State :: struct {
	armed_id:    u64,
	dragging_id: u64,
	start_world: [3]f32,
	base_delta:  [3]f32,
	undo_active: bool,
}

@(private = "file")
_vec3_free_drag: _Vec3_Free_Drag_State

@(private = "file")
_last_vec3_scene_active: engine.Transform_Handle

@(private = "file")
_Vec3_BB_Slot :: struct {
	bb:        engine.VG_Runtime_Blackboard,
	graph_ptr: ^engine.Visual_Graph,
	var_count: int,
	next_uid:  int,
	owner:     engine.Transform_Handle,
	overrides: string,
	last_use:  u64,
}

@(private = "file")
_vec3_bb_slots: [8]_Vec3_BB_Slot

@(private = "file")
_vec3_bb_use_clock: u64

vec3_gizmo_shutdown :: proc() {
	undo.edit_session_abort(&_vec3_gizmo_edit)
	_vec3_gizmo_dragging = false
	_vec3_free_drag = {}
	for &slot in _vec3_bb_slots {
		if slot.bb.initialized {
			engine.vg_destroy_blackboard(&slot.bb)
		}
		if slot.overrides != "" {
			delete(slot.overrides, runtime.default_allocator())
		}
		slot = {}
	}
	_vec3_bb_use_clock = 0
}

@(private = "file")
_vec3_bb_get_cached :: proc(r: ^engine.VisualScriptRunner, g: ^engine.Visual_Graph) -> ^engine.VG_Runtime_Blackboard {
	_vec3_bb_use_clock += 1
	// 1. Check for exact hit across all 8 LRU slots (prevents thrashing when >=2 entities have pinned vec3 gizmos)
	for &slot in _vec3_bb_slots {
		if slot.bb.initialized &&
		   slot.owner == r.owner &&
		   slot.graph_ptr == g &&
		   slot.var_count == len(g.variables) &&
		   slot.next_uid == g.next_uid &&
		   slot.overrides == r.instance_overrides {
			slot.last_use = _vec3_bb_use_clock
			return &slot.bb
		}
	}
	// 2. Reuse matching owner slot if stale, else pick an empty or least-recently-used slot
	pick := 0
	oldest := max(u64)
	for i in 0 ..< len(_vec3_bb_slots) {
		if _vec3_bb_slots[i].bb.initialized && _vec3_bb_slots[i].owner == r.owner {
			pick = i
			break
		}
		if !_vec3_bb_slots[i].bb.initialized {
			pick = i
			break
		}
		if _vec3_bb_slots[i].last_use < oldest {
			oldest = _vec3_bb_slots[i].last_use
			pick = i
		}
	}
	slot := &_vec3_bb_slots[pick]
	if slot.bb.initialized {
		engine.vg_destroy_blackboard(&slot.bb)
	}
	if slot.overrides != "" {
		delete(slot.overrides, runtime.default_allocator())
		slot.overrides = ""
	}
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	engine.vg_sync_blackboard(g, &slot.bb)
	if r.instance_overrides != "" {
		engine.vg_apply_instance_overrides(g, &slot.bb, r.instance_overrides)
		slot.overrides = strings.clone(r.instance_overrides, runtime.default_allocator())
	}
	context.allocator = prev_a
	slot.graph_ptr = g
	slot.var_count = len(g.variables)
	slot.next_uid  = g.next_uid
	slot.owner     = r.owner
	slot.last_use  = _vec3_bb_use_clock
	return &slot.bb
}

@(private = "file")
_VEC3_COLOR_LOCAL :: [4]f32{0.22, 0.86, 1.0, 0.96}

@(private = "file")
_VEC3_COLOR_WORLD :: [4]f32{1.0, 0.74, 0.22, 0.96}

@(private = "file")
_VEC3_COLOR_DIR :: [4]f32{0.35, 1.0, 0.56, 0.96}

@(private = "file")
_VEC3_COLOR_SCALE :: [4]f32{1.0, 0.52, 0.24, 0.96}

@(private = "file")
_VEC3_COLOR_ROT :: [4]f32{0.78, 0.52, 1.0, 0.96}

@(private = "file")
_octahedron_vertices :: proc(center: [3]f32, r: f32) -> (ring: [4][3]f32, top, bot: [3]f32) {
	h := r * 1.38
	ring = {
		center + {r, 0, 0},
		center + {0, 0, r},
		center - {r, 0, 0},
		center - {0, 0, r},
	}
	top = center + {0, h, 0}
	bot = center - {0, h, 0}
	return ring, top, bot
}

@(private = "file")
_draw_octahedron_solid :: proc(ring: [4][3]f32, top, bot: [3]f32) {
	for i in 0 ..< 4 {
		next := ring[(i + 1) % 4]
		gizmos.solid_triangle(top, ring[i], next)
		gizmos.solid_triangle(bot, next, ring[i])
	}
}

@(private = "file")
_draw_octahedron_wire :: proc(ring: [4][3]f32, top, bot: [3]f32) {
	for i in 0 ..< 4 {
		gizmos.line(top, ring[i])
		gizmos.line(bot, ring[i])
		gizmos.line(ring[i], ring[(i + 1) % 4])
	}
}

@(private = "file")
_draw_octahedron_diamond :: proc(center: [3]f32, r: f32, col: [4]f32, selected, hovered: bool) {
	gizmos.in_world_space()
	ring, top, bot := _octahedron_vertices(center, r)

	// Pass 1: Subtle x-ray silhouette so pinned diamonds stay visible & clickable behind geometry.
	xray_face_alpha := f32(0.28) if selected else (f32(0.20) if hovered else f32(0.13))
	xray_rim_alpha := f32(0.65) if (selected || hovered) else f32(0.42)
	gizmos.with_depth_test(false)
	gizmos.with_color({col.r, col.g, col.b, xray_face_alpha})
	_draw_octahedron_solid(ring, top, bot)
	gizmos.with_color({0.04, 0.06, 0.09, xray_rim_alpha})
	_draw_octahedron_wire(ring, top, bot)

	// Pass 2: Crisp foreground 3D faceted octahedron + dark contrast edge cage.
	fg_face_alpha := f32(0.72) if selected else (f32(0.62) if hovered else f32(0.48))
	gizmos.with_depth_test(true)
	gizmos.with_color({col.r, col.g, col.b, fg_face_alpha})
	_draw_octahedron_solid(ring, top, bot)
	gizmos.with_color({0.02, 0.03, 0.05, 0.90})
	_draw_octahedron_wire(ring, top, bot)

	// Pass 3: Luminous highlight rim when hovered or selected.
	if selected || hovered {
		gizmos.with_depth_test(false)
		hi_col := [4]f32{1.0, 1.0, 0.96, 0.95} if selected else [4]f32{1.0, 1.0, 1.0, 0.78}
		gizmos.with_color(hi_col)
		_draw_octahedron_wire(ring, top, bot)
	}

	gizmos.with_depth_test(false)
}

@(private = "file")
_vec3_pin_blueprint_context :: proc(pin: ^inspector.Vec3_Gizmo_Pin) -> (r: ^engine.VisualScriptRunner, g: ^engine.Visual_Graph, ok: bool) {
	if pin == nil do return nil, nil, false
	w := engine.ctx_world()
	if w == nil do return nil, nil, false
	raw := engine.world_pool_get(w, pin.comp_handle)
	if raw == nil do return nil, nil, false
	r = cast(^engine.VisualScriptRunner)raw
	g = vs.get_live_graph_if_open(r.graph_path)
	if g == nil {
		g = engine.visual_script_get_cached_graph(r.graph_path)
	}
	if g == nil do return nil, nil, false
	return r, g, true
}

@(private = "file")
_vec3_pin_read_world :: proc(pin: ^inspector.Vec3_Gizmo_Pin) -> (world_pos, raw_vec, owner_world_pos: [3]f32, ok: bool) {
	if pin == nil do return {}, {}, {}, false
	tw := engine.transform_world(pin.owner_tH)
	owner_world_pos = tw.position

	switch pin.kind {
	case .Component_Field:
		_, vp, rok := inspector.vec3_gizmo_resolve_component_ptr(pin)
		if !rok || vp == nil do return {}, {}, {}, false
		raw_vec = vp^

	case .Blueprint_Var, .Blueprint_Struct_Field:
		r, g, bok := _vec3_pin_blueprint_context(pin)
		if !bok do return {}, {}, {}, false
		bb := _vec3_bb_get_cached(r, g)
		if pin.kind == .Blueprint_Var {
			vi := engine.vg_find_var_index(g, pin.bp_var_name)
			if vi < 0 || vi >= engine.VG_MAX_VARS do return {}, {}, {}, false
			raw_vec = bb.slots[vi].val_vec3
		} else {
			vi := engine.vg_find_var_index(g, pin.bp_var_name)
			if vi < 0 || vi >= len(g.variables) do return {}, {}, {}, false
			vd := &g.variables[vi]
			flds, sz, _ := engine.vg_struct_layout(g, vd.custom_type_name, context.temp_allocator)
			blob := bb.var_blobs[pin.bp_var_name]
			if sz <= 0 || len(blob) < sz do return {}, {}, {}, false
			found := false
			for fl in flds {
				if fl.name == pin.bp_field_name && fl.offset >= 0 && fl.offset + 12 <= len(blob) {
					raw_vec = (cast(^[3]f32)&blob[fl.offset])^
					found = true
					break
				}
			}
			if !found do return {}, {}, {}, false
		}
	}

	if pin.local_space {
		q := engine.quat_to_native(tw.rotation)
		world_pos = tw.position + linalg.quaternion128_mul_vector3(q, raw_vec * tw.scale)
	} else {
		world_pos = raw_vec
	}
	return world_pos, raw_vec, owner_world_pos, true
}

@(private = "file")
_vec3_pin_write_raw :: proc(pin: ^inspector.Vec3_Gizmo_Pin, new_val: [3]f32, commit_override: bool) {
	if pin == nil do return
	switch pin.kind {
	case .Component_Field:
		prop, vp, rok := inspector.vec3_gizmo_resolve_component_ptr(pin)
		if !rok || vp == nil do return
		vp^ = new_val
		engine.type_on_validate(pin.comp_handle.type_key, prop.base)
		if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		if commit_override && prop.nested_host != {} && prop.nested_lid != 0 && prop.record.path != "" {
			prev_host := engine.inspector_set_nested_host(prop.nested_host)
			prev_lid := engine.inspector_set_nested_local_id(prop.nested_lid)
			inspector.record_nested_override(prop.record.ptr, prop.record.tid, prop.record.path, true)
			engine.inspector_set_nested_local_id(prev_lid)
			engine.inspector_set_nested_host(prev_host)
		}

	case .Blueprint_Var, .Blueprint_Struct_Field:
		r, g, bok := _vec3_pin_blueprint_context(pin)
		if !bok do return
		slot := hot.Hot_Slot{pin_type = .Vec3, pass_mode = .Copy_Value, val_vec3 = new_val}
		fmt_val := vs.format_slot_override_value(.Vec3, &slot, "", context.temp_allocator)
		key := pin.kind == .Blueprint_Struct_Field \
			? fmt.tprintf("%s.%s", pin.bp_var_name, pin.bp_field_name) \
			: pin.bp_var_name
		updated := engine.vg_set_instance_override_value(r.instance_overrides, key, fmt_val, context.temp_allocator)
		if r.instance_overrides != "" do delete(r.instance_overrides)
		r.instance_overrides = strings.clone(updated)

		if pin.kind == .Blueprint_Var {
			vi := engine.vg_find_var_index(g, pin.bp_var_name)
			if ptr := engine.visual_script_get_entity_var_ptr(r.owner, vi); ptr != nil {
				engine.vg_write_slot_to_var_ptr(ptr, .Vec3, &slot)
			}
		} else {
			vi := engine.vg_find_var_index(g, pin.bp_var_name)
			if vi >= 0 && vi < len(g.variables) {
				vd := &g.variables[vi]
				flds, sz, _ := engine.vg_struct_layout(g, vd.custom_type_name, context.temp_allocator)
				if sz > 0 {
					if live_blob := engine.visual_script_get_entity_var_blob_ptr(r.owner, pin.bp_var_name, sz); live_blob != nil {
						for fl in flds {
							if fl.name == pin.bp_field_name && fl.offset >= 0 && fl.offset + 12 <= sz {
								dst := cast(^[3]f32)rawptr(uintptr(live_blob) + uintptr(fl.offset))
								dst^ = new_val
								break
							}
						}
					}
				}
			}
		}
		if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		if commit_override {
			host, lid := inspector.nested_context_for_comp(pin.comp_handle)
			if host != {} && lid != 0 {
				prev_host := engine.inspector_set_nested_host(host)
				prev_lid := engine.inspector_set_nested_local_id(lid)
				inspector.record_nested_override(&r.instance_overrides, typeid_of(string), "instance_overrides", true)
				engine.inspector_set_nested_local_id(prev_lid)
				engine.inspector_set_nested_host(prev_host)
			}
		}
	}
}

@(private = "file")
_vec3_pin_write_world :: proc(pin: ^inspector.Vec3_Gizmo_Pin, new_world: [3]f32, commit_override: bool) {
	if pin == nil do return
	tw := engine.transform_world(pin.owner_tH)
	new_val := new_world
	if pin.local_space {
		q := engine.quat_to_native(tw.rotation)
		inv_q := linalg.quaternion_inverse(q)
		unscaled := linalg.quaternion128_mul_vector3(inv_q, new_world - tw.position)
		safe_scale := [3]f32{
			abs(tw.scale.x) > 1e-6 ? tw.scale.x : 1,
			abs(tw.scale.y) > 1e-6 ? tw.scale.y : 1,
			abs(tw.scale.z) > 1e-6 ? tw.scale.z : 1,
		}
		new_val = unscaled / safe_scale
	}
	_vec3_pin_write_raw(pin, new_val, commit_override)
}

@(private = "file")
_vec3_gizmo_undo_target :: proc(pin: ^inspector.Vec3_Gizmo_Pin) -> (tgt: undo.Edit_Target, ok: bool) {
	if pin == nil do return {}, false
	switch pin.kind {
	case .Component_Field:
		_, vp, rok := inspector.vec3_gizmo_resolve_component_ptr(pin)
		if !rok || vp == nil do return {}, false
		return undo.edit_target_pooled(pin.comp_handle, vp, typeid_of([3]f32)), true
	case .Blueprint_Var, .Blueprint_Struct_Field:
		r, _, bok := _vec3_pin_blueprint_context(pin)
		if !bok || r == nil do return {}, false
		return undo.edit_target_pooled(pin.comp_handle, &r.instance_overrides, typeid_of(string)), true
	}
	return {}, false
}

@(private = "file")
_vec3_begin_free_drag :: proc(pin: ^inspector.Vec3_Gizmo_Pin, start_world, base_delta: [3]f32) {
	if pin == nil do return
	_vec3_free_drag.armed_id    = 0
	_vec3_free_drag.dragging_id = pin.id
	_vec3_free_drag.start_world = start_world
	_vec3_free_drag.base_delta  = base_delta
	if !_vec3_free_drag.undo_active {
		if tgt, tok := _vec3_gizmo_undo_target(pin); tok {
			tgts := [1]undo.Edit_Target{tgt}
			handles.begin_drag_edit(&_vec3_gizmo_edit, tgts[:], fmt.tprintf("Drag %s", pin.label))
			_vec3_free_drag.undo_active = true
		}
	}
}

@(private = "file")
_vec3_end_free_drag :: proc() {
	_vec3_free_drag.armed_id    = 0
	_vec3_free_drag.dragging_id = 0
	_vec3_free_drag.base_delta  = {}
	if _vec3_free_drag.undo_active {
		undo.edit_session_end(&_vec3_gizmo_edit)
		_vec3_free_drag.undo_active = false
	}
}

@(private = "file")
_register_diamond_contour_handles :: proc(pin_id: u64, center: [3]f32, r: f32, cam_back: [3]f32, prio := 2) -> handles.Drag {
	d: handles.Drag
	handles.merge_drag(&d, handles.point(handles.id_of(pin_id, 1), center, cam_back, hover_px = 10.0, prio = prio))

	ring, top, bot := _octahedron_vertices(center, r)
	hover_edge := f32(9.0)
	for i in 0 ..< 4 {
		handles.merge_drag(&d, handles.segment(handles.id_of(pin_id, u64(10 + i)), ring[i], ring[(i + 1) % 4], cam_back, hover_px = hover_edge, prio = prio))
		handles.merge_drag(&d, handles.segment(handles.id_of(pin_id, u64(14 + i)), top, ring[i], cam_back, hover_px = hover_edge, prio = prio))
		handles.merge_drag(&d, handles.segment(handles.id_of(pin_id, u64(18 + i)), bot, ring[i], cam_back, hover_px = hover_edge, prio = prio))
	}
	return d
}

// Draws and handles all pinned 3D vector diamonds in Scene 3D using Haati's shared
// clickable contour + multi-pass gizmo architecture (matching Control Rig controls).
// Returns `true` when one of the pinned diamonds currently owns the 3D Translate Gizmo.
vec3_gizmo_scene_frame :: proc() -> (owns_active_gizmo: bool) {
	inspector.vec3_gizmo_prune_dead()

	if _vec3_free_drag.dragging_id != 0 && (!handles.frame().input.down || inspector.vec3_gizmo_find(_vec3_free_drag.dragging_id) == nil) {
		_vec3_end_free_drag()
	}
	if _vec3_gizmo_dragging && !handles.dragging() {
		_vec3_gizmo_dragging = false
		undo.edit_session_end(&_vec3_gizmo_edit)
	}

	cur_sel := sel_scene_active()
	if cur_sel != _last_vec3_scene_active {
		_last_vec3_scene_active = cur_sel
		if !_vec3_gizmo_dragging && _vec3_free_drag.dragging_id == 0 {
			sel_pin := inspector.vec3_gizmo_find(inspector.vec3_gizmo_selected())
			if sel_pin == nil || sel_pin.owner_tH != cur_sel {
				inspector.vec3_gizmo_clear_selection()
				_vec3_free_drag.armed_id = 0
			}
		}
	}

	pins := inspector.vec3_gizmo_pins()
	if len(pins) == 0 do return false

	v := handles.frame().view
	cam_fwd := [3]f32{-v.view[2, 0], -v.view[2, 1], -v.view[2, 2]}
	cam_back := -cam_fwd
	selected_id := inspector.vec3_gizmo_selected()

	for i := 0; i < len(pins); i += 1 {
		pin := &pins[i]
		if !engine.transform_active_in_hierarchy(pin.owner_tH) do continue
		world_pos, raw_vec, owner_pos, ok := _vec3_pin_read_world(pin)
		if !ok do continue

		is_selected := selected_id == pin.id
		locked := engine.node_is_locked_in_hierarchy(pin.owner_tH)
		owner_rot := engine.quat_to_native(engine.transform_world_rotation(pin.owner_tH))

		gizmo_size_at :: #force_inline proc(view: engine.Render_View, p: [3]f32) -> f32 {
			d: f32
			if abs(view.proj[3, 3]) > 0.5 && abs(view.proj[1, 1]) > 1e-6 {
				half_h := 1.0 / abs(view.proj[1, 1])
				d = half_h / math.tan(math.to_radians(SCENE_CAM_FOV_DEG) * 0.5)
			} else {
				d = max(linalg.length(p - view.cam_pos), 0.25)
			}
			return d * _GIZMO_SIZE_FACTOR
		}

		// Non-Position semantics: Direction / Scale / Rotation_Euler
		if pin.semantic == .Direction || pin.semantic == .Scale || pin.semantic == .Rotation_Euler {
			anchor_pos := owner_pos
			cam_depth := linalg.dot(anchor_pos - v.cam_pos, cam_fwd)
			if cam_depth <= SCENE_CAM_NEAR && !is_selected do continue

			gizmos.in_world_space()
			gizmos.with_depth_test(false)

			if pin.semantic == .Direction {
				dir_n := linalg.normalize0(raw_vec)
				if linalg.length2(dir_n) < 1e-8 do dir_n = {0, 1, 0}
				dir_world := pin.local_space ? linalg.normalize0(linalg.quaternion128_mul_vector3(owner_rot, dir_n)) : dir_n
				arrow_len := max(handles.world_per_pixels(anchor_pos, 72.0), 0.75)
				tip := anchor_pos + dir_world * arrow_len

				rad := handles.world_per_pixels(tip, is_selected ? 10.0 : 8.0)
				pick_d := _register_diamond_contour_handles(pin.id, tip, rad, cam_back, prio = 2)
				if pick_d.started && !_vec3_gizmo_dragging {
					inspector.vec3_gizmo_select(pin.id)
					selected_id = pin.id
					is_selected = true
					if sel_scene_active() != pin.owner_tH {
						sel_scene_only(pin.owner_tH)
						engine.inspector_set_active_selection(pin.owner_tH)
						engine.inspector_set_selection_all({pin.owner_tH})
						_last_vec3_scene_active = pin.owner_tH
					}
				}
				dcol := [4]f32{1.00, 0.95, 0.36, 1.00} if is_selected else (handles.COLOR_HOT if pick_d.hot else _VEC3_COLOR_DIR)
				gizmos.with_color(dcol)
				gizmos.line_arrow(anchor_pos, tip, arrow_len * 0.16)
				_draw_octahedron_diamond(tip, rad * 0.85, dcol, is_selected, pick_d.hot)
				gizmos.with_color(dcol)
				gizmos.label(tip, fmt.tprintf("%s (Dir)", pin.label), align = {0.5, 1.0}, offset_px = {0, -16}, scale = 0.92)

				if is_selected && !locked {
					owns_active_gizmo = true
					if !handles.dragging() do gizmo_end_drag_if_any()
					g_sz := gizmo_size_at(v, tip)
					if g_sz > 0 {
						move_tip := tip
						move_d := handles.position_handle(handles.id_of(pin.id, 2), &move_tip, owner_rot if (pin.local_space && gizmo_space == .Local) else quaternion128(1), g_sz, prio = 10)
						if move_d.started {
							_vec3_gizmo_dragging = true
							if tgt, tok := _vec3_gizmo_undo_target(pin); tok {
								tgts := [1]undo.Edit_Target{tgt}
								handles.begin_drag_edit(&_vec3_gizmo_edit, tgts[:], fmt.tprintf("Aim %s", pin.label))
							}
						}
						if _vec3_gizmo_dragging && (move_d.dragging || move_d.released) {
							nd_world := linalg.normalize0(move_tip - anchor_pos)
							if linalg.length2(nd_world) > 1e-8 {
								nd_out := pin.local_space ? linalg.normalize0(linalg.quaternion128_mul_vector3(linalg.quaternion_inverse(owner_rot), nd_world)) : nd_world
								_vec3_pin_write_raw(pin, nd_out, commit_override = false)
							}
						}
						if move_d.released || (_vec3_gizmo_dragging && !move_d.dragging) {
							_vec3_gizmo_dragging = false
							undo.edit_session_end(&_vec3_gizmo_edit)
						}
					}
				}
			} else if pin.semantic == .Scale {
				box_sz := [3]f32{max(abs(raw_vec.x), 0.05), max(abs(raw_vec.y), 0.05), max(abs(raw_vec.z), 0.05)}
				rad := handles.world_per_pixels(anchor_pos, is_selected ? 10.0 : 8.0)
				badge_pos := anchor_pos + {0, box_sz.y * 0.5 + handles.world_per_pixels(anchor_pos, 18.0), 0}
				pick_d := _register_diamond_contour_handles(pin.id, badge_pos, rad, cam_back, prio = 2)
				if pick_d.started && !_vec3_gizmo_dragging {
					inspector.vec3_gizmo_select(pin.id)
					selected_id = pin.id
					is_selected = true
					if sel_scene_active() != pin.owner_tH {
						sel_scene_only(pin.owner_tH)
						engine.inspector_set_active_selection(pin.owner_tH)
						engine.inspector_set_selection_all({pin.owner_tH})
						_last_vec3_scene_active = pin.owner_tH
					}
				}
				scol := [4]f32{1.00, 0.95, 0.36, 1.00} if is_selected else (handles.COLOR_HOT if pick_d.hot else _VEC3_COLOR_SCALE)
				{
					_ = gizmos.with_matrix(linalg.matrix4_translate_f32(anchor_pos) * linalg.matrix4_from_quaternion_f32(owner_rot))
					gizmos.with_color(scol)
					gizmos.wire_box({}, box_sz)
				}
				_draw_octahedron_diamond(badge_pos, rad * 0.80, scol, is_selected, pick_d.hot)
				gizmos.with_color(scol)
				gizmos.label(badge_pos, fmt.tprintf("%s (Scale)", pin.label), align = {0.5, 1.0}, offset_px = {0, -16}, scale = 0.92)

				if is_selected && !locked {
					owns_active_gizmo = true
					if !handles.dragging() do gizmo_end_drag_if_any()
					g_sz := gizmo_size_at(v, anchor_pos)
					if g_sz > 0 {
						edit_sc := raw_vec
						sc_d := handles.scale_handle(handles.id_of(pin.id, 3), &edit_sc, anchor_pos, owner_rot, g_sz, prio = 10)
						if sc_d.started {
							_vec3_gizmo_dragging = true
							if tgt, tok := _vec3_gizmo_undo_target(pin); tok {
								tgts := [1]undo.Edit_Target{tgt}
								handles.begin_drag_edit(&_vec3_gizmo_edit, tgts[:], fmt.tprintf("Scale %s", pin.label))
							}
						}
						if _vec3_gizmo_dragging && (sc_d.dragging || sc_d.released) {
							_vec3_pin_write_raw(pin, edit_sc, commit_override = false)
						}
						if sc_d.released || (_vec3_gizmo_dragging && !sc_d.dragging) {
							_vec3_gizmo_dragging = false
							undo.edit_session_end(&_vec3_gizmo_edit)
						}
					}
				}
			} else { // .Rotation_Euler
				rad := handles.world_per_pixels(anchor_pos, is_selected ? 10.0 : 8.0)
				q_local := engine.quat_to_native(engine.quat_from_euler_xyz(raw_vec.x, raw_vec.y, raw_vec.z))
				q_draw := pin.local_space ? (owner_rot * q_local) : q_local
				axis_len := max(handles.world_per_pixels(anchor_pos, 52.0), 0.55)
				badge_pos := anchor_pos + linalg.quaternion128_mul_vector3(q_draw, [3]f32{0, axis_len * 0.75, 0})
				pick_d := _register_diamond_contour_handles(pin.id, badge_pos, rad, cam_back, prio = 2)
				if pick_d.started && !_vec3_gizmo_dragging {
					inspector.vec3_gizmo_select(pin.id)
					selected_id = pin.id
					is_selected = true
					if sel_scene_active() != pin.owner_tH {
						sel_scene_only(pin.owner_tH)
						engine.inspector_set_active_selection(pin.owner_tH)
						engine.inspector_set_selection_all({pin.owner_tH})
						_last_vec3_scene_active = pin.owner_tH
					}
				}
				rcol := [4]f32{1.00, 0.95, 0.36, 1.00} if is_selected else (handles.COLOR_HOT if pick_d.hot else _VEC3_COLOR_ROT)
				axis_cols := handles.COLOR_AXES
				for ax_i in 0 ..< 3 {
					e_v: [3]f32
					e_v[ax_i] = axis_len
					gizmos.with_color(axis_cols[ax_i])
					gizmos.line(anchor_pos, anchor_pos + linalg.quaternion128_mul_vector3(q_draw, e_v))
				}
				_draw_octahedron_diamond(badge_pos, rad * 0.80, rcol, is_selected, pick_d.hot)
				gizmos.with_color(rcol)
				gizmos.label(badge_pos, fmt.tprintf("%s (Rot)", pin.label), align = {0.5, 1.0}, offset_px = {0, -16}, scale = 0.92)

				if is_selected && !locked {
					owns_active_gizmo = true
					if !handles.dragging() do gizmo_end_drag_if_any()
					g_sz := gizmo_size_at(v, anchor_pos)
					if g_sz > 0 {
						rot_q := q_draw
						rot_d := handles.rotation_handle(handles.id_of(pin.id, 4), &rot_q, anchor_pos, g_sz, local = true, prio = 10)
						if rot_d.started {
							_vec3_gizmo_dragging = true
							if tgt, tok := _vec3_gizmo_undo_target(pin); tok {
								tgts := [1]undo.Edit_Target{tgt}
								handles.begin_drag_edit(&_vec3_gizmo_edit, tgts[:], fmt.tprintf("Rotate %s", pin.label))
							}
						}
						if _vec3_gizmo_dragging && (rot_d.dragging || rot_d.released) {
							out_q := pin.local_space ? (linalg.quaternion_inverse(owner_rot) * rot_q) : rot_q
							new_euler := engine.quat_to_euler_xyz(engine.quat_from_native(out_q))
							_vec3_pin_write_raw(pin, new_euler, commit_override = false)
						}
						if rot_d.released || (_vec3_gizmo_dragging && !rot_d.dragging) {
							_vec3_gizmo_dragging = false
							undo.edit_session_end(&_vec3_gizmo_edit)
						}
					}
				}
			}
			continue
		}

		cam_depth := linalg.dot(world_pos - v.cam_pos, cam_fwd)
		if cam_depth <= SCENE_CAM_NEAR && selected_id != pin.id do continue

		gizmos.in_world_space()
		gizmos.with_depth_test(false)

		base_col := pin.local_space ? _VEC3_COLOR_LOCAL : _VEC3_COLOR_WORLD
		radius := handles.world_per_pixels(world_pos, is_selected ? 11.0 : 9.0)

		// Clickable scene-space octahedron contour handle (prio = 2, matching Control Rig).
		pick_d := _register_diamond_contour_handles(pin.id, world_pos, radius, cam_back, prio = 2)
		if pick_d.started && !_vec3_gizmo_dragging {
			inspector.vec3_gizmo_select(pin.id)
			selected_id = pin.id
			is_selected = true
			if sel_scene_active() != pin.owner_tH {
				sel_scene_only(pin.owner_tH)
				engine.inspector_set_active_selection(pin.owner_tH)
				engine.inspector_set_selection_all({pin.owner_tH})
				_last_vec3_scene_active = pin.owner_tH
			}
			if !locked && gizmo_mode != .Picker {
				if gizmo_mode == .Handles {
					_vec3_begin_free_drag(pin, world_pos, {})
				} else {
					_vec3_free_drag.armed_id    = pin.id
					_vec3_free_drag.start_world = world_pos
				}
			}
		}

		// Direct grab-and-drag after a 5px deadzone (matching Control Rig contour drag).
		if !locked && _vec3_free_drag.dragging_id == 0 && _vec3_free_drag.armed_id == pin.id && is_selected && pick_d.dragging && !_vec3_gizmo_dragging {
			deadzone_w := handles.world_per_pixels(world_pos, 5.0)
			if linalg.length(pick_d.delta) > deadzone_w {
				_vec3_begin_free_drag(pin, _vec3_free_drag.start_world, pick_d.delta)
			}
		}
		if _vec3_free_drag.dragging_id == pin.id && (pick_d.dragging || pick_d.released) {
			new_w := _vec3_free_drag.start_world + (pick_d.delta - _vec3_free_drag.base_delta)
			_vec3_pin_write_world(pin, new_w, commit_override = false)
			world_pos = new_w
		}
		if pick_d.released {
			if _vec3_free_drag.armed_id == pin.id do _vec3_free_drag.armed_id = 0
			if _vec3_free_drag.dragging_id == pin.id do _vec3_end_free_drag()
		}

		if pin.local_space {
			dash := max(handles.world_per_pixels(world_pos, 6.0), 0.04)
			gizmos.with_color({base_col.r, base_col.g, base_col.b, is_selected ? 0.65 : 0.38})
			gizmos.line_dashed(owner_pos, world_pos, dash)
		}

		diamond_col := [4]f32{1.00, 0.95, 0.36, 1.00} if is_selected else (handles.COLOR_HOT if pick_d.hot else base_col)
		_draw_octahedron_diamond(world_pos, radius, diamond_col, is_selected, pick_d.hot)

		lbl_txt := pin.local_space ? pin.label : fmt.tprintf("%s (W)", pin.label)
		gizmos.with_color(diamond_col)
		gizmos.label(world_pos, lbl_txt, align = {0.5, 1.0}, offset_px = {0, -16}, scale = 0.92)

		// Dedicated 3-axis Translate Gizmo (prio = 10) attaches only in Translate mode so
		// Picker (Q), Rotate (E), Scale (R), and Free-Drag Handles (T) never fight selection or axes.
		if is_selected && !locked && gizmo_mode == .Translate {
			owns_active_gizmo = true
			if !handles.dragging() {
				gizmo_end_drag_if_any()
			}
			dist: f32
			if abs(v.proj[3, 3]) > 0.5 && abs(v.proj[1, 1]) > 1e-6 {
				half_h := 1.0 / abs(v.proj[1, 1])
				dist = half_h / math.tan(math.to_radians(SCENE_CAM_FOV_DEG) * 0.5)
			} else {
				dist = max(linalg.length(world_pos - v.cam_pos), 0.25)
			}
			size := dist * _GIZMO_SIZE_FACTOR
			if size > 0 {
				rot := quaternion128(1)
				if pin.local_space && gizmo_space == .Local {
					rot = engine.quat_to_native(engine.transform_world_rotation(pin.owner_tH))
				}
				move_pos := world_pos
				move_d := handles.position_handle(handles.id_of(pin.id, 2), &move_pos, rot, size, prio = 10)
				if move_d.started {
					_vec3_gizmo_dragging = true
					if tgt, tok := _vec3_gizmo_undo_target(pin); tok {
						tgts := [1]undo.Edit_Target{tgt}
						handles.begin_drag_edit(&_vec3_gizmo_edit, tgts[:], fmt.tprintf("Move %s", pin.label))
					}
				}
				if _vec3_gizmo_dragging && (move_d.dragging || move_d.released) {
					_vec3_pin_write_world(pin, move_pos, commit_override = false)
				}
				if move_d.released || (_vec3_gizmo_dragging && !move_d.dragging) {
					_vec3_gizmo_dragging = false
					undo.edit_session_end(&_vec3_gizmo_edit)
				}
			}
		}
	}

	return owns_active_gizmo
}
