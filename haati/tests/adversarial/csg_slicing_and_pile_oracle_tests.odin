package adversarial_tests

// =============================================================================
// Red-Team Visual-vs-Collider Slicing Oracle & 1,000-Piece Real CSG Pile Profiler
// =============================================================================
// Philosophy ("Fail-First / Zero Cheats"):
//   1. Never accept rolling spheres or oversized/undersized fake colliders on
//      wrapped `.fmesh` props or sliced shards.
//   2. Evaluate EVERY actual rendered clipped triangle vertex (via exact
//      Sutherland-Hodgman polygon clipping against `vol.faker_slice_planes`)
//      in world space after settling on a real floor:
//        - ZERO visual clipping into ground (`min_world_y >= -0.012`)
//        - ZERO invisible floating (`min_world_y <= +0.025` for floor-resting pieces)
//        - ZERO collider escape (`sdf_eval_local(&b.shape, p_body) <= 0.008`)
//   3. Flat-cut pieces MUST rest flat and NEVER roll away.
//   4. Escalate a REAL large CSG cube through `csg_volume_clip_by_plane` into
//      256 -> 512 -> 1,024+ honest dynamic CSGVolume pieces piled on top of
//      each other; profile every stage (broadphase, narrowphase, solver,
//      csg_fixed_step, csg_render_collect) and FAIL if the pile refuses to
//      sleep (>= 95% resting) or degrades monotonically.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:testing"
import "core:time"

import "haati:engine"
import gfx "haati:engine/gfx"
import cad_csg "haati:packages/cad_csg"
import cad_ed "haati:packages/cad_csg/editor"
import physics3d "haati:packages/physics3d"
import sdf "haati:packages/physics_sdf"
import common "haati:tests/common"

// -----------------------------------------------------------------------------
// Procedural Test Meshes (> 64 verts so real editor high-poly Wrap path runs!)
// -----------------------------------------------------------------------------

@(private = "file")
_oracle_append_subdiv_quad :: proc(
	verts: ^[dynamic]gfx.Vertex,
	inds:  ^[dynamic]u32,
	p00, p10, p11, p01: [3]f32,
	divs: int,
) {
	n := linalg.normalize(linalg.cross(p10 - p00, p01 - p00))
	base := u32(len(verts))
	stride := u32(divs + 1)
	for j in 0 ..= divs {
		v := f32(j) / f32(divs)
		a := linalg.lerp(p00, p01, v)
		b := linalg.lerp(p10, p11, v)
		for i in 0 ..= divs {
			u := f32(i) / f32(divs)
			p := linalg.lerp(a, b, u)
			append(verts, gfx.Vertex{position = p, normal = n, color = {1, 1, 1, 1}})
		}
	}
	for j in 0 ..< divs {
		for i in 0 ..< divs {
			r0 := base + u32(j) * stride + u32(i)
			r1 := r0 + stride
			append(inds, r0, r0 + 1, r1 + 1, r0, r1 + 1, r1)
		}
	}
}

@(private = "file")
_oracle_make_box_mesh :: proc(
	center, half: [3]f32,
	divs: int,
	verts: ^[dynamic]gfx.Vertex,
	inds:  ^[dynamic]u32,
) {
	c := center
	h := half
	// +Z, -Z, +X, -X, +Y, -Y (outward CCW winding)
	_oracle_append_subdiv_quad(verts, inds, {c.x-h.x, c.y-h.y, c.z+h.z}, {c.x+h.x, c.y-h.y, c.z+h.z}, {c.x+h.x, c.y+h.y, c.z+h.z}, {c.x-h.x, c.y+h.y, c.z+h.z}, divs)
	_oracle_append_subdiv_quad(verts, inds, {c.x+h.x, c.y-h.y, c.z-h.z}, {c.x-h.x, c.y-h.y, c.z-h.z}, {c.x-h.x, c.y+h.y, c.z-h.z}, {c.x+h.x, c.y+h.y, c.z-h.z}, divs)
	_oracle_append_subdiv_quad(verts, inds, {c.x+h.x, c.y-h.y, c.z+h.z}, {c.x+h.x, c.y-h.y, c.z-h.z}, {c.x+h.x, c.y+h.y, c.z-h.z}, {c.x+h.x, c.y+h.y, c.z+h.z}, divs)
	_oracle_append_subdiv_quad(verts, inds, {c.x-h.x, c.y-h.y, c.z-h.z}, {c.x-h.x, c.y-h.y, c.z+h.z}, {c.x-h.x, c.y+h.y, c.z+h.z}, {c.x-h.x, c.y+h.y, c.z-h.z}, divs)
	_oracle_append_subdiv_quad(verts, inds, {c.x-h.x, c.y+h.y, c.z+h.z}, {c.x+h.x, c.y+h.y, c.z+h.z}, {c.x+h.x, c.y+h.y, c.z-h.z}, {c.x-h.x, c.y+h.y, c.z-h.z}, divs)
	_oracle_append_subdiv_quad(verts, inds, {c.x-h.x, c.y-h.y, c.z-h.z}, {c.x+h.x, c.y-h.y, c.z-h.z}, {c.x+h.x, c.y-h.y, c.z+h.z}, {c.x-h.x, c.y-h.y, c.z+h.z}, divs)
}

@(private = "file")
_oracle_make_l_bracket_mesh :: proc(allocator := context.temp_allocator) -> ([]gfx.Vertex, []u32) {
	verts := make([dynamic]gfx.Vertex, 0, 192, allocator)
	inds  := make([dynamic]u32, 0, 384, allocator)
	// Horizontal base + vertical upright back (stepped non-convex L-shape, >96 verts)
	_oracle_make_box_mesh({0.0, -0.30, 0.0}, {0.60, 0.20, 0.35}, 2, &verts, &inds)
	_oracle_make_box_mesh({-0.38, 0.20, 0.0}, {0.22, 0.30, 0.35}, 2, &verts, &inds)
	return verts[:], inds[:]
}

@(private = "file")
_oracle_make_octa_pillar_mesh :: proc(allocator := context.temp_allocator) -> ([]gfx.Vertex, []u32) {
	verts := make([dynamic]gfx.Vertex, 0, 192, allocator)
	inds  := make([dynamic]u32, 0, 384, allocator)
	N :: 12
	r_bot :: f32(0.50)
	r_top :: f32(0.36)
	hy    :: f32(0.65)
	for i in 0 ..< N {
		a0 := f32(i) * (math.TAU / f32(N))
		a1 := f32(i + 1) * (math.TAU / f32(N))
		b0 := [3]f32{math.cos(a0) * r_bot, -hy, math.sin(a0) * r_bot}
		b1 := [3]f32{math.cos(a1) * r_bot, -hy, math.sin(a1) * r_bot}
		t1 := [3]f32{math.cos(a1) * r_top,  hy, math.sin(a1) * r_top}
		t0 := [3]f32{math.cos(a0) * r_top,  hy, math.sin(a0) * r_top}
		_oracle_append_subdiv_quad(&verts, &inds, b0, b1, t1, t0, 2)
		// Top & bottom cap wedges
		ct := u32(len(verts))
		append(&verts, gfx.Vertex{position = {0, hy, 0}, normal = {0, 1, 0}, color = {1, 1, 1, 1}})
		append(&verts, gfx.Vertex{position = t0, normal = {0, 1, 0}, color = {1, 1, 1, 1}})
		append(&verts, gfx.Vertex{position = t1, normal = {0, 1, 0}, color = {1, 1, 1, 1}})
		append(&inds, ct, ct + 1, ct + 2)
		cb := u32(len(verts))
		append(&verts, gfx.Vertex{position = {0, -hy, 0}, normal = {0, -1, 0}, color = {1, 1, 1, 1}})
		append(&verts, gfx.Vertex{position = b1, normal = {0, -1, 0}, color = {1, 1, 1, 1}})
		append(&verts, gfx.Vertex{position = b0, normal = {0, -1, 0}, color = {1, 1, 1, 1}})
		append(&inds, cb, cb + 1, cb + 2)
	}
	return verts[:], inds[:]
}

