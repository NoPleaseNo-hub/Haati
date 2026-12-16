package cad_csg_editor

// Editable Poly Mesh modeling ops (extrude, inset, bevel, connect, dissolve, intrude, loop cut, mirror, plane cut, save & deform).

import "base:runtime"
import "core:encoding/uuid"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strings"
import engine "haati:engine"
import gfx "haati:engine/gfx"
import cad_csg "haati:packages/cad_csg"

// Extrudes the selected Face (or Edge) by `distance` meters along the face normal
// (or along the active Blender-style `X`, `Y`, `Z` Axis Lock!).
// If `distance < -0.02` on a Face, routes through `mesh_op_intrude_selected_face` so inward extrusions
// always carve clean boolean pockets or through-tunnels without self-intersecting walls!
mesh_op_extrude_selected :: proc(distance: f32, commit := true) {
	_ensure_mesh_ed_init()
	if _mesh_ed.select_mode == .Face && distance < -0.02 {
		mesh_op_intrude_selected_face(abs(distance), _mesh_ed.inset_amount, commit = commit)
		return
	}

	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	dir := [3]f32{0, 1, 0}
	if _mesh_ed.axis_lock == .X do dir = {1, 0, 0}
	if _mesh_ed.axis_lock == .Y do dir = {0, 1, 0}
	if _mesh_ed.axis_lock == .Z do dir = {0, 0, 1}

	if _mesh_ed.select_mode == .Face && _mesh_ed.selected_face >= 0 && _mesh_ed.selected_face < len(_mesh_ed.faces) {
		f_idx := _mesh_ed.selected_face
		orig_f := _mesh_ed.faces[f_idx]
		m := len(orig_f.verts)
		if m < 3 do return

		if _mesh_ed.axis_lock == .Free {
			dir, _ = _face_normal_and_center(orig_f)
		}

		old_ring := make([]u32, m, context.temp_allocator)
		copy(old_ring, orig_f.verts[:])
		new_ring := make([]u32, m, context.temp_allocator)

		for i in 0 ..< m {
			old_v := _mesh_ed.verts[old_ring[i]]
			new_ring[i] = u32(len(_mesh_ed.verts))
			append(&_mesh_ed.verts, old_v + dir * distance)
		}

		// Update the extruded cap face to use `new_ring`
		for i in 0 ..< m {
			_mesh_ed.faces[f_idx].verts[i] = new_ring[i]
		}
		// Stitch quad side walls around the extruded ring
		for i in 0 ..< m {
			next := (i + 1) % m
			_add_poly_face({old_ring[i], old_ring[next], new_ring[next], new_ring[i]}, orig_f.color)
		}
		_rebuild_editable_mesh_gpu(commit = commit)
	} else if _mesh_ed.select_mode == .Edge && _mesh_ed.has_selected_edge {
		u := _mesh_ed.selected_edge[0]
		v := _mesh_ed.selected_edge[1]
		if int(u) >= len(_mesh_ed.verts) || int(v) >= len(_mesh_ed.verts) do return
		u2 := u32(len(_mesh_ed.verts))
		append(&_mesh_ed.verts, _mesh_ed.verts[u] + dir * distance)
		v2 := u32(len(_mesh_ed.verts))
		append(&_mesh_ed.verts, _mesh_ed.verts[v] + dir * distance)
		_add_poly_face({u, v, v2, u2})
		_mesh_ed.selected_edge = {u2, v2}
		_rebuild_editable_mesh_gpu(commit = commit)
	}
}

// Insets the selected Face inward by `inset_ratio` (0.05..0.85), creating a quad frame around it
mesh_op_inset_selected_face :: proc(inset_amount: f32, commit := true) {
	_ensure_mesh_ed_init()
	if _mesh_ed.selected_face < 0 || _mesh_ed.selected_face >= len(_mesh_ed.faces) do return

	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	f_idx := _mesh_ed.selected_face
	orig_f := _mesh_ed.faces[f_idx]
	m := len(orig_f.verts)
	if m < 3 do return

	_, center := _face_normal_and_center(orig_f)
	t := clamp(inset_amount, 0.05, 0.85)

	old_ring := make([]u32, m, context.temp_allocator)
	copy(old_ring, orig_f.verts[:])
	new_ring := make([]u32, m, context.temp_allocator)

	for i in 0 ..< m {
		old_v := _mesh_ed.verts[old_ring[i]]
		new_ring[i] = u32(len(_mesh_ed.verts))
		append(&_mesh_ed.verts, linalg.lerp(old_v, center, t))
	}

	for i in 0 ..< m {
		_mesh_ed.faces[f_idx].verts[i] = new_ring[i]
	}
	for i in 0 ..< m {
		next := (i + 1) % m
		_add_poly_face({old_ring[i], old_ring[next], new_ring[next], new_ring[i]}, orig_f.color)
	}
	_rebuild_editable_mesh_gpu(commit = commit)
}

// Bevels / Chamfers the selected Face (insets by `bevel_amt` and pushes along face normal by `bevel_height`)
mesh_op_bevel_selected_face :: proc(bevel_amt: f32, bevel_height: f32 = 0.0, commit := true) {
	_ensure_mesh_ed_init()
	if _mesh_ed.selected_face < 0 || _mesh_ed.selected_face >= len(_mesh_ed.faces) do return
	f_idx := _mesh_ed.selected_face
	fn, _ := _face_normal_and_center(_mesh_ed.faces[f_idx])
	mesh_op_inset_selected_face(clamp(bevel_amt, 0.04, 0.78), commit = false)
	push_h := bevel_height if abs(bevel_height) > 1e-4 else bevel_amt
	for vi in _mesh_ed.faces[f_idx].verts {
		if int(vi) < len(_mesh_ed.verts) {
			_mesh_ed.verts[vi] += fn * push_h
		}
	}
	_rebuild_editable_mesh_gpu(commit = commit)
}

// Bevels / Chamfers the selected Edge `(u, v)` in `[2] Edge` mode by `width`!
// Splits the shared edge between its two adjacent faces into a chamfer quad `{u_a, v_a, v_b, u_b}`.
mesh_op_bevel_selected_edge :: proc(width: f32, commit := true) {
	_ensure_mesh_ed_init()
	if !_mesh_ed.has_selected_edge do return
	u := _mesh_ed.selected_edge[0]
	v := _mesh_ed.selected_edge[1]
	if int(u) >= len(_mesh_ed.verts) || int(v) >= len(_mesh_ed.verts) || u == v do return

	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	// Find the two faces sharing edge `(u, v)`
	fa_idx := -1
	fb_idx := -1
	fa_oriented_uv := true
	for f, fi in _mesh_ed.faces {
		m := len(f.verts)
		for i in 0 ..< m {
			a := f.verts[i]
			b := f.verts[(i + 1) % m]
			if a == u && b == v {
				if fa_idx < 0 { fa_idx = fi; fa_oriented_uv = true } else if fb_idx < 0 { fb_idx = fi }
			} else if a == v && b == u {
				if fa_idx < 0 { fa_idx = fi; fa_oriented_uv = false } else if fb_idx < 0 { fb_idx = fi }
			}
		}
	}
	if fa_idx < 0 || fb_idx < 0 do return
	if !fa_oriented_uv {
		u, v = v, u
	}

	_, ca := _face_normal_and_center(_mesh_ed.faces[fa_idx])
	_, cb := _face_normal_and_center(_mesh_ed.faces[fb_idx])
	t := clamp(width, 0.04, 0.65)

	vu := _mesh_ed.verts[u]
	vv := _mesh_ed.verts[v]
	ua_pt := linalg.lerp(vu, ca, t)
	va_pt := linalg.lerp(vv, ca, t)
	ub_pt := linalg.lerp(vu, cb, t)
	vb_pt := linalg.lerp(vv, cb, t)

	// Move `u` and `v` to `ua_pt` and `va_pt` (used by `fa_idx`), and create `ub` and `vb` for `fb_idx`
	_mesh_ed.verts[u] = ua_pt
	_mesh_ed.verts[v] = va_pt
	ub := u32(len(_mesh_ed.verts))
	append(&_mesh_ed.verts, ub_pt)
	vb := u32(len(_mesh_ed.verts))
	append(&_mesh_ed.verts, vb_pt)

	// Replace `u -> ub` and `v -> vb` inside `fb_idx`
	for &vi in _mesh_ed.faces[fb_idx].verts {
		if vi == u do vi = ub
		else if vi == v do vi = vb
	}

	// For any side face that touches `u` (or `v`) and shares an edge with `fb_idx`, inject `ub` (or `vb`) so the corner stays manifold!
	for &f, fi in _mesh_ed.faces {
		if fi == fa_idx || fi == fb_idx do continue
		_ensure_face_uvs(&f)
		for i := 0; i < len(f.verts); i += 1 {
			curr := f.verts[i]
			next := f.verts[(i + 1) % len(f.verts)]
			prev_v := f.verts[(i - 1 + len(f.verts)) % len(f.verts)]
			if curr == u {
				// Check if `next` belongs to `fb_idx`
				next_in_fb := false
				for fbv in _mesh_ed.faces[fb_idx].verts do if fbv == next { next_in_fb = true; break }
				if next_in_fb {
					uv_c := f.uvs[i] if i < len(f.uvs) else [2]f32{}
					inject_at(&f.verts, i + 1, ub)
					if len(f.uvs) == len(f.verts) - 1 do inject_at(&f.uvs, i + 1, uv_c)
					break
				}
				prev_in_fb := false
				for fbv in _mesh_ed.faces[fb_idx].verts do if fbv == prev_v { prev_in_fb = true; break }
				if prev_in_fb {
					uv_c := f.uvs[i] if i < len(f.uvs) else [2]f32{}
					inject_at(&f.verts, i, ub)
					if len(f.uvs) == len(f.verts) - 1 do inject_at(&f.uvs, i, uv_c)
					break
				}
			}
		}
		for i := 0; i < len(f.verts); i += 1 {
			curr := f.verts[i]
			next := f.verts[(i + 1) % len(f.verts)]
			prev_v := f.verts[(i - 1 + len(f.verts)) % len(f.verts)]
			if curr == v {
				next_in_fb := false
				for fbv in _mesh_ed.faces[fb_idx].verts do if fbv == next { next_in_fb = true; break }
				if next_in_fb {
					uv_c := f.uvs[i] if i < len(f.uvs) else [2]f32{}
					inject_at(&f.verts, i + 1, vb)
					if len(f.uvs) == len(f.verts) - 1 do inject_at(&f.uvs, i + 1, uv_c)
					break
				}
				prev_in_fb := false
				for fbv in _mesh_ed.faces[fb_idx].verts do if fbv == prev_v { prev_in_fb = true; break }
				if prev_in_fb {
					uv_c := f.uvs[i] if i < len(f.uvs) else [2]f32{}
					inject_at(&f.verts, i, vb)
					if len(f.uvs) == len(f.verts) - 1 do inject_at(&f.uvs, i, uv_c)
					break
				}
			}
		}
	}

	// Add the new chamfer quad face `{u, ub, vb, v}`
	_add_poly_face({u, ub, vb, v}, _mesh_ed.faces[fa_idx].color)
	mesh_op_recalculate_outward_normals(commit = false)
	_rebuild_editable_mesh_gpu(commit = commit)
}

