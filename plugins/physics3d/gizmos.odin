package physics3d

// Collider wireframes, shared by two callers: the editor's selected-object
// gizmos (packages/physics3d/editor delegates here) and the in-app debug
// view — the DebugDraw phase subscriber draws EVERY enabled collider when
// engine.debug_draw_enabled is on. Full 3D: shapes go through the owner's
// world position and rotation (scale ignored, matching the sync: the sizes
// are scaled already). Drawn through engine/gizmos.

import "core:math"
import "core:math/linalg"
import sdf "haati:packages/physics_sdf"
import "haati:engine"
import "haati:engine/gizmos"

// Unity's collider gizmo green.
COLLIDER_GIZMO_COLOR :: [4]f32{0.57, 0.96, 0.55, 1}
SPRING_ARM_GIZMO_COLOR :: [4]f32{0.25, 0.85, 1.0, 1}
TIME_DILATION_GIZMO_COLOR :: [4]f32{0.45, 0.82, 1.0, 1}
ROPE_GIZMO_COLOR :: [4]f32{0.96, 0.78, 0.25, 1}
GRAVITY_FIELD_GIZMO_COLOR :: [4]f32{0.95, 0.55, 1.0, 1.0}

draw_physics_rope_wires :: proc(rope: ^PhysicsRope3D, color: [4]f32) {
	if rope == nil || rope.owner == {} do return
	w := engine.ctx_world()
	if w == nil do return

	if rope.is_bound && _state.world_ready && _state.world != nil && sdf.sdf_cable_is_valid(_state.world, rope.cable_id) {
		cb := &_state.world.cables[rope.cable_id]
		gizmos.with_color(color)
		for &st in cb.strands {
			n := len(st.nodes)
			for i in 0 ..< n - 1 {
				gizmos.line(st.nodes[i].pos, st.nodes[i + 1].pos)
			}
			for i in 0 ..< n {
				if st.nodes[i].contact_body != sdf.SDF_INVALID_BODY {
					gizmos.with_color({1.0, 0.42, 0.12, 1.0})
					gizmos.wire_sphere(st.nodes[i].pos, max(cb.radius * 1.25, f32(0.025)))
					gizmos.with_color(color)
				}
			}
			if n > 0 {
				gizmos.with_color({0.25, 0.95, 0.45, 1.0})
				gizmos.wire_sphere(st.nodes[0].pos, max(cb.radius * 1.5, f32(0.035)))
				gizmos.with_color({0.25, 0.85, 1.0, 1.0})
				gizmos.wire_sphere(st.nodes[n - 1].pos, max(cb.radius * 1.5, f32(0.035)))
				gizmos.with_color(color)
			}
		}
		return
	}

	start_pos, end_pos, _, _, ok := _resolve_rope_endpoints(w, rope)
	if !ok do return
	segs := clamp(int(rope.segments), 4, 48)
	span := linalg.length(end_pos - start_pos)
	eff_len := rope.length if rope.length > 1e-4 else span * max(rope.slack_factor, f32(1.0))
	if !rope.pin_end {
		end_pos = start_pos - {0, max(eff_len, f32(0.25)), 0}
	}
	sag := f32(0.0)
	if rope.pin_end && eff_len > span + 1e-3 {
		sag = min(math.sqrt(max(eff_len * eff_len - span * span, 0.0)) * 0.4, eff_len * 0.45)
	}
	gizmos.with_color(color)
	prev_p := start_pos
	for i in 1 ..= segs {
		f := f32(i) / f32(segs)
		p := linalg.lerp(start_pos, end_pos, f)
		if sag > 0.0 do p.y -= sag * 4.0 * f * (1.0 - f)
		gizmos.line(prev_p, p)
		prev_p = p
	}
	r_sock := max(rope.thickness * 1.4, f32(0.035))
	gizmos.with_color({0.25, 0.95, 0.45, 1.0})
	gizmos.wire_sphere(start_pos, r_sock)
	gizmos.with_color({0.25, 0.85, 1.0, 1.0})
	gizmos.wire_sphere(end_pos, r_sock)
}

