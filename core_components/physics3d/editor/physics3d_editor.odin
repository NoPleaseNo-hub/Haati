package physics3d_editor

// Collider wireframes in the scene view via the @(on_draw_gizmos) hook — drawn
// only for objects in the selection (a parent selected counts). The wire geometry
// lives in the runtime package (packages/physics3d/gizmos.odin), shared with
// the in-app @(debug_draw) view — here only the selected-only policy and the
// color choice remain.
//
// In the Handles tool (T), bounds handles on the selected colliders resize
// them (@(on_scene_handles)), one undo step per drag.

import "core:fmt"
import "core:math/linalg"
import im "haati:external/odin-imgui"
import "haati:engine"
import "haati:engine/gizmos"
import "haati:editor/handles"
import "haati:editor/inspector"
import hooks "haati:editor/plugin_hooks"
import "haati:editor/undo"
import "haati:editor/widgets"
import physics3d "haati:packages/physics3d"

@(phase={key=engine.Phase.EditorInit, order=1, mode=Editor})
physics3d_editor_install :: proc() {
	inspector.mapPropertyDrawer[typeid_of(physics3d.Collision_Mask)] = draw_collision_mask_property
	hooks.phys = hooks.Physics_Editor_Hooks{
		apply_dropped_material_to_rope = _hook_apply_dropped_material_to_rope,
		spring_arm_child_local_offset  = _hook_spring_arm_child_local_offset,
	}
	@(static) pick_registered := false
	if !pick_registered {
		pick_registered = true
		handles.pick_register(handles.Pick_Provider{
			click  = _pick_physics_rope_click,
			band   = _pick_physics_rope_band,
			bounds = _physics_rope_selection_bounds,
		})
	}
}

@(private = "file")
_hook_apply_dropped_material_to_rope :: proc(mat_guid: engine.Asset_GUID, target_tH: engine.Transform_Handle) -> bool {
	w := engine.ctx_world()
	if w == nil || target_tH == {} || !engine.pool_valid(&w.transforms, engine.Handle(target_tH)) do return false
	_, rope := engine.transform_get_comp(target_tH, physics3d.PhysicsRope3D)
	if rope == nil || !rope.enabled do return false
	comp_h, hok := engine.comp_handle_of(&rope.base)
	sess: undo.Edit_Session
	if hok {
		sess = undo.edit_session_begin({undo.edit_target_pooled(comp_h, &rope.material, typeid_of(engine.Asset_GUID))}, "Apply Material")
	}
	rope.material = mat_guid
	rope.last_visual_hash = 0
	if hok {
		undo.edit_session_end(&sess)
	}
	return true
}

@(private = "file")
_hook_spring_arm_child_local_offset :: proc(parent_tH: engine.Transform_Handle) -> ([3]f32, bool) {
	if _, arm := physics3d.get_comp(parent_tH, physics3d.SpringArm3D); arm != nil {
		return physics3d.spring_arm_tip_local(arm, arm.spring_length), true
	}
	return {}, false
}

@(private = "file")
_seg2d_hits_rect :: proc(p0, p1, rmin, rmax: [2]f32) -> bool {
	if (p0.x >= rmin.x && p0.x <= rmax.x && p0.y >= rmin.y && p0.y <= rmax.y) ||
	   (p1.x >= rmin.x && p1.x <= rmax.x && p1.y >= rmin.y && p1.y <= rmax.y) {
		return true
	}
	d := p1 - p0
	t0, t1 := f32(0.0), f32(1.0)
	clip_edge :: proc(p, q: f32, t0, t1: ^f32) -> bool {
		if abs(p) < 1e-8 {
			return q >= 0.0
		}
		r := q / p
		if p < 0.0 {
			if r > t1^ do return false
			if r > t0^ do t0^ = r
		} else {
			if r < t0^ do return false
			if r < t1^ do t1^ = r
		}
		return true
	}
	if !clip_edge(-d.x, p0.x - rmin.x, &t0, &t1) do return false
	if !clip_edge(d.x, rmax.x - p0.x, &t0, &t1) do return false
	if !clip_edge(-d.y, p0.y - rmin.y, &t0, &t1) do return false
	if !clip_edge(d.y, rmax.y - p0.y, &t0, &t1) do return false
	return t0 <= t1
}

