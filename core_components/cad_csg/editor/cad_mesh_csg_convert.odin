package cad_csg_editor

// Live Mesh -> CSG compliance checker, multi-hull decomposition, line-trace wrapping, wrap-mode UI & instant `.fmesh` creation.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import im "haati:external/odin-imgui"
import engine "haati:engine"
import gfx "haati:engine/gfx"
import "haati:editor/widgets"
import cad_csg "haati:packages/cad_csg"
import hooks "haati:editor/plugin_hooks"

// ============================================================================
// LIVE `MESH -> CSG` COMPLIANCE CHECKER & CONVERTER
// ============================================================================

// Editor-only cache of pre-conversion source mesh & material GUIDs so `CSGVolume` stays slim at runtime.
@(private = "package")
_ed_orig_source_cache: map[engine.Transform_Handle][2]engine.Asset_GUID

@(private = "package")
_ed_orig_source_mesh_guid :: proc(owner: engine.Transform_Handle) -> engine.Asset_GUID {
	if pair, ok := _ed_orig_source_cache[owner]; ok do return pair[0]
	return {}
}

@(private = "package")
_ed_orig_source_mat_guid :: proc(owner: engine.Transform_Handle) -> engine.Asset_GUID {
	if pair, ok := _ed_orig_source_cache[owner]; ok do return pair[1]
	return {}
}

@(private = "package")
_ed_set_orig_source :: proc(owner: engine.Transform_Handle, mesh_guid: engine.Asset_GUID, mat_guid: engine.Asset_GUID) {
	if owner == {} do return
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	pair := _ed_orig_source_cache[owner]
	if engine.asset_guid_is_empty(pair[0]) && !engine.asset_guid_is_empty(mesh_guid) do pair[0] = mesh_guid
	if engine.asset_guid_is_empty(pair[1]) && !engine.asset_guid_is_empty(mat_guid)  do pair[1] = mat_guid
	if !engine.asset_guid_is_empty(pair[0]) || !engine.asset_guid_is_empty(pair[1]) {
		_ed_orig_source_cache[owner] = pair
	}
}

@(private = "package")
_ed_release_orig_source_cache :: proc() {
	if _ed_orig_source_cache != nil {
		prev := context.allocator
		context.allocator = runtime.default_allocator()
		delete(_ed_orig_source_cache)
		_ed_orig_source_cache = nil
		context.allocator = prev
	}
}

// Persists posed skeletal statue geometry to disk (`.glb`) when an AssetDB project is active,
// falling back to a procedural RAM GUID only in headless tests with no AssetDB.
@(private = "file")
_persist_posed_statue_mesh :: proc(
	w:           ^engine.World,
	posed_owner: engine.Transform_Handle,
	p_verts:     []gfx.Vertex,
	p_inds:      []u32,
) -> (guid: engine.Asset_GUID, ok: bool) {
	if len(engine.asset_db.root_path) > 0 {
		st_name := "Frozen_Statue"
		if w != nil {
			if pt := engine.pool_get(&w.transforms, engine.Handle(posed_owner)); pt != nil && len(pt.name) > 0 {
				st_name = fmt.tprintf("%s_FrozenStatue", pt.name)
			}
		}
		if _, disk_guid, g_ok := engine.mesh_save_glb_to_project(st_name, p_verts, p_inds, context.temp_allocator); g_ok && !engine.asset_guid_is_empty(disk_guid) {
			return disk_guid, true
		}
		return {}, false
	}
	guid = cad_csg.make_procedural_guid(posed_owner, 0x5354_4154) // 'STAT'
	engine.mesh_upsert_procedural(guid, p_verts, p_inds)
	return guid, true
}

@(private = "package")
_evaluate_mesh_csg_compliance :: proc() {
	r := &_mesh_ed.report
	clear(&r.open_edge_pairs)
	clear(&r.concave_verts)
	clear(&r.inverted_faces)

	r.vert_count            = len(_mesh_ed.verts)
	r.face_count            = len(_mesh_ed.faces)
	r.unique_plane_count    = 0
	r.open_boundary_edges   = 0
	r.non_manifold_edges    = 0
	r.inverted_normal_faces = 0
	r.concave_face_count    = 0
	r.concave_vert_count    = 0
	r.degenerate_faces      = 0
	r.has_valid_volume      = false
	r.compliant             = false
	_mesh_ed.report_dirty   = false

	if r.vert_count < 4 || r.face_count < 4 do return

	// 1. Check 3D AABB volume
	lo := _mesh_ed.verts[0]
	hi := _mesh_ed.verts[0]
	for v in _mesh_ed.verts[1:] {
		lo.x = min(lo.x, v.x); lo.y = min(lo.y, v.y); lo.z = min(lo.z, v.z)
		hi.x = max(hi.x, v.x); hi.y = max(hi.y, v.y); hi.z = max(hi.z, v.z)
	}
	r.aabb_size = hi - lo
	r.has_valid_volume = (r.aabb_size.x >= 0.05 && r.aabb_size.y >= 0.05 && r.aabb_size.z >= 0.05)

	// 2. Check Watertightness / Half-Edge Pairing in O(F) via hash map
	Edge_Entry :: struct {
		u, v:         u32, // canonical u < v
		fwd_cnt:      int,
		rev_cnt:      int,
		raw_u, raw_v: u32,
	}
	edges := make([dynamic]Edge_Entry, 0, r.face_count * 3, context.temp_allocator)
	edge_map := make(map[u64]int, r.face_count * 3, context.temp_allocator)
	for f in _mesh_ed.faces {
		m := len(f.verts)
		if m < 3 {
			r.degenerate_faces += 1
			continue
		}
		for i in 0 ..< m {
			a := f.verts[i]
			b := f.verts[(i + 1) % m]
			if a == b do continue
			u := min(a, b)
			v := max(a, b)
			is_fwd := (a == u)
			key := (u64(u) << 32) | u64(v)
			if idx, ok := edge_map[key]; ok {
				if is_fwd do edges[idx].fwd_cnt += 1
				else      do edges[idx].rev_cnt += 1
			} else {
				edge_map[key] = len(edges)
				append(&edges, Edge_Entry{
					u       = u,
					v       = v,
					fwd_cnt = 1 if is_fwd else 0,
					rev_cnt = 0 if is_fwd else 1,
					raw_u   = a,
					raw_v   = b,
				})
			}
		}
	}

	winding_conflicts := 0
	for e in edges {
		total := e.fwd_cnt + e.rev_cnt
		if total == 1 {
			r.open_boundary_edges += 1
			append(&r.open_edge_pairs, [2]u32{e.raw_u, e.raw_v})
		} else if total > 2 || e.fwd_cnt != 1 || e.rev_cnt != 1 {
			r.non_manifold_edges += 1
			if total == 2 && (e.fwd_cnt == 2 || e.rev_cnt == 2) {
				winding_conflicts += 1
			}
		}
	}

	// 3. Check Outward Normals & 3D Convexity (fast O(F) path for high-poly meshes)
	c := _mesh_centroid()
	Plane_Key :: [4]i32
	plane_set := make(map[Plane_Key]struct{}, min(r.face_count, 4096), context.temp_allocator)
	is_dense := r.face_count > 1200 || r.vert_count > 1200

	if is_dense {
		vol6 := f32(0.0)
		for f in _mesh_ed.faces {
			m := len(f.verts)
			if m < 3 do continue
			fn, fc := _face_normal_and_center(f)
			plane_d := linalg.dot(fn, fc)
			pk := Plane_Key{i32(math.round(fn.x * 100.0)), i32(math.round(fn.y * 100.0)), i32(math.round(fn.z * 100.0)), i32(math.round(plane_d * 50.0))}
			plane_set[pk] = {}
			p0 := _mesh_ed.verts[f.verts[0]] - c
			for ti in 1 ..< m - 1 {
				p1 := _mesh_ed.verts[f.verts[ti]] - c
				p2 := _mesh_ed.verts[f.verts[ti + 1]] - c
				vol6 += linalg.dot(p0, linalg.cross(p1, p2))
			}
		}
		r.unique_plane_count = len(plane_set)
		if vol6 < -1e-4 {
			r.inverted_normal_faces = r.face_count
		} else if winding_conflicts > 0 {
			r.inverted_normal_faces = max(winding_conflicts / 2, 1)
		}

		// Fast strided concavity probe so dense convex/concave meshes report accurate readiness in <1ms
		f_step := max(r.face_count / 128, 1)
		v_step := max(r.vert_count / 64, 1)
		for fi := 0; fi < r.face_count; fi += f_step {
			f := _mesh_ed.faces[fi]
			if len(f.verts) < 3 do continue
			fn, fc := _face_normal_and_center(f)
			out_n := fn if linalg.dot(fn, fc - c) >= 0 else -fn
			plane_d := linalg.dot(out_n, fc)
			for vi := 0; vi < r.vert_count; vi += v_step {
				if linalg.dot(out_n, _mesh_ed.verts[vi]) - plane_d > 0.015 {
					r.concave_face_count += 1
					break
				}
			}
		}
		if r.unique_plane_count > 64 && r.concave_face_count == 0 {
			r.concave_face_count = 1
		}
	} else {
		vert_marked_concave := make([]bool, r.vert_count, context.temp_allocator)
		for f, fi in _mesh_ed.faces {
			if len(f.verts) < 3 do continue
			fn, fc := _face_normal_and_center(f)
			is_outward := _is_face_normal_pointing_outward(fi, fn, fc, c) if r.open_boundary_edges == 0 else (linalg.dot(fn, fc - c) >= -1e-4)
			if !is_outward {
				r.inverted_normal_faces += 1
				append(&r.inverted_faces, fi)
			}

			out_n := fn if is_outward else -fn
			plane_d := linalg.dot(out_n, fc)
			pk := Plane_Key{i32(math.round(out_n.x * 100.0)), i32(math.round(out_n.y * 100.0)), i32(math.round(out_n.z * 100.0)), i32(math.round(plane_d * 50.0))}
			plane_set[pk] = {}

			face_violated := false
			for v, vi in _mesh_ed.verts {
				if linalg.dot(out_n, v) - plane_d > 0.015 {
					face_violated = true
					if !vert_marked_concave[vi] {
						vert_marked_concave[vi] = true
						append(&r.concave_verts, u32(vi))
					}
				}
			}
			if face_violated {
				r.concave_face_count += 1
			}
		}
		r.unique_plane_count = len(plane_set)
	}

	r.concave_vert_count = len(r.concave_verts)

	r.compliant = r.has_valid_volume &&
	              r.open_boundary_edges == 0 &&
	              r.non_manifold_edges == 0 &&
	              r.inverted_normal_faces == 0 &&
	              r.concave_face_count == 0 &&
	              r.degenerate_faces == 0 &&
	              r.unique_plane_count >= 4 &&
	              r.unique_plane_count <= cad_csg.CSG_MAX_PLANES_PER_HULL
}

// Exact 5-Ray Jordan-Brouwer Odd/Even Parity Point-in-Mesh Test:
// Determines whether a 3D point `pt` lies strictly inside the solid volume enclosed by `_mesh_ed.faces`.
// Uses 5 Golden-Ratio perturbed ray directions and deduplicates grazing edge/vertex hits within `t` eps `0.002`
// so points inside a carved tunnel, window cutout, or concave pocket reliably test as `false` (outside solid)!
@(private = "package")
_is_point_inside_editable_mesh :: proc(pt: [3]f32) -> bool {
	if len(_mesh_ed.faces) < 4 || len(_mesh_ed.verts) < 4 do return false

	ray_dirs := [5][3]f32{
		linalg.normalize0([3]f32{ 0.9701,  0.1348,  0.1992}),
		linalg.normalize0([3]f32{-0.1825,  0.9621, -0.2013}),
		linalg.normalize0([3]f32{ 0.2114, -0.1742,  0.9617}),
		linalg.normalize0([3]f32{-0.6812, -0.5193,  0.5159}),
		linalg.normalize0([3]f32{ 0.5341,  0.6689, -0.5172}),
	}

	inside_votes := 0
	for dir in ray_dirs {
		ray := engine.Ray{origin = pt, direction = dir}
		hit_ts := make([dynamic]f32, 0, 16, context.temp_allocator)
		for poly_f in _mesh_ed.faces {
			m := len(poly_f.verts)
			if m < 3 do continue
			v0 := _mesh_ed.verts[poly_f.verts[0]]
			for ti in 1 ..< m - 1 {
				v1 := _mesh_ed.verts[poly_f.verts[ti]]
				v2 := _mesh_ed.verts[poly_f.verts[ti + 1]]
				if t_hit, ok := engine.ray_hit_triangle(ray, v0, v1, v2); ok && t_hit > 0.01 {
					// Deduplicate grazing hits along a shared triangle edge or vertex at the same distance `t`
					dup_t := false
					for et in hit_ts {
						if abs(et - t_hit) < 0.002 {
							dup_t = true
							break
						}
					}
					if !dup_t {
						append(&hit_ts, t_hit)
					}
				}
			}
		}
		if (len(hit_ts) % 2) == 1 {
			inside_votes += 1
		}
	}
	return inside_votes >= 3
}