// Blender-Style `Make Face / Fill (F)` in `[1] Vertex` or `[2] Edge` Mode:
// - If in Edge mode: closes the open hole loop containing the selected edge (or all open holes).
// - If 2 vertices are selected in Vertex mode: connects them (splits any shared face along the chord `(v0, v1)` or adds a wireframe edge).
// - If >= 3 vertices are selected in Vertex mode: orders the selected vertices into a planar CCW polygon loop around their centroid,
//   orients its normal outward away from the mesh centroid, and creates a new polygon face!
mesh_op_make_face_from_selected_verts :: proc() -> bool {
	_ensure_mesh_ed_init()
	_clear_active_op()

	if _mesh_ed.select_mode == .Edge {
		mesh_op_close_open_holes()
		return true
	}
	if len(_mesh_ed.selected_verts) == 2 {
		return mesh_op_connect_selected_verts()
	}
	if len(_mesh_ed.selected_verts) < 3 do return false

	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	// Deduplicate selected vertices
	unique := make([dynamic]u32, 0, len(_mesh_ed.selected_verts), context.temp_allocator)
	for vi in _mesh_ed.selected_verts {
		if int(vi) >= len(_mesh_ed.verts) do continue
		dup := false
		for uv in unique do if uv == vi { dup = true; break }
		if !dup do append(&unique, vi)
	}
	n := len(unique)
	if n < 3 do return false

	// Compute centroid of selected vertices
	fc: [3]f32
	for vi in unique do fc += _mesh_ed.verts[vi]
	fc /= f32(n)

	// Compute best-fit plane normal of the selected vertices
	p0 := _mesh_ed.verts[unique[0]]
	best_n := [3]f32{0, 1, 0}
	best_len2: f32 = 0
	for i in 1 ..< n {
		for j in i + 1 ..< n {
			cr := linalg.cross(_mesh_ed.verts[unique[i]] - p0, _mesh_ed.verts[unique[j]] - p0)
			l2 := linalg.length2(cr)
			if l2 > best_len2 {
				best_len2 = l2
				best_n = cr
			}
		}
	}
	fn := linalg.normalize0(best_n)
	if linalg.length2(fn) < 0.5 do fn = {0, 1, 0}

	// Orient `fn` outward away from mesh centroid
	mc := _mesh_centroid()
	if linalg.length2(fc - mc) > 1e-4 && linalg.dot(fn, fc - mc) < 0 {
		fn = -fn
	}

	// Sort `unique` vertices counter-clockwise in the 2D tangent plane `(u_ax, v_ax)` of `fn`
	u_ax, v_ax := cad_csg.plane_tangent_basis(fn)
	Vert_Angle :: struct {
		vi:  u32,
		ang: f32,
	}
	va_list := make([]Vert_Angle, n, context.temp_allocator)
	for vi, idx in unique {
		rel := _mesh_ed.verts[vi] - fc
		va_list[idx] = Vert_Angle{
			vi  = vi,
			ang = math.atan2(linalg.dot(rel, v_ax), linalg.dot(rel, u_ax)),
		}
	}
	slice.sort_by(va_list, proc(a, b: Vert_Angle) -> bool {
		return a.ang < b.ang
	})

	sorted_loop := make([]u32, n, context.temp_allocator)
	for item, idx in va_list do sorted_loop[idx] = item.vi

	// Check if a face with the exact same vertex set already exists
	for &ef, efi in _mesh_ed.faces {
		if len(ef.verts) != n do continue
		matches := 0
		for sv in sorted_loop {
			for fv in ef.verts {
				if sv == fv { matches += 1; break }
			}
		}
		if matches == n {
			_mesh_ed.selected_face = efi
			return false
		}
	}

	col_u8 := [4]u8{
		u8(clamp(_mesh_ed.mesh_color.r * 255.0, 0, 255)),
		u8(clamp(_mesh_ed.mesh_color.g * 255.0, 0, 255)),
		u8(clamp(_mesh_ed.mesh_color.b * 255.0, 0, 255)),
		255,
	}
	_add_poly_face(sorted_loop, col_u8)
	new_fi := len(_mesh_ed.faces) - 1
	mesh_op_recalculate_outward_normals(commit = false)
	_mesh_ed.selected_face = new_fi
	_rebuild_editable_mesh_gpu(commit = true)
	return true
}

// Blender-Style `Connect Vertex Pair / Split Face (J)` in `[1] Vertex` Mode:
// If 2 selected vertices belong to the same face (and aren't already adjacent along an edge),
// splits that face across the chord `(u, v)` into two faces; otherwise connects them with a 3D wireframe edge!
mesh_op_connect_selected_verts :: proc() -> bool {
	_ensure_mesh_ed_init()
	if len(_mesh_ed.selected_verts) < 2 do return false
	u := _mesh_ed.selected_verts[0]
	v := _mesh_ed.selected_verts[1]
	if u == v || int(u) >= len(_mesh_ed.verts) || int(v) >= len(_mesh_ed.verts) do return false

	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	split_any := false
	for fi := 0; fi < len(_mesh_ed.faces); fi += 1 {
		f := _mesh_ed.faces[fi]
		n := len(f.verts)
		if n < 4 do continue
		ku := -1
		kv := -1
		for vi, k in f.verts {
			if vi == u do ku = k
			if vi == v do kv = k
		}
		if ku < 0 || kv < 0 do continue
		if (ku + 1) % n == kv || (kv + 1) % n == ku do continue

		_ensure_face_uvs(&_mesh_ed.faces[fi])
		f = _mesh_ed.faces[fi]
		poly_a := make([dynamic]u32, 0, n)
		uvs_a  := make([dynamic][2]f32, 0, n)
		for idx := ku; ; idx = (idx + 1) % n {
			append(&poly_a, f.verts[idx])
			append(&uvs_a, f.uvs[idx])
			if idx == kv do break
		}
		poly_b := make([dynamic]u32, 0, n)
		uvs_b  := make([dynamic][2]f32, 0, n)
		for idx := kv; ; idx = (idx + 1) % n {
			append(&poly_b, f.verts[idx])
			append(&uvs_b, f.uvs[idx])
			if idx == ku do break
		}
		if len(poly_a) >= 3 && len(poly_b) >= 3 {
			delete(_mesh_ed.faces[fi].verts)
			delete(_mesh_ed.faces[fi].uvs)
			_mesh_ed.faces[fi].verts = poly_a
			_mesh_ed.faces[fi].uvs   = uvs_a
			append(&_mesh_ed.faces, Editable_Poly_Face{verts = poly_b, uvs = uvs_b, color = f.color})
			split_any = true
			break
		} else {
			delete(poly_a)
			delete(uvs_a)
			delete(poly_b)
			delete(uvs_b)
		}
	}
	if !split_any {
		_add_wire_edge(u, v)
	}
	_rebuild_editable_mesh_gpu(commit = true)
	return true
}

// Dissolves the selected vertices from any face loops that contain them (keeping faces with >= 3 remaining vertices)
mesh_op_dissolve_selected_verts :: proc() {
	_ensure_mesh_ed_init()
	if len(_mesh_ed.selected_verts) == 0 do return
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	for fi := len(_mesh_ed.faces) - 1; fi >= 0; fi -= 1 {
		f := &_mesh_ed.faces[fi]
		for sv in _mesh_ed.selected_verts {
			for k := len(f.verts) - 1; k >= 0; k -= 1 {
				if f.verts[k] == sv {
					ordered_remove(&f.verts, k)
					if k < len(f.uvs) do ordered_remove(&f.uvs, k)
				}
			}
		}
		if len(f.verts) < 3 {
			delete(f.verts)
			delete(f.uvs)
			ordered_remove(&_mesh_ed.faces, fi)
		}
	}
	_compact_unused_vertices()
	_rebuild_editable_mesh_gpu(commit = true)
}