@(private = "file")
_pick_physics_rope_click :: proc(view: engine.Render_View, ray: engine.Ray) -> (tH: engine.Transform_Handle, t: f32, ok: bool) {
	w := engine.ctx_world()
	if w == nil do return {}, 0, false
	pool := physics3d.physics_rope3_ds(w)
	if pool == nil do return {}, 0, false

	best_t := max(f32)
	best_owner: engine.Transform_Handle
	found := false

	it := engine.pool_iterator(pool)
	for rope, _ in engine.pool_next(&it) {
		if !rope.enabled || rope.visual_style == .Hidden do continue
		owner_h := engine.Transform_Handle(rope.owner)
		if owner_h == {} || !engine.pool_valid(&w.transforms, engine.Handle(owner_h)) do continue
		if !engine.transform_active_in_hierarchy(owner_h) do continue
		if engine.node_is_locked_in_hierarchy(owner_h) do continue

		strands := physics3d.rope_sample_world_strands(w, rope, context.temp_allocator)
		if len(strands) == 0 do continue

		has_pt := false
		lo, hi: [3]f32
		for pts in strands {
			for p in pts {
				if !has_pt {
					lo, hi = p, p
					has_pt = true
				} else {
					lo = linalg.min(lo, p)
					hi = linalg.max(hi, p)
				}
			}
		}
		if !has_pt do continue

		pad := max(rope.thickness * 2.0, f32(0.35))
		lo -= [3]f32{pad, pad, pad}
		hi += [3]f32{pad, pad, pad}
		if _, aabb_ok := engine.ray_hit_aabb(ray, lo, hi); !aabb_ok do continue

		world_r := max(rope.thickness * 1.5, f32(0.04))
		surf_pad := max(rope.thickness, f32(0.01))
		for pts in strands {
			for i in 0 ..< len(pts) - 1 {
				ray_t, _, dist, closest_ray, closest_seg := physics3d.rope_raycast_segment_distance(ray, pts[i], pts[i + 1])
				if ray_t <= 0.001 do continue

				is_hit := dist <= world_r
				if !is_hit && dist <= 0.35 && view.width > 0 && view.height > 0 {
					sp_ray, ok_r := gizmos.helper_project_in(view, closest_ray)
					sp_seg, ok_s := gizmos.helper_project_in(view, closest_seg)
					if ok_r && ok_s && linalg.length(sp_seg - sp_ray) <= 8.0 {
						is_hit = true
					}
				}
				if !is_hit do continue

				cand_t := max(ray_t - surf_pad, f32(0.001))
				if cand_t < best_t {
					best_t = cand_t
					best_owner = owner_h
					found = true
				}
			}
		}
	}

	if !found do return {}, 0, false
	return best_owner, best_t, true
}

