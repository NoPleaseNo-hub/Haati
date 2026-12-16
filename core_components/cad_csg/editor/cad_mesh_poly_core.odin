package cad_csg_editor

// Editable Poly Mesh storage, UV/normal helpers, GPU rebuild, CSG->Poly conversion, selection sync & coplanar weld/simplify.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import engine "haati:engine"
import gfx "haati:engine/gfx"
import cad_csg "haati:packages/cad_csg"

// ============================================================================
// EDITABLE POLYGON MESH MANAGEMENT & PROCEDURAL GPU SYNC
// ============================================================================

@(private = "package")
_clear_editable_mesh :: proc() {
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	for &f in _mesh_ed.faces {
		delete(f.verts)
		if f.uvs != nil do delete(f.uvs)
	}
	clear(&_mesh_ed.faces)
	clear(&_mesh_ed.verts)
	clear(&_mesh_ed.wire_edges)
	clear(&_mesh_ed.uv_seams)
	clear(&_mesh_ed.selected_verts)
	clear(&_mesh_ed.sel_faces)
	_mesh_ed.wire_last_vert = -1
	_mesh_ed.has_selected_edge = false
	_mesh_ed.selected_face = -1
	_mesh_ed.report_dirty = true
	_uv_clear_slider_snap()
}

@(private = "package")
_add_wire_edge :: proc(u, v: u32) {
	if u == v do return
	a := min(u, v)
	b := max(u, v)
	for e in _mesh_ed.wire_edges {
		if min(e[0], e[1]) == a && max(e[0], e[1]) == b do return
	}
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	append(&_mesh_ed.wire_edges, [2]u32{u, v})
}

@(private = "package")
_face_normal_and_center_of_indices :: proc(indices: []u32) -> (normal: [3]f32, center: [3]f32) {
	n := len(indices)
	if n < 3 do return {0, 1, 0}, {0, 0, 0}
	for idx in indices {
		if int(idx) < len(_mesh_ed.verts) {
			center += _mesh_ed.verts[idx]
		}
	}
	center /= f32(n)

	nx, ny, nz: f32
	for i in 0 ..< n {
		ia := indices[i]
		ib := indices[(i + 1) % n]
		if int(ia) >= len(_mesh_ed.verts) || int(ib) >= len(_mesh_ed.verts) do continue
		va := _mesh_ed.verts[ia]
		vb := _mesh_ed.verts[ib]
		nx += (va.y - vb.y) * (va.z + vb.z)
		ny += (va.z - vb.z) * (va.x + vb.x)
		nz += (va.x - vb.x) * (va.y + vb.y)
	}
	normal = linalg.normalize0([3]f32{nx, ny, nz})
	if linalg.length2(normal) < 1e-6 {
		normal = {0, 1, 0}
	}
	return
}

@(private = "package")
_ensure_face_uvs :: proc(f: ^Editable_Poly_Face) {
	if f == nil do return
	n := len(f.verts)
	if len(f.uvs) == n do return

	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	fn, _ := _face_normal_and_center(f^)
	u_ax, v_ax := cad_csg.plane_tangent_basis(fn)
	resize(&f.uvs, n)
	for vi, idx in f.verts {
		if int(vi) < len(_mesh_ed.verts) {
			p := _mesh_ed.verts[vi]
			f.uvs[idx] = [2]f32{linalg.dot(p, u_ax) * 0.5, linalg.dot(p, v_ax) * 0.5}
		}
	}
}

@(private = "package")
_add_poly_face :: proc(indices: []u32, col: [4]u8 = {196, 210, 230, 255}, uvs: [][2]f32 = nil) {
	if len(indices) < 3 do return
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	v_list := make([dynamic]u32, len(indices))
	copy(v_list[:], indices)
	uv_list := make([dynamic][2]f32, len(indices))
	if uvs != nil && len(uvs) == len(indices) {
		copy(uv_list[:], uvs)
	} else {
		fn, _ := _face_normal_and_center_of_indices(indices)
		u_ax, v_ax := cad_csg.plane_tangent_basis(fn)
		for vi, idx in indices {
			if int(vi) < len(_mesh_ed.verts) {
				p := _mesh_ed.verts[vi]
				uv_list[idx] = [2]f32{linalg.dot(p, u_ax) * 0.5, linalg.dot(p, v_ax) * 0.5}
			}
		}
	}
	append(&_mesh_ed.faces, Editable_Poly_Face{
		verts = v_list,
		uvs   = uv_list,
		color = col,
	})
}

@(private = "package")
_face_normal_and_center :: proc(f: Editable_Poly_Face) -> (normal: [3]f32, center: [3]f32) {
	return _face_normal_and_center_of_indices(f.verts[:])
}

@(private = "package")
_mesh_centroid :: proc() -> [3]f32 {
	if len(_mesh_ed.verts) == 0 do return {0, 0, 0}
	sum: [3]f32
	for v in _mesh_ed.verts do sum += v
	return sum / f32(len(_mesh_ed.verts))
}

// Uploads the current `Editable_Poly_Mesh` to `target_owner`'s `MeshFilter` via `engine.mesh_upsert_procedural`.
// `commit = true` (finished edit): records an Undo step and refreshes the `Mesh -> CSG` compliance report.
// `commit = false` (live gizmo drag frame): GPU upload only, so dragging stays fast on big meshes.
@(private = "package")
_rebuild_editable_mesh_gpu :: proc(commit := true) {
	_mesh_ed.report_dirty = true
	if commit {
		_uv_clear_slider_snap()
		_evaluate_mesh_csg_compliance()
		_history_commit()
	}

	w := engine.ctx_world()
	if w == nil || _mesh_ed.target_owner == {} || !engine.pool_valid(&w.transforms, engine.Handle(_mesh_ed.target_owner)) {
		return
	}

	_, mf := engine.transform_get_comp(_mesh_ed.target_owner, engine.MeshFilter)
	if mf == nil {
		_, ptr := engine.transform_add_comp(_mesh_ed.target_owner, .MeshFilter)
		mf = cast(^engine.MeshFilter)ptr
	}
	_, mr := engine.transform_get_comp(_mesh_ed.target_owner, engine.MeshRenderer)
	if mr == nil {
		_, ptr := engine.transform_add_comp(_mesh_ed.target_owner, .MeshRenderer)
		mr = cast(^engine.MeshRenderer)ptr
	}
	if mr != nil {
		mr.enabled = true
	}
	// If this entity also has a CSGVolume component from a previous Mesh->CSG conversion,
	// keep CSGVolume disabled while editing its MeshRenderer so chunks don't double-render!
	if _, csg_vol := engine.transform_get_comp(_mesh_ed.target_owner, cad_csg.CSGVolume); csg_vol != nil && csg_vol.enabled {
		cad_csg.csg_volume_free_runtime(csg_vol)
		csg_vol.enabled = false
	}

	if engine.asset_guid_is_empty(_mesh_ed.mesh_guid) {
		_mesh_ed.mesh_guid = cad_csg.make_procedural_guid(_mesh_ed.target_owner, 0x4D45_5348)
	}

	gpu_verts := make([dynamic]gfx.Vertex, 0, len(_mesh_ed.faces) * 4, context.temp_allocator)
	gpu_inds  := make([dynamic]u32, 0, len(_mesh_ed.faces) * 6, context.temp_allocator)

	col_u8 := [4]u8{
		u8(clamp(_mesh_ed.mesh_color.r * 255.0, 0, 255)),
		u8(clamp(_mesh_ed.mesh_color.g * 255.0, 0, 255)),
		u8(clamp(_mesh_ed.mesh_color.b * 255.0, 0, 255)),
		255,
	}

	for &f in _mesh_ed.faces {
		if len(f.verts) < 3 do continue
		_ensure_face_uvs(&f)
		fn, _ := _face_normal_and_center(f)
		base_v := u32(len(gpu_verts))
		for vi, corner_i in f.verts {
			if int(vi) >= len(_mesh_ed.verts) do continue
			pos := _mesh_ed.verts[vi]
			uv := f.uvs[corner_i] if corner_i < len(f.uvs) else [2]f32{0, 0}
			append(&gpu_verts, gfx.Vertex{
				position = pos,
				normal   = fn,
				uv       = uv,
				color    = col_u8,
			})
		}
		tri_n := u32(len(f.verts) - 2)
		for t in 0 ..< tri_n {
			append(&gpu_inds, base_v, base_v + t + 1, base_v + t + 2)
		}
	}

	if len(gpu_verts) >= 3 && len(gpu_inds) >= 3 {
		engine.mesh_upsert_procedural(_mesh_ed.mesh_guid, gpu_verts[:], gpu_inds[:], nil, keep_cpu_buffers = true)
		if mf != nil {
			mf.mesh = engine.PPtr{guid = _mesh_ed.mesh_guid, local_id = 0}
		}
	}
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
}

