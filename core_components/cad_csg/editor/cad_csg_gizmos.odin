package cad_csg_editor

// Scene3D CSG volume picking, chunk/warped/SDF collider wireframes, per-brush & 6-face gizmos, and deferred slice queue.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:sync"
import "core:time"
import im "haati:external/odin-imgui"
import engine "haati:engine"
import "haati:engine/gizmos"
import input "haati:engine/input"
import "haati:editor/handles"
import "haati:editor/undo"
import cad_csg "haati:packages/cad_csg"
import hooks "haati:editor/plugin_hooks"
import physics3d "haati:packages/physics3d"
import sdf "haati:packages/physics_sdf"

// ============================================================================
// SCENE3D PICKING, COMPONENT GIZMOS & MODAL CAD BLOCKOUT TOOLS
// ============================================================================

@(private = "package")
_pick_csg_volume_click :: proc(view: engine.Render_View, ray: engine.Ray) -> (tH: engine.Transform_Handle, t: f32, ok: bool) {
	_ = view
	_, _, hit_t, hit_vol, hit_b_idx, hit_ok := cad_csg.csg_raycast_world(ray)
	if !hit_ok || hit_vol == nil do return {}, 0, false
	if hit_b_idx >= 0 && hit_b_idx != _ed.selected_brush_idx {
		_ed.selected_brush_idx = hit_b_idx
		_ed.brush_gizmo_dragging = false
	}
	return engine.Transform_Handle(hit_vol.owner), hit_t, true
}

@(private = "package")
_pick_csg_volume_band :: proc(view: engine.Render_View, rmin, rmax: [2]f32, out: ^[dynamic]engine.Transform_Handle) {
	w := engine.ctx_world()
	if w == nil do return
	it := engine.pool_iterator(cad_csg.csg_volumes(w))
	for vol, _ in engine.pool_next(&it) {
		if !vol.enabled || !engine.transform_active_in_hierarchy(vol.owner) do continue
		lo, hi, aabb_ok := cad_csg.csg_volume_local_aabb(vol)
		if !aabb_ok do continue
		tw := engine.transform_world(engine.Transform_Handle(vol.owner))
		model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)

		first := true
		pmin, pmax: [2]f32
		for k in 0 ..< 8 {
			local := [4]f32{
				k & 1 == 0 ? lo.x : hi.x,
				k & 2 == 0 ? lo.y : hi.y,
				k & 4 == 0 ? lo.z : hi.z,
				1.0,
			}
			wp := (model * local).xyz
			if px, pok := gizmos.helper_project_in(view, wp); pok {
				if first {
					pmin, pmax = px, px
					first = false
				} else {
					pmin = {min(pmin.x, px.x), min(pmin.y, px.y)}
					pmax = {max(pmax.x, px.x), max(pmax.y, px.y)}
				}
			}
		}
		if !first && pmin.x <= rmax.x && pmax.x >= rmin.x && pmin.y <= rmax.y && pmax.y >= rmin.y {
			append(out, engine.Transform_Handle(vol.owner))
		}
	}
}

// Draws the 8m x 8m x 8m Voxel-like `CSG_Chunk` spatial cells + per-chunk telemetry in Scene3D!
@(private = "package")
_draw_csg_chunk_grid :: proc(vol: ^cad_csg.CSGVolume) {
	if vol == nil || !_ed.show_chunk_grid || len(vol.chunks) == 0 do return
	tw := engine.transform_world(engine.Transform_Handle(vol.owner))
	cs := max(vol.chunk_size, 2.0)

	gizmos.in_world_space()
	for coord, ch in vol.chunks {
		if ch == nil || len(ch.indices) == 0 do continue
		cell_min := [3]f32{f32(coord.x) * cs, f32(coord.y) * cs, f32(coord.z) * cs}
		cell_center := tw.position + cell_min + [3]f32{cs * 0.5, cs * 0.5, cs * 0.5}

		// 1. Subtle 8m^3 Voxel-like spatial grid cell boundary
		gizmos.with_depth_test(true)
		gizmos.with_color({0.20, 0.85, 0.95, 0.26})
		gizmos.wire_box(cell_center, {cs, cs, cs} * tw.scale)

		// 2. Tight active chunk geometry AABB + telemetry pill
		geom_center := tw.position + (ch.aabb_min + ch.aabb_max) * 0.5
		geom_size   := (ch.aabb_max - ch.aabb_min) * tw.scale
		gizmos.with_depth_test(false)
		gizmos.with_color({0.30, 0.95, 0.65, 0.65})
		gizmos.wire_box(geom_center, geom_size)

		hulls_n := len(ch.destructible_hulls) + len(ch.indestructible_hulls)
		tris_n  := len(ch.indices) / 3
		lbl := fmt.tprintf("Chunk (%d,%d,%d) | %d hulls | %d tris", coord.x, coord.y, coord.z, hulls_n, tris_n)
		_draw_3d_tracked_pill(tw.position + {geom_center.x - tw.position.x, ch.aabb_max.y + 0.25, geom_center.z - tw.position.z}, lbl, {0.40, 0.95, 1.0, 0.95})
	}
}

@(private = "file")
_draw_oriented_aabb_wire :: proc(lo, hi: [3]f32, world_pos: [3]f32, world_rot: quaternion128) {
	_draw_warped_box_wire(lo, hi, nil, world_pos, world_rot, {}, quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)))
}

@(private = "file")
_draw_warped_segment :: proc(
	warp_shape: ^sdf.SDF_Shape,
	p0_warp:    [3]f32,
	p1_warp:    [3]f32,
	world_pos:  [3]f32,
	world_rot:  quaternion128,
	segs:       int = 8,
) {
	if warp_shape == nil || !sdf.sdf_shape_has_warps(warp_shape) {
		pa := world_pos + linalg.quaternion128_mul_vector3(world_rot, p0_warp)
		pb := world_pos + linalg.quaternion128_mul_vector3(world_rot, p1_warp)
		gizmos.line(pa, pb)
		return
	}
	n := max(segs, 2)
	prev := world_pos + linalg.quaternion128_mul_vector3(world_rot, sdf.sdf_warp_point_forward(warp_shape, p0_warp))
	for i in 1 ..= n {
		t := f32(i) / f32(n)
		pw_loc := sdf.sdf_warp_point_forward(warp_shape, linalg.lerp(p0_warp, p1_warp, t))
		cur := world_pos + linalg.quaternion128_mul_vector3(world_rot, pw_loc)
		gizmos.line(prev, cur)
		prev = cur
	}
}

@(private = "file")
_draw_warped_box_wire :: proc(
	lo, hi:        [3]f32,
	warp_shape:    ^sdf.SDF_Shape,
	warp_pos:      [3]f32,
	warp_rot:      quaternion128,
	sub_local_pos: [3]f32,
	sub_local_rot: quaternion128,
) {
	corners := [8][3]f32{
		{lo.x, lo.y, lo.z}, {hi.x, lo.y, lo.z}, {hi.x, hi.y, lo.z}, {lo.x, hi.y, lo.z},
		{lo.x, lo.y, hi.z}, {hi.x, lo.y, hi.z}, {hi.x, hi.y, hi.z}, {lo.x, hi.y, hi.z},
	}
	edges := [12][2]int{
		{0, 1}, {1, 2}, {2, 3}, {3, 0},
		{4, 5}, {5, 6}, {6, 7}, {7, 4},
		{0, 4}, {1, 5}, {2, 6}, {3, 7},
	}
	for e in edges {
		p0 := sub_local_pos + linalg.quaternion128_mul_vector3(sub_local_rot, corners[e[0]])
		p1 := sub_local_pos + linalg.quaternion128_mul_vector3(sub_local_rot, corners[e[1]])
		_draw_warped_segment(warp_shape, p0, p1, warp_pos, warp_rot, 8)
	}
}