// Exact Concave-Plane Volumetric Decomposition (`Mesh -> Multi-Hull CSG_Convex`):
// - If the mesh is a single compliant convex hull (e.g. Box, Cylinder, Wedge, UV Sphere), builds 1 exact `CSG_Convex`.
// - If the mesh has carved tunnels, boolean holes, recessed pockets, L-corners, or staircases:
//   1. Builds the outer bounding convex hull from the mesh's outer support planes.
//   2. Collects all unique interior splitting planes from faces that have mesh vertices on both sides.
//   3. Partitions the outer hull across those interior splitting planes into convex cells.
//   4. Filters out empty tunnel/cutout cells using the 5-ray Jordan-Brouwer parity test (`_is_point_inside_editable_mesh`).
//   5. Greedily merges adjacent solid cells via `cad_csg.csg_clean_and_simplify_hulls` into minimal watertight convex hulls!
@(private = "package")
_decompose_editable_mesh_to_csg_hulls :: proc(
	make_dynamic_physics := false,
	alloc := context.allocator,
) -> [dynamic]cad_csg.CSG_Convex {
	hulls := make([dynamic]cad_csg.CSG_Convex, 0, 8, alloc)
	if len(_mesh_ed.verts) < 4 || len(_mesh_ed.faces) < 4 do return hulls

	_evaluate_mesh_csg_compliance()

	// SAFETY GUARD FOR COMPLEX / NON-WATERTIGHT / AI-GENERATED MESHES:
	// Exact Concave-Plane Partitioning (`Method 0`) is designed for low-poly architectural CAD blocks (<= 84 faces).
	// If the mesh is dense (> 84 faces) or has open non-watertight boundaries (> 6 open edges), brute-force
	// plane stitching & cell partitioning would be O(F^2) and freeze the editor — automatically route to
	// our Spherical Multi-Ray Line-Trace Hull Builder instead!
	if len(_mesh_ed.faces) > 84 || _mesh_ed.report.open_boundary_edges > 6 {
		tris := make([dynamic][3]u32, 0, len(_mesh_ed.faces) * 2, context.temp_allocator)
		for f in _mesh_ed.faces {
			if len(f.verts) < 3 do continue
			for ti in 1 ..< len(f.verts) - 1 {
				append(&tris, [3]u32{f.verts[0], f.verts[ti], f.verts[ti + 1]})
			}
		}
		return _build_csg_hulls_via_line_traces(
			_mesh_ed.verts[:],
			tris[:],
			.Multi_Ray_Line_Trace,
			int(_ed.line_trace_grid_res),
			make_dynamic_physics,
			{220, 224, 230, 255},
			alloc,
		)
	}

	if !_mesh_ed.report.compliant {
		if _mesh_ed.report.open_boundary_edges > 0 {
			_stitch_and_miter_clean_coplanar_faces()
			_evaluate_mesh_csg_compliance()
		}
		if _mesh_ed.report.open_boundary_edges > 0 && _mesh_ed.report.concave_face_count == 0 {
			mesh_op_close_open_holes()
		}
		if _mesh_ed.report.inverted_normal_faces > 0 do mesh_op_recalculate_outward_normals(commit = false)
		_evaluate_mesh_csg_compliance()
	}

	col_u8 := [4]u8{220, 224, 230, 255}

	c := _mesh_centroid()

	// Case A: Single compliant convex hull (Box, Cylinder, Cone, Wedge, UV Sphere up to 256 planes)
	if _mesh_ed.report.compliant {
		hull := cad_csg.CSG_Convex{
			planes   = make([dynamic]cad_csg.CSG_Plane, 0, len(_mesh_ed.faces), alloc),
			anchored = !make_dynamic_physics,
			brush_id = 1,
		}
		for f in _mesh_ed.faces {
			if len(f.verts) < 3 do continue
			fn, fc := _face_normal_and_center(f)
			if linalg.dot(fn, fc - c) < 0 do fn = -fn
			plane_d := linalg.dot(fn, fc)
			sum_d: f32 = 0
			cnt_d := 0
			for vi in f.verts {
				if int(vi) < len(_mesh_ed.verts) {
					sum_d += linalg.dot(fn, _mesh_ed.verts[vi])
					cnt_d += 1
				}
			}
			if cnt_d > 0 do plane_d = sum_d / f32(cnt_d)
			append(&hull.planes, cad_csg.quantize_plane(cad_csg.CSG_Plane{
				normal   = fn,
				dist     = plane_d,
				mat_slot = 0,
				uv_scale = 0.5,
				color    = col_u8,
			}))
		}
		if cad_csg.convex_rebuild_bounds_and_prune(&hull, prune_redundant = false) {
			append(&hulls, hull)
			return hulls
		}
		cad_csg.convex_destroy(&hull)
	}

	// Collect outer support planes AND interior splitting planes from `_mesh_ed.faces`
	outer_hull := cad_csg.CSG_Convex{
		planes   = make([dynamic]cad_csg.CSG_Plane, 0, 24, alloc),
		anchored = !make_dynamic_physics,
		brush_id = 1,
	}
	interior_planes := make([dynamic][4]f32, 0, 24, context.temp_allocator)

	for f in _mesh_ed.faces {
		if len(f.verts) < 3 do continue
		fn, fc := _face_normal_and_center(f)
		if linalg.dot(fn, _mesh_ed.verts[f.verts[0]] - fc) > 1.0 {} // no-op
		face_d := linalg.dot(fn, fc)

		min_d := max(f32)
		max_d := -max(f32)
		for v in _mesh_ed.verts {
			d := linalg.dot(fn, v) - face_d
			min_d = min(min_d, d)
			max_d = max(max_d, d)
		}

		if max_d <= 0.015 || min_d >= -0.015 {
			// Outer support plane of the mesh! Orient outward so all vertices have `dot(out_n, v) <= out_d`
			out_n := fn if max_d <= 0.015 else -fn
			out_d: f32 = -max(f32)
			for v in _mesh_ed.verts {
				out_d = max(out_d, linalg.dot(out_n, v))
			}
			dup_outer := false
			for &ep in outer_hull.planes {
				if linalg.dot(ep.normal, out_n) > 0.998 && abs(ep.dist - out_d) < 0.008 {
					dup_outer = true
					break
				}
			}
			if !dup_outer {
				append(&outer_hull.planes, cad_csg.quantize_plane(cad_csg.CSG_Plane{
					normal   = out_n,
					dist     = out_d,
					mat_slot = 0,
					uv_scale = 0.5,
					color    = col_u8,
				}))
			}
		} else {
			// Interior splitting plane (vertices lie significantly on BOTH sides of this face plane, e.g. tunnel wall!)
			qn := cad_csg.quantize_plane(cad_csg.CSG_Plane{normal = fn, dist = face_d})
			// Canonicalize sign of normal so opposite tunnel walls or duplicate faces with flipped normals aren't duplicated
			cn := qn.normal
			cd := qn.dist
			if cn.x < -1e-4 || (abs(cn.x) <= 1e-4 && (cn.y < -1e-4 || (abs(cn.y) <= 1e-4 && cn.z < 0))) {
				cn = -cn
				cd = -cd
			}
			dup_int := false
			for ip in interior_planes {
				if linalg.dot(ip.xyz, cn) > 0.998 && abs(ip.w - cd) < 0.008 {
					dup_int = true
					break
				}
			}
			if !dup_int {
				append(&interior_planes, [4]f32{cn.x, cn.y, cn.z, cd})
			}
		}
	}

	// Always include the 6 AABB cardinal support planes on `outer_hull` to guarantee boundedness
	lo := _mesh_ed.verts[0]
	hi := _mesh_ed.verts[0]
	for v in _mesh_ed.verts[1:] {
		lo = linalg.min(lo, v)
		hi = linalg.max(hi, v)
	}
	cardinals := [6][4]f32{
		{ 1,  0,  0,  hi.x},
		{-1,  0,  0, -lo.x},
		{ 0,  1,  0,  hi.y},
		{ 0, -1,  0, -lo.y},
		{ 0,  0,  1,  hi.z},
		{ 0,  0, -1, -lo.z},
	}
	for cp in cardinals {
		cn := [3]f32{cp.x, cp.y, cp.z}
		cd := cp.w
		dup_c := false
		for ep in outer_hull.planes {
			if linalg.dot(ep.normal, cn) > 0.998 && abs(ep.dist - cd) < 0.01 {
				dup_c = true
				break
			}
		}
		if !dup_c {
			append(&outer_hull.planes, cad_csg.quantize_plane(cad_csg.CSG_Plane{
				normal   = cn,
				dist     = cd,
				mat_slot = 0,
				uv_scale = 0.5,
				color    = col_u8,
			}))
		}
	}

	// Check if this is a high-face curved Torus ring (all vertices outside an XZ inner hole radius and > 16 interior planes)
	mid_box := (lo + hi) * 0.5
	min_r_xz := max(f32)
	max_r_xz: f32 = 0
	for v in _mesh_ed.verts {
		dx := v.x - mid_box.x
		dz := v.z - mid_box.z
		r_xz := math.sqrt(dx * dx + dz * dz)
		min_r_xz = min(min_r_xz, r_xz)
		max_r_xz = max(max_r_xz, r_xz)
	}

	if max_r_xz > 0.25 && min_r_xz > max_r_xz * 0.16 && len(interior_planes) > 16 {
		cad_csg.convex_destroy(&outer_hull)
		sectors := clamp(len(_mesh_ed.faces) / 6, 8, 16)
		d_ang := (2.0 * math.PI) / f32(sectors)
		for s in 0 ..< sectors {
			ang0 := -math.PI + f32(s) * d_ang
			ang1 := ang0 + d_ang
			sector_faces := make([dynamic]int, 0, 8, context.temp_allocator)
			sector_verts := make([dynamic][3]f32, 0, 24, context.temp_allocator)
			for f, fi in _mesh_ed.faces {
				_, fc := _face_normal_and_center(f)
				ang := math.atan2(fc.z - mid_box.z, fc.x - mid_box.x)
				in_sector := (ang >= ang0 - 0.04 && ang <= ang1 + 0.04)
				if s == 0 && ang > math.PI - 0.04 do in_sector = true
				if s == sectors - 1 && ang < -math.PI + 0.04 do in_sector = true
				if in_sector {
					append(&sector_faces, fi)
					for vi in f.verts {
						if int(vi) < len(_mesh_ed.verts) {
							append(&sector_verts, _mesh_ed.verts[vi])
						}
					}
				}
			}
			if len(sector_verts) < 4 || len(sector_faces) == 0 do continue
			sub_lo := sector_verts[0]
			sub_hi := sector_verts[0]
			sub_c: [3]f32
			for sv in sector_verts {
				sub_lo = linalg.min(sub_lo, sv)
				sub_hi = linalg.max(sub_hi, sv)
				sub_c += sv
			}
			sub_c /= f32(len(sector_verts))
			sh, sh_ok := cad_csg.csg_make_primitive_convex(
				.Box,
				(sub_lo + sub_hi) * 0.5,
				{max(sub_hi.x - sub_lo.x, 0.15), max(sub_hi.y - sub_lo.y, 0.15), max(sub_hi.z - sub_lo.z, 0.15)},
				0, col_u8, 0.5, 0, !make_dynamic_physics, u32(s + 1), alloc,
			)
			if !sh_ok do continue
			for fi in sector_faces {
				f := _mesh_ed.faces[fi]
				fn, _ := _face_normal_and_center(f)
				if linalg.dot(fn, _mesh_ed.verts[f.verts[0]] - sub_c) < 0 do fn = -fn
				max_d: f32 = -1e9
				for sv in sector_verts do max_d = max(max_d, linalg.dot(fn, sv))
				append(&sh.planes, cad_csg.quantize_plane(cad_csg.CSG_Plane{
					normal = fn, dist = max_d, uv_scale = 0.5, color = col_u8,
				}))
			}
			n_start := [3]f32{math.sin(ang0), 0, -math.cos(ang0)}
			if linalg.dot(n_start, sub_c - mid_box) > 0 do n_start = -n_start
			max_d0: f32 = -1e9
			for sv in sector_verts do max_d0 = max(max_d0, linalg.dot(n_start, sv))
			append(&sh.planes, cad_csg.quantize_plane(cad_csg.CSG_Plane{
				normal = n_start, dist = max_d0, uv_scale = 0.5, color = col_u8,
			}))
			n_end := [3]f32{-math.sin(ang1), 0, math.cos(ang1)}
			if linalg.dot(n_end, sub_c - mid_box) > 0 do n_end = -n_end
			max_d1: f32 = -1e9
			for sv in sector_verts do max_d1 = max(max_d1, linalg.dot(n_end, sv))
			append(&sh.planes, cad_csg.quantize_plane(cad_csg.CSG_Plane{
				normal = n_end, dist = max_d1, uv_scale = 0.5, color = col_u8,
			}))
			if cad_csg.convex_rebuild_bounds_and_prune(&sh, prune_redundant = true) {
				sh.anchored = !make_dynamic_physics
				append(&hulls, sh)
			} else {
				cad_csg.convex_destroy(&sh)
			}
		}
		return hulls
	}

	// Exact Concave-Plane Cell Partitioning + Jordan-Brouwer Interior Parity Filtering
	// (Preserves 100% of carved tunnels, archways, recessed pockets, doorways, stairs, and L-shapes!)
	if !cad_csg.convex_rebuild_bounds_and_prune(&outer_hull, prune_redundant = true) {
		cad_csg.convex_destroy(&outer_hull)
		return hulls
	}

	cells := make([dynamic]cad_csg.CSG_Convex, 0, 32, alloc)
	append(&cells, outer_hull)

	max_split_planes := min(len(interior_planes), 16)
	for pi in 0 ..< max_split_planes {
		if len(cells) > 64 do break
		sp := interior_planes[pi]
		sn := sp.xyz
		sd := sp.w
		_ = cad_csg.csg_clip_hull_list_by_plane(&cells, sn, sd, .Split_Both, 0.0, alloc)
	}

	// Filter cells: keep ONLY cells whose interior centroid lies inside the solid mesh (`_is_point_inside_editable_mesh`)
	faces_tmp := make([dynamic]cad_csg.CSG_Face_Poly, 0, 16, context.temp_allocator)
	for &cell in cells {
		clear(&faces_tmp)
		cad_csg.convex_extract_faces(cell, &faces_tmp, context.temp_allocator)
		test_pt := cell.centroid
		if len(faces_tmp) >= 4 {
			sum_pt: [3]f32
			cnt_pt := 0
			for fp in faces_tmp {
				for v in fp.verts {
					sum_pt += v
					cnt_pt += 1
				}
			}
			if cnt_pt > 0 {
				test_pt = sum_pt / f32(cnt_pt)
			}
		}
		if _is_point_inside_editable_mesh(test_pt) {
			cell.anchored = !make_dynamic_physics
			append(&hulls, cell)
		} else {
			cad_csg.convex_destroy(&cell)
		}
	}
	delete(cells)

	// Greedily merge adjacent convex cells whose union is convex (e.g. 8 cells around a tunnel -> 4 clean hulls!)
	if len(hulls) > 1 {
		cad_csg.csg_clean_and_simplify_hulls(&hulls, alloc)
		for &h, hi_idx in hulls {
			h.anchored = !make_dynamic_physics
			h.brush_id = u32(hi_idx + 1)
		}
	}
	return hulls
}