// Creates or selects an Editable CAD Mesh GameObject with the chosen Unreal Modeling Mode / AutoCAD primitive:
// `0` = Box, `1` = Cylinder, `2` = Wedge Ramp, `3` = Pyramid/Cone, `4` = Non-Compliant Test Mesh,
// `5` = UV Sphere, `6` = Torus, `7` = Linear Stairs, `8` = AutoCAD 3D Car Wireframe & Chassis Blockout!
spawn_editable_cad_mesh :: proc(preset: int) {
	_ensure_mesh_ed_init()
	scene := engine.sm_ensure_active_scene()
	w := engine.ctx_world()
	if scene == nil || w == nil do return

	root_h := engine.Transform_Handle(scene.root.handle)
	preset_names := [9]string{
		"CAD_Mesh_Box",
		"CAD_Mesh_Cylinder",
		"CAD_Mesh_Wedge",
		"CAD_Mesh_Cone",
		"CAD_Mesh_NonCompliant_Test",
		"CAD_Mesh_Sphere",
		"CAD_Mesh_Torus",
		"CAD_Mesh_Stairs",
		"CAD_Car_Wireframe_Chassis",
	}
	name := preset_names[clamp(preset, 0, 8)]

	new_h := engine.transform_new(name, root_h)
	engine.transform_ensure_unique_name(new_h)
	if t := engine.pool_get(&w.transforms, engine.Handle(new_h)); t != nil {
		t.position = {0, 1.0, 0}
	}
	_, _ = engine.transform_add_comp(new_h, .MeshFilter)
	_, _ = engine.transform_add_comp(new_h, .MeshRenderer)

	_mesh_ed.target_owner = new_h
	_mesh_ed.mesh_guid = cad_csg.make_procedural_guid(new_h, 0x4D45_5348)
	_clear_editable_mesh()

	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	hx := max(_mesh_ed.shape_dims.x * 0.5, 0.25)
	hy := max(_mesh_ed.shape_dims.y * 0.5, 0.25)
	hz := max(_mesh_ed.shape_dims.z * 0.5, 0.25)
	sub_n := clamp(_mesh_ed.shape_subdivs, 6, 24)

	switch preset {
	case 0: // Box
		append(&_mesh_ed.verts,
			[3]f32{-hx, -hy, -hz}, // 0
			[3]f32{ hx, -hy, -hz}, // 1
			[3]f32{ hx,  hy, -hz}, // 2
			[3]f32{-hx,  hy, -hz}, // 3
			[3]f32{-hx, -hy,  hz}, // 4
			[3]f32{ hx, -hy,  hz}, // 5
			[3]f32{ hx,  hy,  hz}, // 6
			[3]f32{-hx,  hy,  hz}, // 7
		)
		_add_poly_face({3, 7, 6, 2}) // Top (+Y)
		_add_poly_face({0, 1, 5, 4}) // Bottom (-Y)
		_add_poly_face({4, 5, 6, 7}) // Front (+Z)
		_add_poly_face({0, 3, 2, 1}) // Back (-Z)
		_add_poly_face({1, 2, 6, 5}) // Right (+X)
		_add_poly_face({0, 4, 7, 3}) // Left (-X)
		mesh_op_recalculate_outward_normals(commit = false)
		_mesh_ed.selected_face = 2 // Select Front (+Z) face by default for immediate Extrude / Tunnel

	case 1: // Parametric Cylinder
		n := sub_n
		r := max(hx, hz)
		for i in 0 ..< n {
			ang := f32(i) * (2.0 * math.PI / f32(n))
			append(&_mesh_ed.verts, [3]f32{math.cos(ang) * r, -hy, math.sin(ang) * r})
		}
		for i in 0 ..< n {
			ang := f32(i) * (2.0 * math.PI / f32(n))
			append(&_mesh_ed.verts, [3]f32{math.cos(ang) * r, hy, math.sin(ang) * r})
		}
		top_cap := make([dynamic]u32, n, context.temp_allocator)
		bot_cap := make([dynamic]u32, n, context.temp_allocator)
		for i in 0 ..< n {
			top_cap[i] = u32(n + (n - 1 - i))
			bot_cap[i] = u32(i)
			next := (i + 1) % n
			_add_poly_face({u32(i), u32(n + i), u32(n + next), u32(next)})
		}
		_add_poly_face(top_cap[:])
		_add_poly_face(bot_cap[:])
		mesh_op_recalculate_outward_normals(commit = false)
		_mesh_ed.selected_face = n

	case 2: // Wedge / Ramp
		append(&_mesh_ed.verts,
			[3]f32{-hx, -hy, -hz}, // 0
			[3]f32{ hx, -hy, -hz}, // 1
			[3]f32{ hx, -hy,  hz}, // 2
			[3]f32{-hx, -hy,  hz}, // 3
			[3]f32{-hx,  hy, -hz}, // 4
			[3]f32{ hx,  hy, -hz}, // 5
		)
		_add_poly_face({0, 3, 2, 1}) // Bottom (-Y)
		_add_poly_face({0, 1, 5, 4}) // Back (-Z)
		_add_poly_face({3, 4, 5, 2}) // Sloped Ramp
		_add_poly_face({0, 4, 3})    // Left Triangle (-X)
		_add_poly_face({1, 2, 5})    // Right Triangle (+X)
		mesh_op_recalculate_outward_normals(commit = false)
		_mesh_ed.selected_face = 2

	case 3: // Pyramid / Cone
		n := clamp(sub_n, 4, 16)
		r := max(hx, hz)
		base_ring := make([dynamic]u32, n, context.temp_allocator)
		for i in 0 ..< n {
			ang := f32(i) * (2.0 * math.PI / f32(n))
			base_ring[i] = u32(len(_mesh_ed.verts))
			append(&_mesh_ed.verts, [3]f32{math.cos(ang) * r, -hy, math.sin(ang) * r})
		}
		apex := u32(len(_mesh_ed.verts))
		append(&_mesh_ed.verts, [3]f32{0, hy, 0})
		_add_poly_face(base_ring[:])
		for i in 0 ..< n {
			next := (i + 1) % n
			_add_poly_face({base_ring[next], base_ring[i], apex})
		}
		mesh_op_recalculate_outward_normals(commit = false)
		_mesh_ed.selected_face = 1

	case 4: // Non-Compliant Mesh (Missing Top Face = Open Hole + Pushed-In Concave Vertex!)
		append(&_mesh_ed.verts,
			[3]f32{-hx, -hy, -hz}, // 0
			[3]f32{ hx, -hy, -hz}, // 1
			[3]f32{ hx,  hy, -hz}, // 2
			[3]f32{-hx,  hy, -hz}, // 3
			[3]f32{-hx, -hy,  hz}, // 4
			[3]f32{ hx, -hy,  hz}, // 5
			[3]f32{ hx,  hy,  hz}, // 6
			[3]f32{-hx,  hy,  hz}, // 7
			[3]f32{ 0.0, 0.0, 0.25}, // 8: Interior concave spike vertex!
		)
		_add_poly_face({0, 4, 5, 1}) // Bottom (-Y)
		_add_poly_face({0, 1, 2, 3}) // Back (-Z)
		_add_poly_face({1, 5, 6, 2}) // Right (+X)
		_add_poly_face({0, 3, 7, 4}) // Left (-X)
		_add_poly_face({4, 7, 8})
		_add_poly_face({7, 6, 8})
		_add_poly_face({6, 5, 8})
		_add_poly_face({5, 4, 8})
		_mesh_ed.selected_face = 0

	case 5: // UV Sphere
		rings := 6
		segs  := clamp(sub_n, 8, 16)
		r     := max(hx, hy)
		bot_v := u32(len(_mesh_ed.verts))
		append(&_mesh_ed.verts, [3]f32{0, -r, 0})
		for ri in 1 ..< rings {
			phi := -math.PI * 0.5 + f32(ri) * (math.PI / f32(rings))
			y   := math.sin(phi) * r
			rc  := math.cos(phi) * r
			for si in 0 ..< segs {
				theta := f32(si) * (2.0 * math.PI / f32(segs))
				append(&_mesh_ed.verts, [3]f32{math.cos(theta) * rc, y, math.sin(theta) * rc})
			}
		}
		top_v := u32(len(_mesh_ed.verts))
		append(&_mesh_ed.verts, [3]f32{0, r, 0})
		for si in 0 ..< segs {
			next := (si + 1) % segs
			_add_poly_face({bot_v, u32(1 + next), u32(1 + si)})
		}
		for ri in 0 ..< rings - 2 {
			r0 := u32(1 + ri * segs)
			r1 := u32(1 + (ri + 1) * segs)
			for si in 0 ..< segs {
				next := u32((si + 1) % segs)
				s0 := u32(si)
				_add_poly_face({r0 + s0, r0 + next, r1 + next, r1 + s0})
			}
		}
		last_r := u32(1 + (rings - 2) * segs)
		for si in 0 ..< segs {
			next := u32((si + 1) % segs)
			_add_poly_face({last_r + u32(si), last_r + next, top_v})
		}
		mesh_op_recalculate_outward_normals(commit = false)
		_mesh_ed.selected_face = 0

	case 6: // Torus Ring (Analytical outward normals pointing away from minor tube centerline)
		maj_n := clamp(sub_n, 8, 16)
		min_n := 6
		R     := max(hx, 1.1)
		r_tub := max(hy * 0.35, 0.32)
		for i in 0 ..< maj_n {
			u_ang := f32(i) * (2.0 * math.PI / f32(maj_n))
			cu, su := math.cos(u_ang), math.sin(u_ang)
			for j in 0 ..< min_n {
				v_ang := f32(j) * (2.0 * math.PI / f32(min_n))
				cv, sv := math.cos(v_ang), math.sin(v_ang)
				rad := R + r_tub * cv
				append(&_mesh_ed.verts, [3]f32{cu * rad, r_tub * sv, su * rad})
			}
		}
		for i in 0 ..< maj_n {
			ni := (i + 1) % maj_n
			for j in 0 ..< min_n {
				nj := (j + 1) % min_n
				v00 := u32(i * min_n + j)
				v10 := u32(ni * min_n + j)
				v11 := u32(ni * min_n + nj)
				v01 := u32(i * min_n + nj)
				// Outward CCW winding around tube surface `(v01 -> v11 -> v10 -> v00)`
				_add_poly_face({v01, v11, v10, v00})
			}
		}
		mesh_op_recalculate_outward_normals(commit = false)
		_mesh_ed.selected_face = 0

	case 7: // Linear Stairs (Unreal Modeling Mode `LinStair`)
		steps := 5
		w_x   := hx
		tot_y := hy * 2.0
		tot_z := hz * 2.0
		step_h := tot_y / f32(steps)
		step_d := tot_z / f32(steps)
		for s_i in 0 ..< steps {
			z0 := -hz + f32(s_i) * step_d
			z1 := z0 + step_d
			y_top := -hy + f32(s_i + 1) * step_h
			y_bot := -hy
			b := u32(len(_mesh_ed.verts))
			append(&_mesh_ed.verts,
				[3]f32{-w_x, y_bot, z0}, [3]f32{ w_x, y_bot, z0},
				[3]f32{ w_x, y_top, z0}, [3]f32{-w_x, y_top, z0},
				[3]f32{-w_x, y_bot, z1}, [3]f32{ w_x, y_bot, z1},
				[3]f32{ w_x, y_top, z1}, [3]f32{-w_x, y_top, z1},
			)
			_add_poly_face({b + 3, b + 2, b + 6, b + 7}) // Tread (+Y)
			_add_poly_face({b + 0, b + 1, b + 2, b + 3}) // Riser (-Z)
			_add_poly_face({b + 4, b + 7, b + 6, b + 5}) // Back (+Z)
			_add_poly_face({b + 0, b + 4, b + 5, b + 1}) // Base (-Y)
			_add_poly_face({b + 1, b + 5, b + 6, b + 2}) // Right (+X)
			_add_poly_face({b + 0, b + 3, b + 7, b + 4}) // Left (-X)
		}
		mesh_op_weld_vertices(0.01, commit = false)
		mesh_op_recalculate_outward_normals(commit = false)
		_mesh_ed.selected_face = 0

	case 8: // AutoCAD 3D Car / Coupe Wireframe Cage & Polygon Chassis!
		// Side profile loop (8 vertices in YZ plane, extruded symmetrically to -X and +X with greenhouse cabin taper):
		// 0: Front lower chin, 1: Front bumper nose, 2: Hood/Windshield base, 3: Roof front header,
		// 4: Roof rear header, 5: Rear deck/trunk base, 6: Rear tail panel, 7: Rear lower diffuser
		profile_yz := [8][2]f32{
			{-0.45, -2.15}, // 0: Front chin
			{ 0.12, -2.20}, // 1: Front nose
			{ 0.28, -0.85}, // 2: Windshield base
			{ 0.88, -0.25}, // 3: Front roof
			{ 0.86,  0.85}, // 4: Rear roof
			{ 0.34,  1.45}, // 5: Trunk base
			{ 0.25,  2.15}, // 6: Rear tail
			{-0.45,  2.05}, // 7: Rear underbody
		}
		for side in 0 ..< 2 {
			sgn_x: f32 = -1.0 if side == 0 else 1.0
			for p, pi in profile_yz {
				// Cabin roof (indices 3, 4) tapers slightly inward like a real car greenhouse!
				half_w: f32 = 0.96 if (pi != 3 && pi != 4) else 0.78
				append(&_mesh_ed.verts, [3]f32{sgn_x * half_w, p[0], p[1]})
			}
		}
		// Record explicit AutoCAD 3D Wireframe Cage edges AND polygon body faces!
		for i in 0 ..< 8 {
			next := (i + 1) % 8
			l0, l1 := u32(i), u32(next)
			r0, r1 := u32(8 + i), u32(8 + next)
			_add_wire_edge(l0, l1)
			_add_wire_edge(r0, r1)
			_add_wire_edge(l0, r0)
			// Centerline quad strip (bumper, hood, windshield, roof, rear window, trunk, rear valence, floor)
			_add_poly_face({l0, r0, r1, l1})
		}
		// Left (-X) and Right (+X) body side panels (split into Front Fender, Cabin Door/Window, Rear Quarter)
		_add_poly_face({0, 1, 2, 7})
		_add_poly_face({7, 2, 5, 6})
		_add_poly_face({2, 3, 4, 5})
		_add_poly_face({8 + 0, 8 + 7, 8 + 2, 8 + 1})
		_add_poly_face({8 + 7, 8 + 6, 8 + 5, 8 + 2})
		_add_poly_face({8 + 2, 8 + 5, 8 + 4, 8 + 3})
		mesh_op_recalculate_outward_normals(commit = false)
		_mesh_ed.selected_face = 2 // Select Windshield / Cabin face by default
	}

	_rebuild_editable_mesh_gpu(commit = false)
	_history_reset()
	engine.inspector_request_select(new_h)
}