// Flips the winding order / normal of the currently selected face(s) in `[3] Face` mode
mesh_op_flip_selected_face_normal :: proc() {
	_ensure_mesh_ed_init()
	if _mesh_ed.selected_face < 0 || _mesh_ed.selected_face >= len(_mesh_ed.faces) do return
	f := &_mesh_ed.faces[_mesh_ed.selected_face]
	n := len(f.verts)
	for i in 0 ..< n / 2 {
		f.verts[i], f.verts[n - 1 - i] = f.verts[n - 1 - i], f.verts[i]
	}
	if len(f.uvs) == n {
		for i in 0 ..< n / 2 {
			f.uvs[i], f.uvs[n - 1 - i] = f.uvs[n - 1 - i], f.uvs[i]
		}
	}
	_rebuild_editable_mesh_gpu(commit = true)
}

// Re-applies the active operator (`Extrude`, `Inset`, `Bevel_Face`, `Bevel_Edge`, `Loop_Cut`) from `_mesh_ed.op_snap`
// whenever the user drags an operator parameter slider in the drawer!
@(private = "package")
_reapply_active_op :: proc(commit := false) {
	if !_mesh_ed.has_op_snap || _mesh_ed.active_op == .None do return
	_snapshot_restore(_mesh_ed.op_snap, false)
	_mesh_ed.selected_face = _mesh_ed.op_face_idx
	_mesh_ed.selected_edge = _mesh_ed.op_edge
	_mesh_ed.has_selected_edge = (_mesh_ed.op_edge[0] != _mesh_ed.op_edge[1])

	switch _mesh_ed.active_op {
	case .None:
	case .Extrude:
		mesh_op_extrude_selected(_mesh_ed.extrude_amount, commit = commit)
	case .Inset:
		mesh_op_inset_selected_face(_mesh_ed.inset_amount, commit = commit)
	case .Bevel_Face:
		mesh_op_bevel_selected_face(_mesh_ed.bevel_amount, _mesh_ed.bevel_height, commit = commit)
	case .Bevel_Edge:
		mesh_op_bevel_selected_edge(_mesh_ed.bevel_amount, commit = commit)
	case .Loop_Cut:
		mesh_op_loop_cut(_mesh_ed.op_loop_axis, _mesh_ed.cut_plane_offset, commit = commit)
	}
}

// Subdivides the selected Face (or splits the selected Edge at its midpoint)
mesh_op_subdivide_selected :: proc() {
	_ensure_mesh_ed_init()
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	if _mesh_ed.select_mode == .Face && _mesh_ed.selected_face >= 0 && _mesh_ed.selected_face < len(_mesh_ed.faces) {
		f_idx := _mesh_ed.selected_face
		_ensure_face_uvs(&_mesh_ed.faces[f_idx])
		orig_f := _mesh_ed.faces[f_idx]
		m := len(orig_f.verts)
		if m < 3 do return

		_, center := _face_normal_and_center(orig_f)
		c_idx := u32(len(_mesh_ed.verts))
		append(&_mesh_ed.verts, center)

		ring := make([]u32, m, context.temp_allocator)
		copy(ring, orig_f.verts[:])
		ring_uvs := make([][2]f32, m, context.temp_allocator)
		copy(ring_uvs, orig_f.uvs[:])
		c_uv: [2]f32
		for u in ring_uvs do c_uv += u
		c_uv /= f32(m)

		// Replace original face with first triangle, append remaining triangles with interpolated UVs
		resize(&_mesh_ed.faces[f_idx].verts, 3)
		_mesh_ed.faces[f_idx].verts[0] = ring[0]
		_mesh_ed.faces[f_idx].verts[1] = ring[1]
		_mesh_ed.faces[f_idx].verts[2] = c_idx
		resize(&_mesh_ed.faces[f_idx].uvs, 3)
		_mesh_ed.faces[f_idx].uvs[0] = ring_uvs[0]
		_mesh_ed.faces[f_idx].uvs[1] = ring_uvs[1]
		_mesh_ed.faces[f_idx].uvs[2] = c_uv
		for i in 1 ..< m {
			next := (i + 1) % m
			tri_uvs := [3][2]f32{ring_uvs[i], ring_uvs[next], c_uv}
			_add_poly_face({ring[i], ring[next], c_idx}, orig_f.color, uvs = tri_uvs[:])
		}
		_rebuild_editable_mesh_gpu()
	} else if _mesh_ed.select_mode == .Edge && _mesh_ed.has_selected_edge {
		u := _mesh_ed.selected_edge[0]
		v := _mesh_ed.selected_edge[1]
		if int(u) >= len(_mesh_ed.verts) || int(v) >= len(_mesh_ed.verts) do return
		mid := (_mesh_ed.verts[u] + _mesh_ed.verts[v]) * 0.5
		m_idx := u32(len(_mesh_ed.verts))
		append(&_mesh_ed.verts, mid)

		// Insert midpoint into any face containing edge (u, v) or (v, u), interpolating corner UV
		for &f in _mesh_ed.faces {
			nf := len(f.verts)
			for i in 0 ..< nf {
				a := f.verts[i]
				b := f.verts[(i + 1) % nf]
				if (a == u && b == v) || (a == v && b == u) {
					_ensure_face_uvs(&f)
					mid_uv := (f.uvs[i] + f.uvs[(i + 1) % nf]) * 0.5
					inject_at(&f.verts, i + 1, m_idx)
					inject_at(&f.uvs, i + 1, mid_uv)
					break
				}
			}
		}
		_mesh_ed.select_mode = .Vertex
		clear(&_mesh_ed.selected_verts)
		append(&_mesh_ed.selected_verts, m_idx)
		_rebuild_editable_mesh_gpu()
	}
}

// Welds vertices within `max_dist` meters of each other and cleans degenerate faces.
// When `x_band_max > 0`, only welds vertices near the X=0 mirror seam (`abs(v.x) <= x_band_max`).
// When `collapse_selected` is true (explicit "Weld Selected Verts" user action), collapses selected
// vertices in Vertex mode to their centroid before proximity welding.
mesh_op_weld_vertices :: proc(max_dist: f32, commit := true, x_band_max: f32 = 0.0, collapse_selected := false) {
	_ensure_mesh_ed_init()
	if len(_mesh_ed.verts) < 2 do return

	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	eps_sq := max(max_dist * max_dist, 1e-6)
	new_verts := make([dynamic][3]f32, 0, len(_mesh_ed.verts))
	remap := make([]u32, len(_mesh_ed.verts), context.temp_allocator)

	// Only collapse selected vertices to their centroid when explicitly invoked by the user's Weld Selected tool!
	if collapse_selected && x_band_max <= 0 && _mesh_ed.select_mode == .Vertex && len(_mesh_ed.selected_verts) >= 2 {
		c: [3]f32
		valid_n := 0
		for vi in _mesh_ed.selected_verts {
			if int(vi) < len(_mesh_ed.verts) {
				c += _mesh_ed.verts[vi]
				valid_n += 1
			}
		}
		if valid_n >= 2 {
			c /= f32(valid_n)
			for vi in _mesh_ed.selected_verts {
				if int(vi) < len(_mesh_ed.verts) {
					_mesh_ed.verts[vi] = c
				}
			}
		}
	}

	// O(V) 3D spatial hash grid welding (checks only 27 neighboring cells of width `cell_sz`).
	cell_sz := math.sqrt(eps_sq)
	inv_cell := 1.0 / max(cell_sz, f32(1e-4))
	v_grid := make(map[[3]i32][dynamic]int, len(_mesh_ed.verts), context.temp_allocator)

	for v, i in _mesh_ed.verts {
		found := -1
		if x_band_max <= 0 || abs(v.x) <= x_band_max {
			cx := i32(math.floor(v.x * inv_cell))
			cy := i32(math.floor(v.y * inv_cell))
			cz := i32(math.floor(v.z * inv_cell))
			search_cells: for dz in i32(-1) ..= i32(1) {
				for dy in i32(-1) ..= i32(1) {
					for dx in i32(-1) ..= i32(1) {
						bucket, ok_b := v_grid[[3]i32{cx + dx, cy + dy, cz + dz}]
						if !ok_b do continue
						for ni in bucket {
							nv := new_verts[ni]
							if x_band_max > 0 && abs(nv.x) > x_band_max do continue
							if linalg.length2(v - nv) <= eps_sq {
								found = ni
								break search_cells
							}
						}
					}
				}
			}
		}
		if found >= 0 {
			remap[i] = u32(found)
		} else {
			new_idx := len(new_verts)
			remap[i] = u32(new_idx)
			append(&new_verts, v)
			if x_band_max <= 0 || abs(v.x) <= x_band_max {
				ck := [3]i32{
					i32(math.floor(v.x * inv_cell)),
					i32(math.floor(v.y * inv_cell)),
					i32(math.floor(v.z * inv_cell)),
				}
				blist, ok_bl := &v_grid[ck]
				if !ok_bl {
					v_grid[ck] = make([dynamic]int, 0, 2, context.temp_allocator)
					blist = &v_grid[ck]
				}
				append(blist, new_idx)
			}
		}
	}

	delete(_mesh_ed.verts)
	_mesh_ed.verts = new_verts

	for fi := 0; fi < len(_mesh_ed.faces); {
		f := &_mesh_ed.faces[fi]
		for k in 0 ..< len(f.verts) {
			f.verts[k] = remap[f.verts[k]]
		}
		// Remove consecutive duplicate vertex indices in the face loop (and matching UVs)
		for k := 0; k < len(f.verts); {
			next := (k + 1) % max(len(f.verts), 1)
			if len(f.verts) > 1 && f.verts[k] == f.verts[next] {
				ordered_remove(&f.verts, k)
				if k < len(f.uvs) do ordered_remove(&f.uvs, k)
			} else {
				k += 1
			}
		}
		if len(f.verts) < 3 {
			delete(f.verts)
			delete(f.uvs)
			ordered_remove(&_mesh_ed.faces, fi)
		} else {
			fi += 1
		}
	}
	remap_edges :: proc(edges: ^[dynamic][2]u32, remap: []u32) {
		seen := make(map[u64]bool, len(edges^), context.temp_allocator)
		w_i := 0
		for e in edges^ {
			if int(e[0]) >= len(remap) || int(e[1]) >= len(remap) do continue
			a := remap[e[0]]
			b := remap[e[1]]
			if a == b do continue
			u := min(a, b)
			v := max(a, b)
			key := (u64(u) << 32) | u64(v)
			if seen[key] do continue
			seen[key] = true
			edges^[w_i] = {u, v}
			w_i += 1
		}
		resize(edges, w_i)
	}
	remap_edges(&_mesh_ed.wire_edges, remap)
	remap_edges(&_mesh_ed.uv_seams, remap)
	clear(&_mesh_ed.selected_verts)
	_rebuild_editable_mesh_gpu(commit = commit)
}