// Computes the EXACT visual vertex positions of `vol` in Transform-local space by
// Sutherland-Hodgman clipping every triangle of `src_verts`/`src_inds` against `vol.faker_slice_planes`.
@(private = "file")
_oracle_collect_clipped_faker_local_verts :: proc(
	vol:       ^cad_csg.CSGVolume,
	src_verts: []gfx.Vertex,
	src_inds:  []u32,
	out_pts:   ^[dynamic][3]f32,
) {
	clear(out_pts)
	fscale := cad_csg.csg_faker_scale(vol)
	if linalg.length2(fscale) < 1e-4 do fscale = {1, 1, 1}
	frot := cad_csg.csg_faker_rot_deg(vol)
	foff := cad_csg.csg_faker_offset(vol)
	rx := math.to_radians(frot.x)
	ry := math.to_radians(frot.y)
	rz := math.to_radians(frot.z)
	mrot := linalg.normalize(linalg.quaternion_from_euler_angles_f32(ry, rx, rz, .YXZ))

	poly_a: [32][3]f32
	poly_b: [32][3]f32
	for ti := 0; ti + 2 < len(src_inds); ti += 3 {
		i0 := src_inds[ti]
		i1 := src_inds[ti + 1]
		i2 := src_inds[ti + 2]
		if int(i0) >= len(src_verts) || int(i1) >= len(src_verts) || int(i2) >= len(src_verts) do continue

		p0 := linalg.quaternion_mul_vector3(mrot, src_verts[i0].position * fscale) + foff
		p1 := linalg.quaternion_mul_vector3(mrot, src_verts[i1].position * fscale) + foff
		p2 := linalg.quaternion_mul_vector3(mrot, src_verts[i2].position * fscale) + foff

		poly_a[0] = p0
		poly_a[1] = p1
		poly_a[2] = p2
		cnt := 3

		for pl in cad_csg.csg_faker_slice_planes(vol) {
			if cnt == 0 do break
			pn := [3]f32{pl.x, pl.y, pl.z}
			out_c := 0
			for k in 0 ..< cnt {
				a := poly_a[k]
				b := poly_a[(k + 1) % cnt]
				da := linalg.dot(pn, a) - pl.w
				db := linalg.dot(pn, b) - pl.w
				in_a := da <= 1e-4
				in_b := db <= 1e-4
				if in_a {
					if out_c < len(poly_b) {
						poly_b[out_c] = a
						out_c += 1
					}
					if !in_b {
						denom := da - db
						if abs(denom) > 1e-7 && out_c < len(poly_b) {
							t := clamp(da / denom, f32(0.0), f32(1.0))
							poly_b[out_c] = a + (b - a) * t
							out_c += 1
						}
					}
				} else if in_b {
					denom := da - db
					if abs(denom) > 1e-7 && out_c < len(poly_b) {
						t := clamp(da / denom, f32(0.0), f32(1.0))
						poly_b[out_c] = a + (b - a) * t
						out_c += 1
					}
				}
			}
			for k in 0 ..< out_c do poly_a[k] = poly_b[k]
			cnt = out_c
		}
		for k in 0 ..< cnt do append(out_pts, poly_a[k])
	}
}

@(private = "file")
_oracle_add_static_floor :: proc(sw: ^sdf.SDF_World, y_top: f32 = 0.0, half_xz: f32 = 80.0) -> u32 {
	idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
	return sdf.sdf_add_box(sw, {0, y_top - 1.0, 0}, {half_xz, 1.0, half_xz}, idq, .Static)
}

@(private = "file")
_oracle_add_static_box :: proc(sw: ^sdf.SDF_World, pos, half: [3]f32) -> u32 {
	idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
	return sdf.sdf_add_box(sw, pos, half, idq, .Static)
}

@(private = "file")
_oracle_step_world :: proc(n_steps: int, dt: f32 = 1.0 / 60.0) {
	for _ in 0 ..< n_steps {
		cad_csg.csg_fixed_step(dt)
		physics3d.physics_step(dt)
		free_all(context.temp_allocator)
	}
}

// =============================================================================
// 1. Visual-vs-Collider Multi-Shape `.fmesh` Wrap + 6-Slice Ground-Truth Oracle
// =============================================================================
@(test)
test_redteam_fmesh_wrap_and_multi_slice_visual_ground_truth_oracle :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)
	defer cad_ed.release_cad_mode_memory_cache()
	defer physics3d.physics_shutdown()

	sw := physics3d.physics_world_sdf()
	testing.expect(t, sw != nil, "SDF world must initialize")
	if sw == nil do return
	_ = _oracle_add_static_floor(sw, 0.0, 80.0)

	Mesh_Case :: struct {
		name:  string,
		guid:  engine.Asset_GUID,
		verts: []gfx.Vertex,
		inds:  []u32,
	}

	cube_v := make([dynamic]gfx.Vertex, 0, 150)
	cube_i := make([dynamic]u32, 0, 216)
	defer { delete(cube_v); delete(cube_i) }
	_oracle_make_box_mesh({0, 0, 0}, {0.5, 0.5, 0.5}, 2, &cube_v, &cube_i)

	slab_v := make([dynamic]gfx.Vertex, 0, 150)
	slab_i := make([dynamic]u32, 0, 216)
	defer { delete(slab_v); delete(slab_i) }
	_oracle_make_box_mesh({0, 0, 0}, {1.0, 0.14, 0.6}, 2, &slab_v, &slab_i)

	l_v, l_i := _oracle_make_l_bracket_mesh(context.allocator)
	defer { delete(l_v); delete(l_i) }
	oct_v, oct_i := _oracle_make_octa_pillar_mesh(context.allocator)
	defer { delete(oct_v); delete(oct_i) }

	cases := [4]Mesh_Case{
		{"DenseCube",   engine.Asset_GUID{0xE1, 0x01, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0x01}, cube_v[:], cube_i[:]},
		{"LBracket",    engine.Asset_GUID{0xE1, 0x01, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0x02}, l_v, l_i},
		{"OctaPillar",  engine.Asset_GUID{0xE1, 0x01, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0x03}, oct_v, oct_i},
		{"FlatSlab",    engine.Asset_GUID{0xE1, 0x01, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0x04}, slab_v[:], slab_i[:]},
	}

	cuts := [6][4]f32{
		{ 0.70710678,  0.70710678, 0.0,        0.02},
		{-0.57735027,  0.57735027, 0.57735027, 0.04},
		{ 0.0,         0.89442719, 0.44721360, -0.03},
		{ 0.92387953,  0.38268343, 0.0,        0.05},
		{ 0.35355339, -0.86602540, 0.35355339, 0.01},
		{ 0.0,         0.0,        1.0,        0.06},
	}

	clipped_pts := make([dynamic][3]f32, 0, 512)
	defer delete(clipped_pts)

	for mc, ci in cases {
		engine.mesh_upsert_procedural(mc.guid, mc.verts, mc.inds, keep_cpu_buffers = true, mark_sdf_dirty = false)
		defer engine.mesh_remove_procedural(mc.guid, mark_sdf_dirty = false)

		// Spawn real MeshFilter GameObject and wrap via the EXACT editor `.fmesh` button!
		x_slot := f32(ci) * 8.0 - 12.0
		src_h := engine.transform_new(fmt.tprintf("Oracle_%s", mc.name), {})
		engine.transform_set_world_position(src_h, {x_slot, 2.2, 0})
		_, mf_ptr := engine.transform_add_comp(src_h, .MeshFilter)
		mf := cast(^engine.MeshFilter)mf_ptr
		mf.mesh.guid = mc.guid
		engine.inspector_set_active_selection(src_h)

		wrapped_h := cad_ed.convert_selected_mesh_to_instant_fmesh(make_dynamic_physics = true)
		testing.expectf(t, wrapped_h != {}, "[%s] convert_selected_mesh_to_instant_fmesh must succeed", mc.name)
		if wrapped_h == {} do continue

		_, wvol := engine.transform_get_comp(wrapped_h, cad_csg.CSGVolume)
		testing.expectf(t, wvol != nil && physics3d.is_body_valid(wvol.dynamic_body), "[%s] wrapped .fmesh must have valid dynamic SDF body", mc.name)
		if wvol == nil || !physics3d.is_body_valid(wvol.dynamic_body) do continue

		u_sid := physics3d.body_id_to_sdf(wvol.dynamic_body)
		testing.expectf(t, sw.bodies[u_sid].shape.kind != .Sphere,
			"[%s] wrapped .fmesh MUST NOT collapse to a rolling Sphere (got %v)", mc.name, sw.bodies[u_sid].shape.kind)

		// Collect all surviving pieces across 6 oblique cuts
		pieces := make([dynamic]engine.Transform_Handle, 0, 16)
		defer delete(pieces)
		append(&pieces, wrapped_h)

		for cut, ki in cuts {
			// Slice the largest currently-active piece so we get realistic multi-cut fragments
			target_h := pieces[ki % len(pieces)]
			if !engine.pool_valid(&engine.ctx_world().transforms, engine.Handle(target_h)) do continue
			_, pvol := engine.transform_get_comp(target_h, cad_csg.CSGVolume)
			if pvol == nil do continue
			sp := make([dynamic]engine.Transform_Handle, 0, 4, context.temp_allocator)
			_ = cad_csg.csg_volume_clip_by_plane(pvol, {cut.x, cut.y, cut.z}, cut.w, .Split_Both, 0.015, out_spawned = &sp)
			for nh in sp do append(&pieces, nh)
		}
		// Spread pieces slightly along Z so they fall cleanly onto y = 0 for exact floor-contact oracle check
		for ph, pi in pieces {
			if !engine.pool_valid(&engine.ctx_world().transforms, engine.Handle(ph)) do continue
			ppos := [3]f32{x_slot + f32(pi % 4) * 2.2 - 3.3, 1.4, f32(pi / 4) * 2.2}
			engine.transform_set_world_position(ph, ppos)
			if _, pv := engine.transform_get_comp(ph, cad_csg.CSGVolume); pv != nil && physics3d.is_body_valid(pv.dynamic_body) {
				sid := physics3d.body_id_to_sdf(pv.dynamic_body)
				sdf.sdf_body_set_pose(sw, sid, ppos, sw.bodies[sid].rot, true)
			}
		}

		// Simulate 4.0 seconds (240 frames) so every piece drops, bounces, and settles
		_oracle_step_world(240)

		checked := 0
		worst_clip: f32 = 0.0
		worst_float: f32 = 0.0
		worst_escape: f32 = 0.0
		sphere_cnt := 0
		awake_cnt := 0

		for ph in pieces {
			if !engine.pool_valid(&engine.ctx_world().transforms, engine.Handle(ph)) do continue
			_, pv := engine.transform_get_comp(ph, cad_csg.CSGVolume)
			if pv == nil || !physics3d.is_body_valid(pv.dynamic_body) do continue
			sid := physics3d.body_id_to_sdf(pv.dynamic_body)
			if !sdf.sdf_body_is_valid(sw, sid) do continue
			b := &sw.bodies[sid]

			_oracle_collect_clipped_faker_local_verts(pv, mc.verts, mc.inds, &clipped_pts)
			if len(clipped_pts) == 0 do continue
			checked += 1

			if b.shape.kind == .Sphere do sphere_cnt += 1
			if !b.sleeping do awake_cnt += 1

			tw := engine.transform_world(ph)
			q_world := engine.quat_to_native(tw.rotation)
			min_wy: f32 = 1e9
			max_sd: f32 = -1e9
			for lp in clipped_pts {
				wp := linalg.quaternion_mul_vector3(q_world, lp * tw.scale) + tw.position
				if wp.y < min_wy do min_wy = wp.y
				p_body := lp * tw.scale - b.com_local
				sd, _ := sdf.sdf_eval_local(&b.shape, p_body)
				if sd > max_sd do max_sd = sd
			}
			if -min_wy > worst_clip do worst_clip = -min_wy
			if min_wy > worst_float do worst_float = min_wy
			if max_sd > worst_escape do worst_escape = max_sd
		}

		fmt.printfln("[Oracle/FMesh %s] pieces=%d sphere=%d awake=%d worst_floor_clip=%.4fm worst_float=%.4fm worst_collider_escape=%.4fm",
			mc.name, checked, sphere_cnt, awake_cnt, worst_clip, worst_float, worst_escape)

		testing.expectf(t, checked >= 3, "[%s] must produce >= 3 surviving sliced pieces (got %d)", mc.name, checked)
		testing.expectf(t, sphere_cnt == 0, "[%s] ZERO sliced pieces may collapse to rolling Sphere (got %d)", mc.name, sphere_cnt)
		testing.expectf(t, worst_clip <= 0.015, "[%s] visual vertices MUST NOT clip into floor > 15mm (clipped %.4fm!)", mc.name, worst_clip)
		testing.expectf(t, worst_float <= 0.035, "[%s] floor-resting pieces MUST NOT float > 35mm on invisible hull (floated %.4fm!)", mc.name, worst_float)
		testing.expectf(t, worst_escape <= 0.010, "[%s] EVERY rendered clipped vertex must stay inside collider <= 10mm (escaped %.4fm!)", mc.name, worst_escape)
		testing.expectf(t, awake_cnt == 0, "[%s] all %d landed sliced pieces must settle to sleep within 4.0s (%d still awake!)", mc.name, checked, awake_cnt)

		for ph in pieces {
			if engine.pool_valid(&engine.ctx_world().transforms, engine.Handle(ph)) {
				engine.transform_destroy(ph)
			}
		}
	}
}