// Raycast all scene `MeshFilter` entities (and the active `_mesh_ed` Editable Poly Mesh) so the
// Extrude (`3`) tool can directly hover, extrude (+Out), and intrude (-In) any polygon mesh face!
@(private = "package")
_raycast_scene_poly_mesh_for_extrude :: proc(ray: engine.Ray) -> (hit_tH: engine.Transform_Handle, hit_face_idx: int, hit_t: f32, hit_pos: [3]f32, hit_norm: [3]f32, ok: bool) {
	_ensure_mesh_ed_init()
	w := engine.ctx_world()
	if w == nil do return {}, -1, 0, {}, {}, false

	// Ensure active selection (if it has a MeshFilter and not a CSGVolume) is synced into `_mesh_ed`
	sel := engine.inspector_active_selection()
	if sel != {} && engine.pool_valid(&w.transforms, engine.Handle(sel)) {
		if _, has_csg := engine.transform_get_comp(sel, cad_csg.CSGVolume); has_csg == nil {
			if _, mf := engine.transform_get_comp(sel, engine.MeshFilter); mf != nil {
				_sync_mesh_editor_with_selection()
			}
		}
	}

	// If `_mesh_ed.target_owner` is valid AND does NOT have an active `CSGVolume` (and has an enabled `MeshRenderer`),
	// test its exact `Editable_Poly_Face` polygons first!
	if _mesh_ed.target_owner != {} && engine.pool_valid(&w.transforms, engine.Handle(_mesh_ed.target_owner)) && len(_mesh_ed.faces) > 0 {
		if _, csg_v := engine.transform_get_comp(_mesh_ed.target_owner, cad_csg.CSGVolume); csg_v != nil && csg_v.enabled {
			return {}, -1, 0, {}, {}, false
		}
		if _, mr := engine.transform_get_comp(_mesh_ed.target_owner, engine.MeshRenderer); mr == nil || !mr.enabled {
			return {}, -1, 0, {}, {}, false
		}
		model, inv_m := _mesh_model()
		best_t := max(f32)
		best_fi := -1
		for poly_f, fi in _mesh_ed.faces {
			m := len(poly_f.verts)
			if m < 3 do continue
			v0 := _xf_point(model, _mesh_ed.verts[poly_f.verts[0]])
			for ti in 1 ..< m - 1 {
				v1 := _xf_point(model, _mesh_ed.verts[poly_f.verts[ti]])
				v2 := _xf_point(model, _mesh_ed.verts[poly_f.verts[ti + 1]])
				if tt, th := engine.ray_hit_triangle(ray, v0, v1, v2); th && tt > 0.01 && tt < best_t {
					best_t = tt
					best_fi = fi
				}
			}
		}
		if best_fi >= 0 {
			fn_loc, _ := _face_normal_and_center(_mesh_ed.faces[best_fi])
			fn_w := linalg.normalize0((linalg.transpose(inv_m) * [4]f32{fn_loc.x, fn_loc.y, fn_loc.z, 0.0}).xyz)
			if linalg.length2(fn_w) < 1e-4 do fn_w = fn_loc
			return _mesh_ed.target_owner, best_fi, best_t, ray.origin + ray.direction * best_t, fn_w, true
		}
	}
	return {}, -1, 0, {}, {}, false
}

// Returns true if `ring` covers >= 88% of the mesh's 2D cross-section perpendicular to `axis_n`
// (meaning `ring` is a full outer wall face rather than an already-inset inner face).
@(private = "package")
_face_ring_covers_full_cross_section :: proc(ring: [][3]f32, axis_n: [3]f32) -> bool {
	if len(ring) < 3 || len(_mesh_ed.verts) < 4 do return false
	u_ax, v_ax := cad_csg.plane_tangent_basis(linalg.normalize0(axis_n))
	m_umin, m_umax := f32(1e9), f32(-1e9)
	m_vmin, m_vmax := f32(1e9), f32(-1e9)
	for v in _mesh_ed.verts {
		u := linalg.dot(v, u_ax)
		vv := linalg.dot(v, v_ax)
		m_umin = min(m_umin, u); m_umax = max(m_umax, u)
		m_vmin = min(m_vmin, vv); m_vmax = max(m_vmax, vv)
	}
	r_umin, r_umax := f32(1e9), f32(-1e9)
	r_vmin, r_vmax := f32(1e9), f32(-1e9)
	for v in ring {
		u := linalg.dot(v, u_ax)
		vv := linalg.dot(v, v_ax)
		r_umin = min(r_umin, u); r_umax = max(r_umax, u)
		r_vmin = min(r_vmin, vv); r_vmax = max(r_vmax, vv)
	}
	m_uspan := max(m_umax - m_umin, 1e-4)
	m_vspan := max(m_vmax - m_vmin, 1e-4)
	return (r_umax - r_umin) >= m_uspan * 0.88 && (r_vmax - r_vmin) >= m_vspan * 0.88
}