// Repairs open boundary holes by tracing unpaired boundary half-edges and capping each hole loop!
mesh_op_close_open_holes :: proc() {
	_ensure_mesh_ed_init()
	_evaluate_mesh_csg_compliance()
	if len(_mesh_ed.report.open_edge_pairs) == 0 do return

	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	// Each open directed edge `(a -> b)` in an existing face needs an opposing `(b -> a)` edge in the cap face!
	Half_Edge :: struct {
		u, v: u32,
		used: bool,
	}
	bn := len(_mesh_ed.report.open_edge_pairs)
	boundary := make([dynamic]Half_Edge, 0, bn, context.temp_allocator)
	for pair in _mesh_ed.report.open_edge_pairs {
		// `pair` was recorded as `(u, v)` from the existing face; the cap needs `(v -> u)`
		append(&boundary, Half_Edge{u = pair[1], v = pair[0], used = false})
	}

	head_by_u := make(map[u32]int, bn, context.temp_allocator)
	next_same_u := make([]int, bn, context.temp_allocator)
	for &he, i in boundary {
		if prev_h, ok := head_by_u[he.u]; ok {
			next_same_u[i] = prev_h
		} else {
			next_same_u[i] = -1
		}
		head_by_u[he.u] = i
	}

	for i in 0 ..< bn {
		if boundary[i].used do continue
		boundary[i].used = true
		loop := make([dynamic]u32, 0, 8, context.temp_allocator)
		append(&loop, boundary[i].u)
		curr := boundary[i].v
		start := boundary[i].u

		guard := min(bn + 2, 260)
		for curr != start && guard > 0 {
			guard -= 1
			append(&loop, curr)
			found_next := false
			if j, ok := head_by_u[curr]; ok {
				for j >= 0 {
					if !boundary[j].used {
						boundary[j].used = true
						curr = boundary[j].v
						found_next = true
						break
					}
					j = next_same_u[j]
				}
			}
			if !found_next do break
		}

		if curr == start && len(loop) >= 3 && len(loop) <= 256 {
			_add_poly_face(loop[:])
		}
	}

	mesh_op_recalculate_outward_normals()
}

// Tests whether face `fi`'s normal `fn` at `fc` points outward into empty space.
// - Fast & Exact Convex Support Check: if `fn` (or `-fn`) is an outer support plane of the vertex cloud
//   (no mesh vertices lie in front of it), `dot(fn, fc - c) >= 0` is 100% exact and immune to grazing
//   ray-edge double hits at UV sphere poles!
// - Jordan-Brouwer Ray-Parity Fallback: used only for non-support concave/interior faces (like the inner
//   tube of a Torus ring) where vertices of the opposite side lie in front of the face plane.
@(private = "package")
_is_face_normal_pointing_outward :: proc(fi: int, fn, fc, c: [3]f32) -> bool {
	out_cand := fn if linalg.dot(fn, fc - c) >= 0 else -fn
	d_cand   := linalg.dot(out_cand, fc)
	is_outer_support := true
	for v in _mesh_ed.verts {
		if linalg.dot(out_cand, v) - d_cand > 0.015 {
			is_outer_support = false
			break
		}
	}
	if is_outer_support {
		return linalg.dot(fn, fc - c) >= -1e-4
	}

	if len(_mesh_ed.faces) >= 4 {
		// Perturb ray direction slightly to avoid grazing edges
		dir_pos := linalg.normalize0(fn + [3]f32{0.0013, 0.0017, 0.0011})
		dir_neg := -dir_pos
		ray_pos := engine.Ray{origin = fc + fn * 0.002, direction = dir_pos}
		ray_neg := engine.Ray{origin = fc - fn * 0.002, direction = dir_neg}
		hits_pos := 0
		hits_neg := 0
		for poly_f, fj in _mesh_ed.faces {
			if fj == fi do continue
			m := len(poly_f.verts)
			if m < 3 do continue
			v0 := _mesh_ed.verts[poly_f.verts[0]]
			for ti in 1 ..< m - 1 {
				v1 := _mesh_ed.verts[poly_f.verts[ti]]
				v2 := _mesh_ed.verts[poly_f.verts[ti + 1]]
				if t_p, ok_p := engine.ray_hit_triangle(ray_pos, v0, v1, v2); ok_p && t_p > 0.01 {
					hits_pos += 1
				}
				if t_n, ok_n := engine.ray_hit_triangle(ray_neg, v0, v1, v2); ok_n && t_n > 0.01 {
					hits_neg += 1
				}
			}
		}
		if (hits_pos % 2 == 0) && (hits_neg % 2 == 1) do return true
		if (hits_pos % 2 == 1) && (hits_neg % 2 == 0) do return false
	}
	return linalg.dot(fn, fc - c) >= -1e-4
}

