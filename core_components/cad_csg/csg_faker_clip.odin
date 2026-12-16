package cad_csg

// Faker CSG 26-DOP / voxel-SDF / 2D ear-clipping mesh clipper, async worker & render collectors.

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:sync"
import "core:time"
import engine "haati:engine"
import gfx "haati:engine/gfx"

// Procedural GPU mesh GUID for clipped inner mesh `A` of a Faker CSG (`salt = 9`)
make_faker_clipped_guid :: #force_inline proc(tH: engine.Transform_Handle) -> engine.Asset_GUID {
	return make_procedural_guid(tH, 9)
}

// Procedural GPU mesh GUID for clipped interior cut cap `B` inside `A` of a Faker CSG (`salt = 10`)
make_faker_cut_cap_guid :: #force_inline proc(tH: engine.Transform_Handle) -> engine.Asset_GUID {
	return make_procedural_guid(tH, 10)
}

// Canonical 2D Sutherland-Hodgman half-plane clipper used by faker cap slicing.
// Keeps the side `dot(p - origin, normal) * sign <= eps` (with `sign = +1` when `keep_le`, `-1` otherwise).
@(private = "package")
_clip_poly_2d_halfplane :: proc(
	pts:     [][2]f32,
	origin:  [2]f32,
	normal:  [2]f32,
	keep_le: bool,
	eps:     f32,
	out:     ^[dynamic][2]f32,
) {
	clear(out)
	n := len(pts)
	if n < 3 do return
	sign: f32 = 1.0 if keep_le else -1.0

	prev := pts[n - 1]
	prev_d := linalg.dot(prev - origin, normal) * sign
	prev_in := prev_d <= eps
	for i in 0 ..< n {
		cur := pts[i]
		cur_d := linalg.dot(cur - origin, normal) * sign
		cur_in := cur_d <= eps
		if cur_in {
			if !prev_in {
				denom := prev_d - cur_d
				t := clamp(prev_d / denom, 0.0, 1.0) if abs(denom) > 1e-9 else f32(0.5)
				append(out, prev + (cur - prev) * t)
			}
			append(out, cur)
		} else if prev_in {
			denom := prev_d - cur_d
			t := clamp(prev_d / denom, 0.0, 1.0) if abs(denom) > 1e-9 else f32(0.5)
			append(out, prev + (cur - prev) * t)
		}
		prev = cur
		prev_d = cur_d
		prev_in = cur_in
	}
}

// Sutherland-Hodgman polygon clipper for `[]gfx.Vertex` against half-space `dot(plane.normal, v.position) - plane.dist <= 1e-4`.
@(private = "package")
_clip_vertex_poly_by_plane :: proc(poly_in: []gfx.Vertex, plane: CSG_Plane, poly_out: ^[dynamic]gfx.Vertex) {
	clear(poly_out)
	n := len(poly_in)
	if n < 3 do return

	EPS :: f32(1e-4)
	prev := poly_in[n - 1]
	prev_d := linalg.dot(plane.normal, prev.position) - plane.dist
	prev_in := prev_d <= EPS

	for i in 0 ..< n {
		curr := poly_in[i]
		curr_d := linalg.dot(plane.normal, curr.position) - plane.dist
		curr_in := curr_d <= EPS

		if curr_in {
			if !prev_in {
				denom := prev_d - curr_d
				t := clamp(prev_d / denom, 0.0, 1.0) if abs(denom) > 1e-8 else 0.5
				append(poly_out, _lerp_gfx_vertex(prev, curr, t))
			}
			append(poly_out, curr)
		} else if prev_in {
			denom := prev_d - curr_d
			t := clamp(prev_d / denom, 0.0, 1.0) if abs(denom) > 1e-8 else 0.5
			append(poly_out, _lerp_gfx_vertex(prev, curr, t))
		}

		prev    = curr
		prev_d  = curr_d
		prev_in = curr_in
	}
}

@(private = "package")
_build_unit_cube_fallback_geometry :: proc(alloc := context.temp_allocator) -> (verts: []gfx.Vertex, inds: []u32) {
	v := make([]gfx.Vertex, 24, alloc)
	idx := make([]u32, 36, alloc)
	col := [4]u8{225, 232, 245, 255}
	faces := [6]struct {
		n:   [3]f32,
		pts: [4][3]f32,
	}{
		{{ 0,  1,  0}, {{-0.5,  0.5, -0.5}, {-0.5,  0.5,  0.5}, { 0.5,  0.5,  0.5}, { 0.5,  0.5, -0.5}}},
		{{ 0, -1,  0}, {{-0.5, -0.5, -0.5}, { 0.5, -0.5, -0.5}, { 0.5, -0.5,  0.5}, {-0.5, -0.5,  0.5}}},
		{{ 0,  0,  1}, {{-0.5, -0.5,  0.5}, { 0.5, -0.5,  0.5}, { 0.5,  0.5,  0.5}, {-0.5,  0.5,  0.5}}},
		{{ 0,  0, -1}, {{-0.5, -0.5, -0.5}, {-0.5,  0.5, -0.5}, { 0.5,  0.5, -0.5}, { 0.5, -0.5, -0.5}}},
		{{ 1,  0,  0}, {{ 0.5, -0.5, -0.5}, { 0.5,  0.5, -0.5}, { 0.5,  0.5,  0.5}, { 0.5, -0.5,  0.5}}},
		{{-1,  0,  0}, {{-0.5, -0.5, -0.5}, {-0.5, -0.5,  0.5}, {-0.5,  0.5,  0.5}, {-0.5,  0.5, -0.5}}},
	}
	uvs := [4][2]f32{{0, 0}, {1, 0}, {1, 1}, {0, 1}}
	for f, fi in faces {
		b := u32(fi * 4)
		for k in 0 ..< 4 {
			v[int(b) + k] = gfx.Vertex{position = f.pts[k], normal = f.n, uv = uvs[k], color = col}
		}
		bi := fi * 6
		idx[bi + 0], idx[bi + 1], idx[bi + 2] = b + 0, b + 1, b + 2
		idx[bi + 3], idx[bi + 4], idx[bi + 5] = b + 0, b + 2, b + 3
	}
	return v, idx
}

// Canonical 26-DOP unit direction vectors (6 axial, 12 edge-diagonals, 8 distinct corner octants).
@(private = "package")
_CSG_DOP26_S2 :: f32(0.70710678)
@(private = "package")
_CSG_DOP26_S3 :: f32(0.57735027)
CSG_DOP26_DIRS :: [26][3]f32{
	{+1,  0,  0}, {-1,  0,  0},
	{ 0, +1,  0}, { 0, -1,  0},
	{ 0,  0, +1}, { 0,  0, -1},
	{+_CSG_DOP26_S2, +_CSG_DOP26_S2,  0}, {-_CSG_DOP26_S2, +_CSG_DOP26_S2,  0},
	{+_CSG_DOP26_S2, -_CSG_DOP26_S2,  0}, {-_CSG_DOP26_S2, -_CSG_DOP26_S2,  0},
	{+_CSG_DOP26_S2,  0, +_CSG_DOP26_S2}, {-_CSG_DOP26_S2,  0, +_CSG_DOP26_S2},
	{+_CSG_DOP26_S2,  0, -_CSG_DOP26_S2}, {-_CSG_DOP26_S2,  0, -_CSG_DOP26_S2},
	{ 0, +_CSG_DOP26_S2, +_CSG_DOP26_S2}, { 0, -_CSG_DOP26_S2, +_CSG_DOP26_S2},
	{ 0, +_CSG_DOP26_S2, -_CSG_DOP26_S2}, { 0, -_CSG_DOP26_S2, -_CSG_DOP26_S2},
	{+_CSG_DOP26_S3, +_CSG_DOP26_S3, +_CSG_DOP26_S3}, {-_CSG_DOP26_S3, +_CSG_DOP26_S3, +_CSG_DOP26_S3},
	{+_CSG_DOP26_S3, -_CSG_DOP26_S3, +_CSG_DOP26_S3}, {-_CSG_DOP26_S3, -_CSG_DOP26_S3, +_CSG_DOP26_S3},
	{+_CSG_DOP26_S3, +_CSG_DOP26_S3, -_CSG_DOP26_S3}, {-_CSG_DOP26_S3, +_CSG_DOP26_S3, -_CSG_DOP26_S3},
	{+_CSG_DOP26_S3, -_CSG_DOP26_S3, -_CSG_DOP26_S3}, {-_CSG_DOP26_S3, -_CSG_DOP26_S3, -_CSG_DOP26_S3},
}

// Clips a single leaf triangle against `sd <= 0` using Sutherland-Hodgman and emits fan triangles.
@(private = "package")
_vox_clip_tri_leaf :: proc(
	v0, v1, v2: gfx.Vertex,
	s0, s1, s2: f32,
	out_v:      ^[dynamic]gfx.Vertex,
	out_i:      ^[dynamic]u32,
) {
	if s0 > 0.0 && s1 > 0.0 && s2 > 0.0 {
		return
	}
	if s0 <= 0.0 && s1 <= 0.0 && s2 <= 0.0 {
		bv := u32(len(out_v^))
		append(out_v, v0, v1, v2)
		append(out_i, bv, bv + 1, bv + 2)
		return
	}
	in_verts := [3]gfx.Vertex{v0, v1, v2}
	in_sds   := [3]f32{s0, s1, s2}
	clipped_poly: [6]gfx.Vertex
	poly_len := 0
	for ei in 0 ..< 3 {
		ej := (ei + 1) % 3
		va, sa := in_verts[ei], in_sds[ei]
		vb, sb := in_verts[ej], in_sds[ej]
		a_in := sa <= 0.0
		b_in := sb <= 0.0
		if a_in && b_in {
			clipped_poly[poly_len] = vb
			poly_len += 1
		} else if a_in && !b_in {
			denom := sa - sb
			t := sa / denom if abs(denom) > 1e-6 else 0.5
			clipped_poly[poly_len] = _lerp_gfx_vertex(va, vb, t)
			poly_len += 1
		} else if !a_in && b_in {
			denom := sa - sb
			t := sa / denom if abs(denom) > 1e-6 else 0.5
			clipped_poly[poly_len] = _lerp_gfx_vertex(va, vb, t)
			poly_len += 1
			clipped_poly[poly_len] = vb
			poly_len += 1
		}
	}
	if poly_len >= 3 {
		bv := u32(len(out_v^))
		for k in 0 ..< poly_len {
			append(out_v, clipped_poly[k])
		}
		for k in 0 ..< u32(poly_len - 2) {
			append(out_i, bv, bv + k + 1, bv + k + 2)
		}
	}
}