// =============================================================================
// 2. Flat-Cut Non-Rolling Oracle (Flat Face Down & 12° Tilt Must Settle Flat)
// =============================================================================
@(test)
test_redteam_sliced_flat_cut_never_rolls_oracle :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)
	defer cad_ed.release_cad_mode_memory_cache()
	defer physics3d.physics_shutdown()

	sw := physics3d.physics_world_sdf()
	testing.expect(t, sw != nil, "SDF world must initialize")
	if sw == nil do return
	_ = _oracle_add_static_floor(sw, 0.0, 80.0)

	// Subdivided cube wrapped as .fmesh + sliced horizontally so bottom is a flat cut face
	cube_v := make([dynamic]gfx.Vertex, 0, 150)
	cube_i := make([dynamic]u32, 0, 216)
	defer { delete(cube_v); delete(cube_i) }
	_oracle_make_box_mesh({0, 0, 0}, {0.6, 0.6, 0.6}, 2, &cube_v, &cube_i)
	m_guid := engine.Asset_GUID{0xE2, 0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80, 0x90, 0xA0, 0xB0, 0xC0, 0xD0, 0xE0, 0x01}
	engine.mesh_upsert_procedural(m_guid, cube_v[:], cube_i[:], keep_cpu_buffers = true, mark_sdf_dirty = false)
	defer engine.mesh_remove_procedural(m_guid, mark_sdf_dirty = false)

	src_h := engine.transform_new("FlatRoll_FMesh", {})
	engine.transform_set_world_position(src_h, {0, 2.0, 0})
	_, mf_ptr := engine.transform_add_comp(src_h, .MeshFilter)
	(cast(^engine.MeshFilter)mf_ptr).mesh.guid = m_guid
	engine.inspector_set_active_selection(src_h)

	fm_h := cad_ed.convert_selected_mesh_to_instant_fmesh(make_dynamic_physics = true)
	testing.expect(t, fm_h != {}, "wrap fmesh must succeed")
	if fm_h == {} do return
	_, fm_vol := engine.transform_get_comp(fm_h, cad_csg.CSGVolume)

	sp := make([dynamic]engine.Transform_Handle, 0, 4, context.temp_allocator)
	_ = cad_csg.csg_volume_clip_by_plane(fm_vol, {0, 1, 0}, 0.0, .Split_Both, 0.02, out_spawned = &sp)
	testing.expect(t, len(sp) == 1, "horizontal slice must produce 2 halves")
	if len(sp) != 1 do return

	// Place back half flat-down at X=-3, front half tilted 12 deg at X=+3
	tilt_q := linalg.quaternion_from_euler_angles_f32(0, 0, math.to_radians(f32(12.0)), .YXZ)
	idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
	test_hs := [2]engine.Transform_Handle{fm_h, sp[0]}
	start_p := [2][3]f32{{-3.0, 0.75, 0.0}, {3.0, 0.75, 0.0}}
	start_q := [2]quaternion128{idq, tilt_q}

	for th, i in test_hs {
		engine.transform_set_world_position(th, start_p[i])
		engine.transform_set_world_rotation(th, engine.quat_from_native(start_q[i]))
		if _, pv := engine.transform_get_comp(th, cad_csg.CSGVolume); pv != nil && physics3d.is_body_valid(pv.dynamic_body) {
			sid := physics3d.body_id_to_sdf(pv.dynamic_body)
			sdf.sdf_body_set_pose(sw, sid, start_p[i], start_q[i], true)
			sdf.sdf_body_set_velocity(sw, sid, {}, {})
		}
	}

	_oracle_step_world(210) // 3.5 seconds

	clipped := make([dynamic][3]f32, 0, 256)
	defer delete(clipped)
	for th, i in test_hs {
		_, pv := engine.transform_get_comp(th, cad_csg.CSGVolume)
		testing.expect(t, pv != nil && physics3d.is_body_valid(pv.dynamic_body), "sliced half must stay valid")
		if pv == nil || !physics3d.is_body_valid(pv.dynamic_body) do continue
		sid := physics3d.body_id_to_sdf(pv.dynamic_body)
		b := &sw.bodies[sid]
		dx := b.pos.x - start_p[i].x
		dz := b.pos.z - start_p[i].z
		drift := math.sqrt(dx * dx + dz * dz)

		_oracle_collect_clipped_faker_local_verts(pv, cube_v[:], cube_i[:], &clipped)
		tw := engine.transform_world(th)
		qw := engine.quat_to_native(tw.rotation)
		min_wy: f32 = 1e9
		for lp in clipped {
			wy := (linalg.quaternion_mul_vector3(qw, lp * tw.scale) + tw.position).y
			if wy < min_wy do min_wy = wy
		}

		fmt.printfln("[Oracle/FlatCut #%d] shape=%v drift=%.4fm min_y=%.4fm sleeping=%v |v|=%.4f |w|=%.4f",
			i, b.shape.kind, drift, min_wy, b.sleeping, linalg.length(b.vel), linalg.length(b.ang_vel))

		testing.expectf(t, drift < 0.20, "flat-cut half #%d must NOT roll away (drifted %.4fm!)", i, drift)
		testing.expectf(t, min_wy >= -0.012 && min_wy <= 0.030, "flat-cut half #%d visual bottom must rest flush on floor (min_y=%.4fm)", i, min_wy)
		testing.expectf(t, b.sleeping, "flat-cut half #%d must sleep after 3.5s (|v|=%.4f |w|=%.4f)", i, linalg.length(b.vel), linalg.length(b.ang_vel))
	}
}