@(private = "file")
_pick_physics_rope_band :: proc(view: engine.Render_View, rmin, rmax: [2]f32, out: ^[dynamic]engine.Transform_Handle) {
	w := engine.ctx_world()
	if w == nil do return
	pool := physics3d.physics_rope3_ds(w)
	if pool == nil do return

	it := engine.pool_iterator(pool)
	for rope, _ in engine.pool_next(&it) {
		if !rope.enabled || rope.visual_style == .Hidden do continue
		owner_h := engine.Transform_Handle(rope.owner)
		if owner_h == {} || !engine.pool_valid(&w.transforms, engine.Handle(owner_h)) do continue
		if !engine.transform_active_in_hierarchy(owner_h) do continue
		if engine.node_is_locked_in_hierarchy(owner_h) do continue

		strands := physics3d.rope_sample_world_strands(w, rope, context.temp_allocator)
		if len(strands) == 0 do continue

		hit_band := false
		for pts in strands {
			has_prev := false
			prev_sp: [2]f32
			for p in pts {
				sp, pok := gizmos.helper_project_in(view, p)
				if !pok {
					has_prev = false
					continue
				}
				if sp.x >= rmin.x && sp.x <= rmax.x && sp.y >= rmin.y && sp.y <= rmax.y {
					hit_band = true
					break
				}
				if has_prev && _seg2d_hits_rect(prev_sp, sp, rmin, rmax) {
					hit_band = true
					break
				}
				prev_sp = sp
				has_prev = true
			}
			if hit_band do break
		}
		if hit_band {
			append(out, owner_h)
		}
	}
}

@(private = "file")
_physics_rope_selection_bounds :: proc(tH: engine.Transform_Handle) -> (center: [3]f32, radius: f32, ok: bool) {
	w := engine.ctx_world()
	if w == nil || tH == {} do return {}, 0, false
	_, rope := engine.transform_get_comp(tH, physics3d.PhysicsRope3D)
	if rope == nil || !rope.enabled do return {}, 0, false
	lo, hi, bok := physics3d.rope_world_bounds(w, rope)
	if !bok do return {}, 0, false
	return (lo + hi) * 0.5, max(linalg.length(hi - lo) * 0.5, f32(0.25)), true
}

draw_collision_mask_property :: proc(ptr: rawptr, tid: typeid, label: cstring) {
	mask_ptr := cast(^physics3d.Collision_Mask)ptr
	if mask_ptr == nil do return
	val := mask_ptr^

	inspector.field_row(label)
	im.PushIDPtr(ptr)
	defer im.PopID()

	avail_w := im.GetContentRegionAvail().x
	drop_w := f32(22.0)
	spacing := f32(2.0)
	btn_w := max((avail_w - drop_w - spacing * 8.0) / 8.0, 16.0)

	for i in 0 ..< int(physics3d.NUM_LAYERS) {
		if i > 0 do im.SameLine(0, spacing)
		bit := physics3d.Collision_Mask(1 << u32(i))
		is_on := (val & bit) != 0
		if is_on {
			im.PushStyleColorImVec4(.Button, {0.16, 0.52, 0.28, 1.0})
			im.PushStyleColorImVec4(.ButtonHovered, {0.22, 0.64, 0.36, 1.0})
			im.PushStyleColorImVec4(.ButtonActive, {0.12, 0.42, 0.22, 1.0})
			im.PushStyleColorImVec4(.Text, {0.95, 1.0, 0.95, 1.0})
		} else {
			im.PushStyleColorImVec4(.Button, {0.15, 0.16, 0.19, 1.0})
			im.PushStyleColorImVec4(.ButtonHovered, {0.24, 0.26, 0.30, 1.0})
			im.PushStyleColorImVec4(.ButtonActive, {0.20, 0.22, 0.26, 1.0})
			im.PushStyleColorImVec4(.Text, {0.48, 0.50, 0.55, 1.0})
		}
		btn_lbl := fmt.ctprintf("%d##ch_%d", i + 1, i)
		if im.Button(btn_lbl, {btn_w, 0}) {
			if is_on {
				val &= ~bit
			} else {
				val |= bit
			}
			mask_ptr^ = val
			inspector.field_edit_row_hold()
			inspector.mark_inspector_changed()
		}
		im.PopStyleColor(4)
		ch_name := physics3d.collision_channel_label(i)
		widgets.tooltip(fmt.ctprintf("%d: %s — %s (Click to toggle)", i + 1, ch_name, is_on ? "ACTIVE (Blocks / Collides)" : "IGNORED"))
	}

	im.SameLine(0, spacing)
	if im.Button("v##ch_popup_btn", {drop_w, 0}) {
		im.OpenPopup("##ch_mask_popup")
	}
	widgets.tooltip("Open named channel list (configure channel names in Project Settings -> Physics 3D)")

	if im.BeginPopup("##ch_mask_popup") {
		inspector.field_edit_row_hold()
		if im.Button("All Channels", {105, 0}) {
			val = physics3d.Collision_Mask(0xFF)
			mask_ptr^ = val
			inspector.mark_inspector_changed()
		}
		im.SameLine()
		if im.Button("Ignore All", {105, 0}) {
			val = 0
			mask_ptr^ = val
			inspector.mark_inspector_changed()
		}
		im.Separator()
		for i in 0 ..< int(physics3d.NUM_LAYERS) {
			bit := physics3d.Collision_Mask(1 << u32(i))
			checked := (val & bit) != 0
			ch_name := physics3d.collision_channel_label(i)
			row_lbl := fmt.ctprintf("%d: %s##chk_%d", i + 1, ch_name, i)
			if im.Checkbox(row_lbl, &checked) {
				if checked {
					val |= bit
				} else {
					val &= ~bit
				}
				mask_ptr^ = val
				inspector.mark_inspector_changed()
			}
		}
		im.EndPopup()
	}
}