// Draws the live runtime `SDF_Shape` collider geometry (including bend & deform warps) for any CSGVolume SDF body.
@(private = "file")
_draw_sdf_shape_wireframe :: proc(
	shape:           ^sdf.SDF_Shape,
	world_pos:       [3]f32,
	world_rot:       quaternion128,
	root_warp_shape: ^sdf.SDF_Shape = nil,
	root_pos:        [3]f32 = {},
	root_rot:        quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)),
	sub_local_pos:   [3]f32 = {},
	sub_local_rot:   quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)),
	prim_budget:     ^int = nil,
) {
	if shape == nil do return
	if prim_budget != nil && prim_budget^ <= 0 do return
	warp_shape := root_warp_shape if (root_warp_shape != nil && sdf.sdf_shape_has_warps(root_warp_shape)) else (shape if sdf.sdf_shape_has_warps(shape) else nil)
	warp_pos   := root_pos if root_warp_shape != nil else world_pos
	warp_rot   := root_rot if root_warp_shape != nil else world_rot

	#partial switch shape.kind {
	case .Box:
		gizmos.with_color({0.25, 0.95, 0.35, 0.92})
		_draw_warped_box_wire(-shape.half_extents, shape.half_extents, warp_shape, warp_pos, warp_rot, sub_local_pos, sub_local_rot)

	case .Sphere:
		gizmos.with_color({0.25, 0.95, 0.35, 0.92})
		gizmos.wire_sphere(world_pos, shape.radius)

	case .Capsule, .Cylinder:
		gizmos.with_color({0.25, 0.95, 0.45, 0.92})
		r    := max(shape.radius, f32(0.01))
		hh   := max(shape.half_height, f32(0.005))
		SEGS :: 20
		for si in 0 ..< SEGS {
			a0 := (f32(si) / f32(SEGS)) * 2.0 * f32(math.PI)
			a1 := (f32(si + 1) / f32(SEGS)) * 2.0 * f32(math.PI)
			c0, s0 := math.cos(a0) * r, math.sin(a0) * r
			c1, s1 := math.cos(a1) * r, math.sin(a1) * r
			for y_sgn in ([2]f32{-1.0, 1.0}) {
				p0 := sub_local_pos + linalg.quaternion128_mul_vector3(sub_local_rot, [3]f32{c0, y_sgn * hh, s0})
				p1 := sub_local_pos + linalg.quaternion128_mul_vector3(sub_local_rot, [3]f32{c1, y_sgn * hh, s1})
				_draw_warped_segment(warp_shape, p0, p1, warp_pos, warp_rot, 2)
			}
		}
		rail_dirs := [4][2]f32{{r, 0}, {-r, 0}, {0, r}, {0, -r}}
		for rd in rail_dirs {
			p_lo := sub_local_pos + linalg.quaternion128_mul_vector3(sub_local_rot, [3]f32{rd.x, -hh, rd.y})
			p_hi := sub_local_pos + linalg.quaternion128_mul_vector3(sub_local_rot, [3]f32{rd.x,  hh, rd.y})
			_draw_warped_segment(warp_shape, p_lo, p_hi, warp_pos, warp_rot, 6)
		}
		if shape.kind == .Capsule {
			ARC_SEGS :: 10
			for ai in 0 ..< ARC_SEGS {
				t0 := (f32(ai) / f32(ARC_SEGS)) * f32(math.PI)
				t1 := (f32(ai + 1) / f32(ARC_SEGS)) * f32(math.PI)
				cx0, sy0 := math.cos(t0) * r, math.sin(t0) * r
				cx1, sy1 := math.cos(t1) * r, math.sin(t1) * r
				// Top & bottom XY and ZY dome arcs
				for plane_idx in 0 ..< 2 {
					for cap_sgn in ([2]f32{1.0, -1.0}) {
						l0 := plane_idx == 0 ? [3]f32{cx0, cap_sgn * (hh + sy0), 0} : [3]f32{0, cap_sgn * (hh + sy0), cx0}
						l1 := plane_idx == 0 ? [3]f32{cx1, cap_sgn * (hh + sy1), 0} : [3]f32{0, cap_sgn * (hh + sy1), cx1}
						p0 := sub_local_pos + linalg.quaternion128_mul_vector3(sub_local_rot, l0)
						p1 := sub_local_pos + linalg.quaternion128_mul_vector3(sub_local_rot, l1)
						_draw_warped_segment(warp_shape, p0, p1, warp_pos, warp_rot, 2)
					}
				}
			}
		}

	case .CSG_Convex:
		if shape.convex != nil && len(shape.convex.edges) > 0 && len(shape.convex.verts) > 0 {
			gizmos.with_color({0.20, 0.95, 0.65, 0.92})
			for e in shape.convex.edges {
				if int(e.x) < len(shape.convex.verts) && int(e.y) < len(shape.convex.verts) {
					p0 := sub_local_pos + linalg.quaternion128_mul_vector3(sub_local_rot, shape.convex.verts[e.x])
					p1 := sub_local_pos + linalg.quaternion128_mul_vector3(sub_local_rot, shape.convex.verts[e.y])
					_draw_warped_segment(warp_shape, p0, p1, warp_pos, warp_rot, 8)
				}
			}
		} else {
			gizmos.with_color({0.20, 0.95, 0.65, 0.85})
			_draw_oriented_aabb_wire(shape.local_aabb_min, shape.local_aabb_max, world_pos, world_rot)
		}

	case .Mesh_SDF:
		if bm := shape.brickmap; bm != nil && len(bm.surface_tris) > 0 && len(bm.surface_verts) > 0 {
			gizmos.with_color({0.20, 0.95, 0.65, 0.85})
			step := max(len(bm.surface_tris) / 512, 1)
			for ti := 0; ti < len(bm.surface_tris); ti += step {
				tri := bm.surface_tris[ti]
				v0 := sub_local_pos + linalg.quaternion128_mul_vector3(sub_local_rot, bm.surface_verts[tri[0]])
				v1 := sub_local_pos + linalg.quaternion128_mul_vector3(sub_local_rot, bm.surface_verts[tri[1]])
				v2 := sub_local_pos + linalg.quaternion128_mul_vector3(sub_local_rot, bm.surface_verts[tri[2]])
				if warp_shape != nil {
					v0 = sdf.sdf_warp_point_forward(warp_shape, v0)
					v1 = sdf.sdf_warp_point_forward(warp_shape, v1)
					v2 = sdf.sdf_warp_point_forward(warp_shape, v2)
				}
				w0 := warp_pos + linalg.quaternion128_mul_vector3(warp_rot, v0)
				w1 := warp_pos + linalg.quaternion128_mul_vector3(warp_rot, v1)
				w2 := warp_pos + linalg.quaternion128_mul_vector3(warp_rot, v2)
				gizmos.line(w0, w1)
				gizmos.line(w1, w2)
				gizmos.line(w2, w0)
			}
		} else {
			gizmos.with_color({0.20, 0.95, 0.65, 0.85})
			_draw_oriented_aabb_wire(shape.local_aabb_min, shape.local_aabb_max, world_pos, world_rot)
		}

	case .Compound:
		if shape.compound != nil {
			parent_w := root_warp_shape if root_warp_shape != nil else shape
			p_pos    := root_pos if root_warp_shape != nil else world_pos
			p_rot    := root_rot if root_warp_shape != nil else world_rot
			for &sub in shape.compound.subs {
				if prim_budget != nil && prim_budget^ <= 0 do break
				sub_pos := world_pos + linalg.quaternion128_mul_vector3(world_rot, sub.local_pos)
				sub_rot := world_rot * sub.local_rot
				_draw_sdf_shape_wireframe(&sub.shape, sub_pos, sub_rot, parent_w, p_pos, p_rot, sub.local_pos, sub.local_rot, prim_budget)
				if prim_budget != nil do prim_budget^ -= 1
			}
		}

	case .Faker_Mesh:
		if shape.faker_mesh == nil do return
		fm := shape.faker_mesh
		gizmos.with_color({0.15, 0.90, 1.0, 0.45})
		_draw_oriented_aabb_wire(shape.local_aabb_min, shape.local_aabb_max, world_pos, world_rot)

		if fm.mesh_sdf != nil && fm.mesh_sdf.voxel_size > 1e-5 {
			bm := fm.mesh_sdf
			brick_span := f32(sdf.SDF_BRICK_DIM) * bm.voxel_size
			brick_radius := brick_span * 0.87
			gizmos.with_color({0.15, 0.90, 1.0, 0.85})
			drawn := 0
			max_bricks := min(512, prim_budget^) if prim_budget != nil else 512
			for bz in 0 ..< bm.grid_bricks.z {
				for by in 0 ..< bm.grid_bricks.y {
					for bx in 0 ..< bm.grid_bricks.x {
						if drawn >= max_bricks do break
						idx := (bz * bm.grid_bricks.y + by) * bm.grid_bricks.x + bx
						if int(idx) >= len(bm.brick_indices) || bm.brick_indices[idx] < 0 do continue
						b_lo := bm.origin + [3]f32{f32(bx) * brick_span, f32(by) * brick_span, f32(bz) * brick_span}
						b_hi := b_lo + [3]f32{brick_span, brick_span, brick_span}
						b_mid_mesh := (b_lo + b_hi) * 0.5
						b_mid_body := fm.mesh_offset + fm.cut_offset + linalg.quaternion128_mul_vector3(fm.mesh_rot, b_mid_mesh * fm.mesh_scale)
						clipped_out := false
						for sp in fm.cut_planes {
							if linalg.dot([3]f32{sp.x, sp.y, sp.z}, b_mid_body) - sp.w > brick_radius {
								clipped_out = true
								break
							}
						}
						if clipped_out do continue
						m_rot := world_rot * fm.mesh_rot
						m_pos := world_pos + linalg.quaternion128_mul_vector3(world_rot, fm.mesh_offset + fm.cut_offset)
						_draw_oriented_aabb_wire(b_lo * fm.mesh_scale, b_hi * fm.mesh_scale, m_pos, m_rot)
						drawn += 1
					}
					if drawn >= max_bricks do break
				}
				if drawn >= max_bricks do break
			}
			if prim_budget != nil do prim_budget^ -= drawn
		}

		if sdf.sdf_voxel64_view_valid(fm.cut_grid64) && fm.cut_grid64.has_cuts != nil && fm.cut_grid64.has_cuts^ {
			v := fm.cut_grid64
			brick_span := f32(8) * v.voxel_size^
			gizmos.with_color({1.0, 0.65, 0.15, 0.90})
			cut_pos := world_pos + linalg.quaternion128_mul_vector3(world_rot, fm.cut_offset)
			for bidx in 0 ..< sdf.SDF_VOXEL64_BRICK_TOTAL {
				w_idx := bidx >> 6
				bit   := u64(1) << u32(bidx & 63)
				if (v.cut_brick_mask^[w_idx] & bit) == 0 do continue
				bx := bidx & 7
				by := (bidx >> 3) & 7
				bz := (bidx >> 6) & 7
				b_lo := v.origin^ + [3]f32{f32(bx) * brick_span, f32(by) * brick_span, f32(bz) * brick_span}
				_draw_oriented_aabb_wire(b_lo, b_lo + {brick_span, brick_span, brick_span}, cut_pos, world_rot)
			}
		}

		if len(fm.cut_planes) > 0 {
			ext := (shape.local_aabb_max - shape.local_aabb_min) * 0.5
			r_q := max(f32(0.35), max(ext.x, max(ext.y, ext.z)))
			c_box := (shape.local_aabb_min + shape.local_aabb_max) * 0.5
			gizmos.with_color({1.0, 0.25, 0.85, 0.90})
			for sp in fm.cut_planes {
				n := linalg.normalize0([3]f32{sp.x, sp.y, sp.z})
				if linalg.length2(n) < 0.25 do continue
				d := sp.w
				p0 := c_box - n * (linalg.dot(n, c_box) - d)
				t1 := linalg.normalize0(linalg.cross(n, [3]f32{0, 1, 0} if abs(n.y) < 0.9 else [3]f32{1, 0, 0}))
				t2 := linalg.normalize0(linalg.cross(n, t1))
				q0 := world_pos + linalg.quaternion128_mul_vector3(world_rot, p0 - t1*r_q - t2*r_q)
				q1 := world_pos + linalg.quaternion128_mul_vector3(world_rot, p0 + t1*r_q - t2*r_q)
				q2 := world_pos + linalg.quaternion128_mul_vector3(world_rot, p0 + t1*r_q + t2*r_q)
				q3 := world_pos + linalg.quaternion128_mul_vector3(world_rot, p0 - t1*r_q + t2*r_q)
				gizmos.line(q0, q1)
				gizmos.line(q1, q2)
				gizmos.line(q2, q3)
				gizmos.line(q3, q0)
			}
		}

	case .Voxel_Grid:
		if sdf.sdf_voxel64_solid_view_valid(shape.voxel_grid64) {
			v := shape.voxel_grid64
			brick_span := f32(8) * v.voxel_size^
			drawn := 0
			max_bricks := min(512, prim_budget^) if prim_budget != nil else 512
			gizmos.with_color({0.45, 0.95, 0.25, 0.82})
			for bidx in 0 ..< sdf.SDF_VOXEL64_BRICK_TOTAL {
				if drawn >= max_bricks do break
				if v.active_mask != nil {
					w_idx := bidx >> 6
					bit   := u64(1) << u32(bidx & 63)
					if (v.active_mask^[w_idx] & bit) == 0 do continue
				} else if v.brick_map^[bidx] < 0 {
					continue
				}
				bx := bidx & 7
				by := (bidx >> 3) & 7
				bz := (bidx >> 6) & 7
				b_lo := v.origin^ + [3]f32{f32(bx) * brick_span, f32(by) * brick_span, f32(bz) * brick_span}
				_draw_oriented_aabb_wire(b_lo, b_lo + {brick_span, brick_span, brick_span}, world_pos, world_rot)
				drawn += 1
			}
			if prim_budget != nil do prim_budget^ -= drawn
		} else {
			gizmos.with_color({0.45, 0.95, 0.25, 0.82})
			_draw_oriented_aabb_wire(shape.local_aabb_min, shape.local_aabb_max, world_pos, world_rot)
			if prim_budget != nil do prim_budget^ -= 1
		}

	case:
		gizmos.with_color({0.35, 0.90, 0.55, 0.75})
		_draw_oriented_aabb_wire(shape.local_aabb_min, shape.local_aabb_max, world_pos, world_rot)
		if prim_budget != nil do prim_budget^ -= 1
	}

	// Render live deformed surface wireframe patches over each active soft-deform stamp
	if root_warp_shape == nil && shape.deform_stamps != nil && shape.deform_stamps.count > 0 {
		N :: 7
		gizmos.with_color({0.15, 1.0, 0.75, 0.95})
		cnt := min(int(shape.deform_stamps.count), sdf.SDF_MAX_DEFORM_STAMPS)
		for si in 0 ..< cnt {
			st := shape.deform_stamps.stamps[si]
			if abs(st.depth) < 1e-5 do continue
			R := max(st.radius, f32(0.15))
			n := linalg.normalize0(st.normal)
			if linalg.length2(n) < 0.25 do n = {0, 1, 0}
			up_ref := [3]f32{0, 1, 0} if abs(n.y) < 0.9 else [3]f32{1, 0, 0}
			t1 := linalg.normalize0(linalg.cross(up_ref, n))
			t2 := linalg.normalize0(linalg.cross(n, t1))

			grid_pts: [N][N][3]f32
			grid_ok:  [N][N]bool
			span := R * 0.90
			for iv in 0 ..< N {
				fv := (f32(iv) / f32(N - 1) - 0.5) * 2.0 * span
				for iu in 0 ..< N {
					fu := (f32(iu) / f32(N - 1) - 0.5) * 2.0 * span
					if fu * fu + fv * fv > R * R do continue
					q_tan := st.center + t1 * fu + t2 * fv
					d0, g0 := sdf.sdf_eval_base_local(shape, q_tan)
					if abs(d0) >= R * 0.85 do continue
					q_rest := q_tan - g0 * d0
					q_def := sdf.sdf_warp_point_forward(shape, q_rest)
					grid_pts[iv][iu] = world_pos + linalg.quaternion128_mul_vector3(world_rot, q_def)
					grid_ok[iv][iu] = true
				}
			}
			for iv in 0 ..< N {
				for iu in 0 ..< N {
					if !grid_ok[iv][iu] do continue
					if iu + 1 < N && grid_ok[iv][iu + 1] {
						gizmos.line(grid_pts[iv][iu], grid_pts[iv][iu + 1])
					}
					if iv + 1 < N && grid_ok[iv + 1][iu] {
						gizmos.line(grid_pts[iv][iu], grid_pts[iv + 1][iu])
					}
				}
			}
		}
	}
}