// =============================================================================
// 3. Heavy 12-Slash Tiny-Shard `.fmesh` Torture Oracle (No Rolling/Clipping)
// =============================================================================
@(test)
test_redteam_fmesh_heavy_slash_no_degenerate_sphere_or_clip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)
	defer cad_ed.release_cad_mode_memory_cache()
	defer physics3d.physics_shutdown()

	sw := physics3d.physics_world_sdf()
	testing.expect(t, sw != nil, "SDF world must initialize")
	if sw == nil do return
	_ = _oracle_add_static_floor(sw, 0.0, 80.0)

	oct_v, oct_i := _oracle_make_octa_pillar_mesh(context.allocator)
	defer { delete(oct_v); delete(oct_i) }
	m_guid := engine.Asset_GUID{0xE3, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x01}
	engine.mesh_upsert_procedural(m_guid, oct_v, oct_i, keep_cpu_buffers = true, mark_sdf_dirty = false)
	defer engine.mesh_remove_procedural(m_guid, mark_sdf_dirty = false)

	src_h := engine.transform_new("HeavySlash_Prop", {})
	engine.transform_set_world_position(src_h, {0, 2.0, 0})
	_, mf_ptr := engine.transform_add_comp(src_h, .MeshFilter)
	(cast(^engine.MeshFilter)mf_ptr).mesh.guid = m_guid
	engine.inspector_set_active_selection(src_h)

	fm_h := cad_ed.convert_selected_mesh_to_instant_fmesh(make_dynamic_physics = true)
	testing.expect(t, fm_h != {}, "wrap fmesh must succeed")
	if fm_h == {} do return

	shards := make([dynamic]engine.Transform_Handle, 0, 64)
	defer delete(shards)
	append(&shards, fm_h)

	// 12 rapid alternating slashes carving the prop into ~16-32 smaller shards
	for k in 0 ..< 12 {
		ang := f32(k) * 0.61803399 * math.TAU
		n := linalg.normalize([3]f32{math.cos(ang), math.sin(ang * 1.3) * 0.7, math.sin(ang)})
		d := math.sin(f32(k) * 1.7) * 0.12
		cur_n := len(shards)
		// Slash up to 4 shards per swing (like sweeping a blade across the rubble)
		lim := min(cur_n, 4)
		for si in 0 ..< lim {
			sh := shards[(k + si) % cur_n]
			if !engine.pool_valid(&engine.ctx_world().transforms, engine.Handle(sh)) do continue
			_, pv := engine.transform_get_comp(sh, cad_csg.CSGVolume)
			if pv == nil do continue
			sp := make([dynamic]engine.Transform_Handle, 0, 4, context.temp_allocator)
			_ = cad_csg.csg_volume_clip_by_plane(pv, n, d, .Split_Both, 0.01, out_spawned = &sp)
			for nh in sp do append(&shards, nh)
		}
	}

	// Arrange shards in a tight drop cluster above y = 0 so they bounce and pile naturally
	for sh, idx in shards {
		if !engine.pool_valid(&engine.ctx_world().transforms, engine.Handle(sh)) do continue
		p := [3]f32{f32(idx % 6) * 0.9 - 2.25, 1.0 + f32(idx / 6) * 0.65, f32((idx / 6) % 4) * 0.9 - 1.35}
		engine.transform_set_world_position(sh, p)
		if _, pv := engine.transform_get_comp(sh, cad_csg.CSGVolume); pv != nil && physics3d.is_body_valid(pv.dynamic_body) {
			sid := physics3d.body_id_to_sdf(pv.dynamic_body)
			sdf.sdf_body_set_pose(sw, sid, p, sw.bodies[sid].rot, true)
		}
	}

	_oracle_step_world(300) // 5.0 seconds

	clipped := make([dynamic][3]f32, 0, 256)
	defer delete(clipped)
	alive := 0
	spheres := 0
	awake := 0
	worst_clip: f32 = 0.0
	worst_escape: f32 = 0.0
	for sh in shards {
		if !engine.pool_valid(&engine.ctx_world().transforms, engine.Handle(sh)) do continue
		_, pv := engine.transform_get_comp(sh, cad_csg.CSGVolume)
		if pv == nil || !physics3d.is_body_valid(pv.dynamic_body) do continue
		sid := physics3d.body_id_to_sdf(pv.dynamic_body)
		if !sdf.sdf_body_is_valid(sw, sid) do continue
		b := &sw.bodies[sid]
		_oracle_collect_clipped_faker_local_verts(pv, oct_v, oct_i, &clipped)
		if len(clipped) == 0 do continue
		alive += 1
		if b.shape.kind == .Sphere do spheres += 1
		if !b.sleeping {
			awake += 1
			fmt.printfln("  [HeavySlash AWAKE] sid=%d pos=(%.2f,%.2f,%.2f) |v|=%.4f |w|=%.4f timer=%.3f in_c=%v",
				sid, b.pos.x, b.pos.y, b.pos.z, linalg.length(b.vel), linalg.length(b.ang_vel), b.sleep_timer, b.sleep_in_contact)
		}
		tw := engine.transform_world(sh)
		qw := engine.quat_to_native(tw.rotation)
		for lp in clipped {
			wy := (linalg.quaternion_mul_vector3(qw, lp * tw.scale) + tw.position).y
			if -wy > worst_clip do worst_clip = -wy
			sd, _ := sdf.sdf_eval_local(&b.shape, lp * tw.scale - b.com_local)
			if sd > worst_escape do worst_escape = sd
		}
	}

	fmt.printfln("[Oracle/HeavySlash] shards=%d spheres=%d awake=%d worst_clip=%.4fm worst_escape=%.4fm",
		alive, spheres, awake, worst_clip, worst_escape)
	testing.expectf(t, alive >= 8, "12 slashes must produce >= 8 valid shards (got %d)", alive)
	testing.expectf(t, spheres == 0, "NO heavily-slashed shard may collapse to a rolling Sphere (got %d)", spheres)
	testing.expectf(t, worst_clip <= 0.015, "NO heavily-slashed shard may visually clip into floor > 15mm (got %.4fm!)", worst_clip)
	testing.expectf(t, worst_escape <= 0.012, "EVERY shard visual vertex must stay enclosed by collider <= 12mm (got %.4fm!)", worst_escape)
	testing.expectf(t, awake == 0, "all %d heavily-slashed shards must settle to sleep within 5.0s (%d still awake!)", alive, awake)
}