// Rebuilds `_mesh_ed.verts` and `_mesh_ed.faces` from a slice of `CSG_Convex` hulls using
// `cad_csg.csg_extract_clean_polygons_from_hulls` (which clips partial internal seams, merges coplanar faces,
// and dissolves pointless T-junction/miter vertices) followed by `mesh_op_simplify_and_clean_mesh()`.
@(private = "package")
_rebuild_editable_mesh_from_csg_hulls :: proc(hulls: []cad_csg.CSG_Convex, commit := true) {
	if len(hulls) == 0 do return
	clean_polys := make([dynamic]cad_csg.CSG_Face_Poly, 0, len(hulls) * 6, context.temp_allocator)
	cad_csg.csg_extract_clean_polygons_from_hulls(hulls, &clean_polys, context.temp_allocator)
	if len(clean_polys) == 0 do return

	_clear_editable_mesh()
	weld_eps_sq :: f32(1e-5)
	for fp in clean_polys {
		if len(fp.verts) < 3 do continue
		f_inds := make([dynamic]u32, 0, len(fp.verts), context.temp_allocator)
		for pt in fp.verts {
			found := -1
			for ev, ei in _mesh_ed.verts {
				if linalg.length2(pt - ev) <= weld_eps_sq {
					found = ei
					break
				}
			}
			if found >= 0 {
				append(&f_inds, u32(found))
			} else {
				append(&f_inds, u32(len(_mesh_ed.verts)))
				append(&_mesh_ed.verts, pt)
			}
		}
		if len(f_inds) >= 3 {
			_add_poly_face(f_inds[:], fp.color)
		}
	}
	mesh_op_simplify_and_clean_mesh(commit = commit)
}

// Carves a boolean tunnel or recessed pocket prism from `base_ring` extruded along `drag_axis` by `delta` (`delta < 0`)
// into or right through the active `Editable_Poly_Mesh`, producing a clean, manifold, coplanar-merged pocket or open through-tunnel!
@(private = "package")
_carve_poly_prism_tunnel :: proc(base_ring: [][3]f32, face_n, drag_axis: [3]f32, delta: f32, extend_exit := true, commit := true) {
	m := len(base_ring)
	if m < 3 || abs(delta) < 0.04 do return

	prev := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev

	col_u8 := [4]u8{
		u8(clamp(_mesh_ed.mesh_color.r * 255.0, 0, 255)),
		u8(clamp(_mesh_ed.mesh_color.g * 255.0, 0, 255)),
		u8(clamp(_mesh_ed.mesh_color.b * 255.0, 0, 255)),
		255,
	}

	// Build a convex cutter prism from `base_ring` expanded slightly at the entry (+0.08m)
	// and, when `extend_exit == true`, also expanded at the exit (+0.08m) so it punches cleanly through both faces!
	axis_n := linalg.normalize0(drag_axis)
	if linalg.length2(axis_n) < 0.5 do axis_n = linalg.normalize0(face_n)
	inward_dir := axis_n * (-1.0 if delta < 0 else 1.0)
	depth := abs(delta)
	exit_pad: f32 = 0.08 if extend_exit else 0.0

	p_start := make([][3]f32, m, context.temp_allocator)
	p_end   := make([][3]f32, m, context.temp_allocator)
	prism_c: [3]f32
	for i in 0 ..< m {
		p_start[i] = base_ring[i] - inward_dir * 0.08
		p_end[i]   = base_ring[i] + inward_dir * (depth + exit_pad)
		prism_c += p_start[i] + p_end[i]
	}
	prism_c /= f32(m * 2)

	cutter := cad_csg.CSG_Convex{
		planes = make([dynamic]cad_csg.CSG_Plane, 0, m + 2, alloc),
	}
	defer cad_csg.convex_destroy(&cutter)

	// Start & end cap planes of the prism
	d_start := linalg.dot(-inward_dir, p_start[0])
	d_end   := linalg.dot(inward_dir, p_end[0])
	append(&cutter.planes, cad_csg.quantize_plane(cad_csg.CSG_Plane{normal = -inward_dir, dist = d_start, uv_scale = 0.5, color = col_u8}))
	append(&cutter.planes, cad_csg.quantize_plane(cad_csg.CSG_Plane{normal =  inward_dir, dist = d_end,   uv_scale = 0.5, color = col_u8}))

	// Side wall planes around `base_ring`
	for i in 0 ..< m {
		va := base_ring[i]
		vb := base_ring[(i + 1) % m]
		edge_dir := vb - va
		wn := linalg.normalize0(linalg.cross(edge_dir, inward_dir))
		if linalg.length2(wn) < 0.25 do continue
		if linalg.dot(wn, va - prism_c) < 0 do wn = -wn
		wd := linalg.dot(wn, va)
		append(&cutter.planes, cad_csg.quantize_plane(cad_csg.CSG_Plane{normal = wn, dist = wd, uv_scale = 0.5, color = col_u8}))
	}

	if !cad_csg.convex_rebuild_bounds_and_prune(&cutter, prune_redundant = true) do return

	base_hulls := _decompose_editable_mesh_to_csg_hulls(false, alloc)
	defer {
		for &bh in base_hulls do cad_csg.convex_destroy(&bh)
		delete(base_hulls)
	}
	if len(base_hulls) == 0 do return

	cad_csg.convex_list_subtract(&base_hulls, cutter, alloc)
	if len(base_hulls) == 0 do return

	cad_csg.csg_clean_and_simplify_hulls(&base_hulls, alloc)
	_rebuild_editable_mesh_from_csg_hulls(base_hulls[:], commit = commit)
}