// Builds & uploads the clipped geometry for a **Faker CSG** (`vol.is_faker_mesh == true`):
//   1. **Rule 1 (`A` inside `B` -> render `A`)**:
//      Clips the triangles of inner visual mesh `A` (`vol.faker_mesh_guid`, transformed by `faker_mesh_offset`,
//      `faker_mesh_rot_deg`, `faker_mesh_scale`) against the active convex hulls of outer CSG collider `B` (`vol`).
//      Uploaded to `make_faker_clipped_guid(vol.owner)`.
//   2. **Rule 2 (`B` inside `A` -> render that part as `B`)**:
//      When `vol.faker_render_cut_interior` is enabled, takes any boundary triangle of `B` whose plane cuts
//      strictly through the interior of `A` (where `A` has vertices on BOTH the front `+` and back `-` sides of the plane,
//      such as a 2-Point Slice plane or a Geo-Mod blast crater), clips it against the 26-DOP convex support planes of `A`,
//      and uploads the resulting interior cross-section cap to `make_faker_cut_cap_guid(vol.owner)`!
@(private = "package")
_upload_faker_clipped_meshes_now :: proc(vol: ^CSGVolume) {
	if vol == nil || vol.owner == {} do return
	a_guid     := make_faker_clipped_guid(vol.owner)
	b_cap_guid := make_faker_cut_cap_guid(vol.owner)

	fk := csg_faker(vol)
	if (vol.kind != .Faker_Mesh) || fk == nil {
		engine.mesh_remove_procedural(a_guid)
		engine.mesh_remove_procedural(b_cap_guid)
		return
	}

	scale := fk.mesh_scale
	if linalg.length2(scale) < 1e-4 do scale = {1, 1, 1}
	off := fk.mesh_offset
	rot_deg := fk.mesh_rot_deg

	rx := math.to_radians(rot_deg.x)
	ry := math.to_radians(rot_deg.y)
	rz := math.to_radians(rot_deg.z)
	rot_q := linalg.quaternion_from_euler_angles_f32(ry, rx, rz, .YXZ)
	rot_m := linalg.matrix4_from_quaternion_f32(rot_q)
	local_m := linalg.matrix4_translate_f32(off) * rot_m * linalg.matrix4_scale_f32(scale)

	tmp_mf := engine.MeshFilter{mesh = engine.PPtr{guid = fk.mesh_guid, local_id = fk.mesh_local_id}}
	if gfx.device() != nil {
		if part, pok := engine.mesh_filter_part(&tmp_mf); pok {
			_, _ = engine.mesh_load(fk.mesh_guid, part)
		}
	}
	src_verts, src_inds, ok := engine.mesh_read_cpu_geometry(&tmp_mf, context.temp_allocator)
	if !ok || len(src_verts) == 0 || len(src_inds) < 3 {
		src_verts, src_inds = _build_unit_cube_fallback_geometry(context.temp_allocator)
	}

	inv_scale := [3]f32{
		1.0 / (scale.x if abs(scale.x) > 1e-4 else 1.0),
		1.0 / (scale.y if abs(scale.y) > 1e-4 else 1.0),
		1.0 / (scale.z if abs(scale.z) > 1e-4 else 1.0),
	}
	a_verts := make([]gfx.Vertex, len(src_verts), context.temp_allocator)
	a_min := [3]f32{ 1e30,  1e30,  1e30}
	a_max := [3]f32{-1e30, -1e30, -1e30}
	for v, i in src_verts {
		p4 := local_m * [4]f32{v.position.x, v.position.y, v.position.z, 1.0}
		ns := v.normal * inv_scale
		n4 := rot_m * [4]f32{ns.x, ns.y, ns.z, 0.0}
		nl := linalg.normalize0(n4.xyz)
		if linalg.length2(nl) < 1e-4 do nl = {0, 1, 0}
		a_verts[i]          = v
		a_verts[i].position = p4.xyz
		a_verts[i].normal   = nl
		a_min = linalg.min(a_min, p4.xyz)
		a_max = linalg.max(a_max, p4.xyz)
	}

	hulls := make([dynamic]CSG_Convex, 0, 16, context.temp_allocator)
	for _, ch in vol.chunks {
		if ch == nil do continue
		append(&hulls, ..ch.destructible_hulls[:])
		append(&hulls, ..ch.indestructible_hulls[:])
	}
	if len(hulls) == 0 && len(vol.runtime_hulls) > 0 {
		append(&hulls, ..vol.runtime_hulls[:])
	}
	if len(hulls) == 0 {
		vol.runtime_flags += {.Faker_Clipped_Empty}
		engine.mesh_remove_procedural(a_guid)
		engine.mesh_remove_procedural(b_cap_guid)
		return
	}

	// Helper to clip any triangle soup strictly against the union of `hulls` AND `vol.faker_slice_planes`
	// so `has_cut64` / `has_voxel_cuts` never leak unclipped mesh triangles or crater caps outside CSG `B`!
	clip_soup_to_hulls_and_slices :: proc(
		in_v:   []gfx.Vertex,
		in_i:   []u32,
		hulls:  []CSG_Convex,
		slices: [][4]f32,
	) -> (out_v: [dynamic]gfx.Vertex, out_i: [dynamic]u32) {
		out_v = make([dynamic]gfx.Vertex, 0, len(in_v), context.temp_allocator)
		out_i = make([dynamic]u32,        0, len(in_i), context.temp_allocator)
		if len(in_v) < 3 || len(in_i) < 3 || len(hulls) == 0 do return
		p_cur := make([dynamic]gfx.Vertex, 0, 16, context.temp_allocator)
		p_nxt := make([dynamic]gfx.Vertex, 0, 16, context.temp_allocator)
		nt := len(in_i) / 3
		for ti in 0 ..< nt {
			i0, i1, i2 := in_i[ti * 3 + 0], in_i[ti * 3 + 1], in_i[ti * 3 + 2]
			if int(i0) >= len(in_v) || int(i1) >= len(in_v) || int(i2) >= len(in_v) do continue
			v0, v1, v2 := in_v[i0], in_v[i1], in_v[i2]
			tmin := linalg.min(v0.position, linalg.min(v1.position, v2.position))
			tmax := linalg.max(v0.position, linalg.max(v1.position, v2.position))
			for h in hulls {
				if !aabb_overlaps(tmin, tmax, h.aabb_min, h.aabb_max, 2e-3) do continue
				rej := false
				all_in := true
				for p in h.planes {
					d0 := linalg.dot(p.normal, v0.position) - p.dist
					d1 := linalg.dot(p.normal, v1.position) - p.dist
					d2 := linalg.dot(p.normal, v2.position) - p.dist
					if d0 > 1e-4 && d1 > 1e-4 && d2 > 1e-4 { rej = true; break }
					if d0 > 1e-4 || d1 > 1e-4 || d2 > 1e-4 do all_in = false
				}
				if rej do continue
				for sp in slices {
					sn := [3]f32{sp.x, sp.y, sp.z}
					d0 := linalg.dot(sn, v0.position) - sp.w
					d1 := linalg.dot(sn, v1.position) - sp.w
					d2 := linalg.dot(sn, v2.position) - sp.w
					if d0 > 1e-4 && d1 > 1e-4 && d2 > 1e-4 { rej = true; break }
					if d0 > 1e-4 || d1 > 1e-4 || d2 > 1e-4 do all_in = false
				}
				if rej do continue
				if all_in {
					bv := u32(len(out_v))
					append(&out_v, v0, v1, v2)
					append(&out_i, bv, bv + 1, bv + 2)
				} else {
					clear(&p_cur)
					append(&p_cur, v0, v1, v2)
					for p in h.planes {
						_clip_vertex_poly_by_plane(p_cur[:], p, &p_nxt)
						p_cur, p_nxt = p_nxt, p_cur
						if len(p_cur) < 3 do break
					}
					if len(p_cur) >= 3 {
						for sp in slices {
							_clip_vertex_poly_by_plane(p_cur[:], CSG_Plane{normal = {sp.x, sp.y, sp.z}, dist = sp.w}, &p_nxt)
							p_cur, p_nxt = p_nxt, p_cur
							if len(p_cur) < 3 do break
						}
					}
					if len(p_cur) >= 3 {
						bv := u32(len(out_v))
						for pv in p_cur do append(&out_v, pv)
						fn := u32(len(p_cur) - 2)
						for k in 0 ..< fn do append(&out_i, bv, bv + k + 1, bv + k + 2)
					}
				}
				if len(hulls) == 1 do break
			}
		}
		return
	}

	has_deform := ((.Soft_Deform in vol.flags) && len(vol.soft_deform_stamps) > 0) || (.Deform_Debug_Heatmap in vol.runtime_flags)
	has_voxel_cuts := false
	for _, ch in vol.chunks {
		if ch != nil && ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts {
			has_voxel_cuts = true
			break
		}
	}
	has_cut64 := fk.cut_grid64 != nil && fk.cut_grid64.has_cuts
	all_inside_hulls := len(a_verts) > 0 && !has_deform && len(vol.recorded_blasts) == 0 && !has_voxel_cuts && !has_cut64 && len(fk.slice_planes) == 0
	if all_inside_hulls {
		for v in a_verts {
			inside_any := false
			for h in hulls {
				if !aabb_overlaps(v.position, v.position, h.aabb_min, h.aabb_max, 8e-3) do continue
				in_h := true
				for p in h.planes {
					if linalg.dot(p.normal, v.position) - p.dist > 8e-3 {
						in_h = false
						break
					}
				}
				if in_h {
					inside_any = true
					break
				}
			}
			if !inside_any {
				all_inside_hulls = false
				break
			}
		}
	}
	if all_inside_hulls {
		// Fast Path: `A` is 100% inside undamaged `B` (single-hull OR multi-hull!) -> draw hardware-instanced `vol.faker_mesh_guid`!
		vol.runtime_flags -= {.Faker_Clipped_Empty}
		engine.mesh_remove_procedural(a_guid)
		engine.mesh_remove_procedural(b_cap_guid)
		return
	}

	build_slice_caps_soup :: proc(
		a_verts:      []gfx.Vertex,
		src_inds:     []u32,
		hulls:        []CSG_Convex,
		slice_planes: [][4]f32,
	) -> (out_v: [dynamic]gfx.Vertex, out_i: [dynamic]u32) {
		out_v = make([dynamic]gfx.Vertex, 0, 128, context.temp_allocator)
		out_i = make([dynamic]u32, 0, 256, context.temp_allocator)
		if len(slice_planes) == 0 do return
		tris_2d  := make([dynamic][3][2]f32, 0, 64, context.temp_allocator)
		other_sl := make([dynamic][4]f32, 0, len(slice_planes), context.temp_allocator)
		slice_v  := make([dynamic]gfx.Vertex, 0, 128, context.temp_allocator)
		slice_i  := make([dynamic]u32, 0, 256, context.temp_allocator)
		for sp, sp_idx in slice_planes {
			sp_n := linalg.normalize0(sp.xyz)
			if linalg.length2(sp_n) < 0.5 do continue
			sp_d := sp.w
			u_ax, v_ax := plane_tangent_basis(sp_n)
			plane_origin := sp_n * sp_d
			if !_faker_build_exact_plane_cross_section_2d(a_verts, src_inds, sp_n, sp_d, u_ax, v_ax, plane_origin, &tris_2d) {
				continue
			}
			clear(&slice_v)
			clear(&slice_i)
			for tri2 in tris_2d {
				bv := u32(len(slice_v))
				for q in tri2 {
					p3 := plane_origin + u_ax * q.x + v_ax * q.y
					append(&slice_v, gfx.Vertex{
						position = p3,
						normal   = sp_n,
						uv       = {linalg.dot(p3, u_ax) * 0.5, linalg.dot(p3, v_ax) * 0.5},
						color    = {255, 255, 255, 255},
					})
				}
				append(&slice_i, bv, bv + 1, bv + 2)
			}
			clear(&other_sl)
			for osp, oi in slice_planes {
				if oi != sp_idx do append(&other_sl, osp)
			}
			sv_c, si_c := slice_v, slice_i
			if len(other_sl) > 0 || len(hulls) > 0 {
				sv_c, si_c = clip_soup_to_hulls_and_slices(slice_v[:], slice_i[:], hulls[:], other_sl[:])
			}
			base := u32(len(out_v))
			append(&out_v, ..sv_c[:])
			for idx in si_c do append(&out_i, base + idx)
		}
		return
	}

	// =========================================================================
	// SPARSE 64^3 MESH-SDF CUT CLIPPER (`has_cut64 == true`)
	// 1-cycle sparse brick bitmask reject skips 95%+ triangles untouched;
	// crater interior is emitted directly by crater-only 64^3 Surface Nets!
	// =========================================================================
	if has_cut64 {
		g64 := fk.cut_grid64
		vox_sz64 := max(g64.voxel_size, f32(0.02))

		vox64_clip_or_subdiv_tri :: proc(
			v0, v1, v2: gfx.Vertex,
			depth:      int,
			vox_sz:     f32,
			g64:        ^CSG_Voxel_Grid64,
			out_v:      ^[dynamic]gfx.Vertex,
			out_i:      ^[dynamic]u32,
		) {
			t_min := linalg.min(v0.position, linalg.min(v1.position, v2.position))
			t_max := linalg.max(v0.position, linalg.max(v1.position, v2.position))
			if !csg_voxel64_aabb_has_cut(g64, t_min, t_max) {
				bv := u32(len(out_v^))
				append(out_v, v0, v1, v2)
				append(out_i, bv, bv + 1, bv + 2)
				return
			}

			s0, c0 := csg_voxel64_sample_cut_sdf_trilinear(g64, v0.position)
			s1, c1 := csg_voxel64_sample_cut_sdf_trilinear(g64, v1.position)
			s2, c2 := csg_voxel64_sample_cut_sdf_trilinear(g64, v2.position)
			if !c0 && !c1 && !c2 {
				cm_pos := (v0.position + v1.position + v2.position) * (1.0 / 3.0)
				_, cm_c := csg_voxel64_sample_cut_sdf_trilinear(g64, cm_pos)
				if !cm_c {
					e01 := linalg.length(v1.position - v0.position)
					e12 := linalg.length(v2.position - v1.position)
					e20 := linalg.length(v0.position - v2.position)
					if max(e01, max(e12, e20)) <= vox_sz * 1.45 {
						bv := u32(len(out_v^))
						append(out_v, v0, v1, v2)
						append(out_i, bv, bv + 1, bv + 2)
						return
					}
				}
			}

			if depth < 6 {
				e01 := linalg.length(v1.position - v0.position)
				e12 := linalg.length(v2.position - v1.position)
				e20 := linalg.length(v0.position - v2.position)
				if max(e01, max(e12, e20)) > vox_sz * 1.45 {
					m01 := _lerp_gfx_vertex(v0, v1, 0.5)
					m12 := _lerp_gfx_vertex(v1, v2, 0.5)
					m20 := _lerp_gfx_vertex(v2, v0, 0.5)
					vox64_clip_or_subdiv_tri(v0,  m01, m20, depth + 1, vox_sz, g64, out_v, out_i)
					vox64_clip_or_subdiv_tri(m01, v1,  m12, depth + 1, vox_sz, g64, out_v, out_i)
					vox64_clip_or_subdiv_tri(m20, m12, v2,  depth + 1, vox_sz, g64, out_v, out_i)
					vox64_clip_or_subdiv_tri(m01, m12, m20, depth + 1, vox_sz, g64, out_v, out_i)
					return
				}
			}

			_vox_clip_tri_leaf(v0, v1, v2, s0, s1, s2, out_v, out_i)
		}

		clipped_a_verts := make([dynamic]gfx.Vertex, 0, len(a_verts) * 2, context.temp_allocator)
		clipped_a_inds  := make([dynamic]u32,        0, len(src_inds) * 2, context.temp_allocator)
		tri_n := len(src_inds) / 3
		for ti in 0 ..< tri_n {
			i0, i1, i2 := src_inds[ti * 3 + 0], src_inds[ti * 3 + 1], src_inds[ti * 3 + 2]
			if int(i0) >= len(a_verts) || int(i1) >= len(a_verts) || int(i2) >= len(a_verts) do continue
			vox64_clip_or_subdiv_tri(
				a_verts[i0],
				a_verts[i1],
				a_verts[i2],
				0,
				vox_sz64,
				g64,
				&clipped_a_verts,
				&clipped_a_inds,
			)
		}

		cap_b_verts := make([dynamic]gfx.Vertex, 0, 256, context.temp_allocator)
		cap_b_inds  := make([dynamic]u32,        0, 512, context.temp_allocator)
		if (.Faker_Render_Cut_Interior in vol.flags) {
			_ = csg_voxel64_extract_mesh_incremental(g64, &cap_b_verts, &cap_b_inds)
		}

		clipped_a_verts, clipped_a_inds = clip_soup_to_hulls_and_slices(clipped_a_verts[:], clipped_a_inds[:], hulls[:], fk.slice_planes[:])
		if len(cap_b_verts) >= 3 && len(cap_b_inds) >= 3 {
			cap_b_verts, cap_b_inds = clip_soup_to_hulls_and_slices(cap_b_verts[:], cap_b_inds[:], hulls[:], fk.slice_planes[:])
		}
		if (.Faker_Render_Cut_Interior in vol.flags) && len(fk.slice_planes) > 0 {
			sv, si := build_slice_caps_soup(a_verts, src_inds, hulls[:], fk.slice_planes[:])
			for ti in 0 ..< len(si) / 3 {
				i0, i1, i2 := si[ti * 3 + 0], si[ti * 3 + 1], si[ti * 3 + 2]
				if int(i0) >= len(sv) || int(i1) >= len(sv) || int(i2) >= len(sv) do continue
				vox64_clip_or_subdiv_tri(sv[i0], sv[i1], sv[i2], 0, vox_sz64, g64, &cap_b_verts, &cap_b_inds)
			}
		}

		has_out_a := len(clipped_a_verts) >= 3 && len(clipped_a_inds) >= 3
		has_out_b := len(cap_b_verts) >= 3 && len(cap_b_inds) >= 3
		csg_set_rflag(vol, .Faker_Clipped_Empty, !has_out_a && !has_out_b)

		if has_out_a {
			_upload_faker_piece_with_deform(vol, a_guid, clipped_a_verts[:], clipped_a_inds[:], has_deform && (.Faker_Transfer_Dents in vol.flags), true, (.Dynamic_Rigidbody not_in vol.flags))
		} else {
			csg_gpu_deform_free_guid(a_guid)
			engine.mesh_remove_procedural(a_guid)
		}

		if has_out_b {
			_upload_faker_piece_with_deform(vol, b_cap_guid, cap_b_verts[:], cap_b_inds[:], has_deform, true, (.Dynamic_Rigidbody not_in vol.flags))
		} else {
			csg_gpu_deform_free_guid(b_cap_guid)
			engine.mesh_remove_procedural(b_cap_guid, (.Dynamic_Rigidbody not_in vol.flags))
		}
		return
	}

	// =========================================================================
	// SEVERED STEEL O(1) VOXEL SDF FAKER CLIPPER (`has_voxel_cuts == true`)
	// Clips `A` against the continuous trilinear Voxel SDF in O(1) per triangle
	// and caps interior craters using the chunk's `mat_slot == 1` Surface Nets mesh!
	// =========================================================================
	if has_voxel_cuts {
		active_grids64 := make([dynamic]^CSG_Voxel_Grid64, 0, len(vol.chunks), context.temp_allocator)
		min_vox_sz: f32 = 0.08
		for _, ch in vol.chunks {
			if ch == nil do continue
			if ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts {
				append(&active_grids64, ch.voxel_grid64)
				if ch.voxel_grid64.voxel_size > 1e-4 && ch.voxel_grid64.voxel_size < min_vox_sz {
					min_vox_sz = ch.voxel_grid64.voxel_size
				}
			}
		}

		vox_eval_cut_sdf :: proc(pos: [3]f32, grids64: []^CSG_Voxel_Grid64) -> (sd: f32, is_cut: bool) {
			best_sd: f32 = -1.0
			any_cut := false
			for g64 in grids64 {
				if s, cut := csg_voxel64_sample_cut_sdf_trilinear(g64, pos); cut {
					if !any_cut || s > best_sd {
						best_sd = s
						any_cut = true
					}
				}
			}
			return best_sd, any_cut
		}

		vox_clip_or_subdiv_tri :: proc(
			v0, v1, v2: gfx.Vertex,
			depth:      int,
			min_vox_sz: f32,
			grids64:    []^CSG_Voxel_Grid64,
			blasts:     []CSG_Recorded_Blast,
			out_v:      ^[dynamic]gfx.Vertex,
			out_i:      ^[dynamic]u32,
		) {
			s0, c0 := vox_eval_cut_sdf(v0.position, grids64)
			s1, c1 := vox_eval_cut_sdf(v1.position, grids64)
			s2, c2 := vox_eval_cut_sdf(v2.position, grids64)
			cm_pos := (v0.position + v1.position + v2.position) * (1.0 / 3.0)
			sm, cm_c := vox_eval_cut_sdf(cm_pos, grids64)
			_ = sm

			near_cut := c0 || c1 || c2 || cm_c
			if !near_cut && len(blasts) > 0 {
				t_min := linalg.min(v0.position, linalg.min(v1.position, v2.position))
				t_max := linalg.max(v0.position, linalg.max(v1.position, v2.position))
				for b in blasts {
					r_pad := b.radius * 1.35 + min_vox_sz * 1.5
					b_min := b.local_pos - [3]f32{r_pad, r_pad, r_pad}
					b_max := b.local_pos + [3]f32{r_pad, r_pad, r_pad}
					if aabb_overlaps(t_min, t_max, b_min, b_max, 0.0) {
						near_cut = true
						break
					}
				}
			}

			if !near_cut {
				bv := u32(len(out_v))
				append(out_v, v0, v1, v2)
				append(out_i, bv, bv + 1, bv + 2)
				return
			}

			if depth < 6 {
				e01 := linalg.length(v1.position - v0.position)
				e12 := linalg.length(v2.position - v1.position)
				e20 := linalg.length(v0.position - v2.position)
				max_e := max(e01, max(e12, e20))
				if max_e > min_vox_sz * 1.45 {
					m01 := _lerp_gfx_vertex(v0, v1, 0.5)
					m12 := _lerp_gfx_vertex(v1, v2, 0.5)
					m20 := _lerp_gfx_vertex(v2, v0, 0.5)
					vox_clip_or_subdiv_tri(v0,  m01, m20, depth + 1, min_vox_sz, grids64, blasts, out_v, out_i)
					vox_clip_or_subdiv_tri(m01, v1,  m12, depth + 1, min_vox_sz, grids64, blasts, out_v, out_i)
					vox_clip_or_subdiv_tri(m20, m12, v2,  depth + 1, min_vox_sz, grids64, blasts, out_v, out_i)
					vox_clip_or_subdiv_tri(m01, m12, m20, depth + 1, min_vox_sz, grids64, blasts, out_v, out_i)
					return
				}
			}

			// Leaf triangle SDF clipping against `sd <= 0` (solid interior of `B`)
			_vox_clip_tri_leaf(v0, v1, v2, s0, s1, s2, out_v, out_i)
		}

		clipped_a_verts := make([dynamic]gfx.Vertex, 0, len(a_verts) * 2, context.temp_allocator)
		clipped_a_inds  := make([dynamic]u32,        0, len(src_inds) * 2, context.temp_allocator)
		tri_n := len(src_inds) / 3
		for ti in 0 ..< tri_n {
			i0, i1, i2 := src_inds[ti * 3 + 0], src_inds[ti * 3 + 1], src_inds[ti * 3 + 2]
			if int(i0) >= len(a_verts) || int(i1) >= len(a_verts) || int(i2) >= len(a_verts) do continue
			vox_clip_or_subdiv_tri(
				a_verts[i0],
				a_verts[i1],
				a_verts[i2],
				0,
				min_vox_sz,
				active_grids64[:],
				vol.recorded_blasts[:],
				&clipped_a_verts,
				&clipped_a_inds,
			)
		}

		// Rule 2: Emit interior crater surface (`sm.mat_slot != 0`) from voxel chunks clipped to `A`'s envelope!
		cap_b_verts := make([dynamic]gfx.Vertex, 0, 256, context.temp_allocator)
		cap_b_inds  := make([dynamic]u32,        0, 512, context.temp_allocator)
		if (.Faker_Render_Cut_Interior in vol.flags) {
			surviving_a := clipped_a_verts[:] if len(clipped_a_verts) >= 3 else a_verts
			dop_dirs := CSG_DOP26_DIRS
			dop_planes: [26]CSG_Plane
			for d, di in dop_dirs {
				max_d: f32 = -1e30
				for va in surviving_a {
					proj := linalg.dot(d, va.position)
					if proj > max_d do max_d = proj
				}
				dop_planes[di] = CSG_Plane{normal = d, dist = max_d - 0.002}
			}

			// Precompute 64-direction Fibonacci sphere radial support planes around `a_center` in O(N) once!
			FIB_N :: 64
			a_center := (a_min + a_max) * 0.5
			fib_dirs:   [FIB_N][3]f32
			fib_planes: [FIB_N]CSG_Plane
			fib_valid:  [FIB_N]bool
			golden_ratio :: f32(1.61803398875)
			for fi in 0 ..< FIB_N {
				y := 1.0 - (f32(fi) / f32(FIB_N - 1)) * 2.0
				r := math.sqrt(max(0.0, 1.0 - y * y))
				theta := math.TAU * f32(fi) / golden_ratio
				fib_dirs[fi] = {math.cos(theta) * r, y, math.sin(theta) * r}
				fib_planes[fi] = CSG_Plane{normal = fib_dirs[fi], dist = -1e30}
			}
			for va in surviving_a {
				u_va := linalg.normalize0(va.position - a_center)
				if linalg.length2(u_va) < 0.5 do continue
				for fi in 0 ..< FIB_N {
					if linalg.dot(u_va, fib_dirs[fi]) >= 0.90 {
						pr := linalg.dot(fib_dirs[fi], va.position) - 0.002
						if pr > fib_planes[fi].dist {
							fib_planes[fi].dist = pr
							fib_valid[fi]       = true
						}
					}
				}
			}

			c_poly_a := make([dynamic]gfx.Vertex, 0, 16, context.temp_allocator)
			c_poly_b := make([dynamic]gfx.Vertex, 0, 16, context.temp_allocator)
			for _, ch in vol.chunks {
				if ch == nil || len(ch.submeshes) < 2 do continue
				if ch.voxel_grid64 == nil || !ch.voxel_grid64.has_cuts do continue
				// In `csg_voxel64_triangulate_fcsg_chunk`, `ch.submeshes[1]` is the `slot == 1` crater submesh
				sm := ch.submeshes[1]
				end_idx := int(sm.first_index + sm.index_count)
				if end_idx > len(ch.indices) do end_idx = len(ch.indices)
				for idx := int(sm.first_index); idx + 2 < end_idx; idx += 3 {
						ci0, ci1, ci2 := ch.indices[idx + 0], ch.indices[idx + 1], ch.indices[idx + 2]
						if int(ci0) >= len(ch.verts) || int(ci1) >= len(ch.verts) || int(ci2) >= len(ch.verts) do continue
						cv0, cv1, cv2 := ch.verts[ci0], ch.verts[ci1], ch.verts[ci2]
						cv0.color = {255, 255, 255, 255}
						cv1.color = {255, 255, 255, 255}
						cv2.color = {255, 255, 255, 255}

						clear(&c_poly_a)
						append(&c_poly_a, cv0, cv1, cv2)
						for dp in dop_planes {
							_clip_vertex_poly_by_plane(c_poly_a[:], dp, &c_poly_b)
							c_poly_a, c_poly_b = c_poly_b, c_poly_a
							if len(c_poly_a) < 3 do break
						}
						if len(c_poly_a) < 3 do continue

						// Clip against closest Fibonacci radial support plane to trim outer `+faker_margin` lip on curved meshes
						c_mid := (cv0.position + cv1.position + cv2.position) * (1.0 / 3.0)
						u_mid := linalg.normalize0(c_mid - a_center)
						if linalg.length2(u_mid) > 0.5 {
							best_fi  := -1
							best_dot := f32(-1.0)
							for fi in 0 ..< FIB_N {
								if !fib_valid[fi] do continue
								d_fi := linalg.dot(u_mid, fib_dirs[fi])
								if d_fi > best_dot {
									best_dot = d_fi
									best_fi  = fi
								}
							}
							if best_fi >= 0 {
								_clip_vertex_poly_by_plane(c_poly_a[:], fib_planes[best_fi], &c_poly_b)
								c_poly_a, c_poly_b = c_poly_b, c_poly_a
							}
						}

						if len(c_poly_a) >= 3 {
							bv := u32(len(cap_b_verts))
							for pv in c_poly_a do append(&cap_b_verts, pv)
							for k in 0 ..< u32(len(c_poly_a) - 2) {
								append(&cap_b_inds, bv, bv + k + 1, bv + k + 2)
							}
						}
				}
			}
		}

		clipped_a_verts, clipped_a_inds = clip_soup_to_hulls_and_slices(clipped_a_verts[:], clipped_a_inds[:], hulls[:], fk.slice_planes[:])
		if len(cap_b_verts) >= 3 && len(cap_b_inds) >= 3 {
			cap_b_verts, cap_b_inds = clip_soup_to_hulls_and_slices(cap_b_verts[:], cap_b_inds[:], hulls[:], fk.slice_planes[:])
		}
		if (.Faker_Render_Cut_Interior in vol.flags) && len(fk.slice_planes) > 0 {
			sv, si := build_slice_caps_soup(a_verts, src_inds, hulls[:], fk.slice_planes[:])
			for ti in 0 ..< len(si) / 3 {
				i0, i1, i2 := si[ti * 3 + 0], si[ti * 3 + 1], si[ti * 3 + 2]
				if int(i0) >= len(sv) || int(i1) >= len(sv) || int(i2) >= len(sv) do continue
				vox_clip_or_subdiv_tri(sv[i0], sv[i1], sv[i2], 0, min_vox_sz, active_grids64[:], vol.recorded_blasts[:], &cap_b_verts, &cap_b_inds)
			}
		}

		has_out_a := len(clipped_a_verts) >= 3 && len(clipped_a_inds) >= 3
		has_out_b := len(cap_b_verts) >= 3 && len(cap_b_inds) >= 3
		csg_set_rflag(vol, .Faker_Clipped_Empty, !has_out_a && !has_out_b)

		if has_out_a {
			_upload_faker_piece_with_deform(vol, a_guid, clipped_a_verts[:], clipped_a_inds[:], has_deform && (.Faker_Transfer_Dents in vol.flags), true, (.Dynamic_Rigidbody not_in vol.flags))
		} else {
			csg_gpu_deform_free_guid(a_guid)
			engine.mesh_remove_procedural(a_guid)
		}

		if has_out_b {
			_upload_faker_piece_with_deform(vol, b_cap_guid, cap_b_verts[:], cap_b_inds[:], has_deform, true, (.Dynamic_Rigidbody not_in vol.flags))
		} else {
			csg_gpu_deform_free_guid(b_cap_guid)
			engine.mesh_remove_procedural(b_cap_guid, (.Dynamic_Rigidbody not_in vol.flags))
		}
		return
	}

	// =========================================================================
	// EMPTY LIP PRUNER & HULL TIGHTENER & STANDARD CLIPPER
	// =========================================================================
	if (.Faker_Prune_Empty_Lips in vol.flags) {
		modified_any := _prune_empty_hull_lips_vol(vol, a_verts, a_min, a_max, src_inds)
		if modified_any {
			clear(&hulls)
			for _, ch in vol.chunks {
				if ch == nil do continue
				append(&hulls, ..ch.destructible_hulls[:])
				append(&hulls, ..ch.indestructible_hulls[:])
			}
			if len(hulls) == 0 {
				vol.runtime_flags += {.Faker_Clipped_Empty}
				engine.mesh_remove_procedural(a_guid)
				engine.mesh_remove_procedural(b_cap_guid)
				return
			}
		}
	}

	clipped_a_verts, clipped_a_inds, cap_b_verts, cap_b_inds := _run_faker_standard_clip_and_caps(
		a_verts,
		a_min,
		a_max,
		src_inds,
		hulls[:],
		(.Faker_Render_Cut_Interior in vol.flags),
	)

	has_final_a := len(clipped_a_verts) >= 3 && len(clipped_a_inds) >= 3
	has_final_b := len(cap_b_verts) >= 3 && len(cap_b_inds) >= 3
	csg_set_rflag(vol, .Faker_Clipped_Empty, !has_final_a && !has_final_b)

	has_distinct_cut_mat := !engine.asset_guid_is_empty(vol.faker_cut_material_guid)
	keep_cpu := (gfx.device() == nil)
	if gfx.device() != nil && has_final_a && has_final_b && !has_deform {
		// Merge clipped A and interior cut cap B into ONE mesh (1 or 2 submeshes) to halve draw calls!
		merged_v, merged_i, merged_s := _pack_merged_faker_mesh(
			clipped_a_verts[:],
			clipped_a_inds[:],
			cap_b_verts[:],
			cap_b_inds[:],
			has_distinct_cut_mat,
			context.temp_allocator,
		)
		engine.mesh_upsert_procedural(a_guid, merged_v[:], merged_i[:], merged_s[:], keep_cpu_buffers = false, mark_sdf_dirty = (.Dynamic_Rigidbody not_in vol.flags))
		engine.mesh_remove_procedural(b_cap_guid, (.Dynamic_Rigidbody not_in vol.flags))
		return
	}

	if has_final_a {
		_upload_faker_piece_with_deform(vol, a_guid, clipped_a_verts[:], clipped_a_inds[:], has_deform && (.Faker_Transfer_Dents in vol.flags), keep_cpu, (.Dynamic_Rigidbody not_in vol.flags))
	} else {
		csg_gpu_deform_free_guid(a_guid)
		engine.mesh_remove_procedural(a_guid)
	}

	if has_final_b {
		_upload_faker_piece_with_deform(vol, b_cap_guid, cap_b_verts[:], cap_b_inds[:], has_deform, keep_cpu, (.Dynamic_Rigidbody not_in vol.flags))
	} else {
		csg_gpu_deform_free_guid(b_cap_guid)
		engine.mesh_remove_procedural(b_cap_guid)
	}
}