@(on_draw_gizmos={component=BoxCollider})
box_collider_gizmos :: proc(c: ^physics3d.BoxCollider, ctx: handles.Gizmo_Context) {
	if !c.is_trigger && .In_Selection not_in ctx.state do return
	col := physics3d.TRIGGER_GIZMO_COLOR if c.is_trigger else physics3d.COLLIDER_GIZMO_COLOR
	if c.is_trigger && .In_Selection not_in ctx.state do col.a = 0.45
	physics3d.draw_box_collider_wires(c, col)
}

@(on_draw_gizmos={component=SphereCollider})
sphere_collider_gizmos :: proc(c: ^physics3d.SphereCollider, ctx: handles.Gizmo_Context) {
	if !c.is_trigger && .In_Selection not_in ctx.state do return
	col := physics3d.TRIGGER_GIZMO_COLOR if c.is_trigger else physics3d.COLLIDER_GIZMO_COLOR
	if c.is_trigger && .In_Selection not_in ctx.state do col.a = 0.45
	physics3d.draw_sphere_collider_wires(c, col)
}

@(on_draw_gizmos={component=CapsuleCollider})
capsule_collider_gizmos :: proc(c: ^physics3d.CapsuleCollider, ctx: handles.Gizmo_Context) {
	if !c.is_trigger && .In_Selection not_in ctx.state do return
	col := physics3d.TRIGGER_GIZMO_COLOR if c.is_trigger else physics3d.COLLIDER_GIZMO_COLOR
	if c.is_trigger && .In_Selection not_in ctx.state do col.a = 0.45
	physics3d.draw_capsule_collider_wires(c, col)
}

@(on_draw_gizmos={component=CylinderCollider})
cylinder_collider_gizmos :: proc(c: ^physics3d.CylinderCollider, ctx: handles.Gizmo_Context) {
	if !c.is_trigger && .In_Selection not_in ctx.state do return
	col := physics3d.TRIGGER_GIZMO_COLOR if c.is_trigger else physics3d.COLLIDER_GIZMO_COLOR
	if c.is_trigger && .In_Selection not_in ctx.state do col.a = 0.45
	physics3d.draw_cylinder_collider_wires(c, col)
}

@(on_draw_gizmos={component=MeshCollider})
mesh_collider_gizmos :: proc(c: ^physics3d.MeshCollider, ctx: handles.Gizmo_Context) {
	if !c.is_trigger && .In_Selection not_in ctx.state do return
	col := physics3d.TRIGGER_GIZMO_COLOR if c.is_trigger else physics3d.COLLIDER_GIZMO_COLOR
	if c.is_trigger && .In_Selection not_in ctx.state do col.a = 0.45
	physics3d.draw_mesh_collider_wires(c, col)
}