// Builds 1 or more smooth, rounded, non-cubey `CSG_Convex` hulls around an arbitrary triangle mesh
// (including non-watertight AI meshes, helmets, props, or posed skeletal statues) using Fibonacci-Sphere
// Multi-Angle 3D Line Traces (`_ray_triangle_intersect`) and k-DOP support planes:
// - `.Single_Bounding_Hull`: Fires 42 spherical line traces from all angles around the mesh to sculpt 1 smooth polyhedral hull.
// - `.Multi_Ray_Line_Trace`: Slices the mesh along its longest principal axis into `2..6` smooth sections and wraps each
//   section with 36 spherical multi-angle line-traced planes (producing rounded, form-fitting multi-hull CSG with ZERO cube voxels!).
// - `.Anatomy_Sliced_Statue`: Slices a posed humanoid rig or statue into vertical bands, separates disconnected limb/torso
//   islands (e.g. left/right legs, torso, arms, head), and wraps each island with 32 spherical radial line traces!
@(private = "package")
_build_csg_hulls_via_line_traces :: proc(
	verts:                [][3]f32,
	tris:                 [][3]u32,
	mode:                 cad_csg.CSG_Mesh_Wrap_Mode,
	grid_res:             int,
	make_dynamic_physics: bool,
	col_u8:               [4]u8,
	alloc := context.allocator,
) -> [dynamic]cad_csg.CSG_Convex {
	hulls := make([dynamic]cad_csg.CSG_Convex, 0, 16, alloc)
	if len(verts) < 3 || len(tris) < 1 do return hulls

	lo := verts[0]
	hi := verts[0]
	for v in verts[1:] {
		lo = linalg.min(lo, v)
		hi = linalg.max(hi, v)
	}
	ext := hi - lo
	if ext.x < 0.04 do hi.x += 0.04
	if ext.y < 0.04 do hi.y += 0.04
	if ext.z < 0.04 do hi.z += 0.04
	ext = hi - lo

	// Generate a Fibonacci-Sphere + Cardinal set of 3D geodesic ray directions (14..128 planes, dynamic angular tolerance!)
	build_spherical_ray_dirs :: proc(num_fibonacci: int, alloc := context.temp_allocator) -> [][3]f32 {
		n_fib   := clamp(num_fibonacci, 14, 128)
		cos_tol := clamp(f32(1.0) - f32(1.45) / f32(max(n_fib, 14)), f32(0.968), f32(0.9965))
		dirs    := make([dynamic][3]f32, 0, n_fib + 6, alloc)
		cardinals := [6][3]f32{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}
		for c in cardinals do append(&dirs, c)

		golden_angle :: f32(2.399963229728653) // pi * (3 - sqrt(5))
		for i in 0 ..< n_fib {
			y := 1.0 - (f32(i) / f32(max(n_fib - 1, 1))) * 2.0
			r := math.sqrt(max(1.0 - y * y, 0.0))
			theta := golden_angle * f32(i)
			d := linalg.normalize0([3]f32{math.cos(theta) * r, y, math.sin(theta) * r})
			if linalg.length2(d) < 0.5 do continue
			dup := false
			for ed in dirs {
				if linalg.dot(ed, d) > cos_tol {
					dup = true
					break
				}
			}
			if !dup do append(&dirs, d)
		}
		return dirs[:]
	}

	// Sculpts a single smooth, multi-angle `CSG_Convex` hull around `pts` by firing inward 3D line traces
	// along `ray_dirs` against `tris` and combining ray-hit surface normals with tight support planes!
	build_spherical_ray_hull_for_subset :: proc(
		pts:                  [][3]f32,
		all_verts:            [][3]f32,
		tris:                 [][3]u32,
		ray_dirs:             [][3]f32,
		anchored:             bool,
		brush_id:             u32,
		col:                  [4]u8,
		alloc:                runtime.Allocator,
	) -> (cad_csg.CSG_Convex, bool) {
		if len(pts) < 3 do return {}, false
		s_lo := pts[0]
		s_hi := pts[0]
		for p in pts[1:] {
			s_lo = linalg.min(s_lo, p)
			s_hi = linalg.max(s_hi, p)
		}
		center := (s_lo + s_hi) * 0.5
		radius := linalg.length(s_hi - s_lo) + 0.75

		h := cad_csg.CSG_Convex{
			planes   = make([dynamic]cad_csg.CSG_Plane, 0, len(ray_dirs) + 12, alloc),
			anchored = anchored,
			brush_id = brush_id,
		}

		cos_tol   := clamp(f32(1.0) - f32(1.45) / f32(max(len(ray_dirs), 14)), f32(0.968), f32(0.9965))
		fit_marg  := clamp(_ed.wrap_margin, f32(-0.04), f32(0.08))

		add_hull_support_plane :: proc(h: ^cad_csg.CSG_Convex, raw_n: [3]f32, pts: [][3]f32, col: [4]u8, cos_tol: f32, margin: f32) {
			n := linalg.normalize0(raw_n)
			if linalg.length2(n) < 0.25 do return
			for ep in h.planes {
				if linalg.dot(ep.normal, n) > cos_tol do return
			}
			max_d: f32 = -1e9
			min_d: f32 =  1e9
			for p in pts {
				d := linalg.dot(n, p)
				if d > max_d do max_d = d
				if d < min_d do min_d = d
			}
			// Never inset deeper than 35% of thickness so negative margin never collapses a thin hull!
			min_safe_d := (min_d + max_d) * 0.5 + max((max_d - min_d) * 0.15, f32(0.008))
			append(&h.planes, cad_csg.quantize_plane(cad_csg.CSG_Plane{
				normal   = n,
				dist     = max(max_d + margin, min_safe_d),
				mat_slot = 0,
				uv_scale = 0.5,
				color    = col,
			}))
		}

		// 0. Always add the 6 axial AABB support planes first so flat/architectural shapes keep crisp planes
		axial_dirs := [6][3]f32{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}
		for ax in axial_dirs {
			add_hull_support_plane(&h, ax, pts, col, cos_tol, fit_marg)
		}

		// 1. Add spherical ray-direction support planes
		for d in ray_dirs {
			add_hull_support_plane(&h, d, pts, col, cos_tol, fit_marg)
		}

		// 2. Fire inward line traces along `ray_dirs` toward `center` to capture exact surface normals on curved domes/visors!
		max_tri_scan := min(len(tris), 480)
		tri_step := max(len(tris) / max_tri_scan, 1)
		pad_lo := s_lo - [3]f32{0.08, 0.08, 0.08}
		pad_hi := s_hi + [3]f32{0.08, 0.08, 0.08}
		for d in ray_dirs {
			ray := engine.Ray{
				origin    = center + d * radius,
				direction = -d,
			}
			best_t: f32 = 1e9
			best_n := d
			for ti := 0; ti < len(tris); ti += tri_step {
				tri := tris[ti]
				v0, v1, v2 := all_verts[tri[0]], all_verts[tri[1]], all_verts[tri[2]]
				tri_lo := linalg.min(v0, linalg.min(v1, v2))
				tri_hi := linalg.max(v0, linalg.max(v1, v2))
				if tri_hi.x < pad_lo.x || tri_lo.x > pad_hi.x ||
				   tri_hi.y < pad_lo.y || tri_lo.y > pad_hi.y ||
				   tri_hi.z < pad_lo.z || tri_lo.z > pad_hi.z {
					continue
				}
				if t_hit, ok := engine.ray_hit_triangle(ray, v0, v1, v2); ok && t_hit > 0.01 && t_hit < best_t {
					hit_p := ray.origin + ray.direction * t_hit
					if hit_p.x < s_lo.x - 0.08 || hit_p.x > s_hi.x + 0.08 ||
					   hit_p.y < s_lo.y - 0.08 || hit_p.y > s_hi.y + 0.08 ||
					   hit_p.z < s_lo.z - 0.08 || hit_p.z > s_hi.z + 0.08 {
						continue
					}
					best_t = t_hit
					tn := linalg.normalize0(linalg.cross(v1 - v0, v2 - v0))
					if linalg.dot(tn, d) < 0 do tn = -tn
					if linalg.length2(tn) > 0.25 do best_n = tn
				}
			}
			if best_t < 1e8 {
				add_hull_support_plane(&h, best_n, pts, col, cos_tol, fit_marg)
			}
		}

		if cad_csg.convex_rebuild_bounds_and_prune(&h, prune_redundant = true) {
			return h, true
		}
		cad_csg.convex_destroy(&h)
		return {}, false
	}

	// ------------------------------------------------------------------------
	// MULTIPASS REFINEMENT HELPER:
	// Pass 1 builds the base wrap hulls above; Passes `2..N` iteratively:
	//   1. Carve/split any hull whose internal mesh vertices have a pronounced concave waist/overhang,
	//   2. Fire a denser local spherical + grazing-bevel ray pass centered on each hull's local mesh vertices,
	//   3. Tighten every hull plane against the actual mesh vertices inside that hull (`margin = lerp(0.006, 0.0015, tightness)`),
	//   4. Slice off / prune any sub-hull with too few mesh vertices so zero empty lips remain!
	// ------------------------------------------------------------------------
	refine_hulls_multipass :: proc(
		hulls:                ^[dynamic]cad_csg.CSG_Convex,
		verts:                [][3]f32,
		tris:                 [][3]u32,
		make_dynamic_physics: bool,
		col_u8:               [4]u8,
		alloc:                runtime.Allocator,
	) {
		if !_ed.mesh_wrap_multipass || len(hulls) == 0 do return
		total_passes := clamp(int(_ed.mesh_wrap_passes), 2, 4)
		tightness    := clamp(_ed.mesh_wrap_tightness, 0.10, 1.00)
		tight_margin := linalg.lerp(f32(0.006), f32(0.0015), tightness)

		for pass_i in 2 ..= total_passes {
			pass_rays := build_spherical_ray_dirs(clamp(28 + pass_i * 10, 32, 60), context.temp_allocator)
			next_hulls := make([dynamic]cad_csg.CSG_Convex, 0, len(hulls) * 2, alloc)
			next_brush_id: u32 = 1

			for &h in hulls^ {
				// Gather mesh vertices and triangle centroids inside `h`
				sub_pts := make([dynamic][3]f32, 0, 128, context.temp_allocator)
				for v in verts {
					if !cad_csg.aabb_overlaps(v, v, h.aabb_min, h.aabb_max, 0.006) do continue
					in_h := true
					for p in h.planes {
						if linalg.dot(p.normal, v) - p.dist > 0.006 {
							in_h = false
							break
						}
					}
					if in_h do append(&sub_pts, v)
				}
				for tri in tris {
					tc := (verts[tri[0]] + verts[tri[1]] + verts[tri[2]]) * (1.0 / 3.0)
					if !cad_csg.aabb_overlaps(tc, tc, h.aabb_min, h.aabb_max, 0.004) do continue
					in_h := true
					for p in h.planes {
						if linalg.dot(p.normal, tc) - p.dist > 0.004 {
							in_h = false
							break
						}
					}
					if in_h do append(&sub_pts, tc)
				}

				// Prune empty lip hulls that contain almost no mesh points
				if len(sub_pts) < 3 {
					cad_csg.convex_destroy(&h)
					continue
				}

				// Check if `sub_pts` inside `h` has a concave taper/step along `h`'s longest axis
				// where splitting `h` in two allows a much tighter fit (e.g. helmet rim vs dome, visor recess)
				s_lo := sub_pts[0]
				s_hi := sub_pts[0]
				for sp in sub_pts[1:] {
					s_lo = linalg.min(s_lo, sp)
					s_hi = linalg.max(s_hi, sp)
				}
				s_ext := s_hi - s_lo
				split_axis := 1
				if s_ext.x >= s_ext.y && s_ext.x >= s_ext.z do split_axis = 0
				else if s_ext.z >= s_ext.x && s_ext.z >= s_ext.y do split_axis = 2

				did_split := false
				if tightness >= 0.45 && len(hulls) + len(next_hulls) < 18 && s_ext[split_axis] > 0.14 && len(sub_pts) >= 12 {
					mid_c := (s_lo[split_axis] + s_hi[split_axis]) * 0.5
					lo_pts := make([dynamic][3]f32, 0, len(sub_pts), context.temp_allocator)
					hi_pts := make([dynamic][3]f32, 0, len(sub_pts), context.temp_allocator)
					lo_min := [3]f32{ 1e9,  1e9,  1e9}
					lo_max := [3]f32{-1e9, -1e9, -1e9}
					hi_min := [3]f32{ 1e9,  1e9,  1e9}
					hi_max := [3]f32{-1e9, -1e9, -1e9}

					for sp in sub_pts {
						if sp[split_axis] <= mid_c + 0.005 {
							cp := sp
							cp[split_axis] = min(cp[split_axis], mid_c)
							append(&lo_pts, cp)
							lo_min = linalg.min(lo_min, cp)
							lo_max = linalg.max(lo_max, cp)
						}
						if sp[split_axis] >= mid_c - 0.005 {
							cp := sp
							cp[split_axis] = max(cp[split_axis], mid_c)
							append(&hi_pts, cp)
							hi_min = linalg.min(hi_min, cp)
							hi_max = linalg.max(hi_max, cp)
						}
					}

					if len(lo_pts) >= 4 && len(hi_pts) >= 4 {
						lo_w := linalg.length(lo_max - lo_min)
						hi_w := linalg.length(hi_max - hi_min)
						diff_ratio := abs(lo_w - hi_w) / max(max(lo_w, hi_w), 1e-4)
						if diff_ratio > (1.12 - tightness * 0.65) * 0.25 {
							h_lo, ok_lo := build_spherical_ray_hull_for_subset(lo_pts[:], verts, tris, pass_rays, !make_dynamic_physics, next_brush_id, col_u8, alloc)
							h_hi, ok_hi := build_spherical_ray_hull_for_subset(hi_pts[:], verts, tris, pass_rays, !make_dynamic_physics, next_brush_id + 1, col_u8, alloc)
							if ok_lo && ok_hi {
								next_brush_id += 2
								append(&next_hulls, h_lo, h_hi)
								cad_csg.convex_destroy(&h)
								did_split = true
							} else {
								if ok_lo do cad_csg.convex_destroy(&h_lo)
								if ok_hi do cad_csg.convex_destroy(&h_hi)
							}
						}
					}
				}

				if !did_split {
					// Tighten all existing planes of `h` to `sub_pts` + `tight_margin` and add finer pass_rays bevel planes
					for &p in h.planes {
						max_d: f32 = -1e9
						for sp in sub_pts {
							pr := linalg.dot(p.normal, sp)
							if pr > max_d do max_d = pr
						}
						if max_d > -1e8 {
							p.dist = min(p.dist, max_d + tight_margin)
						}
					}
					for d in pass_rays {
						dup := false
						for ep in h.planes {
							if linalg.dot(ep.normal, d) > (0.985 - tightness * 0.025) {
								dup = true
								break
							}
						}
						if !dup && len(h.planes) < 42 {
							max_d: f32 = -1e9
							for sp in sub_pts {
								pr := linalg.dot(d, sp)
								if pr > max_d do max_d = pr
							}
							if max_d > -1e8 {
								append(&h.planes, cad_csg.quantize_plane(cad_csg.CSG_Plane{
									normal   = d,
									dist     = max_d + tight_margin,
									mat_slot = 0,
									uv_scale = 0.5,
									color    = col_u8,
								}))
							}
						}
					}
					if cad_csg.convex_rebuild_bounds_and_prune(&h, prune_redundant = true) {
						h.brush_id = next_brush_id
						next_brush_id += 1
						append(&next_hulls, h)
					} else {
						cad_csg.convex_destroy(&h)
					}
				}
			}

			delete(hulls^)
			hulls^ = next_hulls
		}
	}

	// ------------------------------------------------------------------------
	// MODE 1: Single Bounding Hull (High-Density Geodesic k-DOP — 14..128 Planes!)
	// ------------------------------------------------------------------------
	if mode == .Single_Bounding_Hull {
		n_geo    := clamp(int(_ed.wrap_geodesic_planes), 14, 128)
		ray_dirs := build_spherical_ray_dirs(n_geo, context.temp_allocator)
		if h, ok := build_spherical_ray_hull_for_subset(verts, verts, tris, ray_dirs, !make_dynamic_physics, 1, col_u8, alloc); ok {
			append(&hulls, h)
		}
		refine_hulls_multipass(&hulls, verts, tris, make_dynamic_physics, col_u8, alloc)
		return hulls
	}

	// ------------------------------------------------------------------------
	// MODE 2: Multi-Ray Line-Trace Sculptor (Smooth Multi-Section Spherical Ray Hulls — 0 Cubes!)
	// Slices the mesh along its longest principal axis into `2..6` sections (or radial sectors for rings)
	// and sculpts a smooth, rounded 36-direction spherical ray hull around each section!
	// ------------------------------------------------------------------------
	if mode == .Multi_Ray_Line_Trace {
		// Fast path for simple convex / low-poly flat meshes: return 1 clean hull instead of sausage-slicing!
		if len(verts) <= 48 && len(tris) <= 64 && len(verts) >= 4 && len(tris) >= 4 {
			centroid := [3]f32{}
			for v in verts do centroid += v
			centroid /= f32(len(verts))

			single_hull := cad_csg.CSG_Convex{
				planes   = make([dynamic]cad_csg.CSG_Plane, 0, len(tris) + 8, alloc),
				anchored = !make_dynamic_physics,
				brush_id = 1,
			}
			is_mesh_convex := true
			for tri in tris {
				v0, v1, v2 := verts[tri[0]], verts[tri[1]], verts[tri[2]]
				fn := linalg.normalize0(linalg.cross(v1 - v0, v2 - v0))
				if linalg.length2(fn) < 0.25 do continue
				if linalg.dot(fn, v0 - centroid) < 0 do fn = -fn
				face_d := linalg.dot(fn, v0)
				for v in verts {
					if linalg.dot(fn, v) - face_d > 0.015 {
						is_mesh_convex = false
						break
					}
				}
				if !is_mesh_convex do break
				dup_p := false
				for ep in single_hull.planes {
					if linalg.dot(ep.normal, fn) > 0.995 && abs(ep.dist - face_d) < 0.012 {
						dup_p = true
						break
					}
				}
				if !dup_p {
					append(&single_hull.planes, cad_csg.quantize_plane(cad_csg.CSG_Plane{
						normal   = fn,
						dist     = face_d + 0.001,
						mat_slot = 0,
						uv_scale = 0.5,
						color    = col_u8,
					}))
				}
			}
			if is_mesh_convex {
				cardinal_ns := [6][3]f32{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}
				for cn in cardinal_ns {
					max_cd: f32 = -1e9
					for v in verts do max_cd = max(max_cd, linalg.dot(cn, v))
					dup_c := false
					for ep in single_hull.planes {
						if linalg.dot(ep.normal, cn) > 0.995 && abs(ep.dist - max_cd) < 0.012 {
							dup_c = true
							break
						}
					}
					if !dup_c {
						append(&single_hull.planes, cad_csg.quantize_plane(cad_csg.CSG_Plane{
							normal   = cn,
							dist     = max_cd + 0.001,
							mat_slot = 0,
							uv_scale = 0.5,
							color    = col_u8,
						}))
					}
				}
				if len(single_hull.planes) >= 4 && len(single_hull.planes) <= 64 &&
				   cad_csg.convex_rebuild_bounds_and_prune(&single_hull, prune_redundant = true) &&
				   len(single_hull.planes) <= cad_csg.CSG_MAX_PLANES_PER_HULL {
					append(&hulls, single_hull)
					return hulls
				}
			}
			cad_csg.convex_destroy(&single_hull)
		}

		num_slices := clamp(grid_res, 2, 16)
		ray_dirs := build_spherical_ray_dirs(clamp(int(_ed.wrap_geodesic_planes), 18, 96), context.temp_allocator)

		// Choose principal slicing axis (0=X, 1=Y, 2=Z) with largest extent (prefer Y for helmets/props if comparable)
		axis := 1
		if ext.x > ext.y * 1.25 && ext.x >= ext.z do axis = 0
		else if ext.z > ext.y * 1.25 && ext.z > ext.x do axis = 2

		step := ext[axis] / f32(num_slices)
		brush_seq: u32 = 1

		for s in 0 ..< num_slices {
			c0 := lo[axis] + f32(s) * step
			c1 := c0 + step
			slice_pts := make([dynamic][3]f32, 0, 128, context.temp_allocator)

			for v in verts {
				if v[axis] >= c0 - 0.008 && v[axis] <= c1 + 0.008 {
					clamped_v := v
					clamped_v[axis] = clamp(v[axis], c0, c1)
					append(&slice_pts, clamped_v)
				}
			}
			// Include exact triangle-edge intersections with slice boundary planes `c0` and `c1`
			for tri in tris {
				tv := [3][3]f32{verts[tri[0]], verts[tri[1]], verts[tri[2]]}
				for e in 0 ..< 3 {
					pa := tv[e]
					pb := tv[(e + 1) % 3]
					for cut_v in ([2]f32{c0, c1}) {
						if (pa[axis] < cut_v && pb[axis] > cut_v) || (pa[axis] > cut_v && pb[axis] < cut_v) {
							t := (cut_v - pa[axis]) / (pb[axis] - pa[axis])
							ipt := linalg.lerp(pa, pb, clamp(t, 0.0, 1.0))
							ipt[axis] = cut_v
							append(&slice_pts, ipt)
						}
					}
				}
			}
			if len(slice_pts) < 4 do continue

			if h, ok := build_spherical_ray_hull_for_subset(slice_pts[:], verts, tris, ray_dirs, !make_dynamic_physics, brush_seq, col_u8, alloc); ok {
				brush_seq += 1
				append(&hulls, h)
			}
		}

		if len(tris) > 64 {
			refine_hulls_multipass(&hulls, verts, tris, make_dynamic_physics, col_u8, alloc)
		}
		if len(hulls) > 1 {
			cad_csg.csg_clean_and_simplify_hulls(&hulls, alloc)
		}
		return hulls
	}

	// ------------------------------------------------------------------------
	// MODE 3: Anatomy Sliced Statue (Vertical Bands + Limb/Torso Island Separation + Spherical Ray Traces)
	// ------------------------------------------------------------------------
	bands := clamp(grid_res, 3, 10)
	dy := ext.y / f32(bands)
	brush_id_seq: u32 = 1
	statue_ray_dirs := build_spherical_ray_dirs(28, context.temp_allocator)

	for b in 0 ..< bands {
		y0 := lo.y + f32(b) * dy
		y1 := y0 + dy
		band_pts := make([dynamic][3]f32, 0, 128, context.temp_allocator)

		// 1. Collect vertices inside `[y0, y1]` and triangle-edge crossings with `y0` and `y1`
		for v in verts {
			if v.y >= y0 - 0.01 && v.y <= y1 + 0.01 {
				append(&band_pts, [3]f32{v.x, clamp(v.y, y0, y1), v.z})
			}
		}
		for tri in tris {
			tv := [3][3]f32{verts[tri[0]], verts[tri[1]], verts[tri[2]]}
			for e in 0 ..< 3 {
				pa := tv[e]
				pb := tv[(e + 1) % 3]
				for cut_y in ([2]f32{y0, y1}) {
					if (pa.y < cut_y && pb.y > cut_y) || (pa.y > cut_y && pb.y < cut_y) {
						t := (cut_y - pa.y) / (pb.y - pa.y)
						ipt := linalg.lerp(pa, pb, clamp(t, 0.0, 1.0))
						ipt.y = cut_y
						append(&band_pts, ipt)
					}
				}
			}
		}
		if len(band_pts) < 4 do continue

		// 2. Sort `band_pts` along X to detect separated anatomical islands (e.g. left leg vs right leg, arms vs torso!)
		slice.sort_by(band_pts[:], proc(a, b: [3]f32) -> bool {
			return a.x < b.x
		})
		gap_thresh := max(ext.x * 0.085, 0.06)
		island_starts := make([dynamic]int, 0, 4, context.temp_allocator)
		append(&island_starts, 0)
		for i in 1 ..< len(band_pts) {
			if band_pts[i].x - band_pts[i - 1].x > gap_thresh && len(island_starts) < 4 {
				append(&island_starts, i)
			}
		}
		append(&island_starts, len(band_pts))

		for isl in 0 ..< len(island_starts) - 1 {
			i_start := island_starts[isl]
			i_end   := island_starts[isl + 1]
			sub_pts := band_pts[i_start:i_end]
			if len(sub_pts) < 3 do continue

			// Ensure top and bottom of the band are represented so the slice hull has thickness
			isl_pts := make([dynamic][3]f32, 0, len(sub_pts) + 8, context.temp_allocator)
			s_lo := sub_pts[0]
			s_hi := sub_pts[0]
			for sp in sub_pts {
				s_lo = linalg.min(s_lo, sp)
				s_hi = linalg.max(s_hi, sp)
				append(&isl_pts, sp)
			}
			if s_hi.y - s_lo.y < dy * 0.35 {
				mid_xz := [2]f32{(s_lo.x + s_hi.x) * 0.5, (s_lo.z + s_hi.z) * 0.5}
				append(&isl_pts, [3]f32{mid_xz.x, y0, mid_xz.y})
				append(&isl_pts, [3]f32{mid_xz.x, y1, mid_xz.y})
			}

			if h, ok := build_spherical_ray_hull_for_subset(isl_pts[:], verts, tris, statue_ray_dirs, !make_dynamic_physics, brush_id_seq, col_u8, alloc); ok {
				brush_id_seq += 1
				append(&hulls, h)
			}
		}
	}

	refine_hulls_multipass(&hulls, verts, tris, make_dynamic_physics, col_u8, alloc)
	if len(hulls) > 1 {
		cad_csg.csg_clean_and_simplify_hulls(&hulls, alloc)
	}
	return hulls
}