@(private = "file")
_upload_faker_piece_with_deform :: proc(
	vol:            ^CSGVolume,
	guid:           engine.Asset_GUID,
	verts:          []gfx.Vertex,
	inds:           []u32,
	apply_deform:   bool,
	keep_cpu:       bool,
	mark_sdf_dirty: bool,
) {
	if apply_deform && gfx.device() != nil {
		if csg_gpu_deform_upload_and_dispatch(vol, guid, verts, inds, nil, mark_sdf_dirty) {
			return
		}
	}
	csg_gpu_deform_free_guid(guid)
	up_v := verts
	up_i := inds
	up_s: []engine.Mesh_Submesh = nil
	if apply_deform {
		up_v, up_i, up_s = csg_tessellate_and_deform_mesh(vol, up_v, up_i, nil, context.temp_allocator)
	}
	engine.mesh_upsert_procedural(guid, up_v, up_i, up_s, keep_cpu_buffers = keep_cpu, mark_sdf_dirty = mark_sdf_dirty)
}

// Fast exact point-in-solid-mesh parity test (skewed +X Möller-Trumbore raycast) for closed `.fmesh` volumes.
// Used so pure interior cut cores and single-outer-face wedges are NEVER mistaken for empty air lips!
@(private = "file")
_faker_point_inside_closed_mesh :: proc(
	p:        [3]f32,
	a_verts:  []gfx.Vertex,
	src_inds: []u32,
	a_min:    [3]f32,
	a_max:    [3]f32,
) -> bool {
	if p.x < a_min.x - 1e-3 || p.x > a_max.x + 1e-3 ||
	   p.y < a_min.y - 1e-3 || p.y > a_max.y + 1e-3 ||
	   p.z < a_min.z - 1e-3 || p.z > a_max.z + 1e-3 {
		return false
	}
	// Deterministic slight skew avoids hitting axis-aligned mesh edges/vertices exactly
	dir := linalg.normalize([3]f32{1.0, 0.000173, 0.000317})
	hits := 0
	nt := len(src_inds) / 3
	for ti in 0 ..< nt {
		i0, i1, i2 := src_inds[ti * 3 + 0], src_inds[ti * 3 + 1], src_inds[ti * 3 + 2]
		if int(i0) >= len(a_verts) || int(i1) >= len(a_verts) || int(i2) >= len(a_verts) do continue
		v0 := a_verts[i0].position
		v1 := a_verts[i1].position
		v2 := a_verts[i2].position
		if max(v0.x, max(v1.x, v2.x)) < p.x - 1e-4 do continue
		e1 := v1 - v0
		e2 := v2 - v0
		h_vec := linalg.cross(dir, e2)
		det := linalg.dot(e1, h_vec)
		if abs(det) < 1e-8 do continue
		inv_det := 1.0 / det
		s := p - v0
		u := inv_det * linalg.dot(s, h_vec)
		if u < 0.0 || u > 1.0 do continue
		q := linalg.cross(s, e1)
		v := inv_det * linalg.dot(dir, q)
		if v < 0.0 || u + v > 1.0 do continue
		t_ray := inv_det * linalg.dot(e2, q)
		if t_ray > 1e-5 {
			hits += 1
		}
	}
	return (hits & 1) == 1
}