@(private = "package")
_draw_volume_sdf_collider_gizmo :: proc(vol: ^cad_csg.CSGVolume) {
	if vol == nil do return
	sw := physics3d.physics_world_sdf()
	if (sw == nil || !physics3d._state.world_ready) && cad_csg.csg_volume_uses_analytic_prims(vol) {
		tw    := engine.transform_world(vol.owner)
		w_rot := engine.quat_to_native(tw.rotation)
		eff_s := tw.scale
		eff_o := [3]f32{0, 0, 0}
		if (vol.kind == .Faker_Mesh) {
			fs := cad_csg.csg_faker_scale(vol)
			eff_s = tw.scale * fs
			eff_o = cad_csg.csg_faker_offset(vol) * tw.scale
		}
		budget_ed := 128
		gizmos.in_world_space()
		gizmos.with_depth_test(false)
		for pr in vol.analytic_prims {
			sub := cad_csg.csg_analytic_prim_to_sdf_sub(pr, eff_s)
			sub.local_pos += eff_o
			sp := tw.position + linalg.quaternion128_mul_vector3(w_rot, sub.local_pos)
			sr := w_rot * sub.local_rot
			_draw_sdf_shape_wireframe(&sub.shape, sp, sr, prim_budget = &budget_ed)
		}
		return
	}
	if sw == nil || !physics3d._state.world_ready do return

	draw_bid :: proc(sw: ^sdf.SDF_World, bid: physics3d.BodyID, budget: ^int) {
		if budget^ <= 0 || !physics3d.is_body_valid(bid) do return
		sid := physics3d.body_id_to_sdf(bid)
		if !sdf.sdf_body_is_valid(sw, sid) do return
		b := &sw.bodies[sid]
		_draw_sdf_shape_wireframe(&b.shape, b.pos, b.rot, prim_budget = budget)
	}

	sync.rw_mutex_shared_lock(&physics3d._state.query_rw_mu)
	defer sync.rw_mutex_shared_unlock(&physics3d._state.query_rw_mu)

	// Cap total bricks/sub-shapes drawn across ALL chunks of a selected CSGVolume so 19-chunk compounds stay < 0.1 ms!
	budget := 384
	gizmos.in_world_space()
	gizmos.with_depth_test(false)
	draw_bid(sw, vol.dynamic_body, &budget)
	draw_bid(sw, vol.faker_static_body, &budget)
	for _, ch in vol.chunks {
		if budget <= 0 do break
		if ch != nil {
			draw_bid(sw, ch.static_body, &budget)
		}
	}
}

// Draws and handles the 3D W / E / R Transform Gizmo directly on the selected `CSG_Brush`
// inside a multi-brush `CSGVolume` so individual CSG brushes can be moved, rotated, or scaled!
@(private = "package")
_draw_and_handle_selected_brush_gizmo :: proc(vol: ^cad_csg.CSGVolume, tool: handles.Tool) {
	if vol == nil || _ed.selected_brush_idx < 0 || _ed.selected_brush_idx >= len(vol.brushes) do return
	f := handles.frame()
	if !f.valid do return

	// Allow clicking a different brush inside the volume when not dragging the gizmo handle
	if f.input.clicked && f.input.hovered && !handles.consumes_mouse() {
		if _, _, _, hit_vol, hit_b_idx, hit_ok := cad_csg.csg_raycast_world(f.ray); hit_ok && hit_vol == vol && hit_b_idx >= 0 {
			if hit_b_idx != _ed.selected_brush_idx {
				_ed.selected_brush_idx = hit_b_idx
				_ed.brush_gizmo_dragging = false
			}
		}
	}

	b := &vol.brushes[_ed.selected_brush_idx]
	tw := engine.transform_world(engine.Transform_Handle(vol.owner))
	model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
	m_det := linalg.determinant(model)
	if math.is_nan(m_det) || math.is_inf(m_det, 0) || abs(m_det) < 1e-12 do return
	inv_m := linalg.inverse(model)
	origin := (model * [4]f32{b.center.x, b.center.y, b.center.z, 1.0}).xyz

	v := f.view
	cam_fwd := [3]f32{-v.view[2, 0], -v.view[2, 1], -v.view[2, 2]}
	cam_depth := linalg.dot(origin - v.cam_pos, cam_fwd)
	if cam_depth <= 0.01 && !_ed.brush_gizmo_dragging do return

	dist := max(cam_depth, 0.25) * (2.41421356 / max(abs(v.proj[1, 1]), 0.1))
	if abs(v.proj[3, 3]) > 0.5 && abs(v.proj[1, 1]) > 1e-6 {
		dist = (1.0 / abs(v.proj[1, 1])) * 2.41421356
	}
	size := dist * 0.15
	if size <= 0 do return

	gizmos.in_world_space()
	_BRUSH_GIZMO_ID :: u64(0x4353_475f_4252_5348)
	d: handles.Drag

	#partial switch tool {
	case .Translate:
		pos := origin
		d = handles.position_handle(_BRUSH_GIZMO_ID, &pos, engine.quat_to_native(tw.rotation), size, handles.PRIO_TOOL)
		if d.started {
			csg_history_ensure_baseline(vol)
			_ed.brush_gizmo_dragging   = true
			_ed.brush_gizmo_start_pos  = origin
			_ed.brush_gizmo_start_cent = b.center
		}
		if _ed.brush_gizmo_dragging && (d.dragging || d.released) {
			old_c := b.center
			delta_w := pos - _ed.brush_gizmo_start_pos
			delta_l := (inv_m * [4]f32{delta_w.x, delta_w.y, delta_w.z, 0.0}).xyz
			b.center = _ed.brush_gizmo_start_cent + delta_l
			half_r := max(b.size.x, max(b.size.y, b.size.z)) * 0.867 + 0.6
			dirty_min := linalg.min(old_c, b.center) - [3]f32{half_r, half_r, half_r}
			dirty_max := linalg.max(old_c, b.center) + [3]f32{half_r, half_r, half_r}
			if d.released {
				cad_csg.csg_volume_rebuild(vol)
			} else {
				_ = cad_csg.csg_volume_rebuild_dirty_aabb(vol, dirty_min, dirty_max)
			}
			if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		}

	case .Rotate:
		if !_ed.brush_gizmo_dragging {
			_ed.brush_gizmo_rot = linalg.quaternion_angle_axis_f32(math.to_radians(b.yaw_deg), [3]f32{0, 1, 0})
		}
		d = handles.rotation_handle(_BRUSH_GIZMO_ID, &_ed.brush_gizmo_rot, origin, size, false, handles.PRIO_TOOL)
		if d.started {
			csg_history_ensure_baseline(vol)
			_ed.brush_gizmo_dragging  = true
			_ed.brush_gizmo_rot_start = _ed.brush_gizmo_rot
			_ed.brush_gizmo_start_yaw = b.yaw_deg
		}
		if _ed.brush_gizmo_dragging && (d.dragging || d.released) {
			turn := _ed.brush_gizmo_rot * conj(_ed.brush_gizmo_rot_start)
			fwd := linalg.quaternion128_mul_vector3(turn, [3]f32{0, 0, 1})
			yaw_delta := math.to_degrees(math.atan2(fwd.x, fwd.z))
			b.yaw_deg = _ed.brush_gizmo_start_yaw + yaw_delta
			half_r := max(b.size.x, max(b.size.y, b.size.z)) * 0.867 + 0.6
			if d.released {
				cad_csg.csg_volume_rebuild(vol)
			} else {
				_ = cad_csg.csg_volume_rebuild_dirty_aabb(vol, b.center - [3]f32{half_r, half_r, half_r}, b.center + [3]f32{half_r, half_r, half_r})
			}
			if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		}

	case .Scale:
		if !_ed.brush_gizmo_dragging {
			_ed.brush_gizmo_scale = {1, 1, 1}
		}
		rot := linalg.quaternion_angle_axis_f32(math.to_radians(b.yaw_deg), [3]f32{0, 1, 0})
		d = handles.scale_handle(_BRUSH_GIZMO_ID, &_ed.brush_gizmo_scale, origin, rot, size, handles.PRIO_TOOL)
		if d.started {
			csg_history_ensure_baseline(vol)
			_ed.brush_gizmo_dragging   = true
			_ed.brush_gizmo_start_size = b.size
		}
		if _ed.brush_gizmo_dragging && (d.dragging || d.released) {
			old_sz := b.size
			b.size = {
				max(_ed.brush_gizmo_start_size.x * _ed.brush_gizmo_scale.x, 0.1),
				max(_ed.brush_gizmo_start_size.y * _ed.brush_gizmo_scale.y, 0.1),
				max(_ed.brush_gizmo_start_size.z * _ed.brush_gizmo_scale.z, 0.1),
			}
			max_sz := linalg.max(old_sz, b.size)
			half_r := max(max_sz.x, max(max_sz.y, max_sz.z)) * 0.867 + 0.6
			if d.released {
				cad_csg.csg_volume_rebuild(vol)
			} else {
				_ = cad_csg.csg_volume_rebuild_dirty_aabb(vol, b.center - [3]f32{half_r, half_r, half_r}, b.center + [3]f32{half_r, half_r, half_r})
			}
			if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		}
	}

	if d.released || (_ed.brush_gizmo_dragging && !d.dragging) {
		_ed.brush_gizmo_dragging = false
		cad_csg.csg_volume_sync_colliders_only(vol)
		csg_history_commit(vol)
	}
}