// Returns true if the active selection is a wrap-eligible 3D Mesh, Skeletal Rig, or already-wrapped `CSGVolume`.
can_wrap_any_selected_mesh :: proc(target_h_in: engine.Transform_Handle = {}) -> bool {
	w := engine.ctx_world()
	if w == nil do return false
	th := target_h_in
	if th == {} do th = engine.inspector_active_selection()
	if th == {} || !engine.pool_valid(&w.transforms, engine.Handle(th)) do return false
	if can_revert_or_rewrap_csg_mesh(th) do return true
	if _, mf := engine.transform_get_comp(th, engine.MeshFilter); mf != nil && !engine.asset_guid_is_empty(mf.mesh.guid) do return true
	if arm_ex, _ := hooks.rig_has_armature_mesh(th); arm_ex do return true
	if t_node := engine.pool_get(&w.transforms, engine.Handle(th)); t_node != nil {
		for ch_ref in t_node.children {
			ch_h := engine.Transform_Handle(ch_ref.handle)
			if arm_ch_ex, _ := hooks.rig_has_armature_mesh(ch_h); arm_ch_ex do return true
		}
	}
	return false
}

// Summarizes the active SDF collider representation on `vol` (e.g. `"Analytic Sphere (R=0.500m)"` or `"SDF Compound: 9 Spheres, 2 Boxes"`).
describe_volume_sdf_wrap :: proc(vol: ^cad_csg.CSGVolume) -> string {
	if vol == nil do return "Unwrapped Mesh"
	if cad_csg.csg_volume_uses_analytic_prims(vol) {
		if len(vol.analytic_prims) == 1 {
			p := vol.analytic_prims[0]
			switch p.kind {
			case .Sphere:   return fmt.tprintf("Analytic SDF Sphere (R=%.3fm)", p.radius)
			case .Box:      return fmt.tprintf("Analytic SDF Box (%.2fx%.2fx%.2fm)", p.half_extents.x * 2, p.half_extents.y * 2, p.half_extents.z * 2)
			case .Capsule:  return fmt.tprintf("Analytic SDF Capsule (R=%.2fm, H=%.2fm)", p.radius, (p.half_height + p.radius) * 2)
			case .Cylinder: return fmt.tprintf("Analytic SDF Cylinder (R=%.2fm, H=%.2fm)", p.radius, p.half_height * 2)
			}
		}
		n_sph, n_cap, n_cyl, n_box := 0, 0, 0, 0
		for p in vol.analytic_prims {
			switch p.kind {
			case .Sphere:   n_sph += 1
			case .Capsule:  n_cap += 1
			case .Cylinder: n_cyl += 1
			case .Box:      n_box += 1
			}
		}
		return fmt.tprintf("SDF Compound: %d Prims (%d Sph, %d Cap, %d Box)", len(vol.analytic_prims), n_sph, n_cap + n_cyl, n_box)
	}
	if (vol.kind == .Faker_Mesh) && len(vol.runtime_hulls) == 0 && len(vol.brushes) <= 1 {
		return ".fmesh Brickmap SDF + Sparse 64^3 Cuts"
	}
	return fmt.tprintf("CSG Convex Hulls (%d hulls)", max(len(vol.runtime_hulls), len(vol.brushes)))
}