@(private = "file")
_eval_and_tighten_single_hull :: proc(
	h:         ^CSG_Convex,
	a_verts:   []gfx.Vertex,
	a_min:     [3]f32,
	a_max:     [3]f32,
	src_inds:  []u32,
	tri_total: int,
	lip_dirs:  [6][3]f32,
	poly_a:    ^[dynamic]gfx.Vertex,
	poly_b:    ^[dynamic]gfx.Vertex,
) -> (keep_hull: bool, modified_hull: bool) {
	m_min := [3]f32{ 1e30,  1e30,  1e30}
	m_max := [3]f32{-1e30, -1e30, -1e30}
	dop_max: [6]f32
	for di in 0 ..< 6 do dop_max[di] = -1e30

	tri_cnt := 0
	mesh_area: f32 = 0.0

	for ti in 0 ..< tri_total {
		i0, i1, i2 := src_inds[ti * 3 + 0], src_inds[ti * 3 + 1], src_inds[ti * 3 + 2]
		if int(i0) >= len(a_verts) || int(i1) >= len(a_verts) || int(i2) >= len(a_verts) do continue
		v0, v1, v2 := a_verts[i0], a_verts[i1], a_verts[i2]
		t_min := linalg.min(v0.position, linalg.min(v1.position, v2.position))
		t_max := linalg.max(v0.position, linalg.max(v1.position, v2.position))
		if !aabb_overlaps(t_min, t_max, h.aabb_min, h.aabb_max, 1e-3) do continue

		rejected := false
		all_in   := true
		for p in h.planes {
			d0 := linalg.dot(p.normal, v0.position) - p.dist
			d1 := linalg.dot(p.normal, v1.position) - p.dist
			d2 := linalg.dot(p.normal, v2.position) - p.dist
			if d0 > 1e-4 && d1 > 1e-4 && d2 > 1e-4 {
				rejected = true
				break
			}
			if d0 > 1e-4 || d1 > 1e-4 || d2 > 1e-4 {
				all_in = false
			}
		}
		if rejected do continue

		if all_in {
			e1 := v1.position - v0.position
			e2 := v2.position - v0.position
			a := 0.5 * linalg.length(linalg.cross(e1, e2))
			if a > 1e-7 {
				tri_cnt += 1
				mesh_area += a
				for vp in ([3][3]f32{v0.position, v1.position, v2.position}) {
					m_min = linalg.min(m_min, vp)
					m_max = linalg.max(m_max, vp)
					for d, di in lip_dirs {
						pr := linalg.dot(d, vp)
						if pr > dop_max[di] do dop_max[di] = pr
					}
				}
			}
		} else {
			clear(poly_a)
			append(poly_a, v0, v1, v2)
			for p in h.planes {
				_clip_vertex_poly_by_plane(poly_a[:], p, poly_b)
				poly_a^, poly_b^ = poly_b^, poly_a^
				if len(poly_a) < 3 do break
			}
			if len(poly_a) >= 3 {
				p0 := poly_a[0].position
				poly_a_area: f32 = 0.0
				for k in 1 ..< len(poly_a) - 1 {
					e1 := poly_a[k].position - p0
					e2 := poly_a[k + 1].position - p0
					poly_a_area += 0.5 * linalg.length(linalg.cross(e1, e2))
				}
				if poly_a_area > 1e-7 {
					tri_cnt += 1
					mesh_area += poly_a_area
					for pv in poly_a^ {
						vp := pv.position
						m_min = linalg.min(m_min, vp)
						m_max = linalg.max(m_max, vp)
						for d, di in lip_dirs {
							pr := linalg.dot(d, vp)
							if pr > dop_max[di] do dop_max[di] = pr
						}
					}
				}
			}
		}
	}

	// Also include EVERY hull vertex lying inside the closed solid volume of `A` so:
	//  (1) Pure interior cores (0 outer triangles of `A`) are NEVER deleted into Jimbo!
	//  (2) Single-outer-face wedges/flaps are NEVER pancaked into 4mm sheets when tightening outer lips!
	solid_interior_verts := 0
	h_verts := make([dynamic][3]f32, 0, 24, context.temp_allocator)
	convex_extract_vertices(h^, &h_verts)
	if _faker_point_inside_closed_mesh(h.centroid, a_verts, src_inds, a_min, a_max) {
		solid_interior_verts += 1
		for d, di in lip_dirs {
			pr := linalg.dot(d, h.centroid)
			if pr > dop_max[di] do dop_max[di] = pr
		}
	}
	for hv in h_verts {
		// Inset slightly toward hull centroid so cut vertices resting cleanly on `A`'s shell evaluate unambiguously
		p_chk := linalg.lerp(hv, h.centroid, f32(0.03))
		if _faker_point_inside_closed_mesh(p_chk, a_verts, src_inds, a_min, a_max) {
			solid_interior_verts += 1
			for d, di in lip_dirs {
				pr := linalg.dot(d, hv)
				if pr > dop_max[di] do dop_max[di] = pr
			}
		}
	}

	if (tri_cnt == 0 || mesh_area < 2e-5) && solid_interior_verts == 0 {
		return false, true
	}

	// Only tighten outer `mat_slot == 0` air-margin planes that protrude BEYOND BOTH surviving surface
	// triangles AND solid interior hull vertices — tested safely on a trial clone so tightening can
	// never degenerate a valid piece!
	hull_span := [6]f32{
		 h.aabb_max.x, -h.aabb_min.x,
		 h.aabb_max.y, -h.aabb_min.y,
		 h.aabb_max.z, -h.aabb_min.z,
	}
	needs_tight := false
	for di in 0 ..< 6 {
		if dop_max[di] > -1e20 && hull_span[di] - dop_max[di] > 0.014 {
			needs_tight = true
			break
		}
	}
	if needs_tight {
		trial := convex_clone(h^, context.temp_allocator)
		trial_mod := false
		for di in 0 ..< 6 {
			if dop_max[di] > -1e20 && hull_span[di] - dop_max[di] > 0.014 {
				d := lip_dirs[di]
				tight_dist := dop_max[di] + 0.004
				found_aligned := false
				for &p in trial.planes {
					if linalg.dot(p.normal, d) > 0.985 && p.mat_slot == 0 {
						if tight_dist < p.dist - 0.004 {
							p.dist = tight_dist
							trial_mod = true
						}
						found_aligned = true
						break
					}
				}
				if !found_aligned && len(trial.planes) < 40 {
					append(&trial.planes, CSG_Plane{normal = d, dist = tight_dist, mat_slot = 0, uv_scale = 0.5})
					trial_mod = true
				}
			}
		}
		if trial_mod && convex_rebuild_bounds_and_prune(&trial, prune_redundant = false) {
			clear(&h.planes)
			append(&h.planes, ..trial.planes[:])
			h.aabb_min = trial.aabb_min
			h.aabb_max = trial.aabb_max
			h.centroid = trial.centroid
			modified_hull = true
		}
	}
	return true, modified_hull
}

@(private = "file")
_lip_prune_dirs :: #force_inline proc() -> [6][3]f32 {
	return [6][3]f32{
		{+1, 0, 0}, {-1, 0, 0},
		{0, +1, 0}, {0, -1, 0},
		{0, 0, +1}, {0, 0, -1},
	}
}

@(private = "file")
_prune_empty_hull_lips_vol :: proc(vol: ^CSGVolume, a_verts: []gfx.Vertex, a_min, a_max: [3]f32, src_inds: []u32) -> bool {
	lip_dirs := _lip_prune_dirs()
	prune_poly_a := make([dynamic]gfx.Vertex, 0, 16, context.temp_allocator)
	prune_poly_b := make([dynamic]gfx.Vertex, 0, 16, context.temp_allocator)
	tri_total := len(src_inds) / 3
	any_chunk_pruned := false
	for _, ch in vol.chunks {
		if ch == nil do continue
		ch_mod := false
		for hi := len(ch.destructible_hulls) - 1; hi >= 0; hi -= 1 {
			keep, mod := _eval_and_tighten_single_hull(&ch.destructible_hulls[hi], a_verts, a_min, a_max, src_inds, tri_total, lip_dirs, &prune_poly_a, &prune_poly_b)
			if !keep {
				convex_destroy(&ch.destructible_hulls[hi])
				ordered_remove(&ch.destructible_hulls, hi)
				ch_mod = true
			} else if mod {
				ch_mod = true
			}
		}
		if ch_mod {
			ch.dirty_physics = true
			any_chunk_pruned = true
		}
	}
	return any_chunk_pruned
}

// =============================================================================
// EXACT WATERTIGHT `S(A, P) ∩ fp` 2D CROSS-SECTION CAPPER FOR `.fmesh` SLICES
// =============================================================================
// Slices the FULL closed source mesh `A` with cut plane `P = (n, d)`, chains the
// canonically-oriented CCW outer loops & CW hole loops, bridges holes, ear-clips
// into exact 2D triangles (handling arbitrary bevels, curves, and concave L/ring
// cross-sections!), and clips each triangle strictly against the convex piece face
// `fp` (which already carries all prior & current slice planes of hull `B`).

@(private = "file")
_cross2d :: #force_inline proc(a, b: [2]f32) -> f32 {
	return a.x * b.y - a.y * b.x
}

@(private = "package")
_signed_area_2d :: proc(poly: [][2]f32) -> f32 {
	n := len(poly)
	if n < 3 do return 0.0
	acc: f32 = 0.0
	for i in 0 ..< n {
		j := (i + 1) % n
		acc += _cross2d(poly[i], poly[j])
	}
	return 0.5 * acc
}

@(private = "file")
_pt_in_tri_2d :: #force_inline proc(p, a, b, c: [2]f32) -> bool {
	c1 := _cross2d(b - a, p - a)
	c2 := _cross2d(c - b, p - b)
	c3 := _cross2d(a - c, p - c)
	return c1 >= -1e-6 && c2 >= -1e-6 && c3 >= -1e-6
}

@(private = "file")
_pt_in_poly_2d :: proc(p: [2]f32, poly: [][2]f32) -> bool {
	inside := false
	n := len(poly)
	j := n - 1
	for i in 0 ..< n {
		pi := poly[i]
		pj := poly[j]
		if ((pi.y > p.y) != (pj.y > p.y)) &&
		   (p.x < (pj.x - pi.x) * (p.y - pi.y) / ((pj.y - pi.y) + 1e-12) + pi.x) {
			inside = !inside
		}
		j = i
	}
	return inside
}