// Starts a live interactive 3D mouse-drag Extrude/Intrude on polygon face `face_idx` of `poly_tH`:
// - Captures `_mesh_ed.pre_extrude_snap` once BEFORE adding vertices/faces so live drag frames never spam Undo
//   and inward pocket/tunnel drags can cleanly restore the pre-drag mesh before boolean subtraction!
// - Creates a new topological face ring (inset by `inset_override` or `_ed.extrude_inset_margin` if > 0.01)
// - Stitches quad side walls around the ring
// - Records `_ed.push_poly_ring_verts` & `_ed.push_poly_base_pos` so dragging the mouse pulls the face
//   outward (Extrude) or pushes it inward (Intrude / Carve Tunnel) along `ax_dir`!
@(private = "package")
_begin_poly_face_interactive_extrude :: proc(
	poly_tH:        engine.Transform_Handle,
	face_idx:       int,
	hit_p:          [3]f32,
	face_n:         [3]f32,
	ax_dir:         [3]f32,
	ray:            engine.Ray,
	inset_override: f32 = -1.0,
) {
	if face_idx < 0 || face_idx >= len(_mesh_ed.faces) do return
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	orig_f := _mesh_ed.faces[face_idx]
	m := len(orig_f.verts)
	if m < 3 do return

	// Save pristine pre-extrude snapshot BEFORE modifying `_mesh_ed.verts` or `_mesh_ed.faces`!
	if _mesh_ed.has_pre_extrude_snap {
		_snapshot_free(&_mesh_ed.pre_extrude_snap)
	}
	_mesh_ed.pre_extrude_snap     = _snapshot_take()
	_mesh_ed.has_pre_extrude_snap = true

	fn_local, center := _face_normal_and_center(orig_f)
	_mesh_ed.extrude_orig_norm_loc = fn_local
	clear(&_mesh_ed.extrude_orig_ring_loc)
	for vi in orig_f.verts {
		append(&_mesh_ed.extrude_orig_ring_loc, _mesh_ed.verts[vi])
	}

	raw_inset := inset_override if inset_override >= 0.0 else _ed.extrude_inset_margin
	inset_t := clamp(raw_inset, 0.0, 0.75)

	old_ring := make([]u32, m, context.temp_allocator)
	copy(old_ring, orig_f.verts[:])
	start_ring := make([]u32, m, context.temp_allocator)
	new_ring   := make([]u32, m, context.temp_allocator)

	clear(&_ed.push_poly_ring_verts)
	clear(&_ed.push_poly_base_pos)

	// If `inset_t > 0.01`, first create a flat inset border ring on the original face plane
	// so the surrounding wall stays flat and the extruded/intruded walls go straight at 90 degrees!
	if inset_t > 0.01 {
		for i in 0 ..< m {
			old_v := _mesh_ed.verts[old_ring[i]]
			base_v := linalg.lerp(old_v, center, inset_t)
			ins_idx := u32(len(_mesh_ed.verts))
			append(&_mesh_ed.verts, base_v)
			start_ring[i] = ins_idx
		}
		for i in 0 ..< m {
			next := (i + 1) % m
			_add_poly_face({old_ring[i], old_ring[next], start_ring[next], start_ring[i]}, orig_f.color)
		}
	} else {
		copy(start_ring, old_ring)
	}

	for i in 0 ..< m {
		base_v := _mesh_ed.verts[start_ring[i]]
		new_idx := u32(len(_mesh_ed.verts))
		append(&_mesh_ed.verts, base_v)
		new_ring[i] = new_idx
		append(&_ed.push_poly_ring_verts, new_idx)
		append(&_ed.push_poly_base_pos, base_v)
	}

	// Update cap face to `new_ring` and stitch quad side walls connecting `start_ring` -> `new_ring`
	for i in 0 ..< m {
		_mesh_ed.faces[face_idx].verts[i] = new_ring[i]
	}
	for i in 0 ..< m {
		next := (i + 1) % m
		_add_poly_face({start_ring[i], start_ring[next], new_ring[next], new_ring[i]}, orig_f.color)
	}
	// Upload preview to GPU without committing an intermediate Undo step!
	_rebuild_editable_mesh_gpu(commit = false)

	_mesh_ed.selected_face   = face_idx
	_ed.push_active          = true
	_ed.push_is_poly_mesh    = true
	_ed.push_poly_face_idx   = face_idx
	_ed.push_world_origin    = hit_p
	_ed.push_world_normal    = linalg.normalize0(face_n)
	_ed.push_drag_axis_world = ax_dir
	_ed.push_start_s         = _ray_closest_dist_along_axis(ray, _ed.push_world_origin, _ed.push_drag_axis_world)
	_ed.push_current_delta   = 0
	_ed.num_len              = 0
	engine.inspector_request_select(poly_tH)
}

// Cancels an in-progress interactive Face Extrude/Intrude drag and restores `_mesh_ed.pre_extrude_snap`.
@(private = "package")
_cancel_poly_face_interactive_extrude :: proc() {
	if _mesh_ed.has_pre_extrude_snap {
		_snapshot_restore(_mesh_ed.pre_extrude_snap, false)
		_snapshot_free(&_mesh_ed.pre_extrude_snap)
		_mesh_ed.has_pre_extrude_snap = false
		_rebuild_editable_mesh_gpu(commit = false)
		_evaluate_mesh_csg_compliance()
	}
	_ed.push_active = false
	_mesh_ed.face_extrude_dragging = false
}

// Called when an interactive polygon-mesh Face Extrude/Intrude finishes (`!lmb_down` or Enter):
// - If `abs(delta) < 0.015`: restores `_mesh_ed.pre_extrude_snap` so clicking a face without dragging never leaves duplicate vertices!
// - If `delta < -0.015` (pushed inward): restores `_mesh_ed.pre_extrude_snap` and performs an exact 3D Boolean Prism Subtraction
//   (auto-insetting if the face covered the full outer wall cross-section, and punching a clean open through-tunnel if it reaches the opposite side!).
// - If `delta >= 0.015` (pulled outward): commits a single Undo step!
@(private = "package")
_finish_poly_face_interactive_extrude :: proc(delta: f32) {
	defer {
		if _mesh_ed.has_pre_extrude_snap {
			_snapshot_free(&_mesh_ed.pre_extrude_snap)
			_mesh_ed.has_pre_extrude_snap = false
		}
	}

	if abs(delta) < 0.015 || len(_ed.push_poly_base_pos) < 3 {
		if _mesh_ed.has_pre_extrude_snap {
			sel_fi := _ed.push_poly_face_idx
			_snapshot_restore(_mesh_ed.pre_extrude_snap, false)
			if sel_fi >= 0 && sel_fi < len(_mesh_ed.faces) {
				_mesh_ed.selected_face = sel_fi
			}
			_rebuild_editable_mesh_gpu(commit = false)
		}
		return
	}

	if delta < -0.015 && _mesh_ed.has_pre_extrude_snap {
		// Copy base ring before restoring snapshot
		ring_pts := make([][3]f32, len(_ed.push_poly_base_pos), context.temp_allocator)
		copy(ring_pts, _ed.push_poly_base_pos[:])

		_, inv := _mesh_model()
		n_dir := linalg.normalize0(_mesh_ed.extrude_orig_norm_loc)
		if linalg.length2(n_dir) < 0.5 do n_dir = linalg.normalize0(_xf_vec(inv, _ed.push_world_normal))
		local_move := _xf_vec(inv, _ed.push_drag_axis_world * delta)
		local_delta := linalg.length(local_move) * (f32(1.0) if delta >= 0 else f32(-1.0))
		drag_axis_loc := linalg.normalize0(_xf_vec(inv, _ed.push_drag_axis_world))
		if linalg.length2(drag_axis_loc) < 0.5 do drag_axis_loc = n_dir

		// Restore the pristine pre-extrude mesh before boolean carving!
		_snapshot_restore(_mesh_ed.pre_extrude_snap, false)

		// If `ring_pts` covers the full outer cross-section of the mesh (because `extrude_inset_margin` was 0 on a full wall face),
		// automatically inset `ring_pts` by `clamp(_mesh_ed.inset_amount, 0.20, 0.45)` so it carves a hollow tunnel or pocket with walls!
		if _face_ring_covers_full_cross_section(ring_pts, n_dir) {
			rc: [3]f32
			for p in ring_pts do rc += p
			rc /= f32(len(ring_pts))
			auto_ins := clamp(_mesh_ed.inset_amount, 0.20, 0.45)
			for &p in ring_pts {
				p = linalg.lerp(p, rc, auto_ins)
			}
		}

		base_c: [3]f32
		for p in ring_pts do base_c += p
		base_c /= f32(len(ring_pts))
		pushed_d := linalg.dot(n_dir, base_c + drag_axis_loc * local_delta)

		min_mesh_d := max(f32)
		max_mesh_d := -max(f32)
		for v in _mesh_ed.verts {
			d := linalg.dot(n_dir, v)
			min_mesh_d = min(min_mesh_d, d)
			max_mesh_d = max(max_mesh_d, d)
		}

		is_through_tunnel := (pushed_d <= min_mesh_d + 0.18)
		carve_delta := local_delta
		if is_through_tunnel {
			// Ensure tunnel cutter extends all the way through the mesh thickness!
			mesh_thick := max(max_mesh_d - min_mesh_d, abs(local_delta))
			carve_delta = -max(abs(local_delta), mesh_thick + 0.25)
		}
		_carve_poly_prism_tunnel(ring_pts, n_dir, drag_axis_loc, carve_delta, extend_exit = is_through_tunnel)
		return
	}

	// Outward extrusion (`delta >= 0.015`): commit a single Undo step!
	_rebuild_editable_mesh_gpu(commit = true)
}