// Direct 6-Face Live Parametric Resize Grips (`handles.box_bounds`) on the selected CSG brush (`+Add` or `-Cut` hole!):
// Dragging any of the 6 face dots (`±X, ±Y, ±Z`) pushes/pulls ONLY that face while keeping the opposite face anchored!
// Hold `Alt` for symmetric center resize, `Shift` for proportional resize.
@(private = "package")
_draw_and_handle_selected_brush_6face_grips :: proc(vol: ^cad_csg.CSGVolume) {
	if vol == nil || !vol.enabled || (vol.kind == .Faker_Mesh) || (vol.kind == .Ghoul_Bone) || !_ed.show_brush_face_grips do return
	if len(vol.brushes) == 0 do return
	f := handles.frame()
	if !f.valid do return

	if (_ed.selected_brush_idx < 0 || _ed.selected_brush_idx >= len(vol.brushes)) && len(vol.brushes) == 1 {
		_ed.selected_brush_idx = 0
	}
	if _ed.selected_brush_idx < 0 || _ed.selected_brush_idx >= len(vol.brushes) do return

	// Allow clicking another brush inside a multi-brush CSGVolume to switch which brush the 6-face grips edit
	if len(vol.brushes) > 1 && f.input.clicked && f.input.hovered && !handles.consumes_mouse() {
		if _, _, _, hit_v, hit_bi, hit_ok := cad_csg.csg_raycast_world(f.ray); hit_ok && hit_v == vol && hit_bi >= 0 && hit_bi < len(vol.brushes) {
			_ed.selected_brush_idx = hit_bi
			_ed.face_grip_dragging = false
		}
	}

	b := &vol.brushes[_ed.selected_brush_idx]
	owner_h := engine.Transform_Handle(vol.owner)
	tw := engine.transform_world(owner_h)
	grip_col := [4]f32{0.22, 0.96, 0.58, 0.96} if b.op == .Add else [4]f32{1.0, 0.36, 0.28, 0.96}
	_BRUSH_6FACE_ID :: u64(0x4353_475f_3646_4345)

	if b.primitive == .Profile_2D {
		// Top / Bottom cap height grip along `b.plane_normal` when aligned to a principal local axis
		ax_n := -1
		if abs(b.plane_normal.x) > 0.92 do ax_n = 0
		if abs(b.plane_normal.y) > 0.92 do ax_n = 1
		if abs(b.plane_normal.z) > 0.92 do ax_n = 2
		if ax_n < 0 do return

		h_abs := max(abs(b.extrude_height), 0.10)
		h_sgn: f32 = 1.0 if b.extrude_height >= 0 else -1.0
		c_cap := b.center + b.plane_normal * (b.extrude_height * 0.5)
		sz_cap := [3]f32{0.5, 0.5, 0.5}
		sz_cap[ax_n] = h_abs
		axes_set: handles.Axes = {.X} if ax_n == 0 else ({.Y} if ax_n == 1 else {.Z})

		gizmos.in_local_space(owner_h)
		gizmos.with_depth_test(false)
		d := handles.box_bounds(_BRUSH_6FACE_ID, &c_cap, &sz_cap, axes_set, grip_col, fixed_center = false)
		if d.started {
			csg_history_ensure_baseline(vol)
			_ed.face_grip_dragging   = true
			_ed.face_grip_start_cent = b.center
			_ed.face_grip_start_h    = b.extrude_height
		}
		if _ed.face_grip_dragging && (d.dragging || d.released) {
			orig_h_abs := max(abs(_ed.face_grip_start_h), 0.10)
			orig_mid   := _ed.face_grip_start_cent + b.plane_normal * (_ed.face_grip_start_h * 0.5)
			raw_dh     := sz_cap[ax_n] - orig_h_abs
			snap_dh    := raw_dh if im.GetIO().KeyAlt else _snap_scalar(raw_dh, _ed.snap_step)
			new_abs    := max(orig_h_abs + snap_dh, 0.10)
			actual_dh  := new_abs - orig_h_abs
			new_mid    := orig_mid
			dc         := c_cap[ax_n] - orig_mid[ax_n]
			if abs(raw_dh) > 1e-4 && abs(dc) > 1e-4 {
				side: f32 = 1.0 if (dc * raw_dh >= 0) else -1.0
				new_mid[ax_n] = orig_mid[ax_n] + side * (actual_dh * 0.5)
			}
			b.extrude_height = new_abs * h_sgn
			b.center         = new_mid - b.plane_normal * (b.extrude_height * 0.5)
			if d.released {
				cad_csg.csg_volume_rebuild(vol)
				cad_csg.csg_volume_sync_colliders_only(vol)
				csg_history_commit(vol)
				_ed.face_grip_dragging = false
			} else {
				cad_csg.csg_volume_rebuild(vol)
			}
			if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		} else if _ed.face_grip_dragging && !d.dragging {
			_ed.face_grip_dragging = false
			cad_csg.csg_volume_rebuild(vol)
			cad_csg.csg_volume_sync_colliders_only(vol)
			csg_history_commit(vol)
		}
		gizmos.in_world_space()
		return
	}

	if abs(b.yaw_deg) > 0.05 do return

	c_edit  := b.center
	sz_edit := b.size

	gizmos.in_local_space(owner_h)
	gizmos.with_depth_test(false)
	gizmos.with_color({grip_col.r, grip_col.g, grip_col.b, 0.55})
	gizmos.wire_box(b.center, b.size)

	d := handles.box_bounds(_BRUSH_6FACE_ID, &c_edit, &sz_edit, handles.ALL_AXES, grip_col, fixed_center = false)
	if d.started {
		csg_history_ensure_baseline(vol)
		_ed.face_grip_dragging   = true
		_ed.face_grip_start_cent = b.center
		_ed.face_grip_start_size = b.size
	}
	if _ed.face_grip_dragging && (d.dragging || d.released) {
		old_c  := b.center
		old_sz := b.size
		new_c  := _ed.face_grip_start_cent
		new_sz := _ed.face_grip_start_size
		orig_mid := _ed.face_grip_start_cent + [3]f32{0, 0, 0}

		for ax in 0 ..< 3 {
			raw_ds := sz_edit[ax] - _ed.face_grip_start_size[ax]
			if abs(raw_ds) > 1e-4 {
				snap_ds := raw_ds if im.GetIO().KeyAlt else _snap_scalar(raw_ds, _ed.snap_step)
				clamped_s := max(_ed.face_grip_start_size[ax] + snap_ds, 0.10)
				actual_ds := clamped_s - _ed.face_grip_start_size[ax]
				new_sz[ax] = clamped_s
				dc := c_edit[ax] - orig_mid[ax]
				if abs(dc) > 1e-4 {
					side: f32 = 1.0 if (dc * raw_ds >= 0) else -1.0
					new_c[ax] = orig_mid[ax] + side * (actual_ds * 0.5)
				}
			}
		}
		b.center = new_c
		b.size   = new_sz

		max_sz := linalg.max(old_sz, b.size)
		half_r := max(max_sz.x, max(max_sz.y, max_sz.z)) * 0.867 + 0.6
		dirty_lo := linalg.min(old_c, b.center) - [3]f32{half_r, half_r, half_r}
		dirty_hi := linalg.max(old_c, b.center) + [3]f32{half_r, half_r, half_r}
		if d.released {
			_ed.face_grip_dragging = false
			cad_csg.csg_volume_rebuild(vol)
			cad_csg.csg_volume_sync_colliders_only(vol)
			csg_history_commit(vol)
		} else {
			_ = cad_csg.csg_volume_rebuild_dirty_aabb(vol, dirty_lo, dirty_hi)
		}
		if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	} else if _ed.face_grip_dragging && !d.dragging {
		_ed.face_grip_dragging = false
		cad_csg.csg_volume_rebuild(vol)
		cad_csg.csg_volume_sync_colliders_only(vol)
		csg_history_commit(vol)
	}

	gizmos.in_world_space()
	if _ed.face_grip_dragging || hooks.rig_get_viewport_mode() == .CAD_Blockout {
		rot_q := engine.quat_to_native(tw.rotation)
		bc_w := tw.position + linalg.quaternion128_mul_vector3(rot_q, b.center * tw.scale)
		top_off := linalg.quaternion128_mul_vector3(rot_q, [3]f32{0, b.size.y * tw.scale.y * 0.5 + 0.22, 0})
		dim_lbl := fmt.tprintf("%.2f × %.2f × %.2f m", b.size.x * tw.scale.x, b.size.y * tw.scale.y, b.size.z * tw.scale.z)
		_draw_3d_tracked_pill(bc_w + top_off, dim_lbl, grip_col)
	}
}