@(private = "file")
_ear_clip_ccw_2d :: proc(poly_in: [][2]f32, out_tris: ^[dynamic][3][2]f32) {
	n := len(poly_in)
	if n < 3 do return
	if n == 3 {
		if _cross2d(poly_in[1] - poly_in[0], poly_in[2] - poly_in[0]) > 1e-8 {
			append(out_tris, [3][2]f32{poly_in[0], poly_in[1], poly_in[2]})
		}
		return
	}
	work := make([dynamic][2]f32, len(poly_in), context.temp_allocator)
	copy(work[:], poly_in)

	guard := len(work) * len(work) + 16
	for len(work) > 3 && guard > 0 {
		guard -= 1
		m := len(work)
		clipped := false
		for i in 0 ..< m {
			prev := work[(i + m - 1) % m]
			curr := work[i]
			next := work[(i + 1) % m]
			if _cross2d(curr - prev, next - prev) <= 1e-7 do continue
			any_inside := false
			for k in 0 ..< m {
				if k == i || k == (i + m - 1) % m || k == (i + 1) % m do continue
				pk := work[k]
				if linalg.length2(pk - prev) < 1e-10 || linalg.length2(pk - curr) < 1e-10 || linalg.length2(pk - next) < 1e-10 do continue
				if _pt_in_tri_2d(pk, prev, curr, next) {
					any_inside = true
					break
				}
			}
			if !any_inside {
				append(out_tris, [3][2]f32{prev, curr, next})
				ordered_remove(&work, i)
				clipped = true
				break
			}
		}
		if !clipped {
			// Fallback for nearly-collinear vertices: prefer a convex corner with the FEWEST interior vertices,
			// then sharpest cross product (prevents self-overlapping fan triangles on concave/holed shapes).
			best_i := -1
			best_inside := max(int)
			best_c: f32 = -1e30
			for i in 0 ..< m {
				prev := work[(i + m - 1) % m]
				curr := work[i]
				next := work[(i + 1) % m]
				cr := _cross2d(curr - prev, next - prev)
				if cr <= 1e-9 do continue
				in_cnt := 0
				for k in 0 ..< m {
					if k == i || k == (i + m - 1) % m || k == (i + 1) % m do continue
					pk := work[k]
					if linalg.length2(pk - prev) < 1e-10 || linalg.length2(pk - curr) < 1e-10 || linalg.length2(pk - next) < 1e-10 do continue
					if _pt_in_tri_2d(pk, prev, curr, next) {
						in_cnt += 1
					}
				}
				if in_cnt < best_inside || (in_cnt == best_inside && cr > best_c) {
					best_inside = in_cnt
					best_c = cr
					best_i = i
				}
			}
			if best_i >= 0 && best_c > 1e-9 {
				prev := work[(best_i + m - 1) % m]
				curr := work[best_i]
				next := work[(best_i + 1) % m]
				append(out_tris, [3][2]f32{prev, curr, next})
				ordered_remove(&work, best_i)
			} else {
				break
			}
		}
	}
	if len(work) == 3 && _cross2d(work[1] - work[0], work[2] - work[0]) > 1e-8 {
		append(out_tris, [3][2]f32{work[0], work[1], work[2]})
	}
}

@(private = "file")
_clip_poly_2d_by_convex_ccw :: proc(
	tri:     [3][2]f32,
	clipper: [][2]f32,
	buf_a:   ^[dynamic][2]f32,
	buf_b:   ^[dynamic][2]f32,
) {
	clear(buf_a)
	append(buf_a, tri[0], tri[1], tri[2])
	cn := len(clipper)
	for ci in 0 ..< cn {
		e0 := clipper[ci]
		e1 := clipper[(ci + 1) % cn]
		ed := e1 - e0
		if linalg.length2(ed) < 1e-10 do continue
		if len(buf_a^) < 3 do break
		// Outward normal `{ed.y, -ed.x}` has `dot(p - e0, n) == -cross2d(ed, p - e0)`,
		// so `keep_le` with `eps = 1e-5` keeps exactly `cross2d(ed, p - e0) >= -1e-5`.
		_clip_poly_2d_halfplane(buf_a^[:], e0, {ed.y, -ed.x}, true, 1e-5, buf_b)
		buf_a^, buf_b^ = buf_b^, buf_a^
		if len(buf_a^) < 3 do break
	}
}

@(private = "file")
_faker_build_exact_plane_cross_section_2d :: proc(
	a_verts:      []gfx.Vertex,
	src_inds:     []u32,
	plane_n:      [3]f32,
	plane_d:      f32,
	u_ax, v_ax:   [3]f32,
	plane_origin: [3]f32,
	out_tris_2d:  ^[dynamic][3][2]f32,
) -> bool {
	clear(out_tris_2d)
	Seg2D :: struct { q0, q1: [2]f32 }
	segs := make([dynamic]Seg2D, 0, 64, context.temp_allocator)

	// Tiny 0.1mm inward offset avoids coplanar-triangle degeneracy while projecting exact points onto `(plane_n, plane_d)`
	d_eval := plane_d - 1e-4
	nt := len(src_inds) / 3
	for ti in 0 ..< nt {
		i0, i1, i2 := src_inds[ti * 3 + 0], src_inds[ti * 3 + 1], src_inds[ti * 3 + 2]
		if int(i0) >= len(a_verts) || int(i1) >= len(a_verts) || int(i2) >= len(a_verts) do continue
		vs := [3][3]f32{a_verts[i0].position, a_verts[i1].position, a_verts[i2].position}
		ds := [3]f32{
			linalg.dot(plane_n, vs[0]) - d_eval,
			linalg.dot(plane_n, vs[1]) - d_eval,
			linalg.dot(plane_n, vs[2]) - d_eval,
		}
		in0 := ds[0] <= 0.0
		in1 := ds[1] <= 0.0
		in2 := ds[2] <= 0.0
		if (in0 && in1 && in2) || (!in0 && !in1 && !in2) do continue

		p_in, p_out: [3]f32
		got_in, got_out := false, false
		for ei in 0 ..< 3 {
			ej := (ei + 1) % 3
			sa := ds[ei]
			sb := ds[ej]
			ea_in := sa <= 0.0
			eb_in := sb <= 0.0
			if ea_in == eb_in do continue
			denom := sa - sb
			t := clamp(sa / denom, 0.0, 1.0) if abs(denom) > 1e-9 else 0.5
			pt := linalg.lerp(vs[ei], vs[ej], t)
			// Project onto exact plane `(plane_n, plane_d)`
			pt -= plane_n * (linalg.dot(plane_n, pt) - plane_d)
			if ea_in && !eb_in {
				p_out = pt
				got_out = true
			} else {
				p_in = pt
				got_in = true
			}
		}
		if got_in && got_out {
			r0 := p_in - plane_origin
			r1 := p_out - plane_origin
			q0 := [2]f32{linalg.dot(r0, u_ax), linalg.dot(r0, v_ax)}
			q1 := [2]f32{linalg.dot(r1, u_ax), linalg.dot(r1, v_ax)}
			if linalg.length2(q1 - q0) > 1e-10 {
				append(&segs, Seg2D{q0 = q0, q1 = q1})
			}
		}
	}
	if len(segs) < 3 do return false

	// Chain directed segments `q0 -> q1` into closed 2D loops (tolerant of split UV/normal vertices)
	used := make([]bool, len(segs), context.temp_allocator)
	outer_loops := make([dynamic][dynamic][2]f32, 0, 4, context.temp_allocator)
	hole_loops  := make([dynamic][dynamic][2]f32, 0, 4, context.temp_allocator)

	for start_i in 0 ..< len(segs) {
		if used[start_i] do continue
		used[start_i] = true
		loop := make([dynamic][2]f32, 0, 32, context.temp_allocator)
		append(&loop, segs[start_i].q0, segs[start_i].q1)
		start_pt := segs[start_i].q0
		cur_pt   := segs[start_i].q1

		closed := false
		for _ in 0 ..< len(segs) {
			if len(loop) >= 4 && linalg.length2(cur_pt - start_pt) <= 4e-6 {
				pop(&loop)
				closed = true
				break
			}
			best_j := -1
			best_d2: f32 = 4e-4 // 2cm max snap tolerance for slight split-edge drift
			for j in 0 ..< len(segs) {
				if used[j] do continue
				d2 := linalg.length2(segs[j].q0 - cur_pt)
				if d2 < best_d2 {
					best_d2 = d2
					best_j = j
				}
			}
			if best_j < 0 {
				if len(loop) >= 3 && linalg.length2(cur_pt - start_pt) <= 4e-4 {
					if linalg.length2(cur_pt - start_pt) <= 4e-6 do pop(&loop)
					closed = true
				}
				break
			}
			used[best_j] = true
			cur_pt = segs[best_j].q1
			append(&loop, cur_pt)
		}
		if !closed || len(loop) < 3 do continue

		// Remove consecutive duplicate or collinear points along the closed loop
		clean := make([dynamic][2]f32, 0, len(loop), context.temp_allocator)
		for pt in loop {
			if len(clean) == 0 || linalg.length2(pt - clean[len(clean) - 1]) > 1e-8 {
				append(&clean, pt)
			}
		}
		for len(clean) >= 3 && linalg.length2(clean[len(clean) - 1] - clean[0]) <= 1e-8 {
			pop(&clean)
		}
		// Collapse strictly collinear vertices (`sin(angle) < 1e-4`)
		changed := true
		for changed && len(clean) > 3 {
			changed = false
			for ci := 0; ci < len(clean) && len(clean) > 3; ci += 1 {
				m := len(clean)
				p0 := clean[(ci + m - 1) % m]
				p1 := clean[ci]
				p2 := clean[(ci + 1) % m]
				e1 := p1 - p0
				e2 := p2 - p1
				l1 := linalg.length(e1)
				l2 := linalg.length(e2)
				if l1 < 1e-5 || l2 < 1e-5 || (abs(_cross2d(e1, e2)) <= 1e-4 * l1 * l2 && linalg.dot(e1, e2) > 0.0) {
					ordered_remove(&clean, ci)
					changed = true
					break
				}
			}
		}
		if len(clean) < 3 do continue

		area := _signed_area_2d(clean[:])
		if area > 1e-6 {
			append(&outer_loops, clean)
		} else if area < -1e-6 {
			append(&hole_loops, clean)
		}
	}

	if len(outer_loops) == 0 do return false

	// Helper: strict 2D open-segment intersection test for mutually visible hole bridging.
	_seg2d_blocks_bridge :: proc(a0, a1, b0, b1: [2]f32) -> bool {
		if linalg.length2(a0 - b0) < 1e-9 || linalg.length2(a0 - b1) < 1e-9 ||
		   linalg.length2(a1 - b0) < 1e-9 || linalg.length2(a1 - b1) < 1e-9 {
			return false
		}
		d1 := a1 - a0
		d2 := b1 - b0
		den := _cross2d(d1, d2)
		if abs(den) <= 1e-9 do return false
		t := _cross2d(b0 - a0, d2) / den
		u := _cross2d(b0 - a0, d1) / den
		return t > 1e-5 && t < 1.0 - 1e-5 && u > -1e-5 && u < 1.0 + 1e-5
	}

	_bridge_is_visible :: proc(p_hole, p_outer: [2]f32, outer_poly, hole_poly: [][2]f32, rh_i, oi: int) -> bool {
		on := len(outer_poly)
		for k in 0 ..< on {
			k1 := (k + 1) % on
			if k == oi || k1 == oi do continue
			if _seg2d_blocks_bridge(p_hole, p_outer, outer_poly[k], outer_poly[k1]) do return false
		}
		hn := len(hole_poly)
		for k in 0 ..< hn {
			k1 := (k + 1) % hn
			if k == rh_i || k1 == rh_i do continue
			if _seg2d_blocks_bridge(p_hole, p_outer, hole_poly[k], hole_poly[k1]) do return false
		}
		return true
	}

	// Bridge any CW interior holes (e.g. hollow pipes/rings) into their enclosing CCW outer loop.
	// Sort holes by descending rightmost-X so outer-right bridges never cross an unbridged hole!
	for hole in hole_loops {
		if len(hole) < 3 do continue
		// Find rightmost hole vertex
		rh_i := 0
		for hi in 1 ..< len(hole) {
			if hole[hi].x > hole[rh_i].x do rh_i = hi
		}
		rh_pt := hole[rh_i]
		for &outer in outer_loops {
			if !_pt_in_poly_2d(rh_pt, outer[:]) do continue
			// 1. Prefer nearest mutually-visible vertex on `outer` to the right (`op.x >= rh_pt.x`)
			best_oi := -1
			best_d2: f32 = 1e30
			for op, oi in outer {
				d2 := linalg.length2(op - rh_pt)
				if op.x >= rh_pt.x - 1e-4 && d2 < best_d2 && _bridge_is_visible(rh_pt, op, outer[:], hole[:], rh_i, oi) {
					best_d2 = d2
					best_oi = oi
				}
			}
			// 2. Next prefer nearest mutually-visible vertex anywhere on `outer`
			if best_oi < 0 {
				for op, oi in outer {
					d2 := linalg.length2(op - rh_pt)
					if d2 < best_d2 && _bridge_is_visible(rh_pt, op, outer[:], hole[:], rh_i, oi) {
						best_d2 = d2
						best_oi = oi
					}
				}
			}
			// 3. Degenerate fallback: closest vertex overall
			if best_oi < 0 {
				best_oi = 0
				for op, oi in outer {
					d2 := linalg.length2(op - rh_pt)
					if d2 < best_d2 {
						best_d2 = d2
						best_oi = oi
					}
				}
			}
			merged := make([dynamic][2]f32, 0, len(outer) + len(hole) + 2, context.temp_allocator)
			for k in 0 ..= best_oi do append(&merged, outer[k])
			for k in 0 ..< len(hole) do append(&merged, hole[(rh_i + k) % len(hole)])
			append(&merged, hole[rh_i])
			for k in best_oi ..< len(outer) do append(&merged, outer[k])
			outer = merged
			break
		}
	}

	for outer in outer_loops {
		_ear_clip_ccw_2d(outer[:], out_tris_2d)
	}
	return len(out_tris_2d^) > 0
}