// Ensures every face normal points outward away from the solid interior in O(F) time
// via Edge-Adjacency BFS winding propagation + Per-Component Signed-Volume orientation!
mesh_op_recalculate_outward_normals :: proc(commit := true) {
	_ensure_mesh_ed_init()
	fn := len(_mesh_ed.faces)
	vn := len(_mesh_ed.verts)
	if fn == 0 || vn == 0 {
		_rebuild_editable_mesh_gpu(commit = commit)
		return
	}

	Edge_Side :: struct {
		fi:  i32,
		fwd: bool,
	}
	Edge_Inc :: struct {
		sides: [2]Edge_Side,
		cnt:   u8,
	}
	edge_map := make(map[u64]Edge_Inc, fn * 3, context.temp_allocator)
	for f, fi in _mesh_ed.faces {
		m := len(f.verts)
		if m < 3 do continue
		for i in 0 ..< m {
			a := f.verts[i]
			b := f.verts[(i + 1) % m]
			if a == b || int(a) >= vn || int(b) >= vn do continue
			u := min(a, b)
			v := max(a, b)
			key := (u64(u) << 32) | u64(v)
			inc := edge_map[key]
			if inc.cnt < 2 {
				inc.sides[inc.cnt] = Edge_Side{fi = i32(fi), fwd = (a == u)}
			}
			if inc.cnt < 255 do inc.cnt += 1
			edge_map[key] = inc
		}
	}

	visited := make([]bool, fn, context.temp_allocator)
	flip := make([]bool, fn, context.temp_allocator)
	bfs := make([dynamic]int, 0, min(fn, 256), context.temp_allocator)
	comp := make([dynamic]int, 0, min(fn, 256), context.temp_allocator)

	for seed in 0 ..< fn {
		if visited[seed] || len(_mesh_ed.faces[seed].verts) < 3 do continue
		clear(&bfs)
		clear(&comp)
		visited[seed] = true
		append(&bfs, seed)
		append(&comp, seed)

		head := 0
		for head < len(bfs) {
			uf := bfs[head]
			head += 1
			f := _mesh_ed.faces[uf]
			m := len(f.verts)
			for i in 0 ..< m {
				a := f.verts[i]
				b := f.verts[(i + 1) % m]
				if a == b || int(a) >= vn || int(b) >= vn do continue
				u := min(a, b)
				v := max(a, b)
				inc, ok := edge_map[(u64(u) << 32) | u64(v)]
				if !ok || inc.cnt != 2 do continue

				s0 := inc.sides[0]
				s1 := inc.sides[1]
				self_side, nb_side: Edge_Side
				if s0.fi == i32(uf) && s1.fi != i32(uf) {
					self_side, nb_side = s0, s1
				} else if s1.fi == i32(uf) && s0.fi != i32(uf) {
					self_side, nb_side = s1, s0
				} else {
					continue
				}
				nf := int(nb_side.fi)
				if visited[nf] do continue

				eff_u := self_side.fwd != flip[uf]
				flip[nf] = (nb_side.fwd == eff_u)
				visited[nf] = true
				append(&bfs, nf)
				append(&comp, nf)
			}
		}

		// Compute component centroid, signed volume, and open-edge ratio
		c_comp := [3]f32{0, 0, 0}
		for fi in comp {
			_, fc_i := _face_normal_and_center(_mesh_ed.faces[fi])
			c_comp += fc_i
		}
		c_comp /= f32(max(len(comp), 1))

		vol6 := f32(0.0)
		out_dot_sum := f32(0.0)
		total_edges := 0
		open_edges := 0
		for fi in comp {
			f := _mesh_ed.faces[fi]
			m := len(f.verts)
			if m < 3 do continue
			for i in 0 ..< m {
				a := f.verts[i]
				b := f.verts[(i + 1) % m]
				if a == b do continue
				total_edges += 1
				u := min(a, b)
				v := max(a, b)
				if inc, ok := edge_map[(u64(u) << 32) | u64(v)]; ok && inc.cnt == 1 {
					open_edges += 1
				}
			}
			p0 := _mesh_ed.verts[f.verts[0]] - c_comp
			f_vol6 := f32(0.0)
			for ti in 1 ..< m - 1 {
				p1 := _mesh_ed.verts[f.verts[ti]] - c_comp
				p2 := _mesh_ed.verts[f.verts[ti + 1]] - c_comp
				f_vol6 += linalg.dot(p0, linalg.cross(p1, p2))
			}
			if flip[fi] do f_vol6 = -f_vol6
			vol6 += f_vol6

			fn_i, fc_i := _face_normal_and_center(f)
			if flip[fi] do fn_i = -fn_i
			out_dot_sum += linalg.dot(fn_i, fc_i - c_comp)
		}

		flip_comp := (vol6 < 0.0) if (open_edges * 4 <= total_edges && abs(vol6) > 1e-4) else (out_dot_sum < 0.0)
		if flip_comp {
			for fi in comp do flip[fi] = !flip[fi]
		}
	}

	for fi in 0 ..< fn {
		if !flip[fi] do continue
		f := &_mesh_ed.faces[fi]
		n := len(f.verts)
		for i in 0 ..< n / 2 {
			f.verts[i], f.verts[n - 1 - i] = f.verts[n - 1 - i], f.verts[i]
		}
		if len(f.uvs) == n {
			for i in 0 ..< n / 2 {
				f.uvs[i], f.uvs[n - 1 - i] = f.uvs[n - 1 - i], f.uvs[i]
			}
		}
	}
	_rebuild_editable_mesh_gpu(commit = commit)
}
// Intrudes the selected Face inward into the mesh (insets by `inset_ratio` if on a full outer wall face
// and pushes inward by `-abs(depth)` along the face normal or active World Axis Lock `X`/`Y`/`Z`) — creates
// recessed windows, vents, grilles, or automatically punches an open through-tunnel if `depth` reaches the opposite face!
mesh_op_intrude_selected_face :: proc(depth: f32, inset_ratio: f32, commit := true) {
	_ensure_mesh_ed_init()
	if _mesh_ed.selected_face < 0 || _mesh_ed.selected_face >= len(_mesh_ed.faces) do return

	f_idx := _mesh_ed.selected_face
	orig_f := _mesh_ed.faces[f_idx]
	if len(orig_f.verts) < 3 do return
	fn, fc := _face_normal_and_center(orig_f)
	drag_dir := fn
	if _mesh_ed.axis_lock == .X do drag_dir = {1, 0, 0} if fn.x >= 0 else {-1, 0, 0}
	if _mesh_ed.axis_lock == .Y do drag_dir = {0, 1, 0} if fn.y >= 0 else {0, -1, 0}
	if _mesh_ed.axis_lock == .Z do drag_dir = {0, 0, 1} if fn.z >= 0 else {0, 0, -1}

	ring_pts := make([][3]f32, len(orig_f.verts), context.temp_allocator)
	for vi, i in orig_f.verts {
		ring_pts[i] = _mesh_ed.verts[vi]
	}
	// Only inset if the face covers the full outer cross-section (avoid double-insetting if user already ran Inset!)
	if _face_ring_covers_full_cross_section(ring_pts, fn) {
		t_ins := clamp(inset_ratio, 0.08, 0.75)
		for &p in ring_pts {
			p = linalg.lerp(p, fc, t_ins)
		}
	}

	min_mesh_d := max(f32)
	max_mesh_d := -max(f32)
	for v in _mesh_ed.verts {
		d := linalg.dot(fn, v)
		min_mesh_d = min(min_mesh_d, d)
		max_mesh_d = max(max_mesh_d, d)
	}
	pushed_d := linalg.dot(fn, fc - drag_dir * abs(depth))
	is_through := (pushed_d <= min_mesh_d + 0.15)
	use_depth := abs(depth)
	if is_through {
		use_depth = max(use_depth, (max_mesh_d - min_mesh_d) + 0.25)
	}
	_carve_poly_prism_tunnel(ring_pts, fn, drag_dir, -use_depth, extend_exit = is_through, commit = commit)
}

// Blender-Style Edge Loop Cut (`Ctrl+R`): Splits all polygon faces straddling the plane `v[axis] = offset`
// into two clean faces WITHOUT deleting either side or adding internal caps, and selects the new ring vertices!
mesh_op_loop_cut :: proc(axis: int, offset: f32, commit := true) {
	_ensure_mesh_ed_init()
	if len(_mesh_ed.faces) == 0 do return
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	ax := clamp(axis, 0, 2)
	n := [3]f32{0, 0, 0}
	n[ax] = 1.0

	new_faces := make([dynamic]Editable_Poly_Face, 0, len(_mesh_ed.faces) * 2)
	for &f in _mesh_ed.faces {
		m := len(f.verts)
		if m < 3 {
			delete(f.verts)
			delete(f.uvs)
			continue
		}
		_ensure_face_uvs(&f)
		neg_loop := make([dynamic]u32, 0, m + 2)
		neg_uvs  := make([dynamic][2]f32, 0, m + 2)
		pos_loop := make([dynamic]u32, 0, m + 2)
		pos_uvs  := make([dynamic][2]f32, 0, m + 2)
		has_neg := false
		has_pos := false
		for vi in f.verts {
			d := linalg.dot(n, _mesh_ed.verts[vi]) - offset
			if d < -1e-4 do has_neg = true
			if d >  1e-4 do has_pos = true
		}
		if !has_neg || !has_pos {
			// Face lies strictly on one side of or coplanar with the cut plane: keep untouched once (never duplicate!).
			delete(neg_loop)
			delete(neg_uvs)
			delete(pos_loop)
			delete(pos_uvs)
			append(&new_faces, f)
			continue
		}
		for i in 0 ..< m {
			ni := (i + 1) % m
			ia := f.verts[i]
			ib := f.verts[ni]
			va := _mesh_ed.verts[ia]
			vb := _mesh_ed.verts[ib]
			uva := f.uvs[i]
			uvb := f.uvs[ni]
			da := linalg.dot(n, va) - offset
			db := linalg.dot(n, vb) - offset
			if da <= 1e-4 {
				append(&neg_loop, ia)
				append(&neg_uvs, uva)
			}
			if da >= -1e-4 {
				append(&pos_loop, ia)
				append(&pos_uvs, uva)
			}
			if (da < -1e-4 && db > 1e-4) || (da > 1e-4 && db < -1e-4) {
				t := clamp(da / (da - db), 0.0, 1.0)
				ipt := linalg.lerp(va, vb, t)
				iuv := linalg.lerp(uva, uvb, t)
				new_vi := u32(len(_mesh_ed.verts))
				append(&_mesh_ed.verts, ipt)
				append(&neg_loop, new_vi)
				append(&neg_uvs, iuv)
				append(&pos_loop, new_vi)
				append(&pos_uvs, iuv)
			}
		}
		delete(f.verts)
		delete(f.uvs)
		if len(neg_loop) >= 3 {
			append(&new_faces, Editable_Poly_Face{verts = neg_loop, uvs = neg_uvs, color = f.color})
		} else {
			delete(neg_loop)
			delete(neg_uvs)
		}
		if len(pos_loop) >= 3 {
			append(&new_faces, Editable_Poly_Face{verts = pos_loop, uvs = pos_uvs, color = f.color})
		} else {
			delete(pos_loop)
			delete(pos_uvs)
		}
	}
	delete(_mesh_ed.faces)
	_mesh_ed.faces = new_faces
	mesh_op_weld_vertices(0.005, commit = false)

	// Automatically select the newly cut edge-ring vertices so the user can immediately scale/move the loop!
	_mesh_ed.select_mode = .Vertex
	clear(&_mesh_ed.selected_verts)
	for v, vi in _mesh_ed.verts {
		if abs(v[ax] - offset) <= 0.015 {
			append(&_mesh_ed.selected_verts, u32(vi))
		}
	}
	_rebuild_editable_mesh_gpu(commit = commit)
}