// Converts the currently active `CSGVolume` in place into an `Editable_Poly_Mesh` and switches to `Mesh_Editor` mode!
convert_active_csg_to_editable_mesh :: proc() -> engine.Transform_Handle {
	_ensure_mesh_ed_init()
	vol, owner := _resolve_active_volume(create_if_missing = false)
	if vol == nil || owner == {} do return {}
	if (.Compiled not_in vol.runtime_flags) {
		cad_csg.csg_volume_rebuild(vol)
	}
	has_carved_vox := false
	for _, ch in vol.chunks {
		if ch != nil && ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts && len(ch.verts) >= 3 && len(ch.indices) >= 3 {
			has_carved_vox = true
			break
		}
	}
	if has_carved_vox {
		_mesh_ed.load_error = ""
		_mesh_ed.target_owner = owner
		_mesh_ed.mesh_guid = cad_csg.make_procedural_guid(owner, 0x4D45_5348)
		_clear_editable_mesh()
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		defer context.allocator = prev_a
		Weld_Key :: [3]i32
		weld := make(map[Weld_Key]u32, 1024, context.temp_allocator)
		for _, ch in vol.chunks {
			if ch == nil || len(ch.verts) < 3 || len(ch.indices) < 3 do continue
			remap := make([]u32, len(ch.verts), context.temp_allocator)
			for v, vi in ch.verts {
				k := Weld_Key{i32(math.round(v.position.x * 1000)), i32(math.round(v.position.y * 1000)), i32(math.round(v.position.z * 1000))}
				if ex, ok := weld[k]; ok {
					remap[vi] = ex
				} else {
					idx := u32(len(_mesh_ed.verts))
					append(&_mesh_ed.verts, v.position)
					weld[k] = idx
					remap[vi] = idx
				}
			}
			tcnt := len(ch.indices) / 3
			for ti in 0 ..< tcnt {
				i0 := remap[ch.indices[ti * 3 + 0]]
				i1 := remap[ch.indices[ti * 3 + 1]]
				i2 := remap[ch.indices[ti * 3 + 2]]
				if i0 == i1 || i1 == i2 || i2 == i0 do continue
				fv := make([dynamic]u32, 3)
				fv[0], fv[1], fv[2] = i0, i1, i2
				append(&_mesh_ed.faces, Editable_Poly_Face{verts = fv, color = {205, 210, 220, 255}})
			}
		}
		if len(_mesh_ed.faces) > 0 {
			_rebuild_editable_mesh_gpu(commit = false)
			_history_reset()
			_mesh_ed.workspace_tab = .Mesh_Editor
			_ed.tool_active = false
			engine.inspector_set_active_selection(owner)
			engine.inspector_request_select(owner)
			return owner
		}
	}

	unified_hulls := make([dynamic]cad_csg.CSG_Convex, 0, 32, context.temp_allocator)
	for _, ch in vol.chunks {
		if ch == nil do continue
		if ch.voxel_grid64 != nil && len(ch.voxel_grid64.base_shell_hulls) > 0 {
			for h in ch.voxel_grid64.base_shell_hulls {
				if len(h.planes) >= 4 do append(&unified_hulls, cad_csg.convex_clone(h, context.temp_allocator))
			}
			for h in ch.indestructible_hulls {
				if len(h.planes) >= 4 do append(&unified_hulls, cad_csg.convex_clone(h, context.temp_allocator))
			}
		} else {
			for h in ch.destructible_hulls {
				if len(h.planes) >= 4 do append(&unified_hulls, cad_csg.convex_clone(h, context.temp_allocator))
			}
			for h in ch.indestructible_hulls {
				if len(h.planes) >= 4 do append(&unified_hulls, cad_csg.convex_clone(h, context.temp_allocator))
			}
		}
	}
	if len(unified_hulls) == 0 && len(vol.runtime_hulls) > 0 {
		for h in vol.runtime_hulls {
			if len(h.planes) >= 4 do append(&unified_hulls, cad_csg.convex_clone(h, context.temp_allocator))
		}
	}
	if len(unified_hulls) == 0 do return {}

	_ = cad_csg.csg_clean_and_simplify_hulls(&unified_hulls, context.temp_allocator)
	_mesh_ed.load_error = ""
	_mesh_ed.target_owner = owner
	_mesh_ed.mesh_guid = cad_csg.make_procedural_guid(owner, 0x4D45_5348)
	_rebuild_editable_mesh_from_csg_hulls(unified_hulls[:])
	_history_reset()
	_mesh_ed.workspace_tab = .Mesh_Editor
	_ed.tool_active = false
	engine.inspector_set_active_selection(owner)
	engine.inspector_request_select(owner)
	return owner
}

// Loads any selected `MeshFilter` or `CSGVolume` entity into the Editable Poly Mesh buffers (welding shared vertices)
@(private = "package")
_sync_mesh_editor_with_selection :: proc() {
	w := engine.ctx_world()
	if w == nil do return
	sel := engine.inspector_active_selection()
	if sel == {} || !engine.pool_valid(&w.transforms, engine.Handle(sel)) do return
	@(static) last_failed: engine.Transform_Handle

	// If multiple objects are selected via Ctrl+Click in Scene3D / Hierarchy and our current `target_owner`
	// is still part of the multi-selection, keep `target_owner` as Target Mesh A (so its Undo history and
	// active edit state are preserved!) and record the newly clicked object as Tool Mesh B (`bool_target_b`).
	all_sel := engine.inspector_selection_all()
	if len(all_sel) > 1 && _mesh_ed.target_owner != {} &&
	   engine.pool_valid(&w.transforms, engine.Handle(_mesh_ed.target_owner)) && len(_mesh_ed.verts) > 0 {
		target_still_selected := false
		for sh in all_sel {
			if sh == _mesh_ed.target_owner {
				target_still_selected = true
			} else if sh != {} && engine.pool_valid(&w.transforms, engine.Handle(sh)) {
				_mesh_ed.bool_target_b = sh
			}
		}
		if target_still_selected {
			return
		}
	}

	// 1. If `sel` has an enabled `CSGVolume` (or `Faker CSG`), NEVER auto-convert or disable `csg_vol`!
	//    (`CSGVolume` -> `Editable_Poly_Mesh` conversion happens ONLY when explicitly clicking `convert_active_csg_to_editable_mesh`).
	if _, csg_vol := engine.transform_get_comp(sel, cad_csg.CSGVolume); csg_vol != nil && csg_vol.enabled {
		if _mesh_ed.target_owner == sel {
			_clear_editable_mesh()
			_mesh_ed.target_owner = {}
		}
		return
	}

	if sel == _mesh_ed.target_owner && len(_mesh_ed.verts) > 0 do return
	if sel == last_failed do return // don't re-read a mesh that failed to load every frame

	if !_load_mesh_editor_target(sel) {
		last_failed = sel
		return
	}
	last_failed = {}
}

// Loads a specific `MeshFilter` entity directly into `_mesh_ed` synchronously (independent of deferred
// inspector selection queues or multi-selection preservation), returning `true` when editable geometry is ready.
@(private = "package")
_load_mesh_editor_target :: proc(target_h: engine.Transform_Handle) -> bool {
	w := engine.ctx_world()
	if w == nil || target_h == {} || !engine.pool_valid(&w.transforms, engine.Handle(target_h)) do return false

	if _, csg_vol := engine.transform_get_comp(target_h, cad_csg.CSGVolume); csg_vol != nil && csg_vol.enabled {
		if _mesh_ed.target_owner == target_h {
			_clear_editable_mesh()
			_mesh_ed.target_owner = {}
		}
		return false
	}

	if target_h == _mesh_ed.target_owner && len(_mesh_ed.verts) > 0 do return true

	_, mf := engine.transform_get_comp(target_h, engine.MeshFilter)
	if mf == nil {
		_mesh_ed.load_error = "Selected object has no MeshFilter or CSGVolume - select a mesh/CSG, or spawn a shape from the drawer."
		return false
	}

	cpu_verts, cpu_inds, ok := engine.mesh_read_cpu_geometry(mf, context.temp_allocator)
	if !ok || len(cpu_verts) < 3 || len(cpu_inds) < 3 {
		_mesh_ed.load_error = "Could not read this mesh's CPU geometry (mesh asset missing or not imported yet)."
		return false
	}
	if len(cpu_inds) / 3 > MESH_EDITOR_MAX_TRIS {
		@(static) err_buf: [192]u8
		_mesh_ed.load_error = fmt.bprintf(err_buf[:], "Mesh too dense for the poly editor (%d tris > %d). Decimate it first.", len(cpu_inds) / 3, MESH_EDITOR_MAX_TRIS)
		return false
	}
	_mesh_ed.load_error = ""

	_mesh_ed.target_owner = target_h
	_mesh_ed.mesh_guid = cad_csg.make_procedural_guid(target_h, 0x4D45_5348)
	if !engine.asset_guid_is_empty(mf.mesh.guid) && mf.mesh.guid != _mesh_ed.mesh_guid {
		_mesh_ed.orig_mesh_pptr = mf.mesh
		_mesh_ed.has_orig_mesh  = true
	} else {
		_mesh_ed.orig_mesh_pptr = {}
		_mesh_ed.has_orig_mesh  = false
	}
	_clear_editable_mesh()

	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	// Weld coincident vertices (UV / normal seams) from triangle soup into an indexed topological mesh.
	// Hashed on a 1mm grid so loading stays O(n) even for dense imported meshes.
	Weld_Key :: [3]i32
	weld := make(map[Weld_Key]u32, len(cpu_verts), context.temp_allocator)
	remap := make([]u32, len(cpu_verts), context.temp_allocator)
	for v, i in cpu_verts {
		k := Weld_Key{i32(math.round(v.position.x * 1000)), i32(math.round(v.position.y * 1000)), i32(math.round(v.position.z * 1000))}
		if existing, found := weld[k]; found {
			remap[i] = existing
		} else {
			idx := u32(len(_mesh_ed.verts))
			append(&_mesh_ed.verts, v.position)
			weld[k] = idx
			remap[i] = idx
		}
	}

	tri_count := len(cpu_inds) / 3
	for t in 0 ..< tri_count {
		raw0 := cpu_inds[t * 3 + 0]
		raw1 := cpu_inds[t * 3 + 1]
		raw2 := cpu_inds[t * 3 + 2]
		if int(raw0) >= len(cpu_verts) || int(raw1) >= len(cpu_verts) || int(raw2) >= len(cpu_verts) do continue
		i0 := remap[raw0]
		i1 := remap[raw1]
		i2 := remap[raw2]
		if i0 == i1 || i1 == i2 || i2 == i0 do continue
		uvs_tri := [3][2]f32{cpu_verts[raw0].uv, cpu_verts[raw1].uv, cpu_verts[raw2].uv}
		_add_poly_face({i0, i1, i2}, uvs = uvs_tri[:])
	}

	// Merge coplanar adjacent triangles into clean convex N-gon / Quad faces only on low-poly CAD shapes!
	if len(_mesh_ed.faces) <= 512 {
		_merge_coplanar_triangles()
		_compact_unused_vertices()
	}
	_evaluate_mesh_csg_compliance()
	_history_reset()
	return len(_mesh_ed.faces) > 0 && len(_mesh_ed.verts) >= 4
}