@(private = "file")
_run_faker_standard_clip_and_caps :: proc(
	a_verts:                   []gfx.Vertex,
	a_min, a_max:              [3]f32,
	src_inds:                  []u32,
	hulls:                     []CSG_Convex,
	faker_render_cut_interior: bool,
) -> (
	clipped_a_verts: [dynamic]gfx.Vertex,
	clipped_a_inds:  [dynamic]u32,
	cap_b_verts:     [dynamic]gfx.Vertex,
	cap_b_inds:      [dynamic]u32,
) {
	PLANE_FLAG_INTERNAL_SEAM :: u8(1)

	hull_plane_flags := make([][]u8, len(hulls), context.temp_allocator)
	for hi in 0 ..< len(hulls) {
		h := hulls[hi]
		hull_plane_flags[hi] = make([]u8, len(h.planes), context.temp_allocator)
		for pi in 0 ..< len(h.planes) {
			p := h.planes[pi]
			if p.mat_slot == 0 {
				is_seam := false
				for hj in 0 ..< len(hulls) {
					if hj == hi do continue
					oh := hulls[hj]
					if !aabb_overlaps(h.aabb_min, h.aabb_max, oh.aabb_min, oh.aabb_max, 0.03) do continue
					for op in oh.planes {
						if linalg.dot(p.normal, op.normal) < -0.985 && abs(p.dist + op.dist) < 0.03 {
							is_seam = true
							break
						}
					}
					if is_seam do break
				}
				if is_seam {
					hull_plane_flags[hi][pi] |= PLANE_FLAG_INTERNAL_SEAM
				}
			}
		}
	}

	clipped_a_verts = make([dynamic]gfx.Vertex, 0, len(a_verts) * 2, context.temp_allocator)
	clipped_a_inds  = make([dynamic]u32,        0, len(src_inds) * 2, context.temp_allocator)
	poly_curr := make([dynamic]gfx.Vertex, 0, 16, context.temp_allocator)
	poly_next := make([dynamic]gfx.Vertex, 0, 16, context.temp_allocator)

	tri_n := len(src_inds) / 3
	for ti in 0 ..< tri_n {
		i0, i1, i2 := src_inds[ti * 3 + 0], src_inds[ti * 3 + 1], src_inds[ti * 3 + 2]
		if int(i0) >= len(a_verts) || int(i1) >= len(a_verts) || int(i2) >= len(a_verts) do continue
		v0, v1, v2 := a_verts[i0], a_verts[i1], a_verts[i2]
		t_min := linalg.min(v0.position, linalg.min(v1.position, v2.position))
		t_max := linalg.max(v0.position, linalg.max(v1.position, v2.position))

		if len(hulls) > 1 {
			tv_pos := [3][3]f32{v0.position, v1.position, v2.position}
			verts_in_union := true
			for vp in tv_pos {
				in_any := false
				for h in hulls {
					if !aabb_overlaps(vp, vp, h.aabb_min, h.aabb_max, 4e-3) do continue
					ok_h := true
					for p in h.planes {
						if linalg.dot(p.normal, vp) - p.dist > 4e-3 {
							ok_h = false
							break
						}
					}
					if ok_h {
						in_any = true
						break
					}
				}
				if !in_any {
					verts_in_union = false
					break
				}
			}
			if verts_in_union {
				crosses_cut := false
				outer_cut_chk: for h, hi in hulls {
					if !aabb_overlaps(t_min, t_max, h.aabb_min, h.aabb_max, 1e-3) do continue
					for p, pi in h.planes {
						if (hull_plane_flags[hi][pi] & PLANE_FLAG_INTERNAL_SEAM) != 0 do continue
						if linalg.dot(p.normal, v0.position) - p.dist > 1e-3 ||
						   linalg.dot(p.normal, v1.position) - p.dist > 1e-3 ||
						   linalg.dot(p.normal, v2.position) - p.dist > 1e-3 {
							crosses_cut = true
							break outer_cut_chk
						}
					}
				}
				if !crosses_cut {
					bv := u32(len(clipped_a_verts))
					append(&clipped_a_verts, v0, v1, v2)
					append(&clipped_a_inds, bv, bv + 1, bv + 2)
					continue
				}
			}
		}

		for h in hulls {
			if !aabb_overlaps(t_min, t_max, h.aabb_min, h.aabb_max, 1e-3) do continue

			rejected := false
			all_in   := true
			for p in h.planes {
				d0 := linalg.dot(p.normal, v0.position) - p.dist
				d1 := linalg.dot(p.normal, v1.position) - p.dist
				d2 := linalg.dot(p.normal, v2.position) - p.dist
				if d0 > 1e-4 && d1 > 1e-4 && d2 > 1e-4 {
					rejected = true
					break
				}
				if d0 > 1e-4 || d1 > 1e-4 || d2 > 1e-4 {
					all_in = false
				}
			}
			if rejected do continue

			if all_in {
				bv := u32(len(clipped_a_verts))
				append(&clipped_a_verts, v0, v1, v2)
				append(&clipped_a_inds, bv, bv + 1, bv + 2)
			} else {
				clear(&poly_curr)
				append(&poly_curr, v0, v1, v2)
				for p in h.planes {
					_clip_vertex_poly_by_plane(poly_curr[:], p, &poly_next)
					poly_curr, poly_next = poly_next, poly_curr
					if len(poly_curr) < 3 do break
				}
				if len(poly_curr) >= 3 {
					bv := u32(len(clipped_a_verts))
					for pv in poly_curr do append(&clipped_a_verts, pv)
					fan_n := u32(len(poly_curr) - 2)
					for k in 0 ..< fan_n {
						append(&clipped_a_inds, bv, bv + k + 1, bv + k + 2)
					}
				}
			}
		}
	}

	cap_b_verts = make([dynamic]gfx.Vertex, 0, 128, context.temp_allocator)
	cap_b_inds  = make([dynamic]u32,        0, 256, context.temp_allocator)

	if faker_render_cut_interior && len(a_verts) > 0 {
		planar_uv_for_plane :: proc(pos: [3]f32, n: [3]f32, uv_scale: f32) -> [2]f32 {
			s := uv_scale if uv_scale > 1e-4 else 0.5
			an := [3]f32{abs(n.x), abs(n.y), abs(n.z)}
			if an.y >= an.x && an.y >= an.z {
				return {pos.x * s, pos.z * s}
			} else if an.x >= an.y && an.x >= an.z {
				return {pos.z * s, pos.y * s}
			}
			return {pos.x * s, pos.y * s}
		}

		// Precompute FULL original mesh `A` 26-DOP strictly as fallback for non-watertight open source meshes
		// (NEVER from `surviving_a`, which collapses interior caps on multi-sliced wedges!).
		dop_dirs := CSG_DOP26_DIRS
		full_a_dop: [26]CSG_Plane
		for d, di in dop_dirs {
			max_d: f32 = -1e30
			for va in a_verts {
				proj := linalg.dot(d, va.position)
				if proj > max_d do max_d = proj
			}
			full_a_dop[di] = CSG_Plane{normal = d, dist = max_d + 0.0005}
		}

		clean_b_faces := make([dynamic]CSG_Face_Poly, 0, len(hulls) * 6, context.temp_allocator)
		csg_extract_clean_polygons_from_hulls(hulls[:], &clean_b_faces, context.temp_allocator)

		tris_2d    := make([dynamic][3][2]f32, 0, 64, context.temp_allocator)
		fp_2d      := make([dynamic][2]f32,    0, 32, context.temp_allocator)
		clip_a_2d  := make([dynamic][2]f32,    0, 16, context.temp_allocator)
		clip_b_2d  := make([dynamic][2]f32,    0, 16, context.temp_allocator)
		poly_buf_a := make([dynamic][3]f32,    0, 32, context.temp_allocator)
		poly_buf_b := make([dynamic][3]f32,    0, 32, context.temp_allocator)

		_ = a_min
		_ = a_max

		for fp in clean_b_faces {
			if len(fp.verts) < 3 do continue
			fp_dist := linalg.dot(fp.normal, fp.verts[0])

			// Check if this plane actually intersects the interior of FULL closed mesh `A`
			// (outer box envelope planes sit outside `A` -> skipped immediately in O(N)!)
			has_front := false
			has_back  := false
			for va in a_verts {
				sd := linalg.dot(fp.normal, va.position) - fp_dist
				if sd >  0.002 do has_front = true
				if sd < -0.002 do has_back  = true
				if has_front && has_back do break
			}
			if !has_front || !has_back do continue

			u_ax, v_ax := plane_tangent_basis(fp.normal)
			plane_origin := fp.normal * fp_dist

			// Project convex face `fp` onto `(u_ax, v_ax)` and guarantee CCW winding matching `+fp.normal`
			clear(&fp_2d)
			for pt in fp.verts {
				rel := pt - plane_origin
				append(&fp_2d, [2]f32{linalg.dot(rel, u_ax), linalg.dot(rel, v_ax)})
			}
			if _signed_area_2d(fp_2d[:]) < 0.0 {
				for li := 0; li < len(fp_2d) / 2; li += 1 {
					ri := len(fp_2d) - 1 - li
					fp_2d[li], fp_2d[ri] = fp_2d[ri], fp_2d[li]
				}
			}

			// Exact Watertight Cross-Section: `Triangulate(S(A_full, P)) ∩ ConvexPoly2D(fp)`!
			if _faker_build_exact_plane_cross_section_2d(a_verts, src_inds, fp.normal, fp_dist, u_ax, v_ax, plane_origin, &tris_2d) {
				for tri2 in tris_2d {
					_clip_poly_2d_by_convex_ccw(tri2, fp_2d[:], &clip_a_2d, &clip_b_2d)
					if len(clip_a_2d) < 3 || _signed_area_2d(clip_a_2d[:]) <= 1e-6 do continue
					bv := u32(len(cap_b_verts))
					for q in clip_a_2d {
						p3 := plane_origin + u_ax * q.x + v_ax * q.y
						append(&cap_b_verts, gfx.Vertex{
							position = p3,
							normal   = fp.normal,
							uv       = planar_uv_for_plane(p3, fp.normal, fp.uv_scale),
							color    = {255, 255, 255, 255},
						})
					}
					for k in 0 ..< u32(len(clip_a_2d) - 2) {
						append(&cap_b_inds, bv, bv + k + 1, bv + k + 2)
					}
				}
			} else if fp.mat_slot != 0 {
				// Fallback ONLY when source mesh `A` is non-watertight/open: clip `fp` to full-`A` 26-DOP
				clear(&poly_buf_a)
				append(&poly_buf_a, ..fp.verts[:])
				for dp in full_a_dop {
					clip_polygon_by_plane(poly_buf_a[:], dp, &poly_buf_b)
					poly_buf_a, poly_buf_b = poly_buf_b, poly_buf_a
					if len(poly_buf_a) < 3 do break
				}
				if len(poly_buf_a) >= 3 && polygon_area(poly_buf_a[:]) > 1e-5 {
					bv := u32(len(cap_b_verts))
					for pt in poly_buf_a {
						append(&cap_b_verts, gfx.Vertex{
							position = pt,
							normal   = fp.normal,
							uv       = planar_uv_for_plane(pt, fp.normal, fp.uv_scale),
							color    = {255, 255, 255, 255},
						})
					}
					for k in 0 ..< u32(len(poly_buf_a) - 2) {
						append(&cap_b_inds, bv, bv + k + 1, bv + k + 2)
					}
				}
			}
		}
	}
	return
}

@(private = "file")
_pack_merged_faker_mesh :: proc(
	a_verts:              []gfx.Vertex,
	a_inds:               []u32,
	b_verts:              []gfx.Vertex,
	b_inds:               []u32,
	has_distinct_cut_mat: bool,
	alloc := context.temp_allocator,
) -> (verts: [dynamic]gfx.Vertex, inds: [dynamic]u32, subs: [dynamic]engine.Mesh_Submesh) {
	verts = make([dynamic]gfx.Vertex, 0, len(a_verts) + len(b_verts), alloc)
	inds  = make([dynamic]u32,        0, len(a_inds) + len(b_inds), alloc)
	subs  = make([dynamic]engine.Mesh_Submesh, 0, 2, alloc)
	append(&verts, ..a_verts)
	append(&inds, ..a_inds)
	if len(b_verts) > 0 && len(b_inds) > 0 {
		base_v := u32(len(verts))
		append(&verts, ..b_verts)
		first_b := u32(len(inds))
		for idx in b_inds {
			append(&inds, base_v + idx)
		}
		if has_distinct_cut_mat {
			append(&subs, engine.Mesh_Submesh{first_index = 0, index_count = u32(len(a_inds))})
			append(&subs, engine.Mesh_Submesh{first_index = first_b, index_count = u32(len(b_inds))})
		} else {
			append(&subs, engine.Mesh_Submesh{first_index = 0, index_count = u32(len(inds))})
		}
	} else {
		append(&subs, engine.Mesh_Submesh{first_index = 0, index_count = u32(len(inds))})
	}
	return
}

@(private = "file")
_Faker_Src_Key :: struct {
	guid:     engine.Asset_GUID,
	local_id: engine.Local_ID,
}

_Faker_Src_Entry :: struct {
	verts: []gfx.Vertex,
	inds:  []u32,
	refs:  i32,
}

@(private = "file")
_faker_src_cache: map[_Faker_Src_Key]^_Faker_Src_Entry
@(private = "file")
_faker_src_cache_mu: sync.Mutex

@(private = "file")
_faker_src_entry_release :: proc(entry: ^_Faker_Src_Entry) {
	if entry == nil do return
	if sync.atomic_sub(&entry.refs, 1) == 1 {
		alloc := runtime.default_allocator()
		if entry.verts != nil do delete(entry.verts, alloc)
		if entry.inds != nil  do delete(entry.inds, alloc)
		free(entry, alloc)
	}
}

@(private = "file")
_get_or_cache_faker_src :: proc(guid: engine.Asset_GUID, local_id: engine.Local_ID) -> (entry: ^_Faker_Src_Entry, ok: bool) {
	if engine.asset_guid_is_empty(guid) do return nil, false
	key := _Faker_Src_Key{guid = guid, local_id = local_id}
	sync.mutex_lock(&_faker_src_cache_mu)
	if existing, found := _faker_src_cache[key]; found && existing != nil {
		sync.atomic_add(&existing.refs, 1)
		sync.mutex_unlock(&_faker_src_cache_mu)
		if len(existing.verts) > 0 && len(existing.inds) >= 3 {
			return existing, true
		}
		_faker_src_entry_release(existing)
		return nil, false
	}
	sync.mutex_unlock(&_faker_src_cache_mu)

	tmp_mf := engine.MeshFilter{mesh = engine.PPtr{guid = guid, local_id = local_id}}
	if gfx.device() != nil {
		if part, pok := engine.mesh_filter_part(&tmp_mf); pok {
			_, _ = engine.mesh_load(guid, part)
		}
	}
	raw_v, raw_i, rok := engine.mesh_read_cpu_geometry(&tmp_mf, context.temp_allocator)
	if !rok || len(raw_v) == 0 || len(raw_i) < 3 do return nil, false

	alloc := runtime.default_allocator()
	v_copy := make([]gfx.Vertex, len(raw_v), alloc)
	copy(v_copy, raw_v)
	i_copy := make([]u32, len(raw_i), alloc)
	copy(i_copy, raw_i)
	created := new(_Faker_Src_Entry, alloc)
	created.verts = v_copy
	created.inds  = i_copy
	created.refs  = 2 // 1 for cache + 1 for caller

	sync.mutex_lock(&_faker_src_cache_mu)
	if existing, found := _faker_src_cache[key]; found && existing != nil {
		sync.atomic_add(&existing.refs, 1)
		sync.mutex_unlock(&_faker_src_cache_mu)
		delete(v_copy, alloc)
		delete(i_copy, alloc)
		free(created, alloc)
		return existing, true
	}
	_faker_src_cache[key] = created
	sync.mutex_unlock(&_faker_src_cache_mu)
	return created, true
}