// Draws and handles the 3D W / E / R Transform Gizmo directly on the inner GPU Mesh Instance
// (`faker_mesh_offset`, `faker_mesh_rot_deg`, `faker_mesh_scale`) inside a stationary `Faker CSG` volume!
@(private = "package")
_draw_and_handle_faker_inner_mesh_gizmo :: proc(vol: ^cad_csg.CSGVolume, tool: handles.Tool) {
	if vol == nil || (vol.kind != .Faker_Mesh) || !_ed.faker_edit_inner_instance_gizmo do return
	f := handles.frame()
	if !f.valid do return

	tw := engine.transform_world(engine.Transform_Handle(vol.owner))
	model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
	m_det := linalg.determinant(model)
	if math.is_nan(m_det) || math.is_inf(m_det, 0) || abs(m_det) < 1e-12 do return
	inv_m := linalg.inverse(model)
	vol_q := engine.quat_to_native(tw.rotation)
	if linalg.length2(vol_q) < 1e-6 do vol_q = quaternion128(1)
	fk := cad_csg.csg_ensure_faker(vol)
	origin := (model * [4]f32{fk.mesh_offset.x, fk.mesh_offset.y, fk.mesh_offset.z, 1.0}).xyz

	v := f.view
	cam_fwd := [3]f32{-v.view[2, 0], -v.view[2, 1], -v.view[2, 2]}
	cam_depth := linalg.dot(origin - v.cam_pos, cam_fwd)
	if cam_depth <= 0.01 && !_ed.faker_gizmo_dragging do return

	dist := max(cam_depth, 0.25) * (2.41421356 / max(abs(v.proj[1, 1]), 0.1))
	if abs(v.proj[3, 3]) > 0.5 && abs(v.proj[1, 1]) > 1e-6 {
		dist = (1.0 / abs(v.proj[1, 1])) * 2.41421356
	}
	size := dist * 0.15
	if size <= 0 do return

	gizmos.in_world_space()
	_FAKER_GIZMO_ID :: u64(0x464B_525f_4d45_5348)
	d: handles.Drag

	rx := math.to_radians(fk.mesh_rot_deg.x)
	ry := math.to_radians(fk.mesh_rot_deg.y)
	rz := math.to_radians(fk.mesh_rot_deg.z)
	cur_rot_q := linalg.quaternion_from_euler_angles_f32(ry, rx, rz, .YXZ)
	world_rot_q := linalg.normalize(vol_q * cur_rot_q)
	vol_h, _ := engine.transform_get_comp(engine.Transform_Handle(vol.owner), cad_csg.CSGVolume)

	#partial switch tool {
	case .Translate:
		pos := origin
		d = handles.position_handle(_FAKER_GIZMO_ID, &pos, vol_q, size, handles.PRIO_TOOL)
		if d.started {
			undo.edit_session_abort(&_ed.faker_gizmo_undo_sess)
			if vol_h.handle != {} {
				_ed.faker_gizmo_undo_sess = undo.edit_session_begin({undo.edit_target_whole(vol_h.handle)}, "Move Faker Inner Mesh")
			}
			_ed.faker_gizmo_dragging  = true
			_ed.faker_gizmo_start_pos = origin
			_ed.faker_gizmo_start_off = fk.mesh_offset
		}
		if _ed.faker_gizmo_dragging && (d.dragging || d.released) {
			delta_w := pos - _ed.faker_gizmo_start_pos
			delta_l := (inv_m * [4]f32{delta_w.x, delta_w.y, delta_w.z, 0.0}).xyz
			fk.mesh_offset = _ed.faker_gizmo_start_off + delta_l
			vol.runtime_flags += {.GPU_Dirty}
			if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		}

	case .Rotate:
		if !_ed.faker_gizmo_dragging {
			_ed.faker_gizmo_rot_q = world_rot_q
		}
		d = handles.rotation_handle(_FAKER_GIZMO_ID, &_ed.faker_gizmo_rot_q, origin, size, false, handles.PRIO_TOOL)
		if d.started {
			undo.edit_session_abort(&_ed.faker_gizmo_undo_sess)
			if vol_h.handle != {} {
				_ed.faker_gizmo_undo_sess = undo.edit_session_begin({undo.edit_target_whole(vol_h.handle)}, "Rotate Faker Inner Mesh")
			}
			_ed.faker_gizmo_dragging      = true
			_ed.faker_gizmo_rot_start_q   = _ed.faker_gizmo_rot_q
			_ed.faker_gizmo_start_rot_deg = fk.mesh_rot_deg
		}
		if _ed.faker_gizmo_dragging && (d.dragging || d.released) {
			new_local_q := linalg.normalize(conj(vol_q) * _ed.faker_gizmo_rot_q)
			rm := linalg.matrix3_from_quaternion_f32(new_local_q)
			pitch_r := math.asin(clamp(-rm[1, 2], f32(-1.0), f32(1.0)))
			yaw_r, roll_r: f32
			if abs(rm[1, 2]) < 0.99999 {
				yaw_r  = math.atan2(rm[0, 2], rm[2, 2])
				roll_r = math.atan2(rm[1, 0], rm[1, 1])
			} else {
				yaw_r  = math.atan2(-rm[2, 0], rm[0, 0])
				roll_r = 0.0
			}
			fk.mesh_rot_deg = {math.to_degrees(pitch_r), math.to_degrees(yaw_r), math.to_degrees(roll_r)}
			vol.runtime_flags += {.GPU_Dirty}
			if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		}

	case .Scale:
		if !_ed.faker_gizmo_dragging {
			_ed.faker_gizmo_scale = {1, 1, 1}
		}
		d = handles.scale_handle(_FAKER_GIZMO_ID, &_ed.faker_gizmo_scale, origin, world_rot_q, size, handles.PRIO_TOOL)
		if d.started {
			undo.edit_session_abort(&_ed.faker_gizmo_undo_sess)
			if vol_h.handle != {} {
				_ed.faker_gizmo_undo_sess = undo.edit_session_begin({undo.edit_target_whole(vol_h.handle)}, "Scale Faker Inner Mesh")
			}
			_ed.faker_gizmo_dragging    = true
			_ed.faker_gizmo_start_scale = fk.mesh_scale
		}
		if _ed.faker_gizmo_dragging && (d.dragging || d.released) {
			fk.mesh_scale = {
				max(_ed.faker_gizmo_start_scale.x * _ed.faker_gizmo_scale.x, 0.02),
				max(_ed.faker_gizmo_start_scale.y * _ed.faker_gizmo_scale.y, 0.02),
				max(_ed.faker_gizmo_start_scale.z * _ed.faker_gizmo_scale.z, 0.02),
			}
			vol.runtime_flags += {.GPU_Dirty}
			if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		}
	}

	if d.released || (_ed.faker_gizmo_dragging && !d.dragging) {
		_ed.faker_gizmo_dragging = false
		undo.edit_session_end(&_ed.faker_gizmo_undo_sess)
		cad_csg.csg_volume_sync_colliders_only(vol)
	}

	_draw_3d_tracked_pill(
		origin + {0, 0.35, 0},
		fmt.tprintf("INNER MESH INSTANCE GIZMO | Pos:(%.2f,%.2f,%.2f) Rot:(%.0f,%.0f,%.0f) Scale:(%.2f,%.2f,%.2f)",
			fk.mesh_offset.x, fk.mesh_offset.y, fk.mesh_offset.z,
			fk.mesh_rot_deg.x, fk.mesh_rot_deg.y, fk.mesh_rot_deg.z,
			fk.mesh_scale.x, fk.mesh_scale.y, fk.mesh_scale.z),
		{1.0, 0.85, 0.22, 1.0},
	)
}

@(private = "package")
_draw_hull_wireframe_edges :: proc(h: cad_csg.CSG_Convex, offset: [3]f32) {
	if len(h.planes) < 4 do return
	buf_a := make([dynamic][3]f32, 0, 32, context.temp_allocator)
	buf_b := make([dynamic][3]f32, 0, 32, context.temp_allocator)
	EXT :: f32(256.0)
	for fp, fi in h.planes {
		u_ax, v_ax := cad_csg.plane_tangent_basis(fp.normal)
		origin := fp.normal * fp.dist
		clear(&buf_a)
		append(&buf_a, origin - u_ax * EXT - v_ax * EXT)
		append(&buf_a, origin + u_ax * EXT - v_ax * EXT)
		append(&buf_a, origin + u_ax * EXT + v_ax * EXT)
		append(&buf_a, origin - u_ax * EXT + v_ax * EXT)
		for cp, ci in h.planes {
			if ci == fi do continue
			cad_csg.clip_polygon_by_plane(buf_a[:], cp, &buf_b)
			buf_a, buf_b = buf_b, buf_a
			if len(buf_a) < 3 do break
		}
		if len(buf_a) >= 3 && cad_csg.polygon_area(buf_a[:]) > 1e-4 {
			m := len(buf_a)
			for i in 0 ..< m {
				gizmos.line(offset + buf_a[i], offset + buf_a[(i + 1) % m])
			}
		}
	}
}