// Checks whether an indexed face loop `loop` with normal `normal` is strictly convex and free of duplicate indices.
@(private = "package")
_is_face_loop_convex :: proc(loop: []u32, normal: [3]f32) -> bool {
	n := len(loop)
	if n < 3 do return false
	for i in 0 ..< n {
		if int(loop[i]) >= len(_mesh_ed.verts) do return false
		for j in i + 1 ..< n {
			if loop[i] == loop[j] || linalg.length2(_mesh_ed.verts[loop[i]] - _mesh_ed.verts[loop[j]]) < 1e-5 {
				return false
			}
		}
	}
	for i in 0 ..< n {
		va := _mesh_ed.verts[loop[(i - 1 + n) % n]]
		vb := _mesh_ed.verts[loop[i]]
		vc := _mesh_ed.verts[loop[(i + 1) % n]]
		e1 := linalg.normalize0(vb - va)
		e2 := linalg.normalize0(vc - vb)
		if linalg.dot(linalg.cross(e1, e2), normal) < -1e-4 {
			return false
		}
	}
	return true
}

// Dissolves consecutive duplicate indices and collinear degree-2 vertices inside a single face loop `loop`.
@(private = "package")
_dissolve_collinear_verts_in_loop :: proc(loop: ^[dynamic]u32) {
	if loop == nil || len(loop) < 3 do return
	changed := true
	guard := 16
	for changed && len(loop) >= 3 && guard > 0 {
		changed = false
		guard -= 1
		for i := 0; i < len(loop) && len(loop) >= 3; {
			next := (i + 1) % len(loop)
			if loop[i] == loop[next] || linalg.length2(_mesh_ed.verts[loop[i]] - _mesh_ed.verts[loop[next]]) <= 1e-5 {
				ordered_remove(loop, next)
				changed = true
			} else {
				i += 1
			}
		}
		if len(loop) < 3 do break
		for i := 0; i < len(loop) && len(loop) >= 3; {
			n := len(loop)
			prev := _mesh_ed.verts[loop[(i - 1 + n) % n]]
			curr := _mesh_ed.verts[loop[i]]
			next := _mesh_ed.verts[loop[(i + 1) % n]]
			e1 := curr - prev
			e2 := next - curr
			l1 := linalg.length(e1)
			l2 := linalg.length(e2)
			if l1 <= 1e-4 || l2 <= 1e-4 || linalg.dot(e1 / l1, e2 / l2) > 0.9992 {
				ordered_remove(loop, i)
				changed = true
			} else {
				i += 1
			}
		}
	}
}

// Removes all unused/orphan vertices from `_mesh_ed.verts` that are not referenced by any face or wireframe edge,
// remapping all face and wireframe vertex indices cleanly.
@(private = "package")
_compact_unused_vertices :: proc() -> (removed_verts: int) {
	vn := len(_mesh_ed.verts)
	if vn == 0 do return 0

	used := make([]bool, vn, context.temp_allocator)
	for f in _mesh_ed.faces {
		for vi in f.verts {
			if int(vi) < vn do used[vi] = true
		}
	}
	for we in _mesh_ed.wire_edges {
		if int(we[0]) < vn do used[we[0]] = true
		if int(we[1]) < vn do used[we[1]] = true
	}

	kept_count := 0
	for u in used {
		if u do kept_count += 1
	}
	if kept_count == vn do return 0

	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	remap := make([]u32, vn, context.temp_allocator)
	new_verts := make([dynamic][3]f32, 0, kept_count)
	for v, i in _mesh_ed.verts {
		if used[i] {
			remap[i] = u32(len(new_verts))
			append(&new_verts, v)
		}
	}
	delete(_mesh_ed.verts)
	_mesh_ed.verts = new_verts

	for &f in _mesh_ed.faces {
		for &vi in f.verts {
			if int(vi) < vn do vi = remap[vi]
		}
	}
	for &we in _mesh_ed.wire_edges {
		if int(we[0]) < vn do we[0] = remap[we[0]]
		if int(we[1]) < vn do we[1] = remap[we[1]]
	}
	if len(_mesh_ed.uv_seams) > 0 {
		out_seams := make([dynamic][2]u32, 0, len(_mesh_ed.uv_seams))
		for s in _mesh_ed.uv_seams {
			if int(s[0]) >= vn || int(s[1]) >= vn || !used[s[0]] || !used[s[1]] do continue
			a := remap[s[0]]
			b := remap[s[1]]
			if a == b do continue
			if a > b do a, b = b, a
			dup := false
			for ex in out_seams {
				if ex[0] == a && ex[1] == b { dup = true; break }
			}
			if !dup do append(&out_seams, [2]u32{a, b})
		}
		delete(_mesh_ed.uv_seams)
		_mesh_ed.uv_seams = out_seams
	}
	clear(&_mesh_ed.selected_verts)
	return vn - kept_count
}