@(on_draw_gizmos={component=SpringArm3D})
spring_arm_gizmos :: proc(arm: ^physics3d.SpringArm3D, ctx: handles.Gizmo_Context) {
	if !arm.in_play_mode {
		physics3d.spring_arm_sync_children(arm, engine.ctx_world(), arm.spring_length)
	}
	if .In_Selection not_in ctx.state do return
	physics3d.draw_spring_arm_wires(arm, physics3d.SPRING_ARM_GIZMO_COLOR)
}

@(on_draw_gizmos={component=TimeDilationVolume})
time_dilation_volume_gizmos :: proc(vol: ^physics3d.TimeDilationVolume, ctx: handles.Gizmo_Context) {
	if .In_Selection not_in ctx.state do return
	physics3d.draw_time_dilation_volume_wires(vol, physics3d.TIME_DILATION_GIZMO_COLOR)
}

@(on_draw_gizmos={component=PhysicsRope3D})
physics_rope_gizmos :: proc(rope: ^physics3d.PhysicsRope3D, ctx: handles.Gizmo_Context) {
	if .In_Selection not_in ctx.state do return
	physics3d.draw_physics_rope_wires(rope, physics3d.ROPE_GIZMO_COLOR)
}

@(on_draw_gizmos={component=GravityField})
gravity_field_gizmos :: proc(gf: ^physics3d.GravityField, ctx: handles.Gizmo_Context) {
	if .In_Selection not_in ctx.state do return
	physics3d.draw_gravity_field_wires(gf, physics3d.GRAVITY_FIELD_GIZMO_COLOR)
}

// --- Bounds handles --------------------------------------------------------------
// The handles work in the collider's space with scaled sizes, as the wires do.
// A field changes only on the axes the drag changed, so a click without a
// move, or the scale round trip, never touches the others.

@(private = "file")
_edit: undo.Edit_Session

@(private = "file")
_axis :: proc(d: physics3d.Capsule_Direction) -> handles.Axis {
	switch d {
	case .X_Axis: return .X
	case .Y_Axis: return .Y
	case .Z_Axis: return .Z
	}
	return .Y
}

@(on_scene_handles={component=BoxCollider})
box_collider_handles :: proc(c: ^physics3d.BoxCollider, ctx: handles.Gizmo_Context) {
	if ctx.tool != .Handles do return
	h, ok := engine.comp_handle_of(&c.base)
	if !ok do return
	s := physics3d.collider_scale(c.owner)
	gizmos.in_local_space(c.owner, use_scale = false)
	rot := c.rotation
	if rot == {} do rot = {0, 0, 0, 1}
	size0, center0 := physics3d.box_scaled(c, s)
	size := size0
	center: [3]f32
	if rot != {0, 0, 0, 1} {
		m := engine.trs_matrix(center0, rot, {1, 1, 1})
		gizmos.with_matrix(m)
		center = {0, 0, 0}
	} else {
		center = center0
	}
	d := handles.box_bounds(handles.id_of(h), &center, &size, color = physics3d.COLLIDER_GIZMO_COLOR)
	if d.started {
		targets := [?]undo.Edit_Target{
			undo.edit_target_pooled(h, &c.size, typeid_of([3]f32)),
			undo.edit_target_pooled(h, &c.center, typeid_of([3]f32)),
		}
		handles.begin_drag_edit(&_edit, targets[:], "Edit Box Collider")
	}
	if d.dragging || d.released {
		as := [3]f32{abs(s.x), abs(s.y), abs(s.z)}
		handles.unscale_vec3(&c.size, size, size0, as)
		if rot != {0, 0, 0, 1} {
			rot_native := engine.quat_to_native(rot)
			actual_center := center0 + linalg.quaternion128_mul_vector3(rot_native, center)
			handles.unscale_vec3(&c.center, actual_center, center0, s)
		} else {
			handles.unscale_vec3(&c.center, center, center0, s)
		}
	}
	if d.released do undo.edit_session_end(&_edit)
}