draw_gravity_field_wires :: proc(gf: ^GravityField, color: [4]f32) {
	if gf == nil || gf.owner == {} do return
	gizmos.with_color(color)
	gizmos.in_local_space(gf.owner, use_scale = false)
	s := collider_scale(gf.owner)
	o := gf.center_offset * s
	switch gf.shape_mode {
	case .Sphere_Radius:
		r := max(gf.sphere_radius * max(s.x, max(s.y, s.z)), 0.05)
		gizmos.wire_sphere(o, r)
	case .Box_Or_Collider:
		sz := [3]f32{
			max(gf.box_size.x, 0.05) * s.x,
			max(gf.box_size.y, 0.05) * s.y,
			max(gf.box_size.z, 0.05) * s.z,
		}
		gizmos.wire_box(o, sz)
	case .Global_Infinite:
		gizmos.wire_sphere(o, 1.25)
	}
	if gf.mode == .Radial_Attractor {
		sign: f32 = gf.strength >= 0 ? 1.0 : -1.0
		dirs := [6][3]f32{{1,0,0}, {-1,0,0}, {0,1,0}, {0,-1,0}, {0,0,1}, {0,0,-1}}
		for d in dirs {
			p0 := o + d * (1.2 if sign > 0 else 0.4)
			p1 := o + d * (0.4 if sign > 0 else 1.2)
			gizmos.line(p0, p1)
		}
	} else {
		dir := linalg.normalize0(gf.direction)
		if linalg.length2(dir) < 1e-6 do dir = {0, -1, 0}
		if gf.mode == .Scale_Only {
			dir = {0, gf.gravity_scale >= 0 ? -1.0 : 1.0, 0}
		} else if gf.strength < 0 {
			dir = -dir
		}
		tip := o + dir * 1.35
		gizmos.line(o - dir * 0.65, tip)
		side := linalg.cross(dir, abs(dir.y) < 0.9 ? [3]f32{0, 1, 0} : [3]f32{1, 0, 0})
		side = linalg.normalize0(side) * 0.25
		gizmos.line(tip, tip - dir * 0.35 + side)
		gizmos.line(tip, tip - dir * 0.35 - side)
	}
}

draw_time_dilation_volume_wires :: proc(vol: ^TimeDilationVolume, color: [4]f32) {
	if vol == nil || vol.owner == {} do return
	gizmos.with_color(color)
	gizmos.in_local_space(vol.owner, use_scale = false)
	s := collider_scale(vol.owner)
	o := vol.center_offset * s
	if vol.shape_mode == .Sphere_Radius {
		r := max(vol.sphere_radius * max(s.x, max(s.y, s.z)), 0.01)
		gizmos.wire_sphere(o, r)
	} else {
		sz := [3]f32{
			max(vol.box_size.x, 0.01) * s.x,
			max(vol.box_size.y, 0.01) * s.y,
			max(vol.box_size.z, 0.01) * s.z,
		}
		gizmos.wire_box(o, sz)
	}
}

draw_spring_arm_wires :: proc(arm: ^SpringArm3D, color: [4]f32) {
	gizmos.with_color(color)
	gizmos.in_local_space(arm.owner, use_scale = false)
	dir := linalg.normalize0(arm.arm_direction_local)
	if linalg.length2(dir) < 1e-6 do dir = {0, 0, -1}
	start := arm.shoulder_offset
	tip := start + dir * max(arm.spring_length, 0.0)
	gizmos.line(start, tip)
	if arm.probe_radius > 0.001 {
		gizmos.wire_sphere(tip, arm.probe_radius)
	}
}

draw_box_collider_wires :: proc(c: ^BoxCollider, color: [4]f32) {
	gizmos.with_color(color)
	gizmos.in_local_space(c.owner, use_scale = false)
	size, o := box_scaled(c, collider_scale(c.owner))
	rot := c.rotation
	if rot == {} do rot = {0, 0, 0, 1}
	if rot != {0, 0, 0, 1} {
		m := engine.trs_matrix(o, rot, {1, 1, 1})
		gizmos.with_matrix(m)
		gizmos.wire_box({0, 0, 0}, size)
	} else {
		gizmos.wire_box(o, size)
	}
}