@(private = "package")
csg_faker_src_cache_invalidate :: proc(mesh_guid: engine.Asset_GUID) {
	if engine.asset_guid_is_empty(mesh_guid) do return
	sync.mutex_lock(&_faker_src_cache_mu)
	if len(_faker_src_cache) == 0 {
		sync.mutex_unlock(&_faker_src_cache_mu)
		return
	}
	to_release := make([dynamic]^_Faker_Src_Entry, 0, 4, context.temp_allocator)
	to_del := make([dynamic]_Faker_Src_Key, 0, 4, context.temp_allocator)
	for k in _faker_src_cache {
		if k.guid == mesh_guid do append(&to_del, k)
	}
	for k in to_del {
		if entry, ok := _faker_src_cache[k]; ok {
			append(&to_release, entry)
			delete_key(&_faker_src_cache, k)
		}
	}
	sync.mutex_unlock(&_faker_src_cache_mu)
	for entry in to_release do _faker_src_entry_release(entry)
}

@(private = "package")
csg_faker_src_cache_shutdown :: proc() {
	sync.mutex_lock(&_faker_src_cache_mu)
	to_release := make([dynamic]^_Faker_Src_Entry, 0, len(_faker_src_cache), context.temp_allocator)
	for _, entry in _faker_src_cache {
		append(&to_release, entry)
	}
	delete(_faker_src_cache)
	_faker_src_cache = nil
	sync.mutex_unlock(&_faker_src_cache_mu)
	for entry in to_release do _faker_src_entry_release(entry)
}

@(private = "file")
_Async_Faker_Clip_Job :: struct {
	world_id:            u64,
	owner:               engine.Transform_Handle,
	clip_gen:            u64,
	pair_id:             u64,
	enqueued_tick:       time.Tick,
	is_dynamic:          bool,
	render_cut_interior: bool,
	prune_empty_lips:    bool,
	has_distinct_cut:    bool,
	owns_src:            bool,
	a_guid:              engine.Asset_GUID,
	b_cap_guid:          engine.Asset_GUID,
	local_m:             matrix[4, 4]f32,
	rot_m:               matrix[4, 4]f32,
	inv_scale:           [3]f32,
	src_entry:           ^_Faker_Src_Entry,
	src_verts:           []gfx.Vertex,
	src_inds:            []u32,
	hulls:               [dynamic]CSG_Convex,
	out_verts:           [dynamic]gfx.Vertex,
	out_inds:            [dynamic]u32,
	out_subs:            [dynamic]engine.Mesh_Submesh,
	out_empty:           bool,
}

@(private = "file")
_pending_faker_commits: [dynamic]^_Async_Faker_Clip_Job
@(private = "file")
_pending_faker_commits_mu: sync.Mutex
@(private = "file")
_faker_pair_seq: u64

@(private = "package")
csg_next_faker_clip_pair_id :: proc() -> u64 {
	sync.mutex_lock(&_pending_faker_commits_mu)
	_faker_pair_seq += 1
	id := _faker_pair_seq
	sync.mutex_unlock(&_pending_faker_commits_mu)
	return id
}

@(private = "file")
_enqueue_faker_commit :: proc(job: ^_Async_Faker_Clip_Job) {
	if job == nil do return
	job.enqueued_tick = time.tick_now()
	sync.mutex_lock(&_pending_faker_commits_mu)
	append(&_pending_faker_commits, job)
	sync.mutex_unlock(&_pending_faker_commits_mu)
}

@(private = "package")
csg_pump_faker_commits :: proc(max_jobs := 4, budget_ms := f64(1.5)) -> int {
	t0 := time.tick_now()
	committed := 0
	for committed < max_jobs {
		job_a: ^_Async_Faker_Clip_Job = nil
		job_b: ^_Async_Faker_Clip_Job = nil
		sync.mutex_lock(&_pending_faker_commits_mu)
		n := len(_pending_faker_commits)
		for i in 0 ..< n {
			cand := _pending_faker_commits[i]
			if cand == nil {
				ordered_remove(&_pending_faker_commits, i)
				break
			}
			if cand.pair_id == 0 {
				job_a = cand
				ordered_remove(&_pending_faker_commits, i)
				break
			}
			// Atomic sibling pair commit: wait until both halves are ready (or 120ms safety timeout).
			mate_idx := -1
			for j in i + 1 ..< n {
				if _pending_faker_commits[j] != nil && _pending_faker_commits[j].pair_id == cand.pair_id {
					mate_idx = j
					break
				}
			}
			if mate_idx >= 0 {
				job_b = _pending_faker_commits[mate_idx]
				job_a = cand
				ordered_remove(&_pending_faker_commits, mate_idx)
				ordered_remove(&_pending_faker_commits, i)
				break
			}
			if time.duration_milliseconds(time.tick_since(cand.enqueued_tick)) >= 120.0 {
				job_a = cand
				ordered_remove(&_pending_faker_commits, i)
				break
			}
		}
		sync.mutex_unlock(&_pending_faker_commits_mu)

		if job_a == nil do break
		_commit_async_faker_clip(job_a)
		committed += 1
		if job_b != nil {
			_commit_async_faker_clip(job_b)
			committed += 1
		}
		if time.duration_milliseconds(time.tick_since(t0)) >= budget_ms {
			break
		}
	}
	return committed
}

@(private = "package")
csg_flush_faker_commits_shutdown :: proc() {
	sync.mutex_lock(&_pending_faker_commits_mu)
	alloc := runtime.default_allocator()
	for job in _pending_faker_commits {
		if job == nil do continue
		_free_async_faker_clip_inputs(job)
		delete(job.out_verts)
		delete(job.out_inds)
		delete(job.out_subs)
		free(job, alloc)
	}
	delete(_pending_faker_commits)
	_pending_faker_commits = nil
	sync.mutex_unlock(&_pending_faker_commits_mu)
}

@(private = "file")
_free_async_faker_clip_inputs :: proc(job: ^_Async_Faker_Clip_Job) {
	alloc := runtime.default_allocator()
	if job.src_entry != nil {
		_faker_src_entry_release(job.src_entry)
		job.src_entry = nil
	} else if job.owns_src {
		if job.src_verts != nil { delete(job.src_verts, alloc) }
		if job.src_inds != nil  { delete(job.src_inds, alloc) }
	}
	job.src_verts = nil
	job.src_inds = nil
	for &h in job.hulls do convex_destroy(&h)
	delete(job.hulls)
	job.hulls = nil
}

@(private = "file")
_commit_async_faker_clip :: proc(raw: rawptr) {
	job := cast(^_Async_Faker_Clip_Job)raw
	if job == nil do return
	alloc := runtime.default_allocator()
	defer {
		delete(job.out_verts)
		delete(job.out_inds)
		delete(job.out_subs)
		free(job, alloc)
	}

	w := engine.ctx_world()
	if w == nil || w.id != job.world_id || !engine.pool_valid(&w.transforms, engine.Handle(job.owner)) do return
	_, vol := engine.transform_get_comp(job.owner, CSGVolume)
	fk := csg_faker(vol)
	if vol == nil || fk == nil || fk.async_clip_gen != job.clip_gen do return

	vol.runtime_flags -= {.Faker_Async_In_Flight}
	vol.runtime_flags -= {.GPU_Dirty}
	csg_set_rflag(vol, .Faker_Clipped_Empty, job.out_empty)
	fk.stale_pivot_offset = {}
	vol.runtime_flags -= {.Faker_Hide_Until_Clipped}
	was_held := (.Faker_Hold_Physics in vol.runtime_flags)
	vol.runtime_flags -= {.Faker_Hold_Physics}

	if !job.out_empty && len(job.out_verts) >= 3 && len(job.out_inds) >= 3 {
		engine.mesh_upsert_procedural(
			job.a_guid,
			job.out_verts[:],
			job.out_inds[:],
			job.out_subs[:],
			keep_cpu_buffers = false,
			mark_sdf_dirty   = !job.is_dynamic,
		)
	} else {
		engine.mesh_remove_procedural(job.a_guid, !job.is_dynamic)
	}
	engine.mesh_remove_procedural(job.b_cap_guid, !job.is_dynamic)

	if was_held {
		csg_volume_sync_colliders_only(vol)
	}
}

@(private = "file")
_async_faker_clip_worker :: proc(raw: rawptr) {
	job := cast(^_Async_Faker_Clip_Job)raw
	if job == nil do return

	alloc := runtime.default_allocator()
	a_verts := make([]gfx.Vertex, len(job.src_verts), context.temp_allocator)
	a_min := [3]f32{ 1e30,  1e30,  1e30}
	a_max := [3]f32{-1e30, -1e30, -1e30}
	for v, i in job.src_verts {
		p4 := job.local_m * [4]f32{v.position.x, v.position.y, v.position.z, 1.0}
		ns := v.normal * job.inv_scale
		n4 := job.rot_m * [4]f32{ns.x, ns.y, ns.z, 0.0}
		nl := linalg.normalize0(n4.xyz)
		if linalg.length2(nl) < 1e-4 do nl = {0, 1, 0}
		a_verts[i]          = v
		a_verts[i].position = p4.xyz
		a_verts[i].normal   = nl
		a_min = linalg.min(a_min, p4.xyz)
		a_max = linalg.max(a_max, p4.xyz)
	}

	if job.prune_empty_lips && len(job.hulls) > 0 {
		lip_dirs := _lip_prune_dirs()
		prune_poly_a := make([dynamic]gfx.Vertex, 0, 16, context.temp_allocator)
		prune_poly_b := make([dynamic]gfx.Vertex, 0, 16, context.temp_allocator)
		tri_total := len(job.src_inds) / 3
		for hi := len(job.hulls) - 1; hi >= 0; hi -= 1 {
			keep, _ := _eval_and_tighten_single_hull(&job.hulls[hi], a_verts, a_min, a_max, job.src_inds, tri_total, lip_dirs, &prune_poly_a, &prune_poly_b)
			if !keep {
				convex_destroy(&job.hulls[hi])
				ordered_remove(&job.hulls, hi)
			}
		}
	}

	if len(job.hulls) == 0 {
		job.out_empty = true
	} else {
		ca_v, ca_i, cb_v, cb_i := _run_faker_standard_clip_and_caps(
			a_verts,
			a_min,
			a_max,
			job.src_inds,
			job.hulls[:],
			job.render_cut_interior,
		)
		has_a := len(ca_v) >= 3 && len(ca_i) >= 3
		has_b := len(cb_v) >= 3 && len(cb_i) >= 3
		if !has_a && !has_b {
			job.out_empty = true
		} else if has_a {
			job.out_verts, job.out_inds, job.out_subs = _pack_merged_faker_mesh(
				ca_v[:],
				ca_i[:],
				cb_v[:] if has_b else nil,
				cb_i[:] if has_b else nil,
				job.has_distinct_cut,
				alloc,
			)
		} else {
			job.out_verts = make([dynamic]gfx.Vertex, len(cb_v), alloc)
			copy(job.out_verts[:], cb_v[:])
			job.out_inds = make([dynamic]u32, len(cb_i), alloc)
			copy(job.out_inds[:], cb_i[:])
			job.out_subs = make([dynamic]engine.Mesh_Submesh, 1, alloc)
			job.out_subs[0] = engine.Mesh_Submesh{first_index = 0, index_count = u32(len(cb_i))}
		}
	}

	_free_async_faker_clip_inputs(job)
	_enqueue_faker_commit(job)
}