@(on_scene_handles={component=SphereCollider})
sphere_collider_handles :: proc(c: ^physics3d.SphereCollider, ctx: handles.Gizmo_Context) {
	if ctx.tool != .Handles do return
	h, ok := engine.comp_handle_of(&c.base)
	if !ok do return
	s := physics3d.collider_scale(c.owner)
	gizmos.in_local_space(c.owner, use_scale = false)
	radius0, center0 := physics3d.sphere_scaled(c, s)
	radius, center := radius0, center0
	d := handles.sphere_bounds(handles.id_of(h), &center, &radius, color = physics3d.COLLIDER_GIZMO_COLOR)
	if d.started {
		targets := [?]undo.Edit_Target{
			undo.edit_target_pooled(h, &c.radius, typeid_of(f32)),
			undo.edit_target_pooled(h, &c.center, typeid_of([3]f32)),
		}
		handles.begin_drag_edit(&_edit, targets[:], "Edit Sphere Collider")
	}
	if d.dragging || d.released {
		handles.unscale_scalar(&c.radius, radius, radius0, max(abs(s.x), abs(s.y), abs(s.z)))
		handles.unscale_vec3(&c.center, center, center0, s)
	}
	if d.released do undo.edit_session_end(&_edit)
}

@(on_scene_handles={component=CapsuleCollider})
capsule_collider_handles :: proc(c: ^physics3d.CapsuleCollider, ctx: handles.Gizmo_Context) {
	if ctx.tool != .Handles do return
	h, ok := engine.comp_handle_of(&c.base)
	if !ok do return
	s := physics3d.collider_scale(c.owner)
	gizmos.in_local_space(c.owner, use_scale = false)
	rot := c.rotation
	if rot == {} do rot = {0, 0, 0, 1}
	radius0, height0, center0 := physics3d.capsule_scaled(c, s)
	radius, height := radius0, height0
	center: [3]f32
	if rot != {0, 0, 0, 1} {
		m := engine.trs_matrix(center0, rot, {1, 1, 1})
		gizmos.with_matrix(m)
		center = {0, 0, 0}
	} else {
		center = center0
	}
	axis := _axis(c.direction)
	d := handles.capsule_bounds(handles.id_of(h), &center, &radius, &height, axis, color = physics3d.COLLIDER_GIZMO_COLOR)
	if d.started {
		targets := [?]undo.Edit_Target{
			undo.edit_target_pooled(h, &c.radius, typeid_of(f32)),
			undo.edit_target_pooled(h, &c.height, typeid_of(f32)),
			undo.edit_target_pooled(h, &c.center, typeid_of([3]f32)),
		}
		handles.begin_drag_edit(&_edit, targets[:], "Edit Capsule Collider")
	}
	if d.dragging || d.released {
		// The scale capsule_scaled applies: the long axis for the height,
		// the larger of the other two for the radius.
		as := [3]f32{abs(s.x), abs(s.y), abs(s.z)}
		i := int(axis)
		handles.unscale_scalar(&c.radius, radius, radius0, max(as[(i + 1) % 3], as[(i + 2) % 3]))
		handles.unscale_scalar(&c.height, height, height0, as[i])
		if rot != {0, 0, 0, 1} {
			rot_native := engine.quat_to_native(rot)
			actual_center := center0 + linalg.quaternion128_mul_vector3(rot_native, center)
			handles.unscale_vec3(&c.center, actual_center, center0, s)
		} else {
			handles.unscale_vec3(&c.center, center, center0, s)
		}
	}
	if d.released do undo.edit_session_end(&_edit)
}