// Mirrors all +X faces across X=0 to -X and welds centerline vertices (Blender Mirror Modifier for cars/props!)
mesh_op_mirror_x :: proc() {
	_ensure_mesh_ed_init()
	if len(_mesh_ed.faces) == 0 do return
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	orig_f_cnt := len(_mesh_ed.faces)
	for fi in 0 ..< orig_f_cnt {
		_ensure_face_uvs(&_mesh_ed.faces[fi])
		f := _mesh_ed.faces[fi]
		_, fc := _face_normal_and_center(f)
		if fc.x <= 0.02 do continue // Only mirror +X faces across X=0
		m := len(f.verts)
		mir_ring := make([dynamic]u32, m, context.temp_allocator)
		mir_uvs  := make([dynamic][2]f32, m, context.temp_allocator)
		for i in 0 ..< m {
			// Reverse winding order because reflection across X=0 flips handedness!
			src_k := m - 1 - i
			src_v := _mesh_ed.verts[f.verts[src_k]]
			mv := [3]f32{-src_v.x, src_v.y, src_v.z}
			if abs(src_v.x) < 0.04 {
				mv.x = 0
				_mesh_ed.verts[f.verts[src_k]].x = 0
			}
			idx := u32(len(_mesh_ed.verts))
			append(&_mesh_ed.verts, mv)
			mir_ring[i] = idx
			mir_uvs[i]  = f.uvs[src_k]
		}
		_add_poly_face(mir_ring[:], f.color, uvs = mir_uvs[:])
	}
	mesh_op_weld_vertices(0.04, commit = false, x_band_max = 0.05)
	mesh_op_recalculate_outward_normals()
}

// AutoCAD 3D Wireframe Skinner: Automatically finds closed 3-edge and 4-edge wireframe loops
// in `_mesh_ed.wire_edges` and skins them into polygon faces!
// Uses an O(E) wire-edge adjacency index + O(1) sorted face signature set so runtime depends
// strictly on wire-edge count E (`O(E * deg^2)`), never on total mesh vertex count V (`O(V^3 * E)`).
mesh_op_skin_wireframe_to_faces :: proc() {
	_ensure_mesh_ed_init()
	if len(_mesh_ed.wire_edges) < 3 do return

	edge_set := make(map[[2]u32]bool, len(_mesh_ed.wire_edges) * 2, context.temp_allocator)
	adj := make(map[u32][dynamic]u32, len(_mesh_ed.wire_edges), context.temp_allocator)
	add_adj :: proc(adj: ^map[u32][dynamic]u32, u, v: u32) {
		if nb, ok := &adj^[u]; ok {
			append(nb, v)
		} else {
			lst := make([dynamic]u32, 0, 6, context.temp_allocator)
			append(&lst, v)
			adj^[u] = lst
		}
	}
	for e in _mesh_ed.wire_edges {
		if e[0] == e[1] do continue
		a, b := min(e[0], e[1]), max(e[0], e[1])
		k := [2]u32{a, b}
		if k in edge_set do continue
		edge_set[k] = true
		add_adj(&adj, a, b)
		add_adj(&adj, b, a)
	}
	if len(edge_set) < 3 do return

	hash_sorted_loop :: proc(loop: []u32) -> u64 {
		tmp: [4]u32
		n := min(len(loop), 4)
		for i in 0 ..< n do tmp[i] = loop[i]
		// Insertion sort <= 4 elements
		for i in 1 ..< n {
			v := tmp[i]
			j := i - 1
			for j >= 0 && tmp[j] > v {
				tmp[j + 1] = tmp[j]
				j -= 1
			}
			tmp[j + 1] = v
		}
		h := u64(0xcbf29ce484222325) ~ u64(n)
		for i in 0 ..< n {
			h = (h ~ u64(tmp[i])) * 0x100000001b3
		}
		return h
	}
	face_sigs := make(map[u64]bool, len(_mesh_ed.faces) * 2 + 16, context.temp_allocator)
	for f in _mesh_ed.faces {
		if len(f.verts) == 3 || len(f.verts) == 4 {
			face_sigs[hash_sorted_loop(f.verts[:])] = true
		}
	}

	// 1. Skin 3-edge triangles (`a < b < c`, O(E * avg_deg))
	for ek in edge_set {
		a, b := ek[0], ek[1]
		nb_a := adj[a]
		for c in nb_a {
			if c <= b do continue
			bc := [2]u32{b, c}
			if bc in edge_set {
				tri := [3]u32{a, b, c}
				sig := hash_sorted_loop(tri[:])
				if !(sig in face_sigs) {
					face_sigs[sig] = true
					_add_poly_face(tri[:])
				}
			}
		}
	}

	// 2. Skin chordless 4-edge quads (`a - b - c - d - a` with `a` minimum and `b < d`, O(E * avg_deg^2))
	for a, nb_a in adj {
		na := len(nb_a)
		if na < 2 do continue
		for i in 0 ..< na {
			b := nb_a[i]
			if b <= a do continue
			for j in 0 ..< na {
				d := nb_a[j]
				if d <= b do continue
				// Skip if diagonal (b, d) exists
				bd := [2]u32{b, d}
				if bd in edge_set do continue
				nb_b := adj[b]
				for c in nb_b {
					if c <= a || c == d do continue
					cd := [2]u32{min(c, d), max(c, d)}
					if !(cd in edge_set) do continue
					// Skip if diagonal (a, c) exists
					ac := [2]u32{a, c}
					if ac in edge_set do continue
					quad := [4]u32{a, b, c, d}
					sig := hash_sorted_loop(quad[:])
					if !(sig in face_sigs) {
						face_sigs[sig] = true
						_add_poly_face(quad[:])
					}
				}
			}
		}
	}
	mesh_op_recalculate_outward_normals()
}