// Draws the full 7-mode `CSG_Mesh_Wrap_Mode` selector + live-tunable parameters for Analytical Primitives,
// Jolt-style Multi-Primitive SDF Compounds (Spheres + Capsules + Boxes), Geodesic k-DOP Hulls, and `.fmesh` Brickmap SDF!
@(private = "package")
_draw_csg_wrap_mode_selector :: proc(avail_w: f32) {
	_ensure_init()
	changed := false

	// Show live telemetry badge when a wrapped CSGVolume is currently selected
	if w := engine.ctx_world(); w != nil {
		sel := engine.inspector_active_selection()
		if sel != {} && engine.pool_valid(&w.transforms, engine.Handle(sel)) {
			if _, sel_vol := engine.transform_get_comp(sel, cad_csg.CSGVolume); sel_vol != nil && sel_vol.enabled {
				widgets.text_coloredf({0.30, 0.96, 0.66, 1.0}, "Active SDF: %s", describe_volume_sdf_wrap(sel_vol))
			}
		}
	}

	wrap_names := [7]cstring{
		"0: Exact CSG Face Decompose (Low-Poly CAD)",
		"1: Geodesic Single Hull (14..128 Smooth Planes)",
		"2: Multi-Section Geodesic Hulls (2..16 Slices)",
		"3: Anatomy Sliced Statue (Rig / Limbs)",
		"4: Analytic SDF Primitive (Exact Sphere/Capsule/Cyl/Box)",
		"5: Multi-Primitive SDF Compound (Spheres + Capsules + Boxes)",
		"6: .fmesh Cached Mesh-SDF + Sparse 64^3 Cuts",
	}
	w_idx := clamp(i32(_ed.mesh_wrap_mode), 0, 6)
	ctrl_w := max(avail_w - 86, 110.0)
	im.SetNextItemWidth(ctrl_w)
	if im.ComboChar("Wrap Mode", &w_idx, raw_data(wrap_names[:]), 7) {
		_ed.mesh_wrap_mode = cad_csg.CSG_Mesh_Wrap_Mode(w_idx)
		changed = true
	}
	widgets.tooltip(
		"Choose how a 3D Mesh is wrapped for SDF Physics & CSG Destruction:\n" +
		"• 4: Analytic SDF Primitive — fits an exact mathematical SDF Sphere, Capsule, Cylinder, or Box (0.000m polyhedral corner bloat on spheres!).\n" +
		"• 5: Multi-Primitive SDF Compound — Jolt-style multi-collider compound of 2..64 packed Spheres, Capsules, and Boxes for high-density curved/concave parts!\n" +
		"• 1..3: High-Density Geodesic CSG Hulls (14..128 Fibonacci planes + tunable margin & multipass concave split).\n" +
		"• 0: Exact Face Decompose — exact planar CSG decomposition for low-poly CAD meshes.\n" +
		"• 6: .fmesh Cached Mesh-SDF — voxelized brickmap SDF + sparse 64^3 boolean cuts.",
	)

	#partial switch _ed.mesh_wrap_mode {
	case .Analytic_Primitive_Fit:
		prim_names := [5]cstring{
			"Auto Best-Fit (Lowest Surface Error)",
			"Force Exact SDF Sphere",
			"Force Exact SDF Box",
			"Force Exact SDF Capsule",
			"Force Exact SDF Cylinder",
		}
		p_idx := clamp(_ed.wrap_prim_override + 1, 0, 4)
		im.SetNextItemWidth(ctrl_w)
		if im.ComboChar("Shape Fit", &p_idx, raw_data(prim_names[:]), 5) {
			_ed.wrap_prim_override = p_idx - 1
			changed = true
		}
		widgets.tooltip("Auto measures RMS surface error across Sphere, Capsule, Cylinder, and Box, or force a specific analytical SDF primitive.")

	case .Multi_Primitive_Compound:
		im.SetNextItemWidth(ctrl_w)
		if im.SliderInt("Max Prims", &_ed.wrap_max_prims, 1, 64, "%d prims") {
			changed = true
		}
		widgets.tooltip("Maximum number of analytical SDF sub-colliders (Spheres / Capsules / Boxes) in the Jolt-style SDF_Compound (1..64).")

		im.SetNextItemWidth(ctrl_w)
		if im.SliderFloat("Sphere Bias", &_ed.wrap_sphere_bias, 0.0, 1.0, "%.2f") {
			changed = true
		}
		widgets.tooltip("• 1.00 = Pure Multi-Sphere Tree (packed analytical SDF spheres for curved/high-density parts, O(1) contacts)\n• 0.65 = Hybrid Spheres + Capsules + Boxes\n• 0.00 = Prefer Boxes & Cylinders")

	case .Single_Bounding_Hull, .Multi_Ray_Line_Trace, .Anatomy_Sliced_Statue:
		im.SetNextItemWidth(ctrl_w)
		if im.SliderInt("Geo Planes", &_ed.wrap_geodesic_planes, 14, 128, "%d planes") {
			changed = true
		}
		widgets.tooltip("Number of Fibonacci geodesic support planes per hull (higher = smoother curve fit with minimal corner overhang).")

		if _ed.mesh_wrap_mode != .Single_Bounding_Hull {
			im.SetNextItemWidth(ctrl_w)
			sec_lbl: cstring = "Sections" if _ed.mesh_wrap_mode == .Multi_Ray_Line_Trace else "Statue Bands"
			if im.SliderInt(sec_lbl, &_ed.line_trace_grid_res, 2, 16, "%d") {
				changed = true
			}
			widgets.tooltip("Number of sliced hull sections along the mesh's principal/vertical axis (2..16).")
		}

		if im.Checkbox("Multipass Concave Split & Lip Prune", &_ed.mesh_wrap_multipass) {
			changed = true
		}
		if _ed.mesh_wrap_multipass {
			im.SetNextItemWidth((avail_w - 92) * 0.44)
			if im.SliderInt("Passes", &_ed.mesh_wrap_passes, 2, 4, "%d") do changed = true
			im.SameLine(0, 6)
			im.SetNextItemWidth((avail_w - 92) * 0.54)
			if im.SliderFloat("Tightness", &_ed.mesh_wrap_tightness, 0.10, 1.00, "%.2f") do changed = true
		}
	}

	im.SetNextItemWidth(ctrl_w)
	if im.SliderFloat("Fit Margin", &_ed.wrap_margin, -0.040, 0.080, "%+.3f m") {
		changed = true
	}
	widgets.tooltip("Surface fit offset in meters (0.000m = exact surface fit, negative = slightly inset, positive = outer padding).")

	if _ed.mesh_wrap_mode <= .Anatomy_Sliced_Statue {
		if im.Checkbox("Keep Crisp Visual Mesh (Faker Shell)", &_ed.wrap_keep_visual_mesh) {
			changed = true
		}
		widgets.tooltip("Keeps the original high-poly visual mesh inside the CSG/SDF collider until sliced or blasted.")
	}

	im.Checkbox("Live Update on Slider Change", &_ed.wrap_live_update)
	widgets.tooltip("Immediately re-wraps and updates the green Scene3D SDF Collider wireframe while dragging any parameter above!")

	if changed && _ed.wrap_live_update && can_revert_or_rewrap_csg_mesh() {
		_ed.show_sdf_colliders = true
		dyn := _mesh_ed.fmesh_make_dynamic
		if w := engine.ctx_world(); w != nil {
			sel := engine.inspector_active_selection()
			if sel != {} && engine.pool_valid(&w.transforms, engine.Handle(sel)) {
				if _, sv := engine.transform_get_comp(sel, cad_csg.CSGVolume); sv != nil {
					dyn = (.Dynamic_Rigidbody in sv.flags)
				}
			}
		}
		_ = convert_editable_mesh_to_csg(make_dynamic_physics = dyn, append_to_active_volume = false)
	}
}