@(on_scene_handles={component=CylinderCollider})
cylinder_collider_handles :: proc(c: ^physics3d.CylinderCollider, ctx: handles.Gizmo_Context) {
	if ctx.tool != .Handles do return
	h, ok := engine.comp_handle_of(&c.base)
	if !ok do return
	s := physics3d.collider_scale(c.owner)
	gizmos.in_local_space(c.owner, use_scale = false)
	rot := c.rotation
	if rot == {} do rot = {0, 0, 0, 1}
	radius0, height0, center0 := physics3d.cylinder_scaled(c, s)
	radius, height := radius0, height0
	center: [3]f32
	if rot != {0, 0, 0, 1} {
		m := engine.trs_matrix(center0, rot, {1, 1, 1})
		gizmos.with_matrix(m)
		center = {0, 0, 0}
	} else {
		center = center0
	}
	axis := _axis(c.direction)
	d := handles.capsule_bounds(handles.id_of(h), &center, &radius, &height, axis, color = physics3d.COLLIDER_GIZMO_COLOR)
	if d.started {
		targets := [?]undo.Edit_Target{
			undo.edit_target_pooled(h, &c.radius, typeid_of(f32)),
			undo.edit_target_pooled(h, &c.height, typeid_of(f32)),
			undo.edit_target_pooled(h, &c.center, typeid_of([3]f32)),
		}
		handles.begin_drag_edit(&_edit, targets[:], "Edit Cylinder Collider")
	}
	if d.dragging || d.released {
		as := [3]f32{abs(s.x), abs(s.y), abs(s.z)}
		i := int(axis)
		handles.unscale_scalar(&c.radius, radius, radius0, max(as[(i + 1) % 3], as[(i + 2) % 3]))
		handles.unscale_scalar(&c.height, height, height0, as[i])
		if rot != {0, 0, 0, 1} {
			rot_native := engine.quat_to_native(rot)
			actual_center := center0 + linalg.quaternion128_mul_vector3(rot_native, center)
			handles.unscale_vec3(&c.center, actual_center, center0, s)
		} else {
			handles.unscale_vec3(&c.center, center, center0, s)
		}
	}
	if d.released do undo.edit_session_end(&_edit)
}

@(on_scene_handles={component=PhysicsRope3D})
physics_rope_handles :: proc(rope: ^physics3d.PhysicsRope3D, ctx: handles.Gizmo_Context) {
	if ctx.tool != .Handles do return
	w := engine.ctx_world()
	if w == nil || rope.owner == {} do return
	h, ok := engine.comp_handle_of(&rope.base)
	if !ok do return

	// Start offset drag handle (in start_body local space, or owner local space)
	start_h := rope.owner
	if engine.pool_valid(&w.transforms, rope.start_body.handle) {
		start_h = engine.Transform_Handle(rope.start_body.handle)
	}
	if engine.pool_valid(&w.transforms, engine.Handle(start_h)) {
		gizmos.in_local_space(start_h, use_scale = false)
		s_off := rope.start_offset
		ds := handles.position_handle(handles.id_of(h, 1), &s_off, size = 0.65)
		if ds.started {
			targets := [?]undo.Edit_Target{
				undo.edit_target_pooled(h, &rope.start_offset, typeid_of([3]f32)),
			}
			handles.begin_drag_edit(&_edit, targets[:], "Edit Rope Start Anchor")
		}
		if ds.dragging || ds.released {
			rope.start_offset = s_off
		}
		if ds.released do undo.edit_session_end(&_edit)
	}

	// End offset drag handle (in end_body local space, or owner local space when unattached)
	has_end_body := engine.pool_valid(&w.transforms, rope.end_body.handle)
	end_h := engine.Transform_Handle(rope.end_body.handle) if has_end_body else rope.owner
	if engine.pool_valid(&w.transforms, engine.Handle(end_h)) {
		gizmos.in_local_space(end_h, use_scale = false)
		e_off := rope.end_offset
		if !has_end_body && e_off == {} {
			e_off = {3.0, 0.0, 0.0}
		}
		de := handles.position_handle(handles.id_of(h, 2), &e_off, size = 0.65)
		if de.started {
			targets := [?]undo.Edit_Target{
				undo.edit_target_pooled(h, &rope.end_offset, typeid_of([3]f32)),
			}
			handles.begin_drag_edit(&_edit, targets[:], "Edit Rope End Anchor")
		}
		if de.dragging || de.released {
			rope.end_offset = e_off
		}
		if de.released do undo.edit_session_end(&_edit)
	}
}