// Stitches T-junctions between coplanar faces and dissolves pointless miter-seam vertices on straight outer edges.
@(private = "package")
_stitch_and_miter_clean_coplanar_faces :: proc() {
	if len(_mesh_ed.faces) > 1200 do return

	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	fn := len(_mesh_ed.faces)
	if fn < 2 do return

	norms := make([][3]f32, fn, context.temp_allocator)
	cents := make([][3]f32, fn, context.temp_allocator)
	bmins := make([][3]f32, fn, context.temp_allocator)
	bmaxs := make([][3]f32, fn, context.temp_allocator)
	for i in 0 ..< fn {
		f := _mesh_ed.faces[i]
		if len(f.verts) < 3 do continue
		norms[i], cents[i] = _face_normal_and_center(f)
		lo := _mesh_ed.verts[f.verts[0]]
		hi := lo
		for vi in f.verts[1:] {
			v := _mesh_ed.verts[vi]
			lo = linalg.min(lo, v)
			hi = linalg.max(hi, v)
		}
		bmins[i] = lo - [3]f32{0.01, 0.01, 0.01}
		bmaxs[i] = hi + [3]f32{0.01, 0.01, 0.01}
	}

	inject_vert_and_uv :: proc(fa: ^Editable_Poly_Face, edge_idx: int, vk_idx: u32, t: f32) {
		old_n := len(fa.verts)
		has_uvs := len(fa.uvs) == old_n
		next_e := (edge_idx + 1) % old_n
		inject_at(&fa.verts, edge_idx + 1, vk_idx)
		if has_uvs {
			inject_at(&fa.uvs, edge_idx + 1, linalg.lerp(fa.uvs[edge_idx], fa.uvs[next_e], t))
		}
	}

	// 1. Stitch T-junctions on coplanar faces
	for i in 0 ..< fn {
		fa := &_mesh_ed.faces[i]
		if len(fa.verts) < 3 do continue
		na, ca := norms[i], cents[i]
		amin, amax := bmins[i], bmaxs[i]
		for j in 0 ..< fn {
			if i == j do continue
			fb := _mesh_ed.faces[j]
			if len(fb.verts) < 3 do continue
			bmin, bmax := bmins[j], bmaxs[j]
			if amax.x < bmin.x || amin.x > bmax.x || amax.y < bmin.y || amin.y > bmax.y || amax.z < bmin.z || amin.z > bmax.z {
				continue
			}
			nb, cb := norms[j], cents[j]
			if linalg.dot(na, nb) < 0.9995 || abs(linalg.dot(na, cb - ca)) > 0.003 do continue

			for vk_idx in fb.verts {
				already := false
				for va_idx in fa.verts {
					if va_idx == vk_idx { already = true; break }
				}
				if already do continue
				vk := _mesh_ed.verts[vk_idx]
				for e := 0; e < len(fa.verts); e += 1 {
					va := _mesh_ed.verts[fa.verts[e]]
					vb := _mesh_ed.verts[fa.verts[(e + 1) % len(fa.verts)]]
					ab := vb - va
					ab_len2 := linalg.length2(ab)
					if ab_len2 < 1e-4 do continue
					t := linalg.dot(vk - va, ab) / ab_len2
					if t <= 0.01 || t >= 0.99 do continue
					if linalg.length2(vk - (va + ab * t)) <= 2.5e-5 {
						inject_vert_and_uv(fa, e, vk_idx, t)
						break
					}
				}
			}
		}
	}

	// 2. Dissolve 2-face coplanar miter seam vertices (pivots vertical T-seams into corner-to-corner miters!)
	vn := len(_mesh_ed.verts)
	v_refs := make([]int, vn, context.temp_allocator)
	v_f0 := make([]i32, vn, context.temp_allocator)
	v_f1 := make([]i32, vn, context.temp_allocator)
	v_k1 := make([]i32, vn, context.temp_allocator)

	changed := true
	guard := 64
	for changed && guard > 0 {
		changed = false
		guard -= 1
		for vi in 0 ..< vn {
			v_refs[vi] = 0
			v_f0[vi] = -1
			v_f1[vi] = -1
			v_k1[vi] = -1
		}
		for fj_idx in 0 ..< fn {
			for vj, kj in _mesh_ed.faces[fj_idx].verts {
				if int(vj) >= vn do continue
				rc := v_refs[vj]
				if rc == 0 {
					v_f0[vj] = i32(fj_idx)
				} else if rc == 1 {
					v_f1[vj] = i32(fj_idx)
					v_k1[vj] = i32(kj)
				}
				v_refs[vj] = rc + 1
			}
		}

		outer_m: for f1_idx in 0 ..< len(_mesh_ed.faces) {
			f1 := &_mesh_ed.faces[f1_idx]
			n1 := len(f1.verts)
			if n1 < 4 do continue
			norm1, c1 := _face_normal_and_center(f1^)

			for k1 in 0 ..< n1 {
				vi := f1.verts[k1]
				if int(vi) >= vn || v_refs[vi] != 2 do continue
				f2_idx := int(v_f1[vi]) if int(v_f0[vi]) == f1_idx else int(v_f0[vi])
				if f2_idx < 0 || f2_idx == f1_idx do continue
				k2_found := -1
				if int(v_f0[vi]) == f1_idx {
					k2_found = int(v_k1[vi])
				} else {
					for vj, kj in _mesh_ed.faces[f2_idx].verts {
						if vj == vi { k2_found = kj; break }
					}
				}
				if k2_found < 0 do continue

				f2 := &_mesh_ed.faces[f2_idx]
				n2 := len(f2.verts)
				if n2 < 3 do continue
				norm2, c2 := _face_normal_and_center(f2^)
				if linalg.dot(norm1, norm2) < 0.9995 || abs(linalg.dot(norm1, c2 - c1)) > 0.003 do continue

				prev1 := f1.verts[(k1 - 1 + n1) % n1]
				next1 := f1.verts[(k1 + 1) % n1]
				prev2 := f2.verts[(k2_found - 1 + n2) % n2]
				next2 := f2.verts[(k2_found + 1) % n2]

				if prev1 == next2 && next1 != prev2 {
					prev_prev1 := f1.verts[(k1 - 2 + n1) % n1]
					dir_in  := linalg.normalize0(_mesh_ed.verts[prev1] - _mesh_ed.verts[prev_prev1])
					dir_out := linalg.normalize0(_mesh_ed.verts[vi] - _mesh_ed.verts[prev1])
					if linalg.dot(dir_in, dir_out) > 0.995 {
						vc := next1
						cand1 := make([dynamic]u32, 0, n1 - 1)
						for m in 0 ..< n1 {
							if m != k1 do append(&cand1, f1.verts[m])
						}
						cand2 := make([dynamic]u32, n2)
						copy(cand2[:], f2.verts[:])
						cand2[k2_found] = vc
						if _is_face_loop_convex(cand1[:], norm1) && _is_face_loop_convex(cand2[:], norm2) {
							delete(f1.verts)
							delete(f2.verts)
							clear(&f1.uvs)
							clear(&f2.uvs)
							f1.verts = cand1
							f2.verts = cand2
							changed = true
							break outer_m
						}
						delete(cand1)
						delete(cand2)
					}
				} else if next1 == prev2 && prev1 != next2 {
					next_next1 := f1.verts[(k1 + 2) % n1]
					dir_in  := linalg.normalize0(_mesh_ed.verts[next1] - _mesh_ed.verts[vi])
					dir_out := linalg.normalize0(_mesh_ed.verts[next_next1] - _mesh_ed.verts[next1])
					if linalg.dot(dir_in, dir_out) > 0.995 {
						vc := prev1
						cand1 := make([dynamic]u32, 0, n1 - 1)
						for m in 0 ..< n1 {
							if m != k1 do append(&cand1, f1.verts[m])
						}
						cand2 := make([dynamic]u32, n2)
						copy(cand2[:], f2.verts[:])
						cand2[k2_found] = vc
						if _is_face_loop_convex(cand1[:], norm1) && _is_face_loop_convex(cand2[:], norm2) {
							delete(f1.verts)
							delete(f2.verts)
							clear(&f1.uvs)
							clear(&f2.uvs)
							f1.verts = cand1
							f2.verts = cand2
							changed = true
							break outer_m
						}
						delete(cand1)
						delete(cand2)
					}
				}
			}
		}
	}

	// 3. Stitch any remaining T-junctions across ALL faces (including perpendicular pillar/slab junctions!)
	//    Uses a 3D spatial hash of unique active vertices queried strictly per edge AABB (O(E) instead of O(F^2 * V^2))
	//    and keeps `fa.uvs` interpolated in lockstep with `fa.verts`!
	v_used := make([]bool, len(_mesh_ed.verts), context.temp_allocator)
	g_min := [3]f32{ max(f32),  max(f32),  max(f32)}
	g_max := [3]f32{-max(f32), -max(f32), -max(f32)}
	used_cnt := 0
	for &f in _mesh_ed.faces {
		if len(f.verts) < 3 do continue
		for vi in f.verts {
			if int(vi) < len(v_used) && !v_used[vi] {
				v_used[vi] = true
				used_cnt += 1
				p := _mesh_ed.verts[vi]
				g_min = linalg.min(g_min, p)
				g_max = linalg.max(g_max, p)
			}
		}
	}
	if used_cnt > 0 {
		mesh_diag := linalg.length(g_max - g_min)
		cell_sz := max(mesh_diag / 16.0, f32(0.25))
		inv_cell := 1.0 / cell_sz
		v_grid := make(map[[3]i32][dynamic]u32, used_cnt, context.temp_allocator)
		for vi in 0 ..< len(v_used) {
			if !v_used[vi] do continue
			p := _mesh_ed.verts[vi]
			key := [3]i32{
				i32(math.floor(p.x * inv_cell)),
				i32(math.floor(p.y * inv_cell)),
				i32(math.floor(p.z * inv_cell)),
			}
			if bucket, ok := &v_grid[key]; ok {
				append(bucket, u32(vi))
			} else {
				nb := make([dynamic]u32, 0, 8, context.temp_allocator)
				append(&nb, u32(vi))
				v_grid[key] = nb
			}
		}
		pad := [3]f32{0.006, 0.006, 0.006}
		for i in 0 ..< len(_mesh_ed.faces) {
			fa := &_mesh_ed.faces[i]
			if len(fa.verts) < 3 do continue
			for e := 0; e < len(fa.verts); e += 1 {
				va := _mesh_ed.verts[fa.verts[e]]
				vb := _mesh_ed.verts[fa.verts[(e + 1) % len(fa.verts)]]
				ab := vb - va
				ab_len2 := linalg.length2(ab)
				if ab_len2 < 1e-4 do continue
				emin := linalg.min(va, vb) - pad
				emax := linalg.max(va, vb) + pad
				cx0, cy0, cz0 := i32(math.floor(emin.x * inv_cell)), i32(math.floor(emin.y * inv_cell)), i32(math.floor(emin.z * inv_cell))
				cx1, cy1, cz1 := i32(math.floor(emax.x * inv_cell)), i32(math.floor(emax.y * inv_cell)), i32(math.floor(emax.z * inv_cell))
				inserted := false
				edge_cells: for cz in cz0 ..= cz1 {
					for cy in cy0 ..= cy1 {
						for cx in cx0 ..= cx1 {
							bucket, ok := v_grid[{cx, cy, cz}]
							if !ok do continue
							for vk_idx in bucket {
								vk := _mesh_ed.verts[vk_idx]
								if vk.x < emin.x || vk.x > emax.x || vk.y < emin.y || vk.y > emax.y || vk.z < emin.z || vk.z > emax.z {
									continue
								}
								already := false
								for va_idx in fa.verts {
									if va_idx == vk_idx { already = true; break }
								}
								if already do continue
								t := linalg.dot(vk - va, ab) / ab_len2
								if t <= 0.01 || t >= 0.99 do continue
								if linalg.length2(vk - (va + ab * t)) <= 2.5e-5 {
									inject_vert_and_uv(fa, e, vk_idx, t)
									inserted = true
									break edge_cells
								}
							}
						}
					}
				}
				if inserted do e -= 1
			}
		}
	}

	// 4. Chord-split any face that still contains a 180-degree collinear stitched T-junction vertex
	//    into strictly convex quads/triangles with 0 collinear vertices and 0 open boundary edges!
	is_loop_collinear_at :: proc(loop: []u32, idx: int) -> (bool, [3]f32) {
		n := len(loop)
		if n < 4 do return false, {}
		prev := _mesh_ed.verts[loop[(idx - 1 + n) % n]]
		curr := _mesh_ed.verts[loop[idx]]
		next := _mesh_ed.verts[loop[(idx + 1) % n]]
		e1 := linalg.normalize0(curr - prev)
		e2 := linalg.normalize0(next - curr)
		if linalg.dot(e1, e2) > 0.999 {
			return true, linalg.normalize0(next - prev)
		}
		return false, {}
	}

	split_any := true
	split_guard := 128
	for split_any && split_guard > 0 {
		split_any = false
		split_guard -= 1
		for fi := 0; fi < len(_mesh_ed.faces); fi += 1 {
			f := _mesh_ed.faces[fi]
			n := len(f.verts)
			if n < 4 do continue

			col_k := -1
			edge_dir: [3]f32
			for k in 0 ..< n {
				if ok, ed := is_loop_collinear_at(f.verts[:], k); ok {
					col_k = k
					edge_dir = ed
					break
				}
			}
			if col_k < 0 do continue

			vk := _mesh_ed.verts[f.verts[col_k]]
			best_m := -1
			best_score := f32(-1e9)
			for m in 0 ..< n {
				if m == col_k || m == (col_k + 1) % n || m == (col_k - 1 + n) % n do continue
				vm := _mesh_ed.verts[f.verts[m]]
				chord := vm - vk
				clen := linalg.length(chord)
				if clen <= 1e-3 do continue
				cdir := chord / clen
				align := abs(linalg.dot(cdir, edge_dir))
				if align > 0.96 do continue

				score := (1.0 - align) * 10.0
				if ok_m, _ := is_loop_collinear_at(f.verts[:], m); ok_m {
					score += 5.0
				}
				if score > best_score {
					best_score = score
					best_m = m
				}
			}
			if best_m < 0 do continue

			poly_a := make([dynamic]u32, 0, n)
			for idx := col_k; ; idx = (idx + 1) % n {
				append(&poly_a, f.verts[idx])
				if idx == best_m do break
			}
			poly_b := make([dynamic]u32, 0, n)
			for idx := best_m; ; idx = (idx + 1) % n {
				append(&poly_b, f.verts[idx])
				if idx == col_k do break
			}

			if len(poly_a) >= 3 && len(poly_b) >= 3 {
				delete(_mesh_ed.faces[fi].verts)
				clear(&_mesh_ed.faces[fi].uvs)
				_mesh_ed.faces[fi].verts = poly_a
				append(&_mesh_ed.faces, Editable_Poly_Face{verts = poly_b, color = f.color})
				split_any = true
				break
			} else {
				delete(poly_a)
				delete(poly_b)
			}
		}
	}
}