draw_sphere_collider_wires :: proc(c: ^SphereCollider, color: [4]f32) {
	gizmos.with_color(color)
	gizmos.in_local_space(c.owner, use_scale = false)
	radius, o := sphere_scaled(c, collider_scale(c.owner))
	gizmos.wire_sphere(o, radius)
}

draw_capsule_collider_wires :: proc(c: ^CapsuleCollider, color: [4]f32) {
	gizmos.with_color(color)
	gizmos.in_local_space(c.owner, use_scale = false)
	axis: [3]f32
	switch c.direction {
	case .X_Axis: axis = {1, 0, 0}
	case .Y_Axis: axis = {0, 1, 0}
	case .Z_Axis: axis = {0, 0, 1}
	}
	radius, height, o := capsule_scaled(c, collider_scale(c.owner))
	half := max(height * 0.5 - radius, 0)
	rot := c.rotation
	if rot == {} do rot = {0, 0, 0, 1}
	if rot != {0, 0, 0, 1} {
		m := engine.trs_matrix(o, rot, {1, 1, 1})
		gizmos.with_matrix(m)
		gizmos.wire_capsule(-axis * half, axis * half, radius)
	} else {
		gizmos.wire_capsule(o - axis * half, o + axis * half, radius)
	}
}

draw_cylinder_collider_wires :: proc(c: ^CylinderCollider, color: [4]f32) {
	gizmos.with_color(color)
	gizmos.in_local_space(c.owner, use_scale = false)
	axis: [3]f32
	switch c.direction {
	case .X_Axis: axis = {1, 0, 0}
	case .Y_Axis: axis = {0, 1, 0}
	case .Z_Axis: axis = {0, 0, 1}
	}
	radius, height, o := cylinder_scaled(c, collider_scale(c.owner))
	half := max(height * 0.5, 0.005)
	rot := c.rotation
	if rot == {} do rot = {0, 0, 0, 1}
	if rot != {0, 0, 0, 1} {
		m := engine.trs_matrix(o, rot, {1, 1, 1})
		gizmos.with_matrix(m)
		gizmos.wire_cylinder(-axis * half, axis * half, radius)
	} else {
		gizmos.wire_cylinder(o - axis * half, o + axis * half, radius)
	}
}

draw_box_collider_solid :: proc(c: ^BoxCollider, color: [4]f32) {
	gizmos.with_color(color)
	gizmos.in_local_space(c.owner, use_scale = false)
	size, o := box_scaled(c, collider_scale(c.owner))
	rot := c.rotation
	if rot == {} do rot = {0, 0, 0, 1}
	if rot != {0, 0, 0, 1} {
		m := engine.trs_matrix(o, rot, {1, 1, 1})
		gizmos.with_matrix(m)
		gizmos.solid_box({0, 0, 0}, size)
	} else {
		gizmos.solid_box(o, size)
	}
}

draw_sphere_collider_solid :: proc(c: ^SphereCollider, color: [4]f32) {
	gizmos.with_color(color)
	gizmos.in_local_space(c.owner, use_scale = false)
	radius, o := sphere_scaled(c, collider_scale(c.owner))
	gizmos.solid_sphere(o, radius)
}

draw_capsule_collider_solid :: proc(c: ^CapsuleCollider, color: [4]f32) {
	gizmos.with_color(color)
	gizmos.in_local_space(c.owner, use_scale = false)
	axis: [3]f32
	switch c.direction {
	case .X_Axis: axis = {1, 0, 0}
	case .Y_Axis: axis = {0, 1, 0}
	case .Z_Axis: axis = {0, 0, 1}
	}
	radius, height, o := capsule_scaled(c, collider_scale(c.owner))
	half := max(height * 0.5 - radius, 0)
	rot := c.rotation
	if rot == {} do rot = {0, 0, 0, 1}
	if rot != {0, 0, 0, 1} {
		m := engine.trs_matrix(o, rot, {1, 1, 1})
		gizmos.with_matrix(m)
		gizmos.solid_capsule(-axis * half, axis * half, radius)
	} else {
		gizmos.solid_capsule(o - axis * half, o + axis * half, radius)
	}
}