// =============================================================================
// 4. Real 1,000+ Piece Sliced CSG Cube Pile Sleep & Stage Profiler (NO CHEATS!)
// =============================================================================
@(test)
test_redteam_real_1000_piece_sliced_csg_cube_pile_sleep_and_stage_profiler :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)
	defer cad_ed.release_cad_mode_memory_cache()
	defer physics3d.physics_shutdown()

	cad_csg.csg_render_collector_init()
	sw := physics3d.physics_world_sdf()
	testing.expect(t, sw != nil, "SDF world must initialize")
	if sw == nil do return

	// Static floor + 4 arena containment walls so 1,024 sliced pieces form a REAL multi-layer rubble pile!
	_ = _oracle_add_static_floor(sw, 0.0, 120.0)
	_ = _oracle_add_static_box(sw, { 0.0, 12.0,  11.0}, {12.0, 12.0, 0.5})
	_ = _oracle_add_static_box(sw, { 0.0, 12.0, -11.0}, {12.0, 12.0, 0.5})
	_ = _oracle_add_static_box(sw, { 11.0, 12.0,  0.0}, {0.5, 12.0, 12.0})
	_ = _oracle_add_static_box(sw, {-11.0, 12.0,  0.0}, {0.5, 12.0, 12.0})

	// Spawn a REAL 14m x 14m x 14m dynamic CSG cube (so even at 1,024 pieces each fragment is ~1.2m-1.75m —
	// honest full-size dynamic CSG blocks, NOT deleted by the tiny-debris ring!)
	root_h := cad_ed.spawn_separate_csg_primitive_volume(.Box, {14.0, 14.0, 14.0}, {0.0, 8.2, 0.0})
	_, root_vol := engine.transform_get_comp(root_h, cad_csg.CSGVolume)
	testing.expect(t, root_vol != nil, "root 14m CSG cube must spawn")
	if root_vol == nil do return
	root_vol.flags += {.Dynamic_Rigidbody}
	cad_csg.csg_volume_rebuild(root_vol)
	cad_csg.csg_volume_sync_colliders_only(root_vol)

	pieces := make([dynamic]engine.Transform_Handle, 0, 1200)
	defer delete(pieces)
	append(&pieces, root_h)

	// Recursive bisecting plane cuts: 1 -> 2 -> 4 -> 8 -> 16 -> 32 -> 64 -> 128 -> 256 -> 512 -> 1,024!
	// Mix axis-aligned and slightly oblique planes to produce authentic irregular CSG polyhedra!
	cut_normals := [10][3]f32{
		{1, 0, 0},
		{0, 1, 0},
		{0, 0, 1},
		linalg.normalize([3]f32{0.96, 0.28, 0.0}),
		linalg.normalize([3]f32{0.0, 0.96, 0.28}),
		linalg.normalize([3]f32{0.25, 0.0, 0.97}),
		{1, 0, 0},
		{0, 1, 0},
		{0, 0, 1},
		linalg.normalize([3]f32{0.94, 0.20, 0.27}),
	}

	view_m := linalg.matrix4_look_at_f32([3]f32{0, 14, 24}, [3]f32{0, 4, 0}, [3]f32{0, 1, 0})
	proj_m := gfx.matrix4_perspective_z01(math.to_radians(f32(60.0)), 16.0 / 9.0, 0.1, 200.0)
	view := engine.render_view_make(view_m, proj_m, 1280, 720, engine.RENDER_LAYER_ALL, .Game)
	rcmds := make([dynamic]engine.Render_Command, 0, 2048)
	defer delete(rcmds)

	t_slice0 := time.tick_now()
	for round in 0 ..< 10 {
		n := cut_normals[round]
		cur_len := len(pieces)
		for i in 0 ..< cur_len {
			ph := pieces[i]
			if !engine.pool_valid(&engine.ctx_world().transforms, engine.Handle(ph)) do continue
			_, pv := engine.transform_get_comp(ph, cad_csg.CSGVolume)
			if pv == nil do continue
			lo, hi, ok_bb := cad_csg.csg_volume_local_aabb(pv)
			if !ok_bb do continue
			mid := (lo + hi) * 0.5
			d_cut := linalg.dot(n, mid)
			sp := make([dynamic]engine.Transform_Handle, 0, 2, context.temp_allocator)
			_ = cad_csg.csg_volume_clip_by_plane(pv, n, d_cut, .Split_Both, 0.02, out_spawned = &sp)
			for nh in sp do append(&pieces, nh)
		}
		free_all(context.temp_allocator)
		// Snapshot stage profile at 256 and 512 milestones (10 frames each)
		if len(pieces) == 256 || len(pieces) == 512 {
			sum_bp, sum_np, sum_sol, sum_csg, sum_rc: f64
			N_PROF :: 10
			for _ in 0 ..< N_PROF {
				t0 := time.tick_now()
				cad_csg.csg_fixed_step(1.0 / 60.0)
				sum_csg += time.duration_milliseconds(time.tick_since(t0))

				physics3d.physics_step(1.0 / 60.0)
				sum_bp  += sw.stats.broadphase_ms
				sum_np  += sw.stats.narrowphase_ms
				sum_sol += sw.stats.solver_ms

				clear(&rcmds)
				t1 := time.tick_now()
				cad_csg.csg_collect_render_commands(view, &rcmds)
				sum_rc += time.duration_milliseconds(time.tick_since(t1))
				free_all(context.temp_allocator)
			}
			fmt.printfln("[Profiler/CSG %d pcs (active)] bp=%.2fms np=%.2fms sol=%.2fms csg_fix=%.2fms rcollect=%.2fms pairs=%d contacts=%d->%d",
				len(pieces), sum_bp/N_PROF, sum_np/N_PROF, sum_sol/N_PROF, sum_csg/N_PROF, sum_rc/N_PROF,
				sw.stats.broadphase_pairs, sw.stats.raw_contacts, sw.stats.reduced_contacts)
		}
	}
	slice_total_ms := time.duration_milliseconds(time.tick_since(t_slice0))

	// Count valid dynamic CSG bodies
	valid_sids := make([dynamic]u32, 0, len(pieces))
	defer delete(valid_sids)
	for ph in pieces {
		if !engine.pool_valid(&engine.ctx_world().transforms, engine.Handle(ph)) do continue
		_, pv := engine.transform_get_comp(ph, cad_csg.CSGVolume)
		if pv == nil || !physics3d.is_body_valid(pv.dynamic_body) do continue
		sid := physics3d.body_id_to_sdf(pv.dynamic_body)
		if sdf.sdf_body_is_valid(sw, sid) {
			append(&valid_sids, sid)
		}
	}

	fmt.printfln("[Profiler/CSG 1024-Cut] total_pieces=%d valid_dynamic_bodies=%d slice_build_ms=%.1f",
		len(pieces), len(valid_sids), slice_total_ms)
	testing.expectf(t, len(valid_sids) >= 1000,
		"10 recursive bisect cuts on 14m CSG cube MUST yield >= 1,000 live dynamic CSG bodies (got %d)", len(valid_sids))

	// Simulate 8.0 seconds (480 frames) of full CSG + Physics + RenderCollect pile settling!
	TOTAL_FRAMES :: 480
	win_bp, win_np, win_sol, win_csg, win_rc: f64
	win_n := 0
	last60_total_ms: f64 = 0.0
	mid60_total_ms: f64 = 0.0

	for frame in 1 ..= TOTAL_FRAMES {
		t_c0 := time.tick_now()
		cad_csg.csg_fixed_step(1.0 / 60.0)
		csg_ms := time.duration_milliseconds(time.tick_since(t_c0))

		physics3d.physics_step(1.0 / 60.0)
		bp_ms  := sw.stats.broadphase_ms
		np_ms  := sw.stats.narrowphase_ms
		sol_ms := sw.stats.solver_ms

		clear(&rcmds)
		t_r0 := time.tick_now()
		cad_csg.csg_collect_render_commands(view, &rcmds)
		rc_ms := time.duration_milliseconds(time.tick_since(t_r0))

		free_all(context.temp_allocator)

		tot_ms := bp_ms + np_ms + sol_ms + csg_ms + rc_ms
		win_bp  += bp_ms
		win_np  += np_ms
		win_sol += sol_ms
		win_csg += csg_ms
		win_rc  += rc_ms
		win_n   += 1
		if frame > 240 && frame <= 300 do mid60_total_ms += tot_ms
		if frame > TOTAL_FRAMES - 60 do last60_total_ms += tot_ms

		if frame % 60 == 0 {
			awake := 0
			sleeping := 0
			for sid in valid_sids {
				if sw.bodies[sid].sleeping do sleeping += 1
				else do awake += 1
			}
			fn := f64(win_n)
			fmt.printfln("[Profiler/CSG 1024 t=%ds] awake=%4d sleep=%4d | bp=%.2fms np=%.2fms sol=%.2fms csg_fix=%.2fms rcollect=%.2fms tot=%.2fms | pairs=%d c=%d->%d",
				frame / 60, awake, sleeping, win_bp/fn, win_np/fn, win_sol/fn, win_csg/fn, win_rc/fn,
				(win_bp+win_np+win_sol+win_csg+win_rc)/fn, sw.stats.broadphase_pairs, sw.stats.raw_contacts, sw.stats.reduced_contacts)
			win_bp, win_np, win_sol, win_csg, win_rc = 0, 0, 0, 0, 0
			win_n = 0
		}
	}

	// Final audit: count sleeping, fallen/exploded, and dump TOP 10 worst still-awake bodies!
	sleeping_final := 0
	awake_final := 0
	fallen_or_nan := 0
	Awake_Info :: struct {
		sid:     u32,
		speed:   f32,
		ang_spd: f32,
		timer:   f32,
		pos:     [3]f32,
		kind:    sdf.SDF_Shape_Kind,
	}
	worst_awake := make([dynamic]Awake_Info, 0, 32)
	defer delete(worst_awake)

	for sid in valid_sids {
		b := &sw.bodies[sid]
		if math.is_nan(b.pos.x) || math.is_nan(b.pos.y) || math.is_nan(b.pos.z) || b.pos.y < -0.5 || linalg.length(b.pos) > 100.0 {
			fallen_or_nan += 1
		}
		if b.sleeping {
			sleeping_final += 1
		} else {
			awake_final += 1
			if len(worst_awake) < 10 {
				append(&worst_awake, Awake_Info{
					sid     = sid,
					speed   = linalg.length(b.vel),
					ang_spd = linalg.length(b.ang_vel),
					timer   = b.sleep_timer,
					pos     = b.pos,
					kind    = b.shape.kind,
				})
			}
		}
	}

	sleep_pct := len(valid_sids) > 0 ? f64(sleeping_final) * 100.0 / f64(len(valid_sids)) : 0.0
	settled_avg_ms := last60_total_ms / 60.0
	mid_avg_ms     := mid60_total_ms / 60.0

	fmt.printfln("[Oracle/CSG 1024 FINAL] sleeping=%d/%d (%.1f%%) awake=%d fallen/nan=%d | mid_avg=%.2fms settled_avg=%.2fms",
		sleeping_final, len(valid_sids), sleep_pct, awake_final, fallen_or_nan, mid_avg_ms, settled_avg_ms)
	for aw in worst_awake {
		fmt.printfln("  [STILL AWAKE] sid=%d kind=%v pos=(%.2f,%.2f,%.2f) |v|=%.4f |w|=%.4f sleep_timer=%.3f",
			aw.sid, aw.kind, aw.pos.x, aw.pos.y, aw.pos.z, aw.speed, aw.ang_spd, aw.timer)
	}

	testing.expectf(t, fallen_or_nan == 0, "0 of 1,024 sliced CSG pieces may fall through floor or NaN (got %d)", fallen_or_nan)
	testing.expectf(t, sleep_pct >= 95.0,
		"1,024 piled sliced CSG pieces MUST settle to sleep (>= 95%%) within 8.0s, got %.1f%% (%d still awake!)", sleep_pct, awake_final)
	testing.expectf(t, settled_avg_ms <= mid_avg_ms * 1.15 + 0.5,
		"frame time must NOT monotonically degrade over time (mid=%.2fms vs final=%.2fms)", mid_avg_ms, settled_avg_ms)
	testing.expectf(t, settled_avg_ms < 8.0,
		"1,024 settled sleeping CSG pieces must cost < 8.0ms/frame total (got %.2fms!)", settled_avg_ms)
}