@(private = "package")
_merge_coplanar_triangles :: proc() {
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	// 1. O(F) removal of internal opposite-facing or duplicate buried faces via vertex-set hash map.
	face_vert_set_hash :: proc(verts: []u32) -> u64 {
		// Order-independent hash combining sum, xor, and squared sum of vertex IDs.
		h_sum: u64 = 0
		h_xor: u64 = 0
		h_sq:  u64 = 0
		for v in verts {
			m := (u64(v) + 0x9E3779B97F4A7C15) * 0xBF58476D1CE4E5B9
			m ~= m >> 30
			h_sum += m
			h_xor ~= m
			h_sq  += m * m
		}
		return (u64(len(verts)) << 48) ~ h_sum ~ (h_xor * 0x94D049BB133111EB) ~ (h_sq >> 7)
	}
	faces_same_vert_set :: proc(a, b: []u32) -> bool {
		if len(a) != len(b) do return false
		for va in a {
			found := false
			for vb in b {
				if va == vb { found = true; break }
			}
			if !found do return false
		}
		return true
	}

	fn0 := len(_mesh_ed.faces)
	dead := make([]bool, fn0, context.temp_allocator)
	fset_buckets := make(map[u64][dynamic]int, fn0, context.temp_allocator)
	for i in 0 ..< fn0 {
		fa := _mesh_ed.faces[i]
		if len(fa.verts) < 3 do continue
		hk := face_vert_set_hash(fa.verts[:])
		matched := false
		if bkt, has_b := fset_buckets[hk]; has_b {
			for prev_i in bkt {
				if dead[prev_i] do continue
				if faces_same_vert_set(_mesh_ed.faces[prev_i].verts[:], fa.verts[:]) {
					n_prev, _ := _face_normal_and_center(_mesh_ed.faces[prev_i])
					n_cur, _  := _face_normal_and_center(fa)
					dead[i] = true
					if linalg.dot(n_prev, n_cur) < -0.5 {
						// Opposite-facing internal seam pair -> remove BOTH faces!
						dead[prev_i] = true
					}
					matched = true
					break
				}
			}
		}
		if !matched {
			bptr, ok_b := &fset_buckets[hk]
			if !ok_b {
				fset_buckets[hk] = make([dynamic]int, 0, 2, context.temp_allocator)
				bptr = &fset_buckets[hk]
			}
			append(bptr, i)
		}
	}
	w_idx := 0
	for i in 0 ..< fn0 {
		if dead[i] {
			delete(_mesh_ed.faces[i].verts)
			if _mesh_ed.faces[i].uvs != nil do delete(_mesh_ed.faces[i].uvs)
			continue
		}
		if w_idx != i {
			_mesh_ed.faces[w_idx] = _mesh_ed.faces[i]
		}
		w_idx += 1
	}
	resize(&_mesh_ed.faces, w_idx)

	// 2. O(F) edge-map sweeps: merge coplanar adjacent faces whose combined loop is strictly convex!
	dir_edge_key :: #force_inline proc(u, v: u32) -> u64 {
		return (u64(u) << 32) | u64(v)
	}
	max_sweeps := 12 if len(_mesh_ed.faces) <= 4096 else 6
	for _ in 0 ..< max_sweeps {
		fn := len(_mesh_ed.faces)
		if fn < 2 do break
		normals := make([][3]f32, fn, context.temp_allocator)
		centers := make([][3]f32, fn, context.temp_allocator)
		half_edges := make(map[u64]int, fn * 3, context.temp_allocator)
		for fi in 0 ..< fn {
			f := _mesh_ed.faces[fi]
			nv := len(f.verts)
			if nv < 3 do continue
			normals[fi], centers[fi] = _face_normal_and_center(f)
			for ei in 0 ..< nv {
				half_edges[dir_edge_key(f.verts[ei], f.verts[(ei + 1) % nv])] = fi
			}
		}
		removed := make([]bool, fn, context.temp_allocator)
		merged_this_sweep := false
		for i in 0 ..< fn {
			if removed[i] do continue
			fa := _mesh_ed.faces[i]
			na := len(fa.verts)
			if na < 3 do continue
			n_a := normals[i]
			c_a := centers[i]
			for ea in 0 ..< na {
				u := fa.verts[ea]
				v := fa.verts[(ea + 1) % na]
				j, has_opp := half_edges[dir_edge_key(v, u)]
				if !has_opp || j == i || removed[j] do continue
				if linalg.dot(n_a, normals[j]) < 0.9995 do continue
				if abs(linalg.dot(n_a, centers[j] - c_a)) > 0.003 do continue
				fb := _mesh_ed.faces[j]
				nb := len(fb.verts)
				if nb < 3 do continue
				eb := -1
				for k in 0 ..< nb {
					if fb.verts[k] == v && fb.verts[(k + 1) % nb] == u {
						eb = k
						break
					}
				}
				if eb < 0 do continue
				comb := make([dynamic]u32, 0, na + nb - 2)
				for k in 0 ..< na - 1 {
					append(&comb, fa.verts[(ea + 1 + k) % na])
				}
				for k in 0 ..< nb - 1 {
					append(&comb, fb.verts[(eb + 1 + k) % nb])
				}
				_dissolve_collinear_verts_in_loop(&comb)
				if len(comb) >= 3 && _is_face_loop_convex(comb[:], n_a) {
					delete(_mesh_ed.faces[i].verts)
					clear(&_mesh_ed.faces[i].uvs)
					delete(_mesh_ed.faces[j].verts)
					if _mesh_ed.faces[j].uvs != nil do delete(_mesh_ed.faces[j].uvs)
					_mesh_ed.faces[j].verts = nil
					_mesh_ed.faces[j].uvs = nil
					_mesh_ed.faces[i].verts = comb
					removed[j] = true
					merged_this_sweep = true
					break
				}
				delete(comb)
			}
		}
		if !merged_this_sweep do break
		w2 := 0
		for fi in 0 ..< fn {
			if removed[fi] do continue
			if w2 != fi do _mesh_ed.faces[w2] = _mesh_ed.faces[fi]
			w2 += 1
		}
		resize(&_mesh_ed.faces, w2)
	}

	// 3. Stitch coplanar T-junctions and dissolve miter seam vertices on outer edges (bounded to blockout-sized meshes)
	if len(_mesh_ed.faces) <= 2048 {
		_stitch_and_miter_clean_coplanar_faces()
	}
}

// Smart Mesh Simplifier & Pointless Vertex / Coplanar Polygon Cleaner (`Simplify / Clean Mesh`):
// 1. Welds close vertices within tolerance,
// 2. Culls buried opposite-facing internal seam faces,
// 3. Merges coplanar adjacent faces into clean convex quads/N-gons,
// 4. Dissolves pointless collinear vertices & T-junction seam points along straight edges,
// 5. Purges all unused/orphan vertices!
mesh_op_simplify_and_clean_mesh :: proc(commit := true) {
	_ensure_mesh_ed_init()
	if len(_mesh_ed.verts) < 3 || len(_mesh_ed.faces) == 0 do return
	mesh_op_weld_vertices(max(_mesh_ed.weld_distance, 0.004), commit = false)
	for &f in _mesh_ed.faces {
		_dissolve_collinear_verts_in_loop(&f.verts)
	}
	_merge_coplanar_triangles()
	_compact_unused_vertices()
	_rebuild_editable_mesh_gpu(commit = commit)
}

// ============================================================================
// BLENDER / FREECAD MESH EDITING OPERATIONS
// ============================================================================