// Converts the selected `Editable_Poly_Mesh`, high-poly `MeshFilter`, OR posed `ArmatureDeformedMesh` skeletal rig into CSG:
// - When `_ed.mesh_wrap_mode == .Exact_Face_Decompose`: uses exact concave-plane decomposition for low-poly CAD meshes
//   (and automatically delegates > 84-face or non-watertight meshes to Spherical Line Traces so it never freezes!).
// - When `_ed.mesh_wrap_mode` is `.Single_Bounding_Hull`, `.Multi_Ray_Line_Trace`, or `.Anatomy_Sliced_Statue` (or when wrapping
//   a posed `ArmatureDeformedMesh` skeletal character into a static/dynamic CSG statue!): fires spherical line traces at the triangles
//   to build smooth, rounded CSG hulls and preserves the mesh's material & Faker CSG reference!
convert_editable_mesh_to_csg :: proc(make_dynamic_physics := false, append_to_active_volume := false) -> engine.Transform_Handle {
	_ensure_init()
	_ensure_mesh_ed_init()

	// Mode 6 (`.FMesh_Brickmap_SDF`) delegates directly to the cached Mesh-SDF + Sparse 64^3 Cut converter
	if !append_to_active_volume && _ed.mesh_wrap_mode == .FMesh_Brickmap_SDF {
		return convert_selected_mesh_to_instant_fmesh(make_dynamic_physics = make_dynamic_physics)
	}

	prev := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev

	w := engine.ctx_world()
	scene := engine.sm_scene_get_active()
	if w == nil || scene == nil do return {}

	sel_h := engine.inspector_active_selection()
	target_h := _mesh_ed.target_owner
	if sel_h != {} && engine.pool_valid(&w.transforms, engine.Handle(sel_h)) {
		target_h = sel_h
	}

	// Inherit any existing material from the target entity's MeshRenderer and use neutral white/silver vertex color
	// instead of `_mesh_ed.mesh_color`'s green wireframe highlight!
	inherited_mat_guid: engine.Asset_GUID = {}
	existing_csg_vol: ^cad_csg.CSGVolume = nil
	if target_h != {} && engine.pool_valid(&w.transforms, engine.Handle(target_h)) {
		_, existing_csg_vol = engine.transform_get_comp(target_h, cad_csg.CSGVolume)
		if _, mr_existing := engine.transform_get_comp(target_h, engine.MeshRenderer); mr_existing != nil && len(mr_existing.materials) > 0 {
			inherited_mat_guid = mr_existing.materials[0]
		} else if existing_csg_vol != nil {
			if orig_m := _ed_orig_source_mat_guid(target_h); !engine.asset_guid_is_empty(orig_m) {
				inherited_mat_guid = orig_m
			} else if !engine.asset_guid_is_empty(existing_csg_vol.custom_material_guid) {
				inherited_mat_guid = existing_csg_vol.custom_material_guid
			}
		}
	}
	col_u8 := [4]u8{255, 255, 255, 255} if !engine.asset_guid_is_empty(inherited_mat_guid) else [4]u8{220, 224, 230, 255}

	// Check if the selected object (or a child of the selected ControlRig root) has a posed `ArmatureDeformedMesh`
	// (including when `arm_c.enabled` was disabled by a previous Mesh->CSG conversion on the same object so the user can re-wrap it!).
	posed_arm_owner: engine.Transform_Handle = {}
	posed_arm_prev_en := false
	if target_h != {} && engine.pool_valid(&w.transforms, engine.Handle(target_h)) {
		if arm_ex, arm_en := hooks.rig_has_armature_mesh(target_h); arm_ex && (arm_en || existing_csg_vol != nil) {
			posed_arm_owner = target_h
			posed_arm_prev_en = arm_en
		} else if t_node := engine.pool_get(&w.transforms, engine.Handle(target_h)); t_node != nil {
			for ch_ref in t_node.children {
				ch_h := engine.Transform_Handle(ch_ref.handle)
				if arm_ex, arm_en := hooks.rig_has_armature_mesh(ch_h); arm_ex && (arm_en || existing_csg_vol != nil) {
					posed_arm_owner = ch_h
					posed_arm_prev_en = arm_en
					target_h = ch_h
					break
				}
			}
		}
	}

	// If re-wrapping an already-converted Editable Poly Mesh in `.Exact_Face_Decompose` mode, make sure `_mesh_ed` is populated from `MeshFilter`
	if posed_arm_owner == {} && _ed.mesh_wrap_mode == .Exact_Face_Decompose && (len(_mesh_ed.verts) < 4 || _mesh_ed.target_owner != target_h) {
		if existing_csg_vol != nil {
			prev_csg_en := existing_csg_vol.enabled
			existing_csg_vol.enabled = false
			_sync_mesh_editor_with_selection()
			existing_csg_vol.enabled = prev_csg_en
		} else {
			_sync_mesh_editor_with_selection()
		}
	}

	// Auto-upgrade non-editable high-poly `MeshFilter` (e.g. Imported Prop / Statue in Scene3D)
	// when `_ed.mesh_wrap_mode` is still on `.Exact_Face_Decompose`: default to `.FMesh_Brickmap_SDF`
	// (true Mesh-SDF brickmap + exact tight convex hull) instead of collapsing arbitrary meshes into spheres!
	effective_wrap_mode := _ed.mesh_wrap_mode
	if !append_to_active_volume && effective_wrap_mode == .Exact_Face_Decompose {
		is_active_editable_mesh := len(_mesh_ed.verts) >= 4 && len(_mesh_ed.faces) >= 4 && (_mesh_ed.target_owner == target_h || target_h == {})
		if !is_active_editable_mesh && target_h != {} && engine.pool_valid(&w.transforms, engine.Handle(target_h)) {
			if _, mf_chk := engine.transform_get_comp(target_h, engine.MeshFilter); mf_chk != nil && !engine.asset_guid_is_empty(mf_chk.mesh.guid) {
				if cv_chk, _, ok_chk := engine.mesh_read_cpu_geometry(mf_chk, context.temp_allocator); ok_chk && len(cv_chk) > 64 {
					return convert_selected_mesh_to_instant_fmesh(make_dynamic_physics = make_dynamic_physics)
				}
			}
		}
	}
	is_analytic_mode := !append_to_active_volume && (effective_wrap_mode == .Analytic_Primitive_Fit || effective_wrap_mode == .Multi_Primitive_Compound)
	fitted_analytic  := make([dynamic]cad_csg.CSG_Analytic_Prim, 0, 16, context.temp_allocator)
	if is_analytic_mode {
		// First ensure target_h is set up as a clean `.fmesh` visual shell so high-res shading + future slice/blast cuts work seamlessly!
		fm_h := convert_selected_mesh_to_instant_fmesh(make_dynamic_physics = make_dynamic_physics)
		if fm_h != {} {
			target_h = fm_h
			_, af_vol := engine.transform_get_comp(target_h, cad_csg.CSGVolume)
			if af_vol != nil {
				pts_fit  := make([dynamic][3]f32, 0, 512, context.temp_allocator)
				tris_fit := make([dynamic][3]u32, 0, 512, context.temp_allocator)
				src_guid := cad_csg.csg_faker_mesh_guid(af_vol)
				src_lid  := cad_csg.csg_faker_mesh_local_id(af_vol)
				if engine.asset_guid_is_empty(src_guid) do src_guid = _ed_orig_source_mesh_guid(target_h)
				if !engine.asset_guid_is_empty(src_guid) {
					tmp_mf := engine.MeshFilter{mesh = engine.PPtr{guid = src_guid, local_id = src_lid}}
					if cv, ci, ok_m := engine.mesh_read_cpu_geometry(&tmp_mf, context.temp_allocator); ok_m && len(cv) >= 3 {
						for v in cv do append(&pts_fit, v.position)
						tc := len(ci) / 3
						for ti in 0 ..< tc {
							append(&tris_fit, [3]u32{ci[ti * 3 + 0], ci[ti * 3 + 1], ci[ti * 3 + 2]})
						}
					}
				}
				if len(pts_fit) < 3 {
					if bm := cad_csg.csg_get_or_bake_faker_mesh_sdf(src_guid, src_lid); bm != nil {
						for sv in bm.surface_verts do append(&pts_fit, sv)
						for st in bm.surface_tris  do append(&tris_fit, st)
					}
				}
				if len(pts_fit) >= 3 {
					if effective_wrap_mode == .Analytic_Primitive_Fit {
						// Include triangle centroids alongside vertices so cubes/prisms never falsely fit as Spheres!
						fit_all := make([dynamic][3]f32, 0, len(pts_fit) + min(len(tris_fit), 256), context.temp_allocator)
						append(&fit_all, ..pts_fit[:])
						if len(tris_fit) > 0 {
							ts := max(len(tris_fit) / 256, 1)
							for ti := 0; ti < len(tris_fit); ti += ts {
								tr := tris_fit[ti]
								if int(tr[0]) < len(pts_fit) && int(tr[1]) < len(pts_fit) && int(tr[2]) < len(pts_fit) {
									append(&fit_all, (pts_fit[tr[0]] + pts_fit[tr[1]] + pts_fit[tr[2]]) * (1.0 / 3.0))
								}
							}
						}
						if pr, _, ok_p := cad_csg.csg_fit_analytic_primitive(fit_all[:], int(_ed.wrap_prim_override), _ed.wrap_margin); ok_p {
							append(&fitted_analytic, pr)
						}
					} else {
						_ = cad_csg.csg_fit_multi_primitive_compound(
							pts_fit[:],
							tris_fit[:],
							int(_ed.wrap_max_prims),
							_ed.wrap_sphere_bias,
							_ed.wrap_margin,
							&fitted_analytic,
						)
					}
				}
				if af_vol.analytic_prims == nil {
					af_vol.analytic_prims = make([dynamic]cad_csg.CSG_Analytic_Prim, 0, len(fitted_analytic), alloc)
				} else {
					clear(&af_vol.analytic_prims)
				}
				for fp in fitted_analytic {
					append(&af_vol.analytic_prims, fp)
				}
				af_vol.wrap_mode_used = effective_wrap_mode
				cad_csg.csg_volume_sync_colliders_only(af_vol)
				scene.dirty = true
				return target_h
			}
		}
	}

	frozen_statue_guid: engine.Asset_GUID = {}
	hulls: [dynamic]cad_csg.CSG_Convex

	if posed_arm_owner != {} {
		_ = hooks.rig_set_armature_mesh_enabled(posed_arm_owner, true)
		// Extract current posed skeletal mesh geometry and persist it to disk as a `.glb` asset
		// (falling back to procedural RAM GUID only in headless tests with no AssetDB).
		if p_verts, p_inds, p_ok := hooks.rig_extract_posed_local_geometry(posed_arm_owner, context.temp_allocator); p_ok && len(p_verts) >= 3 && len(p_inds) >= 3 {
			saved_guid, statue_saved := _persist_posed_statue_mesh(w, posed_arm_owner, p_verts, p_inds)
			if !statue_saved {
				_ = hooks.rig_set_armature_mesh_enabled(posed_arm_owner, posed_arm_prev_en)
				return {}
			}
			frozen_statue_guid = saved_guid

			pts := make([][3]f32, len(p_verts), context.temp_allocator)
			for pv, i in p_verts do pts[i] = pv.position
			tri_cnt := len(p_inds) / 3
			tris := make([][3]u32, tri_cnt, context.temp_allocator)
			for ti in 0 ..< tri_cnt {
				tris[ti] = {p_inds[ti * 3 + 0], p_inds[ti * 3 + 1], p_inds[ti * 3 + 2]}
			}
			use_mode := _ed.mesh_wrap_mode
			if use_mode == .Exact_Face_Decompose {
				// Default posed skeletal statues to Anatomy_Sliced_Statue if Exact_Face_Decompose was selected
				use_mode = .Anatomy_Sliced_Statue
			}
			hulls = _build_csg_hulls_via_line_traces(pts, tris, use_mode, int(_ed.line_trace_grid_res), make_dynamic_physics, col_u8, alloc)
			// Disable live skeletal deformation on the converted statue entity so it stays frozen as a CSG statue!
			_ = hooks.rig_set_armature_mesh_enabled(posed_arm_owner, false)
		} else {
			_ = hooks.rig_set_armature_mesh_enabled(posed_arm_owner, posed_arm_prev_en)
		}
	} else if _ed.mesh_wrap_mode == .Exact_Face_Decompose && len(_mesh_ed.verts) >= 4 && len(_mesh_ed.faces) >= 4 {
		hulls = _decompose_editable_mesh_to_csg_hulls(make_dynamic_physics, alloc)
		if target_h != {} && engine.pool_valid(&w.transforms, engine.Handle(target_h)) {
			if _, mf := engine.transform_get_comp(target_h, engine.MeshFilter); mf != nil && !engine.asset_guid_is_empty(mf.mesh.guid) {
				frozen_statue_guid = mf.mesh.guid
			}
		}
	} else {
		// Build triangle list from either `MeshFilter`, cached original source mesh, or `_mesh_ed`
		pts := make([dynamic][3]f32, 0, 256, context.temp_allocator)
		tris := make([dynamic][3]u32, 0, 256, context.temp_allocator)
		if target_h != {} && engine.pool_valid(&w.transforms, engine.Handle(target_h)) {
			if _, mf := engine.transform_get_comp(target_h, engine.MeshFilter); mf != nil {
				if engine.asset_guid_is_empty(mf.mesh.guid) && existing_csg_vol != nil {
					src_guid := _ed_orig_source_mesh_guid(target_h)
					if engine.asset_guid_is_empty(src_guid) do src_guid = cad_csg.csg_faker_mesh_guid(existing_csg_vol)
					if !engine.asset_guid_is_empty(src_guid) {
						mf.mesh = engine.PPtr{guid = src_guid, local_id = 0}
					}
				}
				if cpu_v, cpu_i, ok := engine.mesh_read_cpu_geometry(mf, context.temp_allocator); ok && len(cpu_v) >= 3 && len(cpu_i) >= 3 {
					for cv in cpu_v do append(&pts, cv.position)
					tc := len(cpu_i) / 3
					for ti in 0 ..< tc {
						append(&tris, [3]u32{cpu_i[ti * 3 + 0], cpu_i[ti * 3 + 1], cpu_i[ti * 3 + 2]})
					}
					if !engine.asset_guid_is_empty(mf.mesh.guid) {
						frozen_statue_guid = mf.mesh.guid
					}
				}
			}
		}
		if len(pts) == 0 && len(_mesh_ed.verts) >= 4 && len(_mesh_ed.faces) >= 4 {
			for v in _mesh_ed.verts do append(&pts, v)
			for f in _mesh_ed.faces {
				if len(f.verts) < 3 do continue
				for ti in 1 ..< len(f.verts) - 1 {
					append(&tris, [3]u32{f.verts[0], f.verts[ti], f.verts[ti + 1]})
				}
			}
		}
		if len(pts) >= 3 && len(tris) >= 1 {
			use_mode := _ed.mesh_wrap_mode
			if use_mode == .Exact_Face_Decompose {
				use_mode = .Multi_Ray_Line_Trace
			}
			hulls = _build_csg_hulls_via_line_traces(pts[:], tris[:], use_mode, int(_ed.line_trace_grid_res), make_dynamic_physics, col_u8, alloc)
		}
	}

	if len(hulls) == 0 {
		delete(hulls)
		return {}
	}
	defer delete(hulls)

	if append_to_active_volume {
		vol, owner := _resolve_active_volume(create_if_missing = true)
		if vol != nil {
			if vol.runtime_hulls == nil {
				vol.runtime_hulls = make([dynamic]cad_csg.CSG_Convex, 0, len(hulls) + 4, alloc)
			}
			// Transform hull planes from `target_h` local space into `owner` volume-local space (full TRS!)
			mat_rel := linalg.MATRIX4F32_IDENTITY
			inv_t_rel := linalg.MATRIX4F32_IDENTITY
			use_rel := false
			if target_h != {} && target_h != owner && engine.pool_valid(&w.transforms, engine.Handle(target_h)) {
				tw_mesh := engine.transform_world(target_h)
				tw_vol  := engine.transform_world(owner)
				m_mesh  := engine.trs_matrix(tw_mesh.position, tw_mesh.rotation, tw_mesh.scale)
				m_vol   := engine.trs_matrix(tw_vol.position, tw_vol.rotation, tw_vol.scale)
				if det_v := linalg.determinant(m_vol); !math.is_nan(det_v) && !math.is_inf(det_v, 0) && abs(det_v) >= 1e-12 {
					mat_rel = linalg.matrix4_inverse(m_vol) * m_mesh
					if det_r := linalg.determinant(mat_rel); !math.is_nan(det_r) && !math.is_inf(det_r, 0) && abs(det_r) >= 1e-12 {
						inv_t_rel = linalg.transpose(linalg.matrix4_inverse(mat_rel))
						use_rel = true
					}
				}
				if _, mr := engine.transform_get_comp(target_h, engine.MeshRenderer); mr != nil {
					mr.enabled = false
				}
			}
			for &h in hulls {
				if use_rel {
					for &p in h.planes {
						pt_m := p.normal * p.dist
						pt_v := (mat_rel * [4]f32{pt_m.x, pt_m.y, pt_m.z, 1.0}).xyz
						n_v := linalg.normalize0((inv_t_rel * [4]f32{p.normal.x, p.normal.y, p.normal.z, 0.0}).xyz)
						if linalg.length2(n_v) > 0.25 {
							p.normal = n_v
							p.dist   = linalg.dot(n_v, pt_v)
						}
					}
					cad_csg.convex_rebuild_bounds_and_prune(&h, prune_redundant = false)
				}
				append(&vol.runtime_hulls, h)
			}
			cad_csg.csg_volume_rebuild(vol)
			scene.dirty = true
			_mesh_ed.target_owner = owner
			_mesh_ed.workspace_tab = .CSG_Editor
			engine.inspector_set_active_selection(owner)
			engine.inspector_request_select(owner)
			return owner
		}
	}

	// Create or upgrade `target_h` into a standalone `CSGVolume`!
	if target_h == {} || !engine.pool_valid(&w.transforms, engine.Handle(target_h)) {
		root_h := engine.Transform_Handle(scene.root.handle)
		target_h = engine.transform_new("Converted_CSG_Mesh", root_h)
		engine.transform_ensure_unique_name(target_h)
	} else {
		// Disable temporary MeshRenderer on the editable mesh / posed statue entity so CSGVolume's chunk renderer takes over cleanly
		if _, mr := engine.transform_get_comp(target_h, engine.MeshRenderer); mr != nil {
			mr.enabled = false
		}
	}

	_, vol := engine.transform_get_comp(target_h, cad_csg.CSGVolume)
	if vol == nil {
		_, ptr := engine.transform_add_comp(target_h, .CSGVolume)
		vol = cast(^cad_csg.CSGVolume)ptr
		if vol != nil do cad_csg.reset_CSGVolume(vol)
	}
	if vol != nil {
		vol.enabled = true
		vol.runtime_flags += {.Converted_From_Mesh}
		cad_csg.csg_volume_clear_brushes(vol)
		if vol.recorded_blasts != nil {
			clear(&vol.recorded_blasts)
		}
		if vol.analytic_prims != nil {
			clear(&vol.analytic_prims)
		}
		vol.wrap_mode_used = _ed.mesh_wrap_mode
		if vol.runtime_hulls != nil {
			for &old_h in vol.runtime_hulls do cad_csg.convex_destroy(&old_h)
			clear(&vol.runtime_hulls)
		} else {
			vol.runtime_hulls = make([dynamic]cad_csg.CSG_Convex, 0, len(hulls), alloc)
		}
		for h in hulls do append(&vol.runtime_hulls, h)
		cad_csg.csg_set_flag(vol, .Dynamic_Rigidbody, make_dynamic_physics)
		src_mesh_g := frozen_statue_guid
		if engine.asset_guid_is_empty(src_mesh_g) do src_mesh_g = cad_csg.csg_faker_mesh_guid(vol)
		if engine.asset_guid_is_empty(src_mesh_g) do src_mesh_g = _mesh_ed.mesh_guid
		_ed_set_orig_source(target_h, src_mesh_g, inherited_mat_guid)
		if !engine.asset_guid_is_empty(inherited_mat_guid) {
			vol.custom_material_guid = inherited_mat_guid
		}
		has_inner_mesh := !engine.asset_guid_is_empty(src_mesh_g)
		if (_ed.mesh_wrap_mode != .Exact_Face_Decompose) && _ed.wrap_keep_visual_mesh && has_inner_mesh {
			vol.kind = .Faker_Mesh
			fk := cad_csg.csg_ensure_faker(vol)
			fk.mesh_guid = src_mesh_g
			if !engine.asset_guid_is_empty(inherited_mat_guid) {
				fk.material_guid = inherited_mat_guid
			}
		} else if vol.kind == .Faker_Mesh {
			vol.kind = .Brush_Volume
		}
		cad_csg.csg_set_flag(vol, .Faker_Hide_Outer_Shell, (vol.kind == .Faker_Mesh))
		vol.flags += {.Faker_Render_Cut_Interior}
		vol.flags += {.Faker_Transfer_Dents}
		vol.flags += {.Faker_Split_On_Slice}
		cad_csg.csg_volume_rebuild(vol)
		cad_csg.csg_volume_sync_colliders_only(vol)
	}
	scene.dirty = true
	_mesh_ed.target_owner = target_h
	_mesh_ed.workspace_tab = .CSG_Editor
	engine.inspector_set_active_selection(target_h)
	engine.inspector_request_select(target_h)
	return target_h
}