// --- GameObject/Volume/* Primitive Trigger & Invisible Blocker Creators ---

@(private = "file")
_record_volume_comp :: proc(tH: engine.Transform_Handle, comp_handle: engine.Handle) {
	w := engine.ctx_world()
	if w == nil do return
	t := engine.pool_get(&w.transforms, engine.Handle(tH))
	if t == nil do return
	undo.record_add_component(tH, comp_handle, len(t.components) - 1)
}

@(menu_item={path="GameObject/Volume/Trigger Box", order=10, shortcut=""})
create_trigger_box_volume_menu :: proc() {
	scene := engine.sm_scene_get_active()
	if scene == nil do return
	root := engine.Transform_Handle(scene.root.handle)

	g := undo.group_begin("Create Trigger Box")
	defer undo.group_end(&g)

	tH := undo.record_create_child("Trigger Box", root)
	if tH == {} do return
	owned, ptr := engine.transform_add_comp(tH, .BoxCollider)
	if bc := cast(^physics3d.BoxCollider)ptr; bc != nil {
		bc.size = {2.0, 2.0, 2.0}
		bc.is_trigger = true
		bc.channel = .Trigger_Sensor
		bc.blocks_channels = physics3d.CHANNEL_TRIGGER_SENSOR
		bc.collision_mask = physics3d.MASK_ALL
		_record_volume_comp(tH, owned.handle)
	}
	undo.group_commit(&g)
	engine.inspector_request_select(tH)
}

@(menu_item={path="GameObject/Volume/Trigger Sphere", order=11, shortcut=""})
create_trigger_sphere_volume_menu :: proc() {
	scene := engine.sm_scene_get_active()
	if scene == nil do return
	root := engine.Transform_Handle(scene.root.handle)

	g := undo.group_begin("Create Trigger Sphere")
	defer undo.group_end(&g)

	tH := undo.record_create_child("Trigger Sphere", root)
	if tH == {} do return
	owned, ptr := engine.transform_add_comp(tH, .SphereCollider)
	if sc := cast(^physics3d.SphereCollider)ptr; sc != nil {
		sc.radius = 1.5
		sc.is_trigger = true
		sc.channel = .Trigger_Sensor
		sc.blocks_channels = physics3d.CHANNEL_TRIGGER_SENSOR
		sc.collision_mask = physics3d.MASK_ALL
		_record_volume_comp(tH, owned.handle)
	}
	undo.group_commit(&g)
	engine.inspector_request_select(tH)
}

@(menu_item={path="GameObject/Volume/Invisible Blocker", order=12, shortcut=""})
create_invisible_blocker_volume_menu :: proc() {
	scene := engine.sm_scene_get_active()
	if scene == nil do return
	root := engine.Transform_Handle(scene.root.handle)

	g := undo.group_begin("Create Invisible Blocker")
	defer undo.group_end(&g)

	tH := undo.record_create_child("Invisible Blocker", root)
	if tH == {} do return
	owned, ptr := engine.transform_add_comp(tH, .BoxCollider)
	if bc := cast(^physics3d.BoxCollider)ptr; bc != nil {
		bc.size = {2.0, 2.0, 2.0}
		bc.is_trigger = false
		bc.channel = .Solid_World
		bc.blocks_channels = physics3d.CHANNEL_SOLID_WORLD
		bc.collision_mask = physics3d.MASK_ALL
		_record_volume_comp(tH, owned.handle)
	}
	undo.group_commit(&g)
	engine.inspector_request_select(tH)
}