draw_cylinder_collider_solid :: proc(c: ^CylinderCollider, color: [4]f32) {
	gizmos.with_color(color)
	gizmos.in_local_space(c.owner, use_scale = false)
	axis: [3]f32
	switch c.direction {
	case .X_Axis: axis = {1, 0, 0}
	case .Y_Axis: axis = {0, 1, 0}
	case .Z_Axis: axis = {0, 0, 1}
	}
	radius, height, o := cylinder_scaled(c, collider_scale(c.owner))
	half := max(height * 0.5, 0.005)
	rot := c.rotation
	if rot == {} do rot = {0, 0, 0, 1}
	if rot != {0, 0, 0, 1} {
		m := engine.trs_matrix(o, rot, {1, 1, 1})
		gizmos.with_matrix(m)
		gizmos.solid_cylinder(-axis * half, axis * half, radius)
	} else {
		gizmos.solid_cylinder(o - axis * half, o + axis * half, radius)
	}
}

draw_mesh_collider_wires :: proc(c: ^MeshCollider, color: [4]f32) {
	w := engine.ctx_world()
	pptr, ok := resolve_mesh_collider_pptr(w, c)
	if !ok do return
	tmp_mf := engine.MeshFilter{mesh = pptr}
	verts, inds, g_ok := engine.mesh_read_cpu_geometry(&tmp_mf, context.temp_allocator)
	if !g_ok || len(verts) < 3 do return

	gizmos.with_color(color)
	gizmos.in_local_space(c.owner, use_scale = false)
	s := collider_scale(c.owner)
	o := c.center * s
	rot := c.rotation
	if rot == {} do rot = {0, 0, 0, 1}
	if rot != {0, 0, 0, 1} {
		m := engine.trs_matrix(o, rot, {1, 1, 1})
		gizmos.with_matrix(m)
		o = {0, 0, 0}
	}

	tri_count := len(inds) / 3
	if tri_count > 0 && tri_count <= 256 {
		for t in 0 ..< tri_count {
			v0 := o + verts[inds[t * 3 + 0]].position * s
			v1 := o + verts[inds[t * 3 + 1]].position * s
			v2 := o + verts[inds[t * 3 + 2]].position * s
			gizmos.line(v0, v1)
			gizmos.line(v1, v2)
			gizmos.line(v2, v0)
		}
	} else {
		bmin := [3]f32{max(f32), max(f32), max(f32)}
		bmax := [3]f32{-max(f32), -max(f32), -max(f32)}
		for v in verts {
			p := v.position * s
			bmin = linalg.min(bmin, p)
			bmax = linalg.max(bmax, p)
		}
		gizmos.wire_box(o + (bmin + bmax) * 0.5, bmax - bmin)
	}
}

// Every enabled collider as a wireframe (Unity's Physics Debug view, there is
// no selection in the app).
@(phase={key=DebugDraw, mode=App})
debug_draw :: proc() {
	w := engine.ctx_world()
	it := engine.pool_iterator(box_colliders(w))
	for c, _ in engine.pool_next(&it) {
		if c.enabled do draw_box_collider_wires(c, COLLIDER_GIZMO_COLOR)
	}
	it2 := engine.pool_iterator(sphere_colliders(w))
	for c, _ in engine.pool_next(&it2) {
		if c.enabled do draw_sphere_collider_wires(c, COLLIDER_GIZMO_COLOR)
	}
	it3 := engine.pool_iterator(capsule_colliders(w))
	for c, _ in engine.pool_next(&it3) {
		if c.enabled do draw_capsule_collider_wires(c, COLLIDER_GIZMO_COLOR)
	}
	it3b := engine.pool_iterator(cylinder_colliders(w))
	for c, _ in engine.pool_next(&it3b) {
		if c.enabled do draw_cylinder_collider_wires(c, COLLIDER_GIZMO_COLOR)
	}
	it4 := engine.pool_iterator(mesh_colliders(w))
	for c, _ in engine.pool_next(&it4) {
		if c.enabled do draw_mesh_collider_wires(c, COLLIDER_GIZMO_COLOR)
	}
	if vol_pool := time_dilation_volumes(w); vol_pool != nil {
		it5 := engine.pool_iterator(vol_pool)
		for vol, _ in engine.pool_next(&it5) {
			if vol.enabled do draw_time_dilation_volume_wires(vol, TIME_DILATION_GIZMO_COLOR)
		}
	}
}