// 1-Click Zero-Lag Mesh -> `.fmesh` Converter:
// Wraps any selected `MeshFilter`, Editable Poly Mesh, posed `ArmatureDeformedMesh`, or existing `CSGVolume`
// as a destructible `.fmesh` backed by `Mesh_SDF - Sparse 64^3 Cut_SDF` with an instant 6-plane box envelope
// (avoiding slow high-poly / spherical hull decomposition!).
convert_selected_mesh_to_instant_fmesh :: proc(make_dynamic_physics := false) -> engine.Transform_Handle {
	_ensure_init()
	_ensure_mesh_ed_init()

	prev := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev

	w := engine.ctx_world()
	scene := engine.sm_scene_get_active()
	if w == nil || scene == nil do return {}

	sel_h := engine.inspector_active_selection()
	target_h := _mesh_ed.target_owner
	if sel_h != {} && engine.pool_valid(&w.transforms, engine.Handle(sel_h)) {
		target_h = sel_h
	}
	if target_h == {} || !engine.pool_valid(&w.transforms, engine.Handle(target_h)) {
		return {}
	}

	_, existing_vol := engine.transform_get_comp(target_h, cad_csg.CSGVolume)

	// Handle Posed Skeletal Rig if present
	mesh_guid: engine.Asset_GUID = {}
	mesh_local_id: engine.Local_ID = 0
	mat_guid:  engine.Asset_GUID = {}
	posed_owner: engine.Transform_Handle = {}
	posed_prev_en := false
	if arm_ex, arm_en := hooks.rig_has_armature_mesh(target_h); arm_ex && (arm_en || existing_vol != nil) {
		posed_owner = target_h
		posed_prev_en = arm_en
	} else if t_node := engine.pool_get(&w.transforms, engine.Handle(target_h)); t_node != nil {
		for ch_ref in t_node.children {
			ch_h := engine.Transform_Handle(ch_ref.handle)
			if arm_ex, arm_en := hooks.rig_has_armature_mesh(ch_h); arm_ex && (arm_en || existing_vol != nil) {
				posed_owner = ch_h
				posed_prev_en = arm_en
				target_h = ch_h
				_, existing_vol = engine.transform_get_comp(target_h, cad_csg.CSGVolume)
				break
			}
		}
	}

	if posed_owner != {} {
		_ = hooks.rig_set_armature_mesh_enabled(posed_owner, true)
		if p_verts, p_inds, p_ok := hooks.rig_extract_posed_local_geometry(posed_owner, context.temp_allocator); p_ok && len(p_verts) >= 3 && len(p_inds) >= 3 {
			saved_guid, saved_ok := _persist_posed_statue_mesh(w, posed_owner, p_verts, p_inds)
			if !saved_ok {
				_ = hooks.rig_set_armature_mesh_enabled(posed_owner, posed_prev_en)
				return {}
			}
			mesh_guid = saved_guid
			mesh_local_id = 0
			_ = hooks.rig_set_armature_mesh_enabled(posed_owner, false)
		} else {
			_ = hooks.rig_set_armature_mesh_enabled(posed_owner, posed_prev_en)
		}
	}

	if _, mr := engine.transform_get_comp(target_h, engine.MeshRenderer); mr != nil {
		if len(mr.materials) > 0 {
			mat_guid = mr.materials[0]
		}
		mr.enabled = false
	}
	if engine.asset_guid_is_empty(mesh_guid) {
		if _, mf := engine.transform_get_comp(target_h, engine.MeshFilter); mf != nil && !engine.asset_guid_is_empty(mf.mesh.guid) {
			mesh_guid = mf.mesh.guid
			mesh_local_id = mf.mesh.local_id
		}
	}
	if engine.asset_guid_is_empty(mesh_guid) && existing_vol != nil {
		mesh_guid = cad_csg.csg_faker_mesh_guid(existing_vol)
		mesh_local_id = cad_csg.csg_faker_mesh_local_id(existing_vol)
		if engine.asset_guid_is_empty(mesh_guid) do mesh_guid = _ed_orig_source_mesh_guid(target_h)
		if engine.asset_guid_is_empty(mat_guid) do mat_guid = _ed_orig_source_mat_guid(target_h)
		if engine.asset_guid_is_empty(mat_guid) do mat_guid = cad_csg.csg_faker_material_guid(existing_vol)
	}
	if engine.asset_guid_is_empty(mesh_guid) && _mesh_ed.target_owner == target_h {
		mesh_guid = _mesh_ed.mesh_guid
		mesh_local_id = 0
	}
	if engine.asset_guid_is_empty(mesh_guid) {
		return {}
	}

	_, vol := engine.transform_get_comp(target_h, cad_csg.CSGVolume)
	if vol == nil {
		_, ptr := engine.transform_add_comp(target_h, .CSGVolume)
		vol = cast(^cad_csg.CSGVolume)ptr
		if vol != nil do cad_csg.reset_CSGVolume(vol)
	}
	if vol == nil do return {}

	// Clear any heavy legacy hulls/brushes so `.fmesh` uses a fast 6-plane box envelope + Mesh_SDF physics!
	cad_csg.csg_volume_free_runtime(vol, true)
	cad_csg.csg_volume_clear_brushes(vol)
	if vol.runtime_hulls != nil {
		for &h in vol.runtime_hulls do cad_csg.convex_destroy(&h)
		clear(&vol.runtime_hulls)
	}
	if vol.analytic_prims != nil {
		clear(&vol.analytic_prims)
	}
	vol.wrap_mode_used = .FMesh_Brickmap_SDF

	vol.enabled                   = true
	vol.runtime_flags += {.Converted_From_Mesh}
	vol.kind = .Faker_Mesh
	vol.destruction_backend       = .Lazy_Voxel_SDF
	fk := cad_csg.csg_ensure_faker(vol)
	fk.mesh_guid                  = mesh_guid
	fk.mesh_local_id              = mesh_local_id
	_ed_set_orig_source(target_h, mesh_guid, mat_guid)
	if !engine.asset_guid_is_empty(mat_guid) {
		vol.custom_material_guid = mat_guid
		fk.material_guid         = mat_guid
	}
	fk.mesh_offset         = {0, 0, 0}
	fk.mesh_rot_deg        = {0, 0, 0}
	fk.mesh_scale          = {1, 1, 1}
	fk.margin              = clamp(fk.margin if fk.margin > 0.005 else f32(0.03), f32(0.005), f32(0.25))
	vol.flags += {.Faker_Hide_Outer_Shell}
	vol.flags += {.Faker_Render_Cut_Interior}
	vol.flags += {.Faker_Transfer_Dents}
	vol.flags += {.Faker_Split_On_Slice}
	cad_csg.csg_set_flag(vol, .Dynamic_Rigidbody, make_dynamic_physics)
	vol.flags += {.Spawn_Debris}

	cad_csg.csg_update_faker_mesh_envelope(vol)
	_ = cad_csg.csg_get_or_bake_faker_mesh_sdf(fk.mesh_guid, fk.mesh_local_id)
	cad_csg.csg_volume_sync_colliders_only(vol)

	scene.dirty = true
	_mesh_ed.target_owner = target_h
	_mesh_ed.workspace_tab = .CSG_Editor
	engine.inspector_set_active_selection(target_h)
	engine.inspector_request_select(target_h)
	return target_h
}

// Returns true if `target_h` (or the active selection) is a `CSGVolume` that was converted from a Mesh or Posed Skeletal Rig
// and can be reverted back to the original Mesh (`revert_csg_to_original_mesh`) or re-wrapped in-place with another `CSG_Mesh_Wrap_Mode`.
can_revert_or_rewrap_csg_mesh :: proc(target_h_in: engine.Transform_Handle = {}) -> bool {
	w := engine.ctx_world()
	if w == nil do return false
	th := target_h_in
	if th == {} do th = engine.inspector_active_selection()
	if th == {} || !engine.pool_valid(&w.transforms, engine.Handle(th)) do return false

	_, vol := engine.transform_get_comp(th, cad_csg.CSGVolume)
	if vol == nil || !vol.enabled do return false
	if (.Converted_From_Mesh in vol.runtime_flags) || !engine.asset_guid_is_empty(_ed_orig_source_mesh_guid(th)) do return true
	if _, mf := engine.transform_get_comp(th, engine.MeshFilter); mf != nil && !engine.asset_guid_is_empty(mf.mesh.guid) do return true
	if arm_ex, _ := hooks.rig_has_armature_mesh(th); arm_ex do return true
	return false
}

// Resets all Ghoul CSG wounds & severed limbs on the selected character rig or bone if present.
reset_ghoul_wounds_if_any :: proc(target_h_in: engine.Transform_Handle = {}) {
	th := target_h_in
	if th == {} do th = engine.inspector_active_selection()
	if th == {} do return
	_ = hooks.rig_reset_ghoul_wounds(th)
}

// Reverts a converted `CSGVolume` back to its original `MeshFilter + MeshRenderer` (or `ArmatureDeformedMesh` skeletal rig),
// freeing all CSG chunks and physics colliders so the user can undo a Mesh->CSG conversion in 1 click!
revert_csg_to_original_mesh :: proc(target_h_in: engine.Transform_Handle = {}) -> bool {
	_ensure_init()
	_ensure_mesh_ed_init()

	w := engine.ctx_world()
	scene := engine.sm_scene_get_active()
	if w == nil || scene == nil do return false

	target_h := target_h_in
	if target_h == {} do target_h = engine.inspector_active_selection()
	if target_h == {} do target_h = _mesh_ed.target_owner
	if target_h == {} || !engine.pool_valid(&w.transforms, engine.Handle(target_h)) do return false

	_, vol := engine.transform_get_comp(target_h, cad_csg.CSGVolume)
	if vol == nil do return false

	orig_mesh_guid := _ed_orig_source_mesh_guid(target_h)
	if engine.asset_guid_is_empty(orig_mesh_guid) do orig_mesh_guid = cad_csg.csg_faker_mesh_guid(vol)
	orig_mat_guid := _ed_orig_source_mat_guid(target_h)
	if engine.asset_guid_is_empty(orig_mat_guid) do orig_mat_guid = vol.custom_material_guid

	// Free all CSG runtime chunks, GPU procedural chunk meshes, and static/dynamic physics bodies!
	cad_csg.csg_volume_free_runtime(vol)
	if vol.runtime_hulls != nil {
		for &h in vol.runtime_hulls do cad_csg.convex_destroy(&h)
		clear(&vol.runtime_hulls)
	}
	if vol.analytic_prims != nil {
		clear(&vol.analytic_prims)
	}
	vol.wrap_mode_used = .FMesh_Brickmap_SDF
	if vol.recorded_blasts != nil {
		clear(&vol.recorded_blasts)
	}
	if vol.analytic_prims != nil {
		clear(&vol.analytic_prims)
	}
	if vol.kind == .Faker_Mesh do vol.kind = .Brush_Volume
	vol.enabled       = false

	// Restore either the Posed Skeletal `ArmatureDeformedMesh` OR the static/editable `MeshFilter + MeshRenderer`
	restored_arm := false
	if hooks.rig_set_armature_mesh_enabled(target_h, true) {
		restored_arm = true
	}
	if !restored_arm {
		_, mf := engine.transform_get_comp(target_h, engine.MeshFilter)
		if mf == nil && !engine.asset_guid_is_empty(orig_mesh_guid) {
			_, ptr := engine.transform_add_comp(target_h, .MeshFilter)
			mf = cast(^engine.MeshFilter)ptr
		}
		if mf != nil {
			mf.enabled = true
			if engine.asset_guid_is_empty(mf.mesh.guid) && !engine.asset_guid_is_empty(orig_mesh_guid) {
				mf.mesh = engine.PPtr{guid = orig_mesh_guid, local_id = 0}
			}
		}

		_, mr := engine.transform_get_comp(target_h, engine.MeshRenderer)
		if mr == nil {
			_, ptr := engine.transform_add_comp(target_h, .MeshRenderer)
			mr = cast(^engine.MeshRenderer)ptr
		}
		if mr != nil {
			mr.enabled = true
			if len(mr.materials) == 0 && !engine.asset_guid_is_empty(orig_mat_guid) {
				prev_alloc := context.allocator
				context.allocator = runtime.default_allocator()
				append(&mr.materials, orig_mat_guid)
				context.allocator = prev_alloc
			}
		}
	}

	_mesh_ed.workspace_tab = .Mesh_Editor
	_ed.tool_active        = false
	_sync_mesh_editor_with_selection()
	scene.dirty = true
	engine.inspector_request_select(target_h)
	return true
}

// ============================================================================
// UNREAL MODELING MODE + AUTOCAD 3D WIREFRAME + BLENDER POLYMODEL OPERATIONS
// ============================================================================