// Fast-path synchronous frame-0 clip for `.fmesh` volumes <= `max_tris` triangles:
// clips and uploads the procedural clipped mesh immediately on the slicing frame with ZERO flash/pop.
@(private = "package")
csg_clip_faker_mesh_sync_if_fast :: proc(vol: ^CSGVolume, max_tris := 4096) -> bool {
	if vol == nil || vol.owner == {} || gfx.device() == nil do return false
	fk := csg_faker(vol)
	if (vol.kind != .Faker_Mesh) || fk == nil || engine.asset_guid_is_empty(fk.mesh_guid) do return false
	has_deform := ((.Soft_Deform in vol.flags) && len(vol.soft_deform_stamps) > 0) || (.Deform_Debug_Heatmap in vol.runtime_flags)
	has_vox64_cuts := false
	for _, ch in vol.chunks {
		if ch != nil && ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts {
			has_vox64_cuts = true
			break
		}
	}
	if has_deform || has_vox64_cuts || (fk.cut_grid64 != nil && fk.cut_grid64.has_cuts) {
		return false
	}
	if len(fk.slice_planes) == 0 && len(vol.recorded_blasts) == 0 {
		return false
	}
	src_entry, ok := _get_or_cache_faker_src(fk.mesh_guid, fk.mesh_local_id)
	if !ok || src_entry == nil do return false
	defer _faker_src_entry_release(src_entry)
	src_verts := src_entry.verts
	src_inds  := src_entry.inds
	if len(src_verts) == 0 || len(src_inds) < 3 do return false
	if len(src_inds) / 3 > max_tris do return false

	scale := fk.mesh_scale
	if linalg.length2(scale) < 1e-4 do scale = {1, 1, 1}
	rot_deg := fk.mesh_rot_deg
	rot_q := linalg.quaternion_from_euler_angles_f32(math.to_radians(rot_deg.y), math.to_radians(rot_deg.x), math.to_radians(rot_deg.z), .YXZ)
	rot_m := linalg.matrix4_from_quaternion_f32(rot_q)
	local_m := linalg.matrix4_translate_f32(fk.mesh_offset) * rot_m * linalg.matrix4_scale_f32(scale)
	inv_scale := [3]f32{
		1.0 / (scale.x if abs(scale.x) > 1e-4 else 1.0),
		1.0 / (scale.y if abs(scale.y) > 1e-4 else 1.0),
		1.0 / (scale.z if abs(scale.z) > 1e-4 else 1.0),
	}

	a_verts := make([]gfx.Vertex, len(src_verts), context.temp_allocator)
	a_min := [3]f32{ 1e30,  1e30,  1e30}
	a_max := [3]f32{-1e30, -1e30, -1e30}
	for v, i in src_verts {
		p4 := local_m * [4]f32{v.position.x, v.position.y, v.position.z, 1.0}
		ns := v.normal * inv_scale
		n4 := rot_m * [4]f32{ns.x, ns.y, ns.z, 0.0}
		nl := linalg.normalize0(n4.xyz)
		if linalg.length2(nl) < 1e-4 do nl = {0, 1, 0}
		a_verts[i]          = v
		a_verts[i].position = p4.xyz
		a_verts[i].normal   = nl
		a_min = linalg.min(a_min, p4.xyz)
		a_max = linalg.max(a_max, p4.xyz)
	}

	hulls := make([dynamic]CSG_Convex, 0, max(len(vol.runtime_hulls), 4), context.temp_allocator)
	for _, ch in vol.chunks {
		if ch == nil do continue
		for &h in ch.destructible_hulls   do append(&hulls, h)
		for &h in ch.indestructible_hulls do append(&hulls, h)
	}
	if len(hulls) == 0 && len(vol.runtime_hulls) > 0 {
		for &h in vol.runtime_hulls do append(&hulls, h)
	}

	fk.async_clip_gen = _csg_next_async_gen()
	vol.runtime_flags -= {.Faker_Async_In_Flight, .GPU_Dirty, .Faker_Hide_Until_Clipped, .Faker_Hold_Physics}
	fk.stale_pivot_offset = {}
	a_guid := make_faker_clipped_guid(vol.owner)
	b_cap_guid := make_faker_cut_cap_guid(vol.owner)
	is_dyn := (.Dynamic_Rigidbody in vol.flags)

	out_empty := false
	if len(hulls) == 0 {
		out_empty = true
	} else {
		if (.Faker_Prune_Empty_Lips in vol.flags) {
			if _prune_empty_hull_lips_vol(vol, a_verts, a_min, a_max, src_inds) {
				clear(&hulls)
				for _, ch in vol.chunks {
					if ch == nil do continue
					append(&hulls, ..ch.destructible_hulls[:])
					append(&hulls, ..ch.indestructible_hulls[:])
				}
				if len(hulls) == 0 && len(vol.runtime_hulls) > 0 {
					append(&hulls, ..vol.runtime_hulls[:])
				}
			}
		}
		if len(hulls) == 0 {
			out_empty = true
		} else {
			ca_v, ca_i, cb_v, cb_i := _run_faker_standard_clip_and_caps(
				a_verts, a_min, a_max, src_inds, hulls[:], (.Faker_Render_Cut_Interior in vol.flags),
			)
			has_a := len(ca_v) >= 3 && len(ca_i) >= 3
			has_b := len(cb_v) >= 3 && len(cb_i) >= 3
			if !has_a && !has_b {
				out_empty = true
			} else if has_a {
				mv, mi, ms := _pack_merged_faker_mesh(
					ca_v[:], ca_i[:], cb_v[:] if has_b else nil, cb_i[:] if has_b else nil,
					!engine.asset_guid_is_empty(vol.faker_cut_material_guid), context.temp_allocator,
				)
				engine.mesh_upsert_procedural(a_guid, mv[:], mi[:], ms[:], keep_cpu_buffers = false, mark_sdf_dirty = !is_dyn)
			} else {
				subs := [1]engine.Mesh_Submesh{{first_index = 0, index_count = u32(len(cb_i))}}
				engine.mesh_upsert_procedural(a_guid, cb_v[:], cb_i[:], subs[:], keep_cpu_buffers = false, mark_sdf_dirty = !is_dyn)
			}
		}
	}
	csg_set_rflag(vol, .Faker_Clipped_Empty, out_empty)
	if out_empty {
		engine.mesh_remove_procedural(a_guid, !is_dyn)
	}
	engine.mesh_remove_procedural(b_cap_guid, !is_dyn)
	return true
}

// Dispatches clipped Faker CSG + cut-cap construction onto Jobs V2 `.Background` lane
// and commits the GPU mesh on the main thread with zero frame hitch and zero CSG cube pop.
@(private = "package")
csg_dispatch_async_faker_clip :: proc(vol: ^CSGVolume, pair_id: u64 = 0) -> bool {
	if vol == nil || vol.owner == {} || gfx.device() == nil do return false
	fk := csg_faker(vol)
	if (vol.kind != .Faker_Mesh) || fk == nil || engine.asset_guid_is_empty(fk.mesh_guid) do return false
	has_deform := ((.Soft_Deform in vol.flags) && len(vol.soft_deform_stamps) > 0) || (.Deform_Debug_Heatmap in vol.runtime_flags)
	has_vox64_cuts := false
	for _, ch in vol.chunks {
		if ch != nil && ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts {
			has_vox64_cuts = true
			break
		}
	}
	if has_deform || has_vox64_cuts || (fk.cut_grid64 != nil && fk.cut_grid64.has_cuts) {
		return false
	}
	if len(fk.slice_planes) == 0 && len(vol.recorded_blasts) == 0 {
		return false
	}
	w := engine.ctx_world()
	if w == nil do return false

	src_entry, ok := _get_or_cache_faker_src(fk.mesh_guid, fk.mesh_local_id)
	if !ok || src_entry == nil do return false
	if len(src_entry.verts) == 0 || len(src_entry.inds) < 3 {
		_faker_src_entry_release(src_entry)
		return false
	}

	scale := fk.mesh_scale
	if linalg.length2(scale) < 1e-4 do scale = {1, 1, 1}
	rot_deg := fk.mesh_rot_deg
	rot_q := linalg.quaternion_from_euler_angles_f32(math.to_radians(rot_deg.y), math.to_radians(rot_deg.x), math.to_radians(rot_deg.z), .YXZ)
	rot_m := linalg.matrix4_from_quaternion_f32(rot_q)
	local_m := linalg.matrix4_translate_f32(fk.mesh_offset) * rot_m * linalg.matrix4_scale_f32(scale)
	inv_scale := [3]f32{
		1.0 / (scale.x if abs(scale.x) > 1e-4 else 1.0),
		1.0 / (scale.y if abs(scale.y) > 1e-4 else 1.0),
		1.0 / (scale.z if abs(scale.z) > 1e-4 else 1.0),
	}

	alloc := runtime.default_allocator()
	job := new(_Async_Faker_Clip_Job, alloc)
	fk.async_clip_gen = _csg_next_async_gen()
	vol.runtime_flags += {.Faker_Async_In_Flight}
	job.world_id            = w.id
	job.owner               = vol.owner
	job.clip_gen            = fk.async_clip_gen
	job.pair_id             = pair_id
	job.is_dynamic          = (.Dynamic_Rigidbody in vol.flags)
	job.render_cut_interior = (.Faker_Render_Cut_Interior in vol.flags)
	job.prune_empty_lips    = (.Faker_Prune_Empty_Lips in vol.flags)
	job.has_distinct_cut    = !engine.asset_guid_is_empty(vol.faker_cut_material_guid)
	job.owns_src            = false
	job.a_guid              = make_faker_clipped_guid(vol.owner)
	job.b_cap_guid          = make_faker_cut_cap_guid(vol.owner)
	job.local_m             = local_m
	job.rot_m               = rot_m
	job.inv_scale           = inv_scale

	job.src_entry = src_entry
	job.src_verts = src_entry.verts
	job.src_inds  = src_entry.inds

	job.hulls = make([dynamic]CSG_Convex, 0, max(len(vol.runtime_hulls), 4), alloc)
	for _, ch in vol.chunks {
		if ch == nil do continue
		for &h in ch.destructible_hulls   do append(&job.hulls, convex_clone(h, alloc))
		for &h in ch.indestructible_hulls do append(&job.hulls, convex_clone(h, alloc))
	}
	if len(job.hulls) == 0 && len(vol.runtime_hulls) > 0 {
		for &h in vol.runtime_hulls do append(&job.hulls, convex_clone(h, alloc))
	}

	fence := _csg_worker_fence()
	engine.job_dispatch(_async_faker_clip_worker, job, fence, lane = .Background)
	return true
}

// Emits render commands for a `CSGVolume` configured as a **Faker CSG** (`vol.is_faker_mesh == true`):
// - Rule 1 ("If A is inside of B, render A"):
//   - When `B` is undamaged and `A` lies 100% inside `B`, emits `vol.faker_mesh_guid` as a fast hardware instance.
//   - When `B` is sliced, boolean-blasted, or soft-deformed, emits `make_faker_clipped_guid(vol.owner)` (`A` clipped to `B`).
// - Rule 2 ("If any part of B cuts inside A, render that part as B"):
//   - Emits `make_faker_cut_cap_guid(vol.owner)` (`B`'s interior cut faces clipped strictly to `A`),
//     while keeping the outer CSG shell of `B` hidden whenever `vol.faker_hide_outer_shell == true`!
@(private = "package")
_collect_faker_mesh_commands :: proc(
	vol:       ^CSGVolume,
	owner_h:   engine.Transform_Handle,
	model_mat: matrix[4, 4]f32,
	var_mats:  []engine.Asset_GUID,
	out:       ^[dynamic]engine.Render_Command,
) -> (skip_outer_csg_chunks: bool) {
	fk := csg_faker(vol)
	if vol == nil || (vol.kind != .Faker_Mesh) || fk == nil || engine.asset_guid_is_empty(fk.mesh_guid) {
		return false
	}

	// Resolve materials slice for inner mesh `A` (plus optional cut-cap / strain-damage submesh slot `[1]`)
	slot1_mat := vol.faker_cut_material_guid
	if (.Soft_Deform in vol.flags) && len(vol.soft_deform_stamps) > 0 && !engine.asset_guid_is_empty(vol.damage_material_guid) {
		slot1_mat = vol.damage_material_guid
	}
	mats_a := var_mats
	if !engine.asset_guid_is_empty(fk.material_guid) {
		if !engine.asset_guid_is_empty(slot1_mat) {
			custom_slice := make([]engine.Asset_GUID, 2, context.temp_allocator)
			custom_slice[0] = fk.material_guid
			custom_slice[1] = slot1_mat
			mats_a = custom_slice
		} else {
			custom_slice := make([]engine.Asset_GUID, 1, context.temp_allocator)
			custom_slice[0] = fk.material_guid
			mats_a = custom_slice
		}
	} else if !engine.asset_guid_is_empty(slot1_mat) && len(var_mats) > 0 {
		custom_slice := make([]engine.Asset_GUID, 2, context.temp_allocator)
		custom_slice[0] = var_mats[0]
		custom_slice[1] = slot1_mat
		mats_a = custom_slice
	}

	a_guid     := make_faker_clipped_guid(vol.owner)
	b_cap_guid := make_faker_cut_cap_guid(vol.owner)
	has_clipped_a := !engine.asset_guid_is_empty(a_guid) && engine.mesh_is_cached(a_guid)
	has_cut_cap_b := !engine.asset_guid_is_empty(b_cap_guid) && engine.mesh_is_cached(b_cap_guid)

	if has_clipped_a || has_cut_cap_b {
		draw_model := model_mat
		if linalg.length2(fk.stale_pivot_offset) > 1e-8 {
			draw_model = model_mat * linalg.matrix4_translate_f32(fk.stale_pivot_offset)
		}
		if has_clipped_a {
			append(out, engine.Render_Command{
				owner   = owner_h,
				variant = engine.Draw_Mesh{
					mesh          = a_guid,
					part          = 0,
					model         = draw_model,
					materials     = mats_a,
					unlit_heatmap = (.Deform_Debug_Heatmap in vol.runtime_flags),
					no_shadow     = (.Cast_Planar_Shadows not_in vol.flags),
				},
			})
		}
		if has_cut_cap_b {
			mats_b := mats_a
			if !engine.asset_guid_is_empty(vol.faker_cut_material_guid) {
				cut_slice := make([]engine.Asset_GUID, 1, context.temp_allocator)
				cut_slice[0] = vol.faker_cut_material_guid
				mats_b = cut_slice
			}
			append(out, engine.Render_Command{
				owner   = owner_h,
				variant = engine.Draw_Mesh{
					mesh          = b_cap_guid,
					part          = 0,
					model         = draw_model,
					materials     = mats_b,
					unlit_heatmap = (.Deform_Debug_Heatmap in vol.runtime_flags),
					no_shadow     = (.Cast_Planar_Shadows not_in vol.flags),
				},
			})
		}
		return (.Faker_Hide_Outer_Shell in vol.flags)
	}

	// Hard render guard: NEVER fall through to unmasked `vol.faker_mesh_guid` once a `.fmesh`
	// has been sliced or voxel-cut, EXCEPT on Slice #1 of an undamaged heavy (>4096 tri) `.fmesh`
	// while its first async clip pair is in flight (the spawned child is hidden via `.Faker_Hide_Until_Clipped`,
	// while the parent temporarily keeps showing its intact mesh offset back by `faker_stale_pivot_offset`
	// until the atomic `pair_id` commit swaps both halves in on the exact same frame!).
	is_cut_or_sliced := len(fk.slice_planes) > 0 || (.Has_Been_Sliced in vol.flags) || (fk.cut_grid64 != nil && fk.cut_grid64.has_cuts)
	allow_first_slice_bridge := is_cut_or_sliced &&
		(.Faker_Async_In_Flight in vol.runtime_flags) &&
		(.Faker_Hide_Until_Clipped not_in vol.runtime_flags) &&
		(.Faker_Clipped_Empty not_in vol.runtime_flags)
	if (.Faker_Clipped_Empty in vol.runtime_flags) || (.Faker_Hide_Until_Clipped in vol.runtime_flags) || (is_cut_or_sliced && !allow_first_slice_bridge) {
		return (.Faker_Hide_Outer_Shell in vol.flags)
	}

	// Compute local instance transform for undamaged visual mesh `A` inside CSG envelope `B`
	scale := fk.mesh_scale
	if linalg.length2(scale) < 1e-4 do scale = {1, 1, 1}
	off := fk.mesh_offset
	rot_deg := fk.mesh_rot_deg

	rx := math.to_radians(rot_deg.x)
	ry := math.to_radians(rot_deg.y)
	rz := math.to_radians(rot_deg.z)
	rot_q := linalg.quaternion_from_euler_angles_f32(ry, rx, rz, .YXZ)
	local_m := linalg.matrix4_translate_f32(off) * linalg.matrix4_from_quaternion_f32(rot_q) * linalg.matrix4_scale_f32(scale)
	inst_world_m := model_mat * local_m

	tmp_mf := engine.MeshFilter{mesh = engine.PPtr{guid = fk.mesh_guid, local_id = fk.mesh_local_id}}
	inst_part, part_ok := engine.mesh_filter_part(&tmp_mf)
	if !part_ok do inst_part = 0

	// Emit Hardware-Instanced `Draw_Mesh` command for undamaged visual mesh `A`!
	append(out, engine.Render_Command{
		owner   = owner_h,
		variant = engine.Draw_Mesh{
			mesh          = fk.mesh_guid,
			part          = inst_part,
			model         = inst_world_m,
			materials     = mats_a,
			unlit_heatmap = (.Deform_Debug_Heatmap in vol.runtime_flags),
			no_shadow     = (.Cast_Planar_Shadows not_in vol.flags),
		},
	})

	return (.Faker_Hide_Outer_Shell in vol.flags)
}