// Unreal `PlnCut`: Slices the editable mesh cleanly across a 3D plane (`axis`: 0=X, 1=Y, 2=Z at `offset`)
// and automatically caps the sliced cross-section!
mesh_op_plane_cut :: proc(axis: int, offset: f32, keep_neg: bool) {
	_ensure_mesh_ed_init()
	if len(_mesh_ed.faces) == 0 do return
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	ax := clamp(axis, 0, 2)
	n := [3]f32{0, 0, 0}
	n[ax] = 1.0 if keep_neg else -1.0
	d_plane := offset if keep_neg else -offset

	new_faces := make([dynamic]Editable_Poly_Face, 0, len(_mesh_ed.faces) + 2)
	for &f in _mesh_ed.faces {
		m := len(f.verts)
		if m < 3 {
			delete(f.verts)
			delete(f.uvs)
			continue
		}
		_ensure_face_uvs(&f)
		clipped     := make([dynamic]u32, 0, m + 2)
		clipped_uvs := make([dynamic][2]f32, 0, m + 2)
		for i in 0 ..< m {
			ni := (i + 1) % m
			ia := f.verts[i]
			ib := f.verts[ni]
			va := _mesh_ed.verts[ia]
			vb := _mesh_ed.verts[ib]
			uva := f.uvs[i]
			uvb := f.uvs[ni]
			da := linalg.dot(n, va) - d_plane
			db := linalg.dot(n, vb) - d_plane
			if da <= 1e-4 {
				append(&clipped, ia)
				append(&clipped_uvs, uva)
			}
			if (da <= 1e-4 && db > 1e-4) || (da > 1e-4 && db <= 1e-4) {
				t := clamp(da / (da - db), 0.0, 1.0)
				ipt := linalg.lerp(va, vb, t)
				iuv := linalg.lerp(uva, uvb, t)
				new_vi := u32(len(_mesh_ed.verts))
				append(&_mesh_ed.verts, ipt)
				append(&clipped, new_vi)
				append(&clipped_uvs, iuv)
			}
		}
		delete(f.verts)
		delete(f.uvs)
		if len(clipped) >= 3 {
			append(&new_faces, Editable_Poly_Face{verts = clipped, uvs = clipped_uvs, color = f.color})
		} else {
			delete(clipped)
			delete(clipped_uvs)
		}
	}
	delete(_mesh_ed.faces)
	_mesh_ed.faces = new_faces
	mesh_op_weld_vertices(0.01, commit = false)
	mesh_op_close_open_holes()
}
// Saves the current `Editable_Poly_Mesh` to disk as both a binary glTF 2.0 `.glb` (`assets/meshes/<name>.glb`)
// and Wavefront `.obj` (`assets/meshes/<name>.obj`), refreshes `AssetDB`, and binds `mf.mesh` to the saved disk asset!
mesh_op_save_to_disk :: proc(custom_name: string = "") -> (saved_glb_path: string, ok: bool) {
	_ensure_mesh_ed_init()
	if len(_mesh_ed.verts) < 3 || len(_mesh_ed.faces) < 1 do return "", false

	w := engine.ctx_world()
	raw_name := custom_name
	if len(raw_name) == 0 && w != nil && _mesh_ed.target_owner != {} {
		if t := engine.pool_get(&w.transforms, engine.Handle(_mesh_ed.target_owner)); t != nil && len(t.name) > 0 {
			raw_name = t.name
		}
	}
	if len(raw_name) == 0 do raw_name = "CAD_Custom_Mesh"

	safe_name := engine.sanitize_filename_segment(raw_name, "CAD_Custom_Mesh", context.temp_allocator)
	if !engine.path_is_writable_in_active_project("assets/meshes") {
		_mesh_ed.save_status = "Blocked: assets/meshes is outside active project"
		return "", false
	}
	obj_path := fmt.tprintf("assets/meshes/%s.obj", safe_name)
	if !engine.path_is_writable_in_active_project(obj_path) {
		_mesh_ed.save_status = "Blocked: target mesh path is outside active project"
		return "", false
	}
	_ = os.make_directory_all("assets/meshes")

	// Build flat indexed GPU vertices & triangles
	verts_arr := make([dynamic]gfx.Vertex, 0, len(_mesh_ed.faces) * 4, context.temp_allocator)
	ind_arr   := make([dynamic]u32, 0, len(_mesh_ed.faces) * 6, context.temp_allocator)

	for &f in _mesh_ed.faces {
		if len(f.verts) < 3 do continue
		_ensure_face_uvs(&f)
		fn, _ := _face_normal_and_center(f)
		base_v := u32(len(verts_arr))
		for vi, corner_i in f.verts {
			if int(vi) >= len(_mesh_ed.verts) do continue
			p := _mesh_ed.verts[vi]
			uv := f.uvs[corner_i] if corner_i < len(f.uvs) else [2]f32{0, 0}
			append(&verts_arr, gfx.Vertex{position = p, normal = fn, uv = uv, color = f.color})
		}
		tri_n := u32(len(f.verts) - 2)
		for t in 0 ..< tri_n {
			append(&ind_arr, base_v, base_v + t + 1, base_v + t + 2)
		}
	}
	if len(verts_arr) < 3 || len(ind_arr) < 3 do return "", false

	// 1. Write Wavefront `.obj` file atomically (preserves N-gon/Quad topology and UVs for Blender/Maya)
	obj_sb := strings.builder_make(0, 4096, context.temp_allocator)
	fmt.sbprintf(&obj_sb, "# Haati CAD Mesh Export: %s\no %s\n", safe_name, safe_name)
	for v in _mesh_ed.verts {
		fmt.sbprintf(&obj_sb, "v %.6f %.6f %.6f\n", v.x, v.y, v.z)
	}
	for f in _mesh_ed.faces {
		for uv in f.uvs {
			fmt.sbprintf(&obj_sb, "vt %.6f %.6f\n", uv.x, uv.y)
		}
	}
	for f in _mesh_ed.faces {
		if len(f.verts) < 3 do continue
		fn, _ := _face_normal_and_center(f)
		fmt.sbprintf(&obj_sb, "vn %.6f %.6f %.6f\n", fn.x, fn.y, fn.z)
	}
	vt_counter := 1
	for f, fi in _mesh_ed.faces {
		if len(f.verts) < 3 do continue
		fmt.sbprintf(&obj_sb, "f")
		for vi in f.verts {
			fmt.sbprintf(&obj_sb, " %d/%d/%d", int(vi) + 1, vt_counter, fi + 1)
			vt_counter += 1
		}
		fmt.sbprintf(&obj_sb, "\n")
	}
	_ = engine.os_write_file_atomic(obj_path, obj_sb.buf[:])

	// 2. Write standard binary glTF 2.0 `.glb` atomically via shared jailed engine exporter & refresh AssetDB
	glb_path, disk_guid, saved_ok := engine.mesh_save_glb_to_project(safe_name, verts_arr[:], ind_arr[:], context.temp_allocator)
	if !saved_ok {
		_mesh_ed.save_status = "Failed to write .glb to assets/meshes/"
		return "", false
	}

	if !engine.asset_guid_is_empty(disk_guid) {
		if w != nil && _mesh_ed.target_owner != {} {
			if _, mf := engine.transform_get_comp(_mesh_ed.target_owner, engine.MeshFilter); mf != nil {
				mf.mesh = engine.PPtr{guid = disk_guid, local_id = 0}
				_mesh_ed.orig_mesh_pptr = mf.mesh
				_mesh_ed.has_orig_mesh  = true
			}
		}
	}
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	@(static) status_buf: [192]u8
	_mesh_ed.save_status = fmt.bprintf(status_buf[:], "Saved: %s (+ .obj)", glb_path)
	return glb_path, true
}

// Auto-persists any transient RAM-only CAD/UV procedural meshes (`0x4D45_5348`) in the active
// scene to disk `.glb` assets right before `scene_save`, preventing silent mesh loss on reload.
@(private = "package")
_cad_persist_edited_procedural_meshes_before_save :: proc() {
	w := engine.ctx_world()
	s := engine.sm_scene_get_active()
	if w == nil || s == nil do return
	if !engine.path_is_writable_in_active_project("assets/meshes") do return

	it := engine.pool_iterator(&w.transforms)
	for t, h in engine.pool_next(&it) {
		if t.scene != s do continue
		th := engine.Transform_Handle(h)
		th.type_key = .Transform
		_, mf := engine.transform_get_comp(th, engine.MeshFilter)
		if mf == nil || engine.asset_guid_is_empty(mf.mesh.guid) do continue
		if mf.mesh.guid != cad_csg.make_procedural_guid(th, 0x4D45_5348) do continue
		if _, has_disk := engine.asset_db_get_path(uuid.Identifier(mf.mesh.guid)); has_disk do continue
		cpu_verts, cpu_inds, ok := engine.mesh_read_cpu_geometry(mf, context.temp_allocator)
		if !ok || len(cpu_verts) < 3 || len(cpu_inds) < 3 do continue

		raw_name := len(t.name) > 0 ? t.name : "CAD_Edited_Mesh"
		safe_name := engine.sanitize_filename_segment(raw_name, "CAD_Edited_Mesh", context.temp_allocator)
		asset_name := fmt.tprintf("%s_%d", safe_name, u64(t.local_id))
		_, disk_guid, saved_ok := engine.mesh_save_glb_to_project(asset_name, cpu_verts, cpu_inds, context.temp_allocator)
		if saved_ok && !engine.asset_guid_is_empty(disk_guid) {
			mf.mesh = engine.PPtr{guid = disk_guid, local_id = 0}
			if th == _mesh_ed.target_owner && len(_mesh_ed.undo_stack) == 0 {
				_mesh_ed.orig_mesh_pptr = mf.mesh
				_mesh_ed.has_orig_mesh  = true
			}
		}
	}
}

// Raycasts against the active `Editable_Poly_Mesh` (`_mesh_ed.target_owner`) in World Space,
// returning the closest hit position, outward world normal, and ray distance `t`.
@(private = "package")
raycast_editable_poly_mesh_world :: proc(ray: engine.Ray) -> (hit_pos, hit_norm: [3]f32, hit_t: f32, ok: bool) {
	_ensure_mesh_ed_init()
	w := engine.ctx_world()
	if w == nil do return {}, {}, max(f32), false
	if sel := engine.inspector_active_selection(); sel != {} && engine.pool_valid(&w.transforms, engine.Handle(sel)) {
		if _, csg_v := engine.transform_get_comp(sel, cad_csg.CSGVolume); csg_v != nil && csg_v.enabled {
			return {}, {}, max(f32), false
		}
	}
	_sync_mesh_editor_with_selection()
	if _mesh_ed.target_owner == {} || !engine.pool_valid(&w.transforms, engine.Handle(_mesh_ed.target_owner)) ||
	   len(_mesh_ed.verts) == 0 || len(_mesh_ed.faces) == 0 {
		return {}, {}, max(f32), false
	}
	// If the entity has an active CSGVolume, let CSG raycasting handle it instead
	if _, csg_v := engine.transform_get_comp(_mesh_ed.target_owner, cad_csg.CSGVolume); csg_v != nil && csg_v.enabled {
		return {}, {}, max(f32), false
	}

	model, inv := _mesh_model()
	if len(_mesh_ed.verts) > 0 {
		w_first := _xf_point(model, _mesh_ed.verts[0])
		w_min := w_first
		w_max := w_first
		for vi in 1 ..< len(_mesh_ed.verts) {
			wp := _xf_point(model, _mesh_ed.verts[vi])
			w_min = linalg.min(w_min, wp)
			w_max = linalg.max(w_max, wp)
		}
		w_min -= {0.02, 0.02, 0.02}
		w_max += {0.02, 0.02, 0.02}
		t_min := f32(0.0)
		t_max := max(f32)
		for axis in 0 ..< 3 {
			d := ray.direction[axis]
			if abs(d) < 1e-8 {
				if ray.origin[axis] < w_min[axis] || ray.origin[axis] > w_max[axis] {
					return {}, {}, max(f32), false
				}
			} else {
				inv_d := 1.0 / d
				t1 := (w_min[axis] - ray.origin[axis]) * inv_d
				t2 := (w_max[axis] - ray.origin[axis]) * inv_d
				if t1 > t2 do t1, t2 = t2, t1
				t_min = max(t_min, t1)
				t_max = min(t_max, t2)
				if t_min > t_max {
					return {}, {}, max(f32), false
				}
			}
		}
	}

	best_t := max(f32)
	best_n := [3]f32{0, 1, 0}
	normal_mat := linalg.transpose(inv)

	for poly_f in _mesh_ed.faces {
		m := len(poly_f.verts)
		if m < 3 do continue
		v0_w := _xf_point(model, _mesh_ed.verts[poly_f.verts[0]])
		fn_l, _ := _face_normal_and_center(poly_f)
		fn_w := linalg.normalize0(_xf_vec(normal_mat, fn_l))
		for ti in 1 ..< m - 1 {
			v1_w := _xf_point(model, _mesh_ed.verts[poly_f.verts[ti]])
			v2_w := _xf_point(model, _mesh_ed.verts[poly_f.verts[ti + 1]])
			if t_hit, hit_ok := engine.ray_hit_triangle(ray, v0_w, v1_w, v2_w); hit_ok && t_hit > 0.01 && t_hit < best_t {
				best_t = t_hit
				best_n = fn_w
			}
		}
	}
	if best_t < max(f32) {
		return ray.origin + ray.direction * best_t, best_n, best_t, true
	}
	return {}, {}, max(f32), false
}