// Draws the unmistakable 3D Object Type Badge (`[FAKER CSG]` vs `[CSG VOLUME]`) + Faker CSG wireframe cages in Scene3D!
@(private = "package")
_draw_csg_object_type_3d_badge_and_cages :: proc(vol: ^cad_csg.CSGVolume) {
	if vol == nil || !vol.enabled do return
	w := engine.ctx_world()
	owner_h := engine.Transform_Handle(vol.owner)
	if w == nil || owner_h == {} || !engine.pool_valid(&w.transforms, engine.Handle(owner_h)) do return

	tw := engine.transform_world(owner_h)
	obj_name := "CSG"
	if t := engine.pool_get(&w.transforms, engine.Handle(owner_h)); t != nil && len(t.name) > 0 {
		obj_name = t.name
	}

	lo, hi, aabb_ok := cad_csg.csg_volume_local_aabb(vol)
	if !aabb_ok {
		lo = {-0.5, -0.5, -0.5}
		hi = {0.5, 0.5, 0.5}
	}
	c_local := (lo + hi) * 0.5
	sz_local := hi - lo
	c_world := tw.position + c_local * tw.scale
	top_pt := [3]f32{c_world.x, tw.position.y + hi.y * tw.scale.y + 0.32, c_world.z}

	// Count active chunk hulls (or fallback to runtime_hulls)
	chunk_hulls_n := 0
	for _, ch in vol.chunks {
		if ch != nil {
			chunk_hulls_n += len(ch.destructible_hulls) + len(ch.indestructible_hulls)
		}
	}

	if cad_csg.csg_volume_uses_analytic_prims(vol) {
		w_rot := engine.quat_to_native(tw.rotation)
		eff_s := tw.scale
		eff_o := [3]f32{0, 0, 0}
		if (vol.kind == .Faker_Mesh) {
			fs := cad_csg.csg_faker_scale(vol)
			eff_s = tw.scale * fs
			eff_o = cad_csg.csg_faker_offset(vol) * tw.scale
		}
		budget_sel := 128
		gizmos.in_world_space()
		gizmos.with_depth_test(false)
		for pr in vol.analytic_prims {
			sub := cad_csg.csg_analytic_prim_to_sdf_sub(pr, eff_s)
			sub.local_pos += eff_o
			sp := tw.position + linalg.quaternion128_mul_vector3(w_rot, sub.local_pos)
			sr := w_rot * sub.local_rot
			_draw_sdf_shape_wireframe(&sub.shape, sp, sr, prim_budget = &budget_sel)
		}
		_draw_3d_tracked_pill(
			top_pt,
			fmt.tprintf("[%s] %s", describe_volume_sdf_wrap(vol), obj_name),
			{0.20, 0.98, 0.60, 1.0},
		)
	} else if (vol.kind == .Faker_Mesh) {
		is_instant_sdf := len(vol.runtime_hulls) == 0 && len(vol.brushes) <= 1
		gizmos.in_local_space(owner_h)
		if is_instant_sdf {
			// Subtle depth-tested bounds indicator so instant `.fmesh` doesn't look like a solid yellow/green box
			gizmos.with_depth_test(true)
			gizmos.with_color({0.18, 0.92, 0.68, 0.30})
			gizmos.wire_box(c_local, sz_local)
			gizmos.in_world_space()
			tag := "[.fmesh SDF | Dynamic] %s" if (.Dynamic_Rigidbody in vol.flags) else "[.fmesh SDF] %s (Mesh SDF - 64^3 Cuts)"
			_draw_3d_tracked_pill(
				top_pt,
				fmt.tprintf(tag, obj_name),
				{0.20, 0.98, 0.60, 1.0},
			)
		} else {
			// 1. Emerald-Green Outer CSG Collider Wireframe Cage in `owner_h`'s Local Space
			gizmos.with_depth_test(false)
			gizmos.with_color({0.18, 0.96, 0.56, 0.72})
			if chunk_hulls_n > 0 {
				for _, ch in vol.chunks {
					if ch == nil do continue
					for h in ch.destructible_hulls   do _draw_hull_wireframe_edges(h, {0, 0, 0})
					for h in ch.indestructible_hulls do _draw_hull_wireframe_edges(h, {0, 0, 0})
				}
			} else if len(vol.runtime_hulls) > 0 {
				for h in vol.runtime_hulls {
					_draw_hull_wireframe_edges(h, {0, 0, 0})
				}
			} else {
				gizmos.wire_box(c_local, sz_local)
			}

			gizmos.in_world_space()
			hulls_n := max(chunk_hulls_n, max(len(vol.runtime_hulls), len(vol.brushes)))
			_draw_3d_tracked_pill(
				top_pt,
				fmt.tprintf("[.fmesh] %s (CSG Hulls: %d)", obj_name, hulls_n),
				{0.20, 0.98, 0.60, 1.0},
			)
		}
	} else {
		gizmos.in_local_space(owner_h)
		gizmos.with_depth_test((vol.kind != .Ghoul_Bone))
		gizmos.with_color({1.0, 0.42, 0.24, 0.75} if (vol.kind == .Ghoul_Bone) else {0.25, 0.84, 1.0, 0.45})

		total_hulls := chunk_hulls_n > 0 ? chunk_hulls_n : len(vol.runtime_hulls)
		if total_hulls > 0 {
			if total_hulls <= 48 {
				// Compute lightweight topology fingerprint so O(N^2) polygon seam welding runs ONCE per edit/selection, NEVER per frame!
				wh: u64 = u64(len(vol.brushes)) * 1315423911 + u64(total_hulls) * 2654435761 + u64(len(vol.chunks)) * 97531
				for b in vol.brushes {
					wh = wh * 1099511628211 ~ u64(transmute(u32)b.center.x) ~ (u64(transmute(u32)b.size.x) << 16) ~ u64(b.op)
				}
				if chunk_hulls_n > 0 {
					for _, ch in vol.chunks {
						if ch != nil && len(ch.destructible_hulls) > 0 {
							h0 := ch.destructible_hulls[0]
							wh = wh * 1315423911 ~ u64(len(ch.destructible_hulls)) ~ u64(transmute(u32)h0.aabb_min.x)
						}
					}
				} else if len(vol.runtime_hulls) > 0 {
					h0 := vol.runtime_hulls[0]
					wh = wh * 1315423911 ~ u64(transmute(u32)h0.aabb_min.x) ~ (u64(transmute(u32)h0.aabb_max.y) << 13)
				}

				if _ed.sel_wire_vol != rawptr(vol) || _ed.sel_wire_hash != wh {
					_ed.sel_wire_vol      = rawptr(vol)
					_ed.sel_wire_hash     = wh
					_ed.sel_wire_count    = 0
					_ed.sel_wire_overflow = false

					welded_faces := make([dynamic]cad_csg.CSG_Face_Poly, 0, total_hulls * 6, context.temp_allocator)
					if chunk_hulls_n > 0 {
						all_hulls := make([dynamic]cad_csg.CSG_Convex, 0, chunk_hulls_n, context.temp_allocator)
						for _, ch in vol.chunks {
							if ch == nil do continue
							append(&all_hulls, ..ch.destructible_hulls[:])
							append(&all_hulls, ..ch.indestructible_hulls[:])
						}
						cad_csg.csg_extract_clean_polygons_from_hulls(all_hulls[:], &welded_faces, context.temp_allocator)
					} else {
						cad_csg.csg_extract_clean_polygons_from_hulls(vol.runtime_hulls[:], &welded_faces, context.temp_allocator)
					}

					for fp in welded_faces {
						fn := len(fp.verts)
						for vi in 0 ..< fn {
							if _ed.sel_wire_count >= len(_ed.sel_wire_segs) {
								_ed.sel_wire_overflow = true
								break
							}
							_ed.sel_wire_segs[_ed.sel_wire_count] = {fp.verts[vi], fp.verts[(vi + 1) % fn]}
							_ed.sel_wire_count += 1
						}
						if _ed.sel_wire_overflow do break
					}
				}

				for si in 0 ..< _ed.sel_wire_count {
					seg := _ed.sel_wire_segs[si]
					gizmos.line(seg[0], seg[1])
				}
			} else if chunk_hulls_n > 0 {
				drawn_h := 0
				for _, ch in vol.chunks {
					if ch == nil || drawn_h >= 192 do continue
					for h in ch.destructible_hulls {
						if drawn_h >= 192 do break
						_draw_hull_wireframe_edges(h, {0, 0, 0})
						drawn_h += 1
					}
					for h in ch.indestructible_hulls {
						if drawn_h >= 192 do break
						_draw_hull_wireframe_edges(h, {0, 0, 0})
						drawn_h += 1
					}
				}
			} else {
				limit_h := min(len(vol.runtime_hulls), 192)
				for hi_idx in 0 ..< limit_h {
					_draw_hull_wireframe_edges(vol.runtime_hulls[hi_idx], {0, 0, 0})
				}
			}
		} else if (vol.kind != .Ghoul_Bone) {
			gizmos.wire_box(c_local, sz_local)
		}

		if (vol.kind != .Ghoul_Bone) {
			gizmos.in_world_space()
			hulls_n := max(chunk_hulls_n, len(vol.runtime_hulls))
			_draw_3d_tracked_pill(
				top_pt,
				fmt.tprintf("[CSG VOLUME] %s (%d Brushes, %d Hulls)", obj_name, len(vol.brushes), hulls_n),
				{0.28, 0.88, 1.0, 1.0},
			)
		}
	}
}

// Draws selection outline and clicked brush wireframe when a `CSGVolume` is selected in standard Scene3D mode
@(on_draw_gizmos={component=CSGVolume})
on_draw_gizmos_csg_volume :: proc(vol: ^cad_csg.CSGVolume, ctx: handles.Gizmo_Context) {
	if vol == nil || !vol.enabled do return
	if .Selected not_in ctx.state do return
	if is_cad_tool_active() do return

	_draw_csg_chunk_grid(vol)
	_draw_csg_object_type_3d_badge_and_cages(vol)

	tw := engine.transform_world(engine.Transform_Handle(vol.owner))
	gizmos.in_world_space()

	// Highlight the last clicked brush inside a multi-brush CSGVolume only when `Selected Brush` gizmo target is active
	if _ed.gizmo_edits_brush && _ed.selected_brush_idx >= 0 && _ed.selected_brush_idx < len(vol.brushes) {
		b := vol.brushes[_ed.selected_brush_idx]
		gizmos.with_depth_test(false)
		gizmos.with_color({1.0, 0.78, 0.22, 0.85} if b.op == .Add else {1.0, 0.30, 0.25, 0.85})
		if b.primitive != .Profile_2D {
			gizmos.wire_box(tw.position + b.center, b.size)
		}
		if len(vol.brushes) > 1 {
			tag := fmt.tprintf("CSG Brush: %s (%v)", b.name, b.primitive)
			_draw_3d_tracked_pill(tw.position + b.center + {0, b.size.y * 0.5 + 0.28, 0}, tag, {1.0, 0.84, 0.28, 0.95})
		}
	}
}

Pending_Slice_Op :: struct {
	owner:        engine.Transform_Handle,
	world_pt:     [3]f32,
	world_normal: [3]f32,
	mode:         cad_csg.CSG_Clip_Mode,
	split_gap:    f32,
	cut_mat_guid: engine.Asset_GUID,
	cut_albedo:   [4]u8,
}

@(private = "package")
tool_cut_albedo_u8 :: proc() -> [4]u8 {
	if _ed.tool_cut_albedo_enabled || !engine.asset_guid_is_empty(_ed.tool_cut_material_guid) || !engine.asset_guid_is_empty(_ed.tool_cut_tex_guid) {
		return {
			u8(clamp(_ed.tool_cut_albedo.r * 255.0 + 0.5, 0.0, 255.0)),
			u8(clamp(_ed.tool_cut_albedo.g * 255.0 + 0.5, 0.0, 255.0)),
			u8(clamp(_ed.tool_cut_albedo.b * 255.0 + 0.5, 0.0, 255.0)),
			255,
		}
	}
	return {0, 0, 0, 0}
}

@(private = "package")
_pending_slice_queue: [dynamic]Pending_Slice_Op

@(private = "file")
_drain_pending_slice_queue :: proc() {
	if len(_pending_slice_queue) == 0 do return
	w := engine.ctx_world()
	if w == nil {
		clear(&_pending_slice_queue)
		return
	}
	sc_active := engine.sm_scene_get_active()
	g := undo.group_begin("Slice CSG")
	defer undo.group_end(&g)
	any_sliced := false
	spawned_hs := make([dynamic]engine.Transform_Handle, 0, 16, context.temp_allocator)

	max_slices := 2
	sliced_this_frame := 0
	start_tick := time.tick_now()
	for len(_pending_slice_queue) > 0 && sliced_this_frame < max_slices {
		if sliced_this_frame > 0 && time.duration_milliseconds(time.tick_since(start_tick)) >= 1.5 {
			break
		}
		op := _pending_slice_queue[0]
		ordered_remove(&_pending_slice_queue, 0)
		if op.owner == {} || !engine.pool_valid(&w.transforms, engine.Handle(op.owner)) do continue
		vol_h, cur_v := engine.transform_get_comp(op.owner, cad_csg.CSGVolume)
		if cur_v == nil || !cur_v.enabled do continue
		tr_p := engine.pool_get(&w.transforms, engine.Handle(op.owner))
		if tr_p == nil do continue
		fk_s := cad_csg.csg_faker(cur_v)
		is_heavy_vol := (fk_s != nil && (!engine.asset_guid_is_empty(fk_s.mesh_guid) || fk_s.cut_grid64 != nil)) || len(cur_v.brushes) > 16
		parent_h := engine.Transform_Handle(sc_active.root.handle) if sc_active != nil else engine.Transform_Handle{}
		if tr_p.parent.handle != {} {
			parent_h = engine.Transform_Handle(tr_p.parent.handle)
		}
		tw := engine.transform_world(op.owner)
		m_t := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
		if m_det := linalg.determinant(m_t); math.is_nan(m_det) || math.is_inf(m_det, 0) || abs(m_det) < 1e-12 do continue
		inv_m := linalg.inverse(m_t)
		local_pt := (inv_m * [4]f32{op.world_pt.x, op.world_pt.y, op.world_pt.z, 1.0}).xyz
		local_n  := linalg.normalize0((linalg.transpose(m_t) * [4]f32{op.world_normal.x, op.world_normal.y, op.world_normal.z, 0.0}).xyz)
		local_d  := linalg.dot(local_n, local_pt)

		sess := undo.edit_session_begin({
			undo.edit_target_transform(op.owner, &tr_p.position, typeid_of([3]f32)),
			undo.edit_target_whole(vol_h.handle),
		}, "Slice CSG")
		clear(&spawned_hs)
		sc_cnt := cad_csg.csg_volume_clip_by_plane(cur_v, local_n, local_d, op.mode, op.split_gap, op.cut_mat_guid, op.cut_albedo, &spawned_hs)
		undo.edit_session_end(&sess)
		for sp_h in spawned_hs {
			undo.record_create(sp_h, parent_h)
		}
		if sc_cnt > 0 {
			any_sliced = true
			sliced_this_frame += 1
			if is_heavy_vol do break
		}
	}
	if any_sliced {
		undo.group_commit(&g)
	}
}