// =============================================================================
// 5. RED-FIRST `.fmesh` Visual Solid-Cap & Zero-Vanishing-Piece Oracle
//    (Reproduces Images 3–6: multi-angle + horizontal pile slice + vertical
//    flap slice + interior core slice on a smooth bevelled cube & concave L!)
// =============================================================================

@(private = "file")
_oracle_make_bevelled_cube_mesh :: proc(half_ext: f32, bevel: f32, alloc := context.allocator) -> (verts: []gfx.Vertex, inds: []u32) {
	// Closed watertight chamfered/bevelled cube (`26` faces: 6 large flat faces + 12 bevel edges + 8 corner bevels)
	// whose large flat faces have vertices ONLY around the bevel perimeter — exact match for `D2_Sliceable_FMesh_Core`!
	// Constructed cleanly from exact 26 half-space planes via convex face extraction so normals & winding are 100% CCW watertight!
	h := cad_csg.CSG_Convex{planes = make([dynamic]cad_csg.CSG_Plane, 0, 26, context.temp_allocator)}
	defer delete(h.planes)
	s2 :: f32(0.70710678)
	s3 :: f32(0.57735027)
	// 6 main faces at `half_ext`
	axis_n := [6][3]f32{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}
	for n in axis_n {
		append(&h.planes, cad_csg.CSG_Plane{normal = n, dist = half_ext})
	}
	// 12 edge chamfers cutting `bevel` off each cube edge
	d_edge := (2.0 * half_ext - bevel) * s2
	edge_n := [12][3]f32{
		{ s2,  s2, 0}, {-s2,  s2, 0}, { s2, -s2, 0}, {-s2, -s2, 0},
		{ s2, 0,  s2}, {-s2, 0,  s2}, { s2, 0, -s2}, {-s2, 0, -s2},
		{0,  s2,  s2}, {0, -s2,  s2}, {0,  s2, -s2}, {0, -s2, -s2},
	}
	for n in edge_n {
		append(&h.planes, cad_csg.CSG_Plane{normal = n, dist = d_edge})
	}
	// 8 corner chamfers
	d_corner := (3.0 * half_ext - 1.5 * bevel) * s3
	corner_n := [8][3]f32{
		{ s3,  s3,  s3}, {-s3,  s3,  s3}, { s3, -s3,  s3}, {-s3, -s3,  s3},
		{ s3,  s3, -s3}, {-s3,  s3, -s3}, { s3, -s3, -s3}, {-s3, -s3, -s3},
	}
	for n in corner_n {
		append(&h.planes, cad_csg.CSG_Plane{normal = n, dist = d_corner})
	}
	cad_csg.convex_rebuild_bounds_and_prune(&h, prune_redundant = false)

	faces := make([dynamic]cad_csg.CSG_Face_Poly, 0, 26, context.temp_allocator)
	cad_csg.convex_extract_faces(h, &faces, context.temp_allocator, 0)

	vs := make([dynamic]gfx.Vertex, 0, 128, alloc)
	is := make([dynamic]u32, 0, 256, alloc)
	for f in faces {
		if len(f.verts) < 3 do continue
		bv := u32(len(vs))
		for p in f.verts {
			append(&vs, gfx.Vertex{position = p, normal = f.normal, color = {255, 255, 255, 255}})
		}
		for k in 0 ..< u32(len(f.verts) - 2) {
			append(&is, bv, bv + k + 1, bv + k + 2)
		}
	}
	return vs[:], is[:]
}

@(private = "file")
_oracle_mesh_signed_volume :: proc(verts: []gfx.Vertex, inds: []u32) -> f32 {
	vol6: f32 = 0.0
	nt := len(inds) / 3
	for ti in 0 ..< nt {
		i0, i1, i2 := inds[ti * 3 + 0], inds[ti * 3 + 1], inds[ti * 3 + 2]
		if int(i0) >= len(verts) || int(i1) >= len(verts) || int(i2) >= len(verts) do continue
		a := verts[i0].position
		b := verts[i1].position
		c := verts[i2].position
		vol6 += linalg.dot(a, linalg.cross(b, c))
	}
	return vol6 / 6.0
}

@(private = "file")
_oracle_convex_volume :: proc(h: cad_csg.CSG_Convex) -> f32 {
	faces := make([dynamic]cad_csg.CSG_Face_Poly, 0, len(h.planes), context.temp_allocator)
	cad_csg.convex_extract_faces(h, &faces, context.temp_allocator, 0)
	vol6: f32 = 0.0
	for f in faces {
		if len(f.verts) < 3 do continue
		v0 := f.verts[0]
		for k in 1 ..< len(f.verts) - 1 {
			vol6 += linalg.dot(v0, linalg.cross(f.verts[k], f.verts[k + 1]))
		}
	}
	return abs(vol6) / 6.0
}

@(private = "file")
_oracle_read_faker_visual_meshes :: proc(
	vol: ^cad_csg.CSGVolume,
	alloc := context.temp_allocator,
) -> (
	av: []gfx.Vertex,
	ai: []u32,
	bv: []gfx.Vertex,
	bi: []u32,
) {
	a_guid := cad_csg.make_faker_clipped_guid(vol.owner)
	b_guid := cad_csg.make_faker_cut_cap_guid(vol.owner)
	if engine.mesh_is_cached(a_guid) {
		mfa := engine.MeshFilter{mesh = engine.PPtr{guid = a_guid}}
		va, ia, oka := engine.mesh_read_cpu_geometry(&mfa, alloc)
		if oka { av, ai = va, ia }
	}
	if engine.mesh_is_cached(b_guid) {
		mfb := engine.MeshFilter{mesh = engine.PPtr{guid = b_guid}}
		vb, ib, okb := engine.mesh_read_cpu_geometry(&mfb, alloc)
		if okb { bv, bi = vb, ib }
	}
	return
}