// Applies a Soft Deformer impulse (`Dent_Inward`, `Bulge_Outward`, `Shockwave_Ripple`, `Twist_Shear`)
// directly to the vertices of the active `Editable_Poly_Mesh`, automatically subdividing any large
// low-poly face under the brush so even a simple 8-vert box mesh dents smoothly, and commits to Undo!
@(private = "package")
apply_soft_deform_to_editable_poly_mesh :: proc(
	world_pos:  [3]f32,
	world_norm: [3]f32,
	radius:     f32,
	amplitude:  f32,
	mode:       cad_csg.CSG_Soft_Deform_Mode,
) -> int {
	_ensure_mesh_ed_init()
	_sync_mesh_editor_with_selection()
	w := engine.ctx_world()
	if w == nil || _mesh_ed.target_owner == {} || !engine.pool_valid(&w.transforms, engine.Handle(_mesh_ed.target_owner)) ||
	   len(_mesh_ed.verts) == 0 {
		return 0
	}

	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	model, inv := _mesh_model()
	tw_poly := engine.transform_world(_mesh_ed.target_owner)
	min_s := max(min(abs(tw_poly.scale.x), min(abs(tw_poly.scale.y), abs(tw_poly.scale.z))), f32(1e-4))
	local_pos  := _xf_point(inv, world_pos)
	local_norm := linalg.normalize0((linalg.transpose(model) * [4]f32{world_norm.x, world_norm.y, world_norm.z, 0.0}).xyz)
	if linalg.length2(local_norm) < 0.25 do local_norm = {0, 1, 0}
	r_loc := max(radius / min_s, 0.05)
	n_scale := max(linalg.length(local_norm * tw_poly.scale), f32(1e-4))
	local_amp := amplitude / n_scale

	// If any face near `local_pos` has long coarse edges (`> r_loc * 0.45`), perform up to 2 passes
	// of watertight 1-to-4 edge+centroid subdivision (sharing edge midpoint vertices across adjacent faces
	// and stitching shared midpoints into un-subdivided boundary neighbors so no cracks or T-junctions open!).
	subdivided_any := false
	for _ in 0 ..< 2 {
		if len(_mesh_ed.faces) >= 1200 do break
		orig_face_n := len(_mesh_ed.faces)
		kept_unsplit := orig_face_n
		split_any := false
		edge_mid := make(map[[2]u32]u32, 64, context.temp_allocator)
		get_or_create_mid :: proc(u, v: u32, edge_mid: ^map[[2]u32]u32) -> u32 {
			ek := [2]u32{min(u, v), max(u, v)}
			if mi, ok := edge_mid^[ek]; ok do return mi
			mi := u32(len(_mesh_ed.verts))
			append(&_mesh_ed.verts, (_mesh_ed.verts[u] + _mesh_ed.verts[v]) * 0.5)
			edge_mid^[ek] = mi
			return mi
		}
		for fi := orig_face_n - 1; fi >= 0; fi -= 1 {
			f := _mesh_ed.faces[fi]
			m := len(f.verts)
			if m < 3 do continue
			_, fc := _face_normal_and_center(f)
			r_lim := r_loc * 1.25
			if linalg.length2(fc - local_pos) > r_lim * r_lim do continue
			max_edge_sq: f32 = 0.0
			for i in 0 ..< m {
				va := _mesh_ed.verts[f.verts[i]]
				vb := _mesh_ed.verts[f.verts[(i + 1) % m]]
				max_edge_sq = max(max_edge_sq, linalg.length2(vb - va))
			}
			split_thresh := max(r_loc * 0.42, 0.28)
			if max_edge_sq > split_thresh * split_thresh {
				ring := make([]u32, m, context.temp_allocator)
				copy(ring, f.verts[:])
				has_uvs := len(f.uvs) == m
				ring_uvs: [][2]f32 = nil
				if has_uvs {
					ring_uvs = make([][2]f32, m, context.temp_allocator)
					copy(ring_uvs, f.uvs[:])
				}
				f_col := f.color
				delete(_mesh_ed.faces[fi].verts)
				if _mesh_ed.faces[fi].uvs != nil do delete(_mesh_ed.faces[fi].uvs)
				ordered_remove(&_mesh_ed.faces, fi)
				kept_unsplit -= 1

				if m == 3 {
					// 1-to-4 triangle midpoint subdivision with shared edge midpoints
					v0, v1, v2 := ring[0], ring[1], ring[2]
					m01 := get_or_create_mid(v0, v1, &edge_mid)
					m12 := get_or_create_mid(v1, v2, &edge_mid)
					m20 := get_or_create_mid(v2, v0, &edge_mid)
					if has_uvs {
						u0, u1, u2 := ring_uvs[0], ring_uvs[1], ring_uvs[2]
						um01, um12, um20 := (u0 + u1) * 0.5, (u1 + u2) * 0.5, (u2 + u0) * 0.5
						_add_poly_face({v0,  m01, m20}, f_col, {u0,   um01, um20})
						_add_poly_face({m01, v1,  m12}, f_col, {um01, u1,   um12})
						_add_poly_face({m20, m12, v2},  f_col, {um20, um12, u2})
						_add_poly_face({m01, m12, m20}, f_col, {um01, um12, um20})
					} else {
						_add_poly_face({v0,  m01, m20}, f_col)
						_add_poly_face({m01, v1,  m12}, f_col)
						_add_poly_face({m20, m12, v2},  f_col)
						_add_poly_face({m01, m12, m20}, f_col)
					}
				} else {
					// 1-to-m quad/polygon subdivision using shared edge midpoints + centroid
					c_vi := u32(len(_mesh_ed.verts))
					append(&_mesh_ed.verts, fc)
					mids := make([]u32, m, context.temp_allocator)
					for i in 0 ..< m {
						u := ring[i]
						v := ring[(i + 1) % m]
						mids[i] = get_or_create_mid(u, v, &edge_mid)
					}
					c_uv: [2]f32
					if has_uvs {
						for uv in ring_uvs do c_uv += uv
						c_uv /= f32(m)
					}
					for i in 0 ..< m {
						prev_i := (i - 1 + m) % m
						next_i := (i + 1) % m
						prev_m := mids[prev_i]
						curr_v := ring[i]
						curr_m := mids[i]
						if has_uvs {
							pm_uv := (ring_uvs[prev_i] + ring_uvs[i]) * 0.5
							cm_uv := (ring_uvs[i] + ring_uvs[next_i]) * 0.5
							_add_poly_face({prev_m, curr_v, curr_m, c_vi}, f_col, {pm_uv, ring_uvs[i], cm_uv, c_uv})
						} else {
							_add_poly_face({prev_m, curr_v, curr_m, c_vi}, f_col)
						}
					}
				}
				split_any = true
				subdivided_any = true
			}
		}
		if !split_any do break
		// Stitch any shared edge midpoints into adjacent un-subdivided faces so the mesh stays 100% watertight.
		for fi in 0 ..< kept_unsplit {
			fa := &_mesh_ed.faces[fi]
			if len(fa.verts) < 3 do continue
			for e := 0; e < len(fa.verts); e += 1 {
				old_n := len(fa.verts)
				next_e := (e + 1) % old_n
				u := fa.verts[e]
				v := fa.verts[next_e]
				if mi, ok := edge_mid[[2]u32{min(u, v), max(u, v)}]; ok {
					dup := false
					for ev in fa.verts {
						if ev == mi { dup = true; break }
					}
					if !dup {
						has_uvs := len(fa.uvs) == old_n
						inject_at(&fa.verts, e + 1, mi)
						if has_uvs {
							inject_at(&fa.uvs, e + 1, (fa.uvs[e] + fa.uvs[next_e]) * 0.5)
						}
						e += 1
					}
				}
			}
		}
	}

	stamp := [1]cad_csg.CSG_Soft_Deform_Stamp{{
		local_pos     = local_pos,
		local_normal  = local_norm,
		radius        = r_loc,
		plastic_depth = local_amp,
		elastic_depth = 0.0,
		elastic_vel   = 0.0,
		mode          = mode,
	}}

	moved_verts := 0
	for vi in 0 ..< len(_mesh_ed.verts) {
		disp, _ := cad_csg.csg_eval_soft_deform_offset(stamp[:], _mesh_ed.verts[vi])
		if linalg.length2(disp) > 1e-6 {
			_mesh_ed.verts[vi] += disp
			moved_verts += 1
		}
	}

	if moved_verts > 0 || subdivided_any {
		// Record mesh undo snapshot while keeping `_rebuild_editable_mesh_gpu(commit = false)` fast (skips CSG compliance dry-run).
		_rebuild_editable_mesh_gpu(commit = false)
		_history_commit()
		if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	}
	return moved_verts
}