// Called directly from `editor/gizmo_pass.odin` while `handles.frame()` and `.Tools` channel are active
cad_csg_draw_gizmos :: proc(tool: handles.Tool = .Translate) {
	_drain_pending_slice_queue()
	cad_csg.csg_draw_volume_role_gizmos()
	if _csg_bool_preview.active {
		_draw_csg_bool_preview_gizmos()
	}
	if hooks.rig_get_viewport_mode() == .CAD_Blockout && active_workspace_tab() == .Mesh_Editor {
		// If Soft Deform Brush (Key 6) or 2-Point Clip Plane Slicer (Key 5) is active while in Mesh Editor tab,
		// run the interactive tool right over the Editable_Poly_Mesh / CSGVolume!
		if !(_ed.tool_active && (_ed.sub_tool == .Soft_Deform_Brush || _ed.sub_tool == .Clip_Brush_Plane)) {
			draw_and_handle_mesh_editor_gizmos(tool)
			return
		}
	}
	if _ed.show_all_sdf_colliders {
		if w_sdf := engine.ctx_world(); w_sdf != nil {
			s_it := engine.pool_iterator(cad_csg.csg_volumes(w_sdf))
			for sv, _ in engine.pool_next(&s_it) {
				if sv != nil && sv.enabled {
					_draw_volume_sdf_collider_gizmo(sv)
				}
			}
		}
	} else if _ed.show_sdf_colliders {
		if vol_sel, _ := _resolve_active_volume(false); vol_sel != nil {
			_draw_volume_sdf_collider_gizmo(vol_sel)
		}
	}

	if !is_cad_tool_active() {
		if vol_sel, _ := _resolve_active_volume(false); vol_sel != nil {
			_draw_csg_object_type_3d_badge_and_cages(vol_sel)
			if (vol_sel.kind == .Faker_Mesh) && _ed.faker_edit_inner_instance_gizmo {
				_draw_and_handle_faker_inner_mesh_gizmo(vol_sel, tool)
				return
			}
			_draw_and_handle_selected_brush_6face_grips(vol_sel)
		}
		if is_editing_csg_brush() {
			if vol, _ := _resolve_active_volume(false); vol != nil {
				_draw_and_handle_selected_brush_gizmo(vol, tool)
			}
		}
		return
	}


	f := handles.frame()
	if !f.valid do return

	if vol_g, _ := _resolve_active_volume(false); vol_g != nil {
		_draw_csg_chunk_grid(vol_g)
		_draw_csg_object_type_3d_badge_and_cages(vol_g)
	}
	// Also draw bone-attached Ghoul CSG cages when in CAD Mode so you can see the exact contoured limb hulls!
	if w_g := engine.ctx_world(); w_g != nil {
		g_it := engine.pool_iterator(cad_csg.csg_volumes(w_g))
		for gv, _ in engine.pool_next(&g_it) {
			if gv != nil && gv.enabled && (gv.kind == .Ghoul_Bone) {
				_draw_csg_object_type_3d_badge_and_cages(gv)
			}
		}
	}

	mp := f.input.mouse
	mouse_in_vp := f.input.hovered
	lmb_clicked := f.input.clicked
	lmb_down    := f.input.down
	rmb_clicked := im.IsMouseClicked(.Right) && mouse_in_vp
	rmb_down    := im.IsMouseDown(.Right) || input.mouse_down(.Right)
	ray := f.ray

	// 1. Raycast against compiled CSG volumes & Auto-Surface WorkPlane (when Idle & unlocked!)
	hit_pos, hit_norm, _, hit_vol, hit_b_idx, hit_mesh := cad_csg.csg_raycast_world(ray)
	_ed.hover_vol_owner = engine.Transform_Handle(hit_vol.owner) if hit_vol != nil else {}
	_ed.hover_brush_idx = hit_b_idx
	if hit_mesh {
		_ed.hover_raw_pos = hit_pos
		_ed.hover_raw_normal = hit_norm
	}

	// Auto-Surface WorkPlane: dynamically align to hovered CSG face BEFORE Point 1 is clicked,
	// then stay 100% locked onto that surface throughout the sketch/extrusion!
	if mouse_in_vp && !_ed.plane_locked && _ed.draft_stage == .Idle && len(_ed.sketch_points) == 0 && !_ed.push_active &&
	   (_ed.sub_tool == .Spline_Poly_Sketch || _ed.sub_tool == .Box_Primitive) {
		if hit_mesh && linalg.length2(hit_norm) > 0.25 {
			_align_workplane_to_surface(hit_pos, hit_norm)
			// Phase-lock tangent origin to metric grid while preserving exact surface normal offset!
			n_dist := linalg.dot(hit_pos, _ed.plane.normal)
			u_snap := _snap_scalar(linalg.dot(hit_pos, _ed.plane.u_axis), _ed.snap_step)
			v_snap := _snap_scalar(linalg.dot(hit_pos, _ed.plane.v_axis), _ed.snap_step)
			_ed.plane.origin = _ed.plane.normal * n_dist + _ed.plane.u_axis * u_snap + _ed.plane.v_axis * v_snap
		} else if _ed.plane.is_custom {
			_reset_workplane_to_ground()
		}
	}

	wp_pt, wp_uv, wp_ok := _raycast_workplane(ray)
	_ed.hover_valid = wp_ok
	if wp_ok {
		_ed.hover_snapped = wp_pt
		_ed.hover_uv = wp_uv
	}

	// 2. Global CAD Mode Hotkeys (when not flying camera with RMB and keybindings are enabled in settings)
	if mouse_in_vp && !rmb_down && !im.GetIO().WantTextInput && are_cad_hotkeys_enabled() {
		if are_subtool_number_hotkeys_enabled() {
			if _key_just_pressed(._1, ._1) && _ed.num_len == 0 && _ed.draft_stage == .Idle && !_ed.push_active {
				activate_cad_tool(.Spline_Poly_Sketch)
			}
			if _key_just_pressed(._2, ._2) && _ed.num_len == 0 && _ed.draft_stage == .Idle && !_ed.push_active {
				activate_cad_tool(.Box_Primitive)
			}
			if _key_just_pressed(._3, ._3) && _ed.num_len == 0 && _ed.draft_stage == .Idle && !_ed.push_active {
				activate_cad_tool(.Face_Push_Pull)
			}
			if _key_just_pressed(._4, ._4) && _ed.num_len == 0 && _ed.draft_stage == .Idle && !_ed.push_active {
				activate_cad_tool(.Mesh_Stamp)
			}
			if _key_just_pressed(._5, ._5) && _ed.num_len == 0 && _ed.draft_stage == .Idle && !_ed.push_active {
				activate_cad_tool(.Clip_Brush_Plane)
			}
			if _key_just_pressed(._6, ._6) && _ed.num_len == 0 && _ed.draft_stage == .Idle && !_ed.push_active {
				activate_cad_tool(.Soft_Deform_Brush)
			}
		}
		if _ed.sub_tool == .Mesh_Stamp && _ed.num_len == 0 && _key_just_pressed(.TAB, .Tab) {
			if f.input.shift || input.key_down(.LSHIFT) || input.key_down(.RSHIFT) {
				_ed.stamp_shape = cad_csg.CSG_Stamp_Shape((int(_ed.stamp_shape) + 1) % 4)
			} else {
				_ed.stamp_mode = CAD_Stamp_Mode((int(_ed.stamp_mode) + 1) % 3)
			}
		}
		if _ed.sub_tool == .Soft_Deform_Brush && _ed.num_len == 0 && _key_just_pressed(.TAB, .Tab) {
			_ed.deform_mode = cad_csg.CSG_Soft_Deform_Mode((int(_ed.deform_mode) + 1) % 5)
		}
		if _ed.sub_tool == .Clip_Brush_Plane && _ed.num_len == 0 && _key_just_pressed(.TAB, .Tab) {
			_ed.clip_mode = cad_csg.CSG_Clip_Mode((int(_ed.clip_mode) + 1) % 3)
		}
		if _ed.sub_tool == .Face_Push_Pull && _ed.num_len == 0 && are_axis_lock_hotkeys_enabled() {
			// Blender-Style Extrude/Intrude Axis Selection Hotkeys (`N` = Normal, `X` = World X, `Y` = World Y, `Z` = World Z, `G` = Free Cursor, `Tab` = Mode)
			if _key_just_pressed(.N, .N) do _ed.extrude_axis_mode = .Face_Normal
			if _key_just_pressed(.X, .X) do _ed.extrude_axis_mode = (.World_X if _ed.extrude_axis_mode != .World_X else .Face_Normal)
			if _key_just_pressed(.Y, .Y) do _ed.extrude_axis_mode = (.World_Y if _ed.extrude_axis_mode != .World_Y else .Face_Normal)
			if _key_just_pressed(.Z, .Z) do _ed.extrude_axis_mode = (.World_Z if _ed.extrude_axis_mode != .World_Z else .Face_Normal)
			if _key_just_pressed(.G, .G) do _ed.extrude_axis_mode = (.Free_Cursor if _ed.extrude_axis_mode != .Free_Cursor else .Face_Normal)
			if _key_just_pressed(.TAB, .Tab) && !_ed.push_active {
				_ed.extrude_csg_behavior = (.Move_Face_Plane if _ed.extrude_csg_behavior == .Extrude_Intrude_Segment else .Extrude_Intrude_Segment)
			}
		} else if _key_just_pressed(.X, .X) && _ed.num_len == 0 && _ed.draft_stage != .Drawing_Footprint && are_axis_lock_hotkeys_enabled() {
			_ed.brush_op = .Subtract if _ed.brush_op == .Add else .Add
			if _ed.draft_stage == .Extruding_Height {
				_ed.extrude_height = -abs(_ed.extrude_height) if _ed.brush_op == .Subtract else abs(_ed.extrude_height)
			}
		}
		if are_modeling_op_hotkeys_enabled() {
			// `[` and `]` keys: adjust Mesh Stamp radius & size live in Scene3D!
			if _key_just_pressed(.LEFTBRACKET, .LeftBracket) {
				old_r := max(_ed.blast_radius, f32(0.12))
				_ed.blast_radius = clamp(_ed.blast_radius - 0.10, 0.12, 8.0)
				ratio := _ed.blast_radius / old_r
				_ed.stamp_size = linalg.clamp(_ed.stamp_size * ratio, [3]f32{0.20, 0.20, 0.20}, [3]f32{16.0, 16.0, 16.0})
			}
			if _key_just_pressed(.RIGHTBRACKET, .RightBracket) {
				old_r := max(_ed.blast_radius, f32(0.12))
				_ed.blast_radius = clamp(_ed.blast_radius + 0.10, 0.12, 8.0)
				ratio := _ed.blast_radius / old_r
				_ed.stamp_size = linalg.clamp(_ed.stamp_size * ratio, [3]f32{0.20, 0.20, 0.20}, [3]f32{16.0, 16.0, 16.0})
			}
			// `C` key: toggle Smooth Spline / Bezier vs Sharp Corner (on hovered/selected sketch vertex or next placed vertex)
			if _key_just_pressed(.C, .C) && _ed.sub_tool == .Spline_Poly_Sketch {
				hovered_pt := _find_hovered_sketch_point(wp_uv)
				target_pt := hovered_pt if hovered_pt >= 0 else (_ed.sketch_selected_pt if _ed.draft_stage == .Editing_Profile_2D else -1)
				if target_pt >= 0 && target_pt < len(_ed.sketch_points) {
					_sketch_push_undo()
					_toggle_sketch_point_curve_mode(target_pt)
				} else {
					_ed.sketch_next_smooth = !_ed.sketch_next_smooth
				}
			}
			// `F` key: toggle manual WorkPlane lock on hovered surface (`Shift+F` unlocks & resets to Ground Y=0)
			if _key_just_pressed(.F, .F) {
				if input.key_down(.LSHIFT) || input.key_down(.RSHIFT) || f.input.shift {
					_ed.plane_locked = false
					_reset_workplane_to_ground()
				} else {
					if !_ed.plane_locked && hit_mesh {
						_align_workplane_to_surface(hit_pos, hit_norm)
					}
					_ed.plane_locked = !_ed.plane_locked
				}
			}
			// `B` key: instant Mesh Stamp at hovered surface point!
			if _key_just_pressed(.B, .B) {
				target := hit_pos if hit_mesh else wp_pt
				norm   := hit_norm if hit_mesh else _ed.plane.normal
				if hit_mesh || wp_ok {
					_fire_active_mesh_stamp(target, norm)
				}
			}
		}
		// `Escape`: cancel active draft or spline sketch (or exit CAD tool if already idle)
		if _key_just_pressed(.ESCAPE, .Escape) {
			if _ed.draft_stage != .Idle || _ed.push_active || len(_ed.sketch_points) > 0 || _ed.num_len > 0 || _ed.clip_has_pt_a {
				_reset_transient_tool_state()
				clear(&_ed.sketch_points)
			} else {
				deactivate_cad_tool()
				return
			}
		}
	}

	// 3. Draw the Dynamic 2D WorkPlane Grid + Polar Protractor Arc / OSNAP Marker in WorldSpace
	_draw_workplane_grid()
	_draw_axis_snap_guide()

	// 4. Execute Active CAD Sub-Tool State Machine
	if mouse_in_vp {
		switch _ed.sub_tool {
		case .Spline_Poly_Sketch:
			_update_and_draw_spline_sketch_tool(ray, wp_ok, wp_pt, wp_uv, f.input.shift, lmb_clicked, lmb_down, rmb_clicked)
		case .Box_Primitive:
			_update_and_draw_box_primitive_tool(ray, wp_ok, wp_pt, wp_uv, lmb_clicked, lmb_down)
		case .Face_Push_Pull:
			_update_and_draw_face_push_pull(ray, hit_mesh, hit_pos, hit_norm, hit_vol, hit_b_idx, lmb_clicked, lmb_down)
		case .Mesh_Stamp:
			_update_and_draw_mesh_stamp_tool(mp, hit_mesh, hit_pos, hit_norm, hit_vol, wp_ok, wp_pt, lmb_clicked)
		case .Clip_Brush_Plane:
			_update_and_draw_clip_plane_tool(hit_mesh, hit_pos, hit_norm, hit_vol, wp_ok, wp_pt, lmb_clicked, rmb_clicked)
		case .Soft_Deform_Brush:
			_update_and_draw_soft_deform_brush_tool(hit_mesh, hit_pos, hit_norm, hit_vol, wp_ok, wp_pt, lmb_clicked, rmb_clicked)
		}
	} else {
		// Allow keyboard commit/cancel during active extrusion even if the pointer drifted over a toolbar!
		if !im.GetIO().WantTextInput && !im.IsPopupOpen(nil, im.PopupFlags_AnyPopupId | im.PopupFlags_AnyPopupLevel) {
			if _key_just_pressed(.ESCAPE, .Escape) && (_ed.draft_stage != .Idle || _ed.push_active || len(_ed.sketch_points) > 0 || _ed.num_len > 0 || _ed.clip_has_pt_a) {
				_reset_transient_tool_state()
				clear(&_ed.sketch_points)
			} else if _ed.draft_stage == .Extruding_Height {
				if _key_just_pressed(.RETURN, .Enter) || _key_just_pressed(.KP_ENTER, .KeypadEnter) {
					if _ed.sub_tool == .Spline_Poly_Sketch {
						_commit_drafted_spline_profile_brush()
					} else if _ed.sub_tool == .Box_Primitive {
						_commit_drafted_box_brush()
						_ed.draft_stage = .Idle
						_ed.footprint_dragged = false
					}
				} else if _ed.sub_tool == .Spline_Poly_Sketch && _ed.num_len == 0 && _key_just_pressed(.BACKSPACE, .Backspace) {
					_ed.draft_stage = .Editing_Profile_2D
				}
			}
		}
		// Still draw active sketch / extrusion preview when mouse is over toolbar
		if _ed.sub_tool == .Spline_Poly_Sketch && len(_ed.sketch_points) > 0 {
			_draw_spline_sketch_preview(wp_ok, wp_uv)
		} else if _ed.sub_tool == .Box_Primitive && _ed.draft_stage != .Idle {
			_draw_box_draft_preview()
		}
	}

	// 5. Highlight selected brush wireframe AND show subtractive/blast crater wireframes in CAD Mode so they are never invisible!
	if vol, owner := _resolve_active_volume(false); vol != nil {
		tw := engine.transform_world(owner)
		gizmos.in_world_space()
		gizmos.with_depth_test(false)

		if _ed.show_cut_and_blast_wireframes {
			for b, b_i in vol.brushes {
				if b.op != .Subtract || b_i == _ed.selected_brush_idx do continue
				gizmos.with_color({1.0, 0.32, 0.25, 0.42})
				if b.primitive == .Profile_2D && len(b.profile_points) >= 3 {
					poly := cad_csg.csg_eval_profile_2d(b.profile_points[:], true, 6, context.temp_allocator)
					orig := tw.position + b.center
					for i in 0 ..< len(poly) {
						pa := poly[i]
						pb := poly[(i + 1) % len(poly)]
						p0 := orig + b.plane_u * pa.x + b.plane_v * pa.y
						p1 := orig + b.plane_u * pb.x + b.plane_v * pb.y
						gizmos.line(p0, p1)
						gizmos.line(p0 + b.plane_normal * b.extrude_height, p1 + b.plane_normal * b.extrude_height)
					}
				} else {
					gizmos.wire_box(tw.position + b.center, b.size)
				}
			}
			if _ed.selected_blast_idx >= 0 && _ed.selected_blast_idx < len(vol.recorded_blasts) {
				rb := vol.recorded_blasts[_ed.selected_blast_idx]
				model_w := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
				world_c := (model_w * [4]f32{rb.local_pos.x, rb.local_pos.y, rb.local_pos.z, 1.0}).xyz
				gizmos.with_color({1.0, 0.78, 0.18, 0.95})
				hs := rb.local_half if (rb.has_stamp && (rb.local_half.x > 1e-4 || rb.local_half.y > 1e-4 || rb.local_half.z > 1e-4)) else [3]f32{rb.radius, rb.radius, rb.radius}
				rot_w := engine.quat_from_native(engine.quat_to_native(tw.rotation) * engine.quat_to_native(rb.local_rot))
				switch rb.shape {
				case .Box:
					gizmos.with_matrix(engine.trs_matrix(world_c, rot_w, tw.scale))
					gizmos.wire_box({0, 0, 0}, hs * 2.0)
				case .Cylinder:
					gizmos.with_matrix(engine.trs_matrix(world_c, rot_w, tw.scale))
					cr := max(hs.x, hs.z)
					gizmos.wire_circle({0, -hs.y, 0}, {0, 1, 0}, cr, 24)
					gizmos.wire_circle({0,  hs.y, 0}, {0, 1, 0}, cr, 24)
					gizmos.line({-cr, -hs.y, 0}, {-cr, hs.y, 0})
					gizmos.line({ cr, -hs.y, 0}, { cr, hs.y, 0})
				case .Sphere, .Plane_Slice:
					gizmos.wire_sphere(world_c, max(rb.radius, max(hs.x, max(hs.y, hs.z))))
				}
			}
		}

		if _ed.selected_brush_idx >= 0 && _ed.selected_brush_idx < len(vol.brushes) {
			b := vol.brushes[_ed.selected_brush_idx]
			sel_col := [4]f32{0.25, 0.90, 0.45, 0.85} if b.op == .Add else [4]f32{1.0, 0.30, 0.25, 0.92}
			gizmos.with_color(sel_col)
			if b.primitive == .Profile_2D && len(b.profile_points) >= 3 {
				poly := cad_csg.csg_eval_profile_2d(b.profile_points[:], true, 6, context.temp_allocator)
				orig := tw.position + b.center
				for i in 0 ..< len(poly) {
					pa := poly[i]
					pb := poly[(i + 1) % len(poly)]
					p0 := orig + b.plane_u * pa.x + b.plane_v * pa.y
					p1 := orig + b.plane_u * pb.x + b.plane_v * pb.y
					gizmos.line(p0, p1)
					gizmos.line(p0 + b.plane_normal * b.extrude_height, p1 + b.plane_normal * b.extrude_height)
					gizmos.line(p0, p0 + b.plane_normal * b.extrude_height)
				}
			} else {
				gizmos.wire_box(tw.position + b.center, b.size)
			}
		}

		if (_ed.show_deform_vectors || _ed.sub_tool == .Soft_Deform_Brush) && len(vol.soft_deform_stamps) > 0 {
			_draw_soft_deform_renderer_math_debug(vol)
		}
	}
}