@(test)
test_redteam_fmesh_multislice_no_missing_caps_no_vanished_pieces :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)
	defer cad_ed.release_cad_mode_memory_cache()
	defer physics3d.physics_shutdown()

	// 1. Build a smooth bevelled 1.4m cube (`D2_Sliceable_FMesh_Core` geometry) and measure exact ground-truth volume
	bev_v, bev_i := _oracle_make_bevelled_cube_mesh(0.70, 0.14, context.allocator)
	defer { delete(bev_v); delete(bev_i) }
	orig_vol := _oracle_mesh_signed_volume(bev_v, bev_i)
	testing.expectf(t, orig_vol > 2.4 && orig_vol < 2.8, "bevelled cube volume sanity (got %.4f m^3)", orig_vol)

	m_guid := engine.Asset_GUID{0xF4, 0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80, 0x90, 0xA0, 0xB0, 0xC0, 0xD0, 0xE0, 0x01}
	engine.mesh_upsert_procedural(m_guid, bev_v, bev_i, keep_cpu_buffers = true, mark_sdf_dirty = false)
	defer engine.mesh_remove_procedural(m_guid, mark_sdf_dirty = false)

	src_h := engine.transform_new("D2_Sliceable_FMesh_Core", {})
	engine.transform_set_world_position(src_h, {0, 1.0, 0})
	_, mf_ptr := engine.transform_add_comp(src_h, .MeshFilter)
	(cast(^engine.MeshFilter)mf_ptr).mesh.guid = m_guid
	engine.inspector_set_active_selection(src_h)

	fm_h := cad_ed.convert_selected_mesh_to_instant_fmesh(make_dynamic_physics = true)
	testing.expect(t, fm_h != {}, "wrap bevelled cube to .fmesh must succeed")
	if fm_h == {} do return

	pieces := make([dynamic]engine.Transform_Handle, 0, 64)
	defer delete(pieces)
	append(&pieces, fm_h)

	// Helper: slice ALL current pieces with a WORLD-space plane (exact View Knife workflow from Images 2-6!)
	slice_all_world :: proc(pieces: ^[dynamic]engine.Transform_Handle, world_n: [3]f32, world_pt: [3]f32) {
		n_cur := len(pieces^)
		wn := linalg.normalize(world_n)
		for i in 0 ..< n_cur {
			ph := pieces^[i]
			if !engine.pool_valid(&engine.ctx_world().transforms, engine.Handle(ph)) do continue
			_, pv := engine.transform_get_comp(ph, cad_csg.CSGVolume)
			if pv == nil do continue
			tw := engine.transform_world(ph)
			m_t := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
			inv_m := linalg.inverse(m_t)
			l_pt := (inv_m * [4]f32{world_pt.x, world_pt.y, world_pt.z, 1.0}).xyz
			l_n  := linalg.normalize0((linalg.transpose(m_t) * [4]f32{wn.x, wn.y, wn.z, 0.0}).xyz)
			l_d  := linalg.dot(l_n, l_pt)
			sp := make([dynamic]engine.Transform_Handle, 0, 4, context.temp_allocator)
			_ = cad_csg.csg_volume_clip_by_plane(pv, l_n, l_d, .Split_Both, 0.0, out_spawned = &sp)
			for nh in sp do append(pieces, nh)
		}
	}

	// Exact sequence reproducing Images 2 -> 3 -> 4 -> 5 -> 6:
	// Cut 1: Diagonal slice across the bevelled cube (Image 2) -> 2 pieces
	slice_all_world(&pieces, {0.72, 0.69, 0.0}, {0.0, 1.0, 0.0})
	// Cut 2: Opposing diagonal slice creating angled flaps & wedges (Image 3) -> 4 pieces
	slice_all_world(&pieces, {-0.68, 0.73, 0.12}, {0.0, 1.05, 0.0})
	// Cut 3: Horizontal slice straight across the entire pile (Image 4 — where caps disappeared & left hollow paper shells!) -> 8 pieces
	slice_all_world(&pieces, {0.0, 1.0, 0.0}, {0.0, 0.92, 0.0})
	// Cut 4: Vertical top-to-down cut across the single-outer-face flaps (Images 5 -> 6 — where a whole piece vanished into Jimbo!)
	slice_all_world(&pieces, {0.95, 0.0, 0.31}, {0.15, 1.0, 0.0})
	// Cut 5: Cross-Z cut producing an interior core chunk & small outer wedges!
	slice_all_world(&pieces, {0.0, 0.0, 1.0}, {0.0, 1.0, 0.12})

	// Now force visual clipped mesh + cut cap generation (`_prune_empty_hull_lips_vol` + `_run_faker_standard_clip_and_caps`)
	// on EVERY piece (zero gap!) and audit EVERY piece for missing caps, hollow shells, pancaking, and vanished chunks!
	valid_pieces := 0
	vanished_empty := 0
	missing_cap_planes := 0
	bad_volume_pieces := 0
	total_visual_vol: f32 = 0.0

	for ph, idx in pieces {
		if !engine.pool_valid(&engine.ctx_world().transforms, engine.Handle(ph)) do continue
		_, pv := engine.transform_get_comp(ph, cad_csg.CSGVolume)
		if pv == nil do continue
		cad_csg.csg_volume_upload_gpu_now(pv)

		if .Faker_Clipped_Empty in pv.runtime_flags {
			vanished_empty += 1
			fmt.printfln("  [VANISHED PIECE #%d] faker_clipped_empty=true hulls=%d slices=%d",
				idx, len(pv.runtime_hulls), len(cad_csg.csg_faker_slice_planes(pv)))
			continue
		}

		av, ai, bv, bi := _oracle_read_faker_visual_meshes(pv, context.temp_allocator)
		valid_pieces += 1

		// Compute signed volume of closed visual mesh `clipped_a U cap_b`
		vol_a := _oracle_mesh_signed_volume(av, ai)
		vol_b := _oracle_mesh_signed_volume(bv, bi)
		vis_vol := vol_a + vol_b
		total_visual_vol += vis_vol

		// Compute expected solid volume of this piece (`original bevelled cube ∩ piece's cut planes`)
		// Since the bevelled cube is convex, its exact intersection with `pv.faker_slice_planes` is a convex polyhedron!
		exact_h := cad_csg.CSG_Convex{planes = make([dynamic]cad_csg.CSG_Plane, 0, 40, context.temp_allocator)}
		s2 :: f32(0.70710678)
		s3 :: f32(0.57735027)
		half_e :: f32(0.70)
		bev_d  :: f32(0.14)
		off := cad_csg.csg_faker_offset(pv)
		for n in ([6][3]f32{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}) {
			append(&exact_h.planes, cad_csg.CSG_Plane{normal = n, dist = half_e + linalg.dot(n, off)})
		}
		d_edge := (2.0 * half_e - bev_d) * s2
		for n in ([12][3]f32{
			{ s2,  s2, 0}, {-s2,  s2, 0}, { s2, -s2, 0}, {-s2, -s2, 0},
			{ s2, 0,  s2}, {-s2, 0,  s2}, { s2, 0, -s2}, {-s2, 0, -s2},
			{0,  s2,  s2}, {0, -s2,  s2}, {0,  s2, -s2}, {0, -s2, -s2},
		}) {
			append(&exact_h.planes, cad_csg.CSG_Plane{normal = n, dist = d_edge + linalg.dot(n, off)})
		}
		d_corner := (3.0 * half_e - 1.5 * bev_d) * s3
		for n in ([8][3]f32{
			{ s3,  s3,  s3}, {-s3,  s3,  s3}, { s3, -s3,  s3}, {-s3, -s3,  s3},
			{ s3,  s3, -s3}, {-s3,  s3, -s3}, { s3, -s3, -s3}, {-s3, -s3, -s3},
		}) {
			append(&exact_h.planes, cad_csg.CSG_Plane{normal = n, dist = d_corner + linalg.dot(n, off)})
		}
		for sp in cad_csg.csg_faker_slice_planes(pv) {
			append(&exact_h.planes, cad_csg.CSG_Plane{normal = {sp.x, sp.y, sp.z}, dist = sp.w, mat_slot = 1})
		}
		ok_ex := cad_csg.convex_rebuild_bounds_and_prune(&exact_h, prune_redundant = true)
		exp_vol := ok_ex ? _oracle_convex_volume(exact_h) : 0.0

		if exp_vol > 0.002 {
			rel_err := abs(vis_vol - exp_vol) / exp_vol
			if vis_vol <= 0.0 || rel_err > 0.12 {
				bad_volume_pieces += 1
				fmt.printfln("  [HOLLOW/PANCAKED PIECE #%d] vis_vol=%.5f (A=%.5f + B=%.5f) vs exact_vol=%.5f (err=%.1f%%) a_tris=%d b_tris=%d",
					idx, vis_vol, vol_a, vol_b, exp_vol, rel_err * 100.0, len(ai) / 3, len(bi) / 3)
			}

			// Verify EVERY active cut face of `exact_h` (`mat_slot == 1`) actually exists in visual cap `bv/bi`!
			ex_faces := make([dynamic]cad_csg.CSG_Face_Poly, 0, len(exact_h.planes), context.temp_allocator)
			cad_csg.convex_extract_faces(exact_h, &ex_faces, context.temp_allocator, 0)
			for ef in ex_faces {
				if ef.mat_slot == 0 || len(ef.verts) < 3 do continue
				ef_area := cad_csg.polygon_area(ef.verts[:])
				if ef_area < 0.005 do continue
				ef_d := linalg.dot(ef.normal, ef.verts[0])
				// Sum triangle area in `bv/bi` lying on this cut plane with outward normal matching `ef.normal`
				cap_area: f32 = 0.0
				b_nt := len(bi) / 3
				for ti in 0 ..< b_nt {
					p0 := bv[bi[ti * 3 + 0]].position
					p1 := bv[bi[ti * 3 + 1]].position
					p2 := bv[bi[ti * 3 + 2]].position
					if abs(linalg.dot(ef.normal, p0) - ef_d) > 6e-3 ||
					   abs(linalg.dot(ef.normal, p1) - ef_d) > 6e-3 ||
					   abs(linalg.dot(ef.normal, p2) - ef_d) > 6e-3 {
						continue
					}
					cr := linalg.cross(p1 - p0, p2 - p0)
					ta := 0.5 * linalg.length(cr)
					if ta > 1e-7 && linalg.dot(cr, ef.normal) > 0.0 {
						cap_area += ta
					}
				}
				if cap_area < ef_area * 0.85 || cap_area > ef_area * 1.12 {
					missing_cap_planes += 1
					fmt.printfln("  [MISSING/BAD CAP PIECE #%d] plane_n=(%.2f,%.2f,%.2f) d=%.3f | cap_area=%.5f vs exact_area=%.5f",
						idx, ef.normal.x, ef.normal.y, ef.normal.z, ef_d, cap_area, ef_area)
				}
			}
		}
		delete(exact_h.planes)
	}

	vol_ratio := total_visual_vol / max(orig_vol, f32(1e-5))
	fmt.printfln("[Oracle/FMesh MultiSlice Visual] pieces=%d vanished=%d missing_caps=%d bad_vol=%d total_vis_vol=%.4f / orig=%.4f (%.1f%%)",
		valid_pieces, vanished_empty, missing_cap_planes, bad_volume_pieces, total_visual_vol, orig_vol, vol_ratio * 100.0)

	testing.expectf(t, vanished_empty == 0, "NO sliced .fmesh piece may vanish into empty shadow realm (got %d vanished!)", vanished_empty)
	testing.expectf(t, valid_pieces >= 18, "5-cut bevelled cube must yield >= 18 solid pieces without deleting flaps/cores (got %d)", valid_pieces)
	testing.expectf(t, missing_cap_planes == 0, "EVERY cut plane on EVERY sliced .fmesh piece MUST have a watertight matching visual cap (got %d missing/corrupt caps!)", missing_cap_planes)
	testing.expectf(t, bad_volume_pieces == 0, "NO sliced .fmesh piece may be hollow or pancaked (got %d bad-volume pieces!)", bad_volume_pieces)
	testing.expectf(t, vol_ratio >= 0.94 && vol_ratio <= 1.04,
		"Total visual volume across all sliced pieces MUST conserve original bevelled cube volume (%.1f%% of %.4f m^3)!", vol_ratio * 100.0, orig_vol)
}

@(test)
test_redteam_fmesh_interior_core_and_concave_cap_oracle :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tc := common.test_ctx_begin()
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)
	defer cad_ed.release_cad_mode_memory_cache()
	defer physics3d.physics_shutdown()

	// Part A: Pure INTERIOR CORE chunk sliced out of the dead center of a 2m bevelled cube (0 outer triangles of `A`!)
	bev_v, bev_i := _oracle_make_bevelled_cube_mesh(1.0, 0.12, context.allocator)
	defer { delete(bev_v); delete(bev_i) }
	m_guid := engine.Asset_GUID{0xF4, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2A, 0x2B, 0x2C, 0x2D, 0x02}
	engine.mesh_upsert_procedural(m_guid, bev_v, bev_i, keep_cpu_buffers = true, mark_sdf_dirty = false)
	defer engine.mesh_remove_procedural(m_guid, mark_sdf_dirty = false)

	src_h := engine.transform_new("CoreTest_Cube", {})
	engine.transform_set_world_position(src_h, {0, 1.5, 0})
	_, mf_ptr := engine.transform_add_comp(src_h, .MeshFilter)
	(cast(^engine.MeshFilter)mf_ptr).mesh.guid = m_guid
	engine.inspector_set_active_selection(src_h)

	fm_h := cad_ed.convert_selected_mesh_to_instant_fmesh(make_dynamic_physics = true)
	testing.expect(t, fm_h != {}, "wrap 2m cube must succeed")
	if fm_h == {} do return

	_, pv := engine.transform_get_comp(fm_h, cad_csg.CSGVolume)
	testing.expect(t, pv != nil, "CSGVolume must exist")
	if pv == nil do return

	// Trim all 6 sides inward to [-0.35, +0.35]^3 -> pure interior solid cube (`0.7^3 = 0.343 m^3`), ZERO outer triangles of `A`!
	pv.flags += {.Faker_Prune_Empty_Lips}
	_ = cad_csg.csg_volume_clip_by_plane(pv, { 1, 0, 0},  0.35, .Keep_Back,  0.0)
	_ = cad_csg.csg_volume_clip_by_plane(pv, {-1, 0, 0},  0.35, .Keep_Back,  0.0)
	_ = cad_csg.csg_volume_clip_by_plane(pv, { 0, 1, 0},  0.35, .Keep_Back,  0.0)
	_ = cad_csg.csg_volume_clip_by_plane(pv, { 0,-1, 0},  0.35, .Keep_Back,  0.0)
	_ = cad_csg.csg_volume_clip_by_plane(pv, { 0, 0, 1},  0.35, .Keep_Back,  0.0)
	_ = cad_csg.csg_volume_clip_by_plane(pv, { 0, 0,-1},  0.35, .Keep_Back,  0.0)

	cad_csg.csg_volume_upload_gpu_now(pv)
	av, ai, bv, bi := _oracle_read_faker_visual_meshes(pv, context.temp_allocator)
	core_vol := _oracle_mesh_signed_volume(av, ai) + _oracle_mesh_signed_volume(bv, bi)
	fmt.printfln("[Oracle/FMesh InteriorCore] empty=%v a_tris=%d b_tris=%d vis_vol=%.4f (expected 0.3430)",
		.Faker_Clipped_Empty in pv.runtime_flags, len(ai) / 3, len(bi) / 3, core_vol)
	testing.expectf(t, .Faker_Clipped_Empty not_in pv.runtime_flags, "pure interior core piece MUST NOT vanish into Jimbo!")
	testing.expectf(t, len(bi) >= 36, "pure interior 6-cut core MUST emit all 6 cut faces (>= 12 tris, got %d tris)", len(bi) / 3)
	testing.expectf(t, abs(core_vol - 0.343) < 0.025, "pure interior core visual volume must match 0.343 m^3 (got %.4f m^3)", core_vol)

	// Part B: Concave L-bracket sliced horizontally -> cut cap MUST match the exact L-shaped cross section (NO bridging across empty notch!)
	lb_v, lb_i := _oracle_make_l_bracket_mesh(context.allocator)
	defer { delete(lb_v); delete(lb_i) }
	lb_guid := engine.Asset_GUID{0xF4, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A, 0x3B, 0x3C, 0x3D, 0x03}
	engine.mesh_upsert_procedural(lb_guid, lb_v, lb_i, keep_cpu_buffers = true, mark_sdf_dirty = false)
	defer engine.mesh_remove_procedural(lb_guid, mark_sdf_dirty = false)

	lb_src := engine.transform_new("ConcaveL_CapTest", {})
	engine.transform_set_world_position(lb_src, {4.0, 1.5, 0.0})
	_, lmf := engine.transform_add_comp(lb_src, .MeshFilter)
	(cast(^engine.MeshFilter)lmf).mesh.guid = lb_guid
	engine.inspector_set_active_selection(lb_src)

	lb_fm := cad_ed.convert_selected_mesh_to_instant_fmesh(make_dynamic_physics = true)
	testing.expect(t, lb_fm != {}, "wrap L-bracket must succeed")
	if lb_fm == {} do return
	_, lb_vol := engine.transform_get_comp(lb_fm, cad_csg.CSGVolume)
	if lb_vol == nil do return

	// Slice L-bracket in Z at z = 0 (cross-section is the exact concave L-shape in XY:
	// horizontal base 1.20*0.40=0.480 + vertical upright 0.44*0.60=0.264 => exact area = 0.7440 m^2, vs bounding box 1.2000 m^2!)
	lb_vol.flags += {.Faker_Prune_Empty_Lips}
	_ = cad_csg.csg_volume_clip_by_plane(lb_vol, {0, 0, 1}, 0.0, .Keep_Back, 0.0)
	cad_csg.csg_volume_upload_gpu_now(lb_vol)
	_, _, lb_bv, lb_bi := _oracle_read_faker_visual_meshes(lb_vol, context.temp_allocator)
	l_cap_area: f32 = 0.0
	for ti in 0 ..< len(lb_bi) / 3 {
		p0 := lb_bv[lb_bi[ti * 3 + 0]].position
		p1 := lb_bv[lb_bi[ti * 3 + 1]].position
		p2 := lb_bv[lb_bi[ti * 3 + 2]].position
		cr := linalg.cross(p1 - p0, p2 - p0)
		if cr.z > 0.0 do l_cap_area += 0.5 * linalg.length(cr)
	}
	fmt.printfln("[Oracle/FMesh ConcaveL Cap] b_tris=%d cap_area=%.4f m^2 (exact L=0.7440 m^2, bbox=1.2000 m^2)",
		len(lb_bi) / 3, l_cap_area)
	testing.expectf(t, abs(l_cap_area - 0.7440) < 0.025,
		"Concave L-bracket cut cap MUST match exact L cross-section 0.7440 m^2 (NOT missing and NOT bridging empty air at 1.20 m^2! got %.4f m^2)", l_cap_area)
}
