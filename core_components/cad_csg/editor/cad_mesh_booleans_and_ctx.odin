package cad_csg_editor

// Mesh & CSG boolean operations, interactive CSG boolean confirmation preview bar, and Scene3D CAD context menu.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import im "haati:external/odin-imgui"
import engine "haati:engine"
import gfx "haati:engine/gfx"
import "haati:engine/gizmos"
import "haati:editor/undo"
import "haati:editor/widgets"
import cad_csg "haati:packages/cad_csg"
import hooks "haati:editor/plugin_hooks"

// Unreal `MshBool`: Performs exact 3D Boolean Union (`+Add`) or Boolean Subtract (`-Cut`) of the
// adjustable 3D Cutter Box (`_mesh_ed.bool_box_offset`, `_mesh_ed.bool_box_size`) against the editable mesh!
// Decomposes the existing mesh into exact multi-hull CSG cells first so carving multiple tunnels or
// cutting into an already-concave mesh preserves all existing holes, then reconstructs a clean,
// zero-internal-poly, zero-pointless-vertex Editable Poly Mesh!
mesh_op_boolean_box :: proc(op: cad_csg.Brush_Op) {
	_ensure_mesh_ed_init()
	if len(_mesh_ed.faces) == 0 do return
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

	result_hulls := _decompose_editable_mesh_to_csg_hulls(false, alloc)
	defer {
		for &rh in result_hulls do cad_csg.convex_destroy(&rh)
		delete(result_hulls)
	}
	if len(result_hulls) == 0 do return

	cutter, c_ok := cad_csg.csg_make_primitive_convex(
		.Box,
		_mesh_ed.bool_box_offset,
		_mesh_ed.bool_box_size,
		0,
		col_u8,
		0.5,
		0,
		false,
		1,
		alloc,
	)
	if !c_ok do return

	if op == .Subtract {
		cad_csg.convex_list_subtract(&result_hulls, cutter, alloc, allow_vaporize = false)
		cad_csg.convex_destroy(&cutter)
	} else {
		// Union: subtract cutter from base so they don't overlap, then append cutter!
		cad_csg.convex_list_subtract(&result_hulls, cutter, alloc, allow_vaporize = false)
		append(&result_hulls, cutter)
	}

	if len(result_hulls) == 0 do return
	cad_csg.csg_clean_and_simplify_hulls(&result_hulls, alloc)
	_rebuild_editable_mesh_from_csg_hulls(result_hulls[:])
}

// Unreal Modeling Mode 2-Mesh Booleans (`Mesh A` & `Mesh B` in World Space):
// - `mode == 0`: `A + B` (Union — combines Mesh A and Mesh B into one clean manifold mesh)
// - `mode == 1`: `A - B` (Subtract / Difference — carves Mesh B out of Mesh A)
// - `mode == 2`: `A ∩ B` (Intersection — keeps only the overlapping volume of Mesh A and Mesh B)
// - `mode == 3`: `B - A` (Subtract Inverse — carves Mesh A out of Mesh B)
// Note: Tool Mesh B is NEVER hidden or deleted; it remains active and untouched in the scene.
mesh_op_boolean_with_other_mesh :: proc(other_h: engine.Transform_Handle, mode: int, commit := true) -> bool {
	_ensure_mesh_ed_init()
	w := engine.ctx_world()
	if w == nil || _mesh_ed.target_owner == {} || other_h == {} || other_h == _mesh_ed.target_owner do return false
	if !engine.pool_valid(&w.transforms, engine.Handle(_mesh_ed.target_owner)) ||
	   !engine.pool_valid(&w.transforms, engine.Handle(other_h)) {
		return false
	}
	if len(_mesh_ed.faces) == 0 || len(_mesh_ed.verts) < 4 do return false

	prev := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev

	// 1. Decompose Mesh A into CSG hulls in Mesh A's local space
	hulls_a := _decompose_editable_mesh_to_csg_hulls(false, alloc)
	defer {
		for &ha in hulls_a do cad_csg.convex_destroy(&ha)
		delete(hulls_a)
	}
	if len(hulls_a) == 0 do return false

	// Compute transform from `other_h` local space -> World -> `_mesh_ed.target_owner` local space (`mat_b_to_a`)
	_, inv_a := _mesh_model()
	tw_b := engine.transform_world(other_h)
	sc_b := tw_b.scale
	for i in 0 ..< 3 do if abs(sc_b[i]) < 1e-5 do sc_b[i] = 1e-5
	model_b := engine.trs_matrix(tw_b.position, tw_b.rotation, sc_b)
	mat_b_to_a := inv_a * model_b
	flip_b := linalg.determinant(mat_b_to_a) < 0

	// 2. Temporarily load `other_h` (transformed by `mat_b_to_a`) into `_mesh_ed` and decompose it into `hulls_b`
	snap_a := _snapshot_take()
	_clear_editable_mesh()

	loaded_b := false
	if _, csg_b := engine.transform_get_comp(other_h, cad_csg.CSGVolume); csg_b != nil && len(csg_b.chunks) > 0 {
		b_hulls_local := make([dynamic]cad_csg.CSG_Convex, 0, 16, context.temp_allocator)
		for _, ch in csg_b.chunks {
			if ch == nil do continue
			for h in ch.destructible_hulls {
				if len(h.planes) >= 4 do append(&b_hulls_local, cad_csg.convex_clone(h, context.temp_allocator))
			}
			for h in ch.indestructible_hulls {
				if len(h.planes) >= 4 do append(&b_hulls_local, cad_csg.convex_clone(h, context.temp_allocator))
			}
		}
		if len(b_hulls_local) > 0 {
			polys_b := make([dynamic]cad_csg.CSG_Face_Poly, 0, len(b_hulls_local) * 6, context.temp_allocator)
			cad_csg.csg_extract_clean_polygons_from_hulls(b_hulls_local[:], &polys_b, context.temp_allocator)
			for fp in polys_b {
				if len(fp.verts) < 3 do continue
				f_inds := make([dynamic]u32, 0, len(fp.verts), context.temp_allocator)
				for pt in fp.verts {
					pt_a := _xf_point(mat_b_to_a, pt)
					found := -1
					for ev, ei in _mesh_ed.verts {
						if linalg.length2(pt_a - ev) <= 1e-5 { found = ei; break }
					}
					if found >= 0 {
						append(&f_inds, u32(found))
					} else {
						append(&f_inds, u32(len(_mesh_ed.verts)))
						append(&_mesh_ed.verts, pt_a)
					}
				}
				if len(f_inds) >= 3 {
					if flip_b {
						for l, r := 0, len(f_inds) - 1; l < r; l, r = l + 1, r - 1 {
							f_inds[l], f_inds[r] = f_inds[r], f_inds[l]
						}
					}
					_add_poly_face(f_inds[:], fp.color)
				}
			}
			loaded_b = len(_mesh_ed.faces) >= 4
		}
	}

	if !loaded_b {
		if _, mf_b := engine.transform_get_comp(other_h, engine.MeshFilter); mf_b != nil {
			if cpu_v, cpu_i, ok_b := engine.mesh_read_cpu_geometry(mf_b, context.temp_allocator); ok_b && len(cpu_v) >= 3 && len(cpu_i) >= 3 {
				Weld_Key :: [3]i32
				weld := make(map[Weld_Key]u32, len(cpu_v), context.temp_allocator)
				remap := make([]u32, len(cpu_v), context.temp_allocator)
				for v, i in cpu_v {
					pt_a := _xf_point(mat_b_to_a, v.position)
					k := Weld_Key{i32(math.round(pt_a.x * 1000)), i32(math.round(pt_a.y * 1000)), i32(math.round(pt_a.z * 1000))}
					if ex, found := weld[k]; found {
						remap[i] = ex
					} else {
						idx := u32(len(_mesh_ed.verts))
						append(&_mesh_ed.verts, pt_a)
						weld[k] = idx
						remap[i] = idx
					}
				}
				tri_cnt := len(cpu_i) / 3
				for t in 0 ..< tri_cnt {
					i0, i1, i2 := remap[cpu_i[t * 3 + 0]], remap[cpu_i[t * 3 + 1]], remap[cpu_i[t * 3 + 2]]
					if i0 == i1 || i1 == i2 || i2 == i0 do continue
					if flip_b {
						_add_poly_face({i0, i2, i1})
					} else {
						_add_poly_face({i0, i1, i2})
					}
				}
				if len(_mesh_ed.faces) <= 3000 {
					_merge_coplanar_triangles()
					_compact_unused_vertices()
				}
				loaded_b = len(_mesh_ed.faces) >= 4
			}
		}
	}

	if !loaded_b {
		_snapshot_restore(snap_a, false)
		_snapshot_free(&snap_a)
		return false
	}

	hulls_b := _decompose_editable_mesh_to_csg_hulls(false, alloc)
	defer {
		for &hb in hulls_b do cad_csg.convex_destroy(&hb)
		delete(hulls_b)
	}

	// Restore Mesh A before applying boolean result
	_snapshot_restore(snap_a, false)
	_snapshot_free(&snap_a)

	if len(hulls_b) == 0 do return false

	// 3. Execute exact 3D Boolean operation between `hulls_a` and `hulls_b`
	switch mode {
	case 0: // A + B (Union)
		for hb in hulls_b {
			cad_csg.convex_list_subtract(&hulls_a, hb, alloc, allow_vaporize = false)
		}
		for hb in hulls_b {
			append(&hulls_a, cad_csg.convex_clone(hb, alloc))
		}
	case 1: // A - B (Subtract B from A)
		for hb in hulls_b {
			cad_csg.convex_list_subtract(&hulls_a, hb, alloc, allow_vaporize = false)
		}
	case 2: // A ∩ B (Intersection: A - (A - B))
		diff_b := make([dynamic]cad_csg.CSG_Convex, 0, len(hulls_a), alloc)
		for ha in hulls_a {
			append(&diff_b, cad_csg.convex_clone(ha, alloc))
		}
		for hb in hulls_b {
			cad_csg.convex_list_subtract(&diff_b, hb, alloc, allow_vaporize = false)
		}
		for hd in diff_b {
			cad_csg.convex_list_subtract(&hulls_a, hd, alloc, allow_vaporize = false)
		}
		for &hd in diff_b do cad_csg.convex_destroy(&hd)
		delete(diff_b)
	case 3: // B - A (Subtract A from B)
		for ha in hulls_a {
			cad_csg.convex_list_subtract(&hulls_b, ha, alloc, allow_vaporize = false)
		}
		for &ha in hulls_a do cad_csg.convex_destroy(&ha)
		clear(&hulls_a)
		for hb in hulls_b {
			append(&hulls_a, cad_csg.convex_clone(hb, alloc))
		}
	}

	if len(hulls_a) == 0 do return false
	cad_csg.csg_clean_and_simplify_hulls(&hulls_a, alloc)
	_rebuild_editable_mesh_from_csg_hulls(hulls_a[:], commit = commit)
	return true
}

// Unreal-Style Multi-Mesh Booleans:
// Operates on Target Mesh A with one or more Tool Meshes (B, C, D...) selected via Ctrl+Click in Scene3D!
// When `consume_tools` is true, Tool meshes are removed atomically with Mesh A's undo snapshot so a single Ctrl+Z restores both.
mesh_op_boolean_multi :: proc(target_h: engine.Transform_Handle, tool_handles: []engine.Transform_Handle, mode: int, consume_tools: bool = false) -> bool {
	_ensure_mesh_ed_init()
	w := engine.ctx_world()
	if w == nil || target_h == {} || len(tool_handles) == 0 do return false
	if !engine.pool_valid(&w.transforms, engine.Handle(target_h)) do return false

	// If `target_h` is a character rig (`ArmatureDeformedMesh` or has bone Ghoul `CSGVolume` children),
	// delegate directly to `csg_op_boolean_multi` so Mesh Bool carves the character's Ghoul CSG bones!
	if adm_ex, _ := hooks.rig_has_armature_mesh(target_h); adm_ex {
		return csg_op_boolean_multi(target_h, tool_handles, mode, consume_tools)
	}

	if _mesh_ed.target_owner != target_h || len(_mesh_ed.verts) == 0 {
		if !_load_mesh_editor_target(target_h) do return false
		engine.inspector_request_select(target_h)
	}
	if _mesh_ed.target_owner != target_h || len(_mesh_ed.faces) == 0 || len(_mesh_ed.verts) < 4 do return false

	any_ok := false
	for tool_h in tool_handles {
		if tool_h == {} || tool_h == target_h do continue
		if !engine.pool_valid(&w.transforms, engine.Handle(tool_h)) do continue
		if mesh_op_boolean_with_other_mesh(tool_h, mode, commit = false) {
			any_ok = true
		}
	}
	if !any_ok do return false

	consumed: [dynamic]Mesh_Consumed_Tool
	if consume_tools {
		alloc := runtime.default_allocator()
		consumed = make([dynamic]Mesh_Consumed_Tool, 0, len(tool_handles), alloc)
		for tool_h in tool_handles {
			if tool_h == {} || tool_h == target_h do continue
			if t_tool := engine.pool_get(&w.transforms, engine.Handle(tool_h)); t_tool != nil {
				p_lid := engine.Local_ID(0)
				if t_tool.parent.handle != {} {
					if pt := engine.pool_get(&w.transforms, t_tool.parent.handle); pt != nil {
						p_lid = pt.local_id
					}
				}
				payload := engine.scene_copy_subtree(tool_h)
				append(&consumed, Mesh_Consumed_Tool{
					parent_lid = p_lid,
					live_lid   = t_tool.local_id,
					payload    = payload,
				})
				engine.transform_destroy(tool_h)
			}
		}
		_mesh_ed.bool_target_b = {}
		_mesh_ed.csg_bool_target_b = {}
		engine.inspector_request_select(target_h)
		if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	}
	_rebuild_editable_mesh_gpu(commit = true)
	if len(consumed) > 0 {
		_mesh_ed.committed.consumed_tools = consumed
	} else if consumed != nil {
		delete(consumed)
	}
	return true
}

// Spawns a standalone `CSGVolume` GameObject with a single primitive brush (`Box`, `Cylinder`, `Wedge`, etc.)
// so the user can move independent CSG objects with `Q / E / R` and run `Ctrl + Click` Multi-CSG Booleans!
spawn_separate_csg_primitive_volume :: proc(prim: cad_csg.Brush_Primitive = .Box, size: [3]f32 = {2, 2, 2}, world_pos: [3]f32 = {0, 1.0, 0}) -> engine.Transform_Handle {
	_ensure_init()
	_ensure_mesh_ed_init()
	w := engine.ctx_world()
	scene := engine.sm_ensure_active_scene()
	if w == nil || scene == nil do return {}

	root_h := engine.Transform_Handle(scene.root.handle)
	new_h := engine.transform_new(fmt.tprintf("CSG_%v_Volume", prim), root_h)
	engine.transform_ensure_unique_name(new_h)
	if t := engine.pool_get(&w.transforms, engine.Handle(new_h)); t != nil {
		t.position = world_pos
	}
	_, ptr := engine.transform_add_comp(new_h, .CSGVolume)
	vol := cast(^cad_csg.CSGVolume)ptr
	if vol != nil {
		cad_csg.reset_CSGVolume(vol)
		col_u8 := [4]u8{
			u8(clamp(_ed.brush_color.r * 255.0, 0, 255)),
			u8(clamp(_ed.brush_color.g * 255.0, 0, 255)),
			u8(clamp(_ed.brush_color.b * 255.0, 0, 255)),
			255,
		}
		_ = cad_csg.csg_volume_add_brush(vol, fmt.tprintf("Add_%v_1", prim), .Add, prim, {0, 0, 0}, size, 0, col_u8, true, true)
		cad_csg.csg_volume_rebuild(vol)
		csg_history_reset(vol)
	}
	undo.record_create(new_h, root_h)
	deactivate_cad_tool()
	scene.dirty = true
	engine.inspector_request_select(new_h)
	return new_h
}

// Extracts unified convex hulls from a `CSGVolume` in its local space.
@(private = "file")
_extract_csg_volume_hulls_local :: proc(vol: ^cad_csg.CSGVolume, alloc: runtime.Allocator) -> [dynamic]cad_csg.CSG_Convex {
	hulls := make([dynamic]cad_csg.CSG_Convex, 0, 16, alloc)
	if vol == nil do return hulls
	if (.Compiled not_in vol.runtime_flags) {
		cad_csg.csg_volume_rebuild(vol)
	}
	for _, ch in vol.chunks {
		if ch == nil do continue
		for h in ch.destructible_hulls {
			if len(h.planes) >= 4 do append(&hulls, cad_csg.convex_clone(h, alloc))
		}
		for h in ch.indestructible_hulls {
			if len(h.planes) >= 4 {
				cl := cad_csg.convex_clone(h, alloc)
				cl.indestructible = true
				append(&hulls, cl)
			}
		}
	}
	if len(hulls) == 0 && len(vol.runtime_hulls) > 0 {
		for h in vol.runtime_hulls {
			if len(h.planes) >= 4 do append(&hulls, cad_csg.convex_clone(h, alloc))
		}
	}
	if len(hulls) > 1 {
		cad_csg.csg_clean_and_simplify_hulls(&hulls, alloc)
	}
	return hulls
}

// Unreal-Style 2-Volume CSG Booleans (`CSG Volume A` & `CSG Volume / Mesh B` in World Space):
// - `mode == 0`: `A + B` (Union — combines CSG A and Tool B in world space into CSG A)
// - `mode == 1`: `A - B` (Subtract / Difference — carves Tool B out of CSG A in world space)
// - `mode == 2`: `A & B` (Intersection — keeps only the overlapping volume of CSG A and Tool B)
// - `mode == 3`: `B - A` (Subtract Inverse — carves CSG A out of Tool B and stores in CSG A)
// Note: Tool B (`other_h`) is NEVER hidden or deleted; it remains active and untouched in the scene!
csg_op_boolean_with_other :: proc(target_h, other_h: engine.Transform_Handle, mode: int, commit_undo := true) -> bool {
	_ensure_mesh_ed_init()
	w := engine.ctx_world()
	if w == nil || target_h == {} || other_h == {} || target_h == other_h do return false
	if !engine.pool_valid(&w.transforms, engine.Handle(target_h)) ||
	   !engine.pool_valid(&w.transforms, engine.Handle(other_h)) {
		return false
	}

	_, vol_a := engine.transform_get_comp(target_h, cad_csg.CSGVolume)
	if vol_a == nil || !vol_a.enabled do return false

	undo_committed := false
	if commit_undo {
		csg_history_ensure_baseline(vol_a)
	}
	defer if commit_undo && !undo_committed {
		csg_history_reset(vol_a)
	}

	vol_alloc := context.allocator
	prev := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev

	// 1. Extract Target CSG A's convex hulls in A's local space
	context.allocator = vol_alloc
	if (.Compiled not_in vol_a.runtime_flags) {
		cad_csg.csg_volume_rebuild(vol_a)
	}
	context.allocator = alloc
	hulls_a := _extract_csg_volume_hulls_local(vol_a, alloc)
	defer {
		for &ha in hulls_a do cad_csg.convex_destroy(&ha)
		delete(hulls_a)
	}
	if len(hulls_a) == 0 do return false

	// 2. Compute transform from Tool B's local space into Target A's local space
	tw_a := engine.transform_world(target_h)
	mat_a := engine.trs_matrix(tw_a.position, tw_a.rotation, tw_a.scale)
	if det_a := linalg.determinant(mat_a); math.is_nan(det_a) || math.is_inf(det_a, 0) || abs(det_a) < 1e-12 do return false
	inv_a := linalg.matrix4_inverse(mat_a)

	tw_b := engine.transform_world(other_h)
	mat_b := engine.trs_matrix(tw_b.position, tw_b.rotation, tw_b.scale)
	mat_b_to_a := inv_a * mat_b
	det_ba := linalg.determinant(mat_b_to_a)
	if math.is_nan(det_ba) || math.is_inf(det_ba, 0) || abs(det_ba) < 1e-12 do return false
	flip_b := det_ba < 0
	inv_trans_b_to_a := linalg.transpose(linalg.matrix4_inverse(mat_b_to_a))

	// 3. Extract Tool B's convex hulls transformed into Target A's local space
	hulls_b := make([dynamic]cad_csg.CSG_Convex, 0, 16, alloc)
	defer {
		for &hb in hulls_b do cad_csg.convex_destroy(&hb)
		delete(hulls_b)
	}

	if _, vol_b := engine.transform_get_comp(other_h, cad_csg.CSGVolume); vol_b != nil && vol_b.enabled {
		context.allocator = vol_alloc
		if (.Compiled not_in vol_b.runtime_flags) {
			cad_csg.csg_volume_rebuild(vol_b)
		}
		context.allocator = alloc
		raw_b := _extract_csg_volume_hulls_local(vol_b, alloc)
		defer delete(raw_b)
		for &hb in raw_b {
			for &p in hb.planes {
				pt_b := p.normal * p.dist
				pt_a := _xf_point(mat_b_to_a, pt_b)
				n_a  := linalg.normalize0((inv_trans_b_to_a * [4]f32{p.normal.x, p.normal.y, p.normal.z, 0.0}).xyz)
				if linalg.length2(n_a) < 0.25 do n_a = p.normal
				p.normal = n_a
				p.dist   = linalg.dot(n_a, pt_a)
				p = cad_csg.quantize_plane(p)
			}
			if cad_csg.convex_rebuild_bounds_and_prune(&hb, prune_redundant = false) {
				append(&hulls_b, hb)
			} else {
				cad_csg.convex_destroy(&hb)
			}
		}
	} else if _, mf_b := engine.transform_get_comp(other_h, engine.MeshFilter); mf_b != nil {
		if cpu_v, cpu_i, ok := engine.mesh_read_cpu_geometry(mf_b, context.temp_allocator); ok && len(cpu_v) >= 3 && len(cpu_i) >= 3 {
			snap_ed := _snapshot_take()
			_clear_editable_mesh()
			Weld_Key :: struct { x, y, z: i32 }
			weld := make(map[Weld_Key]u32, len(cpu_v), context.temp_allocator)
			remap := make([]u32, len(cpu_v), context.temp_allocator)
			for v, i in cpu_v {
				pt_a := _xf_point(mat_b_to_a, v.position)
				k := Weld_Key{i32(math.round(pt_a.x * 1000)), i32(math.round(pt_a.y * 1000)), i32(math.round(pt_a.z * 1000))}
				if ex, found := weld[k]; found {
					remap[i] = ex
				} else {
					idx := u32(len(_mesh_ed.verts))
					append(&_mesh_ed.verts, pt_a)
					weld[k] = idx
					remap[i] = idx
				}
			}
			tri_cnt := len(cpu_i) / 3
			for t in 0 ..< tri_cnt {
				i0, i1, i2 := remap[cpu_i[t * 3 + 0]], remap[cpu_i[t * 3 + 1]], remap[cpu_i[t * 3 + 2]]
				if i0 == i1 || i1 == i2 || i2 == i0 do continue
				if flip_b {
					_add_poly_face({i0, i2, i1})
				} else {
					_add_poly_face({i0, i1, i2})
				}
			}
			if len(_mesh_ed.faces) <= 3000 {
				_merge_coplanar_triangles()
				_compact_unused_vertices()
			}
			if len(_mesh_ed.faces) >= 4 {
				decomp_b := _decompose_editable_mesh_to_csg_hulls(false, alloc)
				for hb in decomp_b do append(&hulls_b, hb)
				delete(decomp_b)
			}
			_snapshot_restore(snap_ed, false)
			_snapshot_free(&snap_ed)
		}
	}

	if len(hulls_b) == 0 do return false
	if (vol_a.kind == .Ghoul_Bone) && mode == 1 {
		for &hb in hulls_b {
			for &p in hb.planes {
				p.mat_slot      = 1
				p.uv_lock_brush = false
				p.color         = {155, 28, 28, 255}
			}
		}
	}

	// 4. Execute exact 3D Boolean operation between `hulls_a` and `hulls_b`
	switch mode {
	case 0: // A + B (Union)
		for hb in hulls_b {
			cad_csg.convex_list_subtract(&hulls_a, hb, alloc, allow_vaporize = false)
		}
		for hb in hulls_b {
			append(&hulls_a, cad_csg.convex_clone(hb, alloc))
		}
	case 1: // A - B (Subtract B from A)
		for hb in hulls_b {
			cad_csg.convex_list_subtract(&hulls_a, hb, alloc, allow_vaporize = false)
		}
	case 2: // A & B (Intersection: A - (A - B))
		diff_b := make([dynamic]cad_csg.CSG_Convex, 0, len(hulls_a), alloc)
		for ha in hulls_a {
			append(&diff_b, cad_csg.convex_clone(ha, alloc))
		}
		for hb in hulls_b {
			cad_csg.convex_list_subtract(&diff_b, hb, alloc, allow_vaporize = false)
		}
		for hd in diff_b {
			cad_csg.convex_list_subtract(&hulls_a, hd, alloc, allow_vaporize = false)
		}
		for &hd in diff_b do cad_csg.convex_destroy(&hd)
		delete(diff_b)
	case 3: // B - A (Subtract A from B)
		for ha in hulls_a {
			cad_csg.convex_list_subtract(&hulls_b, ha, alloc, allow_vaporize = false)
		}
		for &ha in hulls_a do cad_csg.convex_destroy(&ha)
		clear(&hulls_a)
		for hb in hulls_b {
			append(&hulls_a, cad_csg.convex_clone(hb, alloc))
		}
	}

	if len(hulls_a) == 0 && !((vol_a.kind == .Ghoul_Bone) && mode == 1) do return false
	if len(hulls_a) > 1 {
		cad_csg.csg_clean_and_simplify_hulls(&hulls_a, alloc)
	}

	// 5. Store booleaned convex hulls into `vol_a.runtime_hulls`, retire stale analytic/faker wrappers, rebuild `vol_a`, and commit CSG Undo!
	context.allocator = vol_alloc
	cad_csg.csg_volume_clear_brushes(vol_a)
	if vol_a.analytic_prims != nil {
		clear(&vol_a.analytic_prims)
	}
	if vol_a.kind != .Ghoul_Bone {
		vol_a.kind = .Brush_Volume
		vol_a.flags -= {.Faker_Hide_Outer_Shell}
	}
	if vol_a.runtime_hulls != nil {
		for &old_h in vol_a.runtime_hulls do cad_csg.convex_destroy(&old_h)
		clear(&vol_a.runtime_hulls)
	} else {
		vol_a.runtime_hulls = make([dynamic]cad_csg.CSG_Convex, 0, len(hulls_a), vol_alloc)
	}
	for ha, hi_idx in hulls_a {
		cloned := cad_csg.convex_clone(ha, vol_alloc)
		cloned.brush_id = u32(hi_idx + 1)
		cloned.anchored = (.Dynamic_Rigidbody not_in vol_a.flags)
		append(&vol_a.runtime_hulls, cloned)
	}
	_ed.selected_brush_idx = -1
	cad_csg.csg_volume_rebuild(vol_a)
	if mode == 0 {
		_ = csg_volume_recenter_pivot(vol_a)
	}
	cad_csg.csg_volume_sync_colliders_only(vol_a)
	if commit_undo {
		csg_history_commit(vol_a)
		undo_committed = true
	}
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	return true
}

// Unreal-Style Multi-CSG Booleans:
// Operates on Target CSG Volume A (`target_h`) with one or more Tool Volumes/Meshes (`tool_handles`) selected via Ctrl+Click in Scene3D!
// When `consume_tools` is true, Tool volumes/meshes are removed after a successful boolean so carved holes are immediately visible.
csg_op_boolean_multi :: proc(target_h: engine.Transform_Handle, tool_handles: []engine.Transform_Handle, mode: int, consume_tools: bool = false) -> bool {
	_ensure_mesh_ed_init()
	w := engine.ctx_world()
	if w == nil || target_h == {} || len(tool_handles) == 0 do return false
	if !engine.pool_valid(&w.transforms, engine.Handle(target_h)) do return false

	// If `target_h` is a character root (`ArmatureDeformedMesh`) or a Ghoul bone, collect all Ghoul bone `CSGVolume`s in the character hierarchy!
	_, vol_a := engine.transform_get_comp(target_h, cad_csg.CSGVolume)
	if (vol_a == nil || !vol_a.enabled) || (vol_a.kind == .Ghoul_Bone) {
		char_root := target_h
		// Walk up to character root if a single bone was selected
		for _ in 0 ..< 16 {
			if adm_ex, _ := hooks.rig_has_armature_mesh(char_root); adm_ex do break
			t_cur := engine.pool_get(&w.transforms, engine.Handle(char_root))
			if t_cur == nil || t_cur.parent.handle == {} do break
			p_h := engine.Transform_Handle(t_cur.parent.handle)
			if p_h == engine.Transform_Handle(engine.sm_scene_get_active().root.handle) do break
			char_root = p_h
		}
		bone_vols := make([dynamic]engine.Transform_Handle, 0, 24, context.temp_allocator)
		collect_ghoul_bones :: proc(w: ^engine.World, tH: engine.Transform_Handle, out: ^[dynamic]engine.Transform_Handle) {
			t := engine.pool_get(&w.transforms, engine.Handle(tH))
			if t == nil do return
			if _, v := engine.transform_get_comp(tH, cad_csg.CSGVolume); v != nil && v.enabled {
				append(out, tH)
			}
			for ch in t.children {
				if ch.handle != {} && engine.pool_valid(&w.transforms, ch.handle) {
					collect_ghoul_bones(w, engine.Transform_Handle(ch.handle), out)
				}
			}
		}
		collect_ghoul_bones(w, char_root, &bone_vols)
		if len(bone_vols) > 0 {
			g_ghoul := undo.group_begin("Ghoul CSG Boolean")
			defer undo.group_end(&g_ghoul)
			b_targets := make([dynamic]undo.Edit_Target, 0, len(bone_vols) * 2, context.temp_allocator)
			for bh in bone_vols {
				if bt := engine.pool_get(&w.transforms, engine.Handle(bh)); bt != nil {
					append(&b_targets, undo.edit_target_transform(bh, &bt.position, typeid_of([3]f32)))
				}
				if bvh, _ := engine.transform_get_comp(bh, cad_csg.CSGVolume); bvh.handle != {} {
					append(&b_targets, undo.edit_target_whole(bvh.handle))
				}
			}
			b_sess: undo.Edit_Session
			has_b_sess := false
			if len(b_targets) > 0 {
				b_sess = undo.edit_session_begin(b_targets[:], "Ghoul CSG Boolean")
				has_b_sess = true
			}
			any_bone_ok := false
			for bh in bone_vols {
				for tool_h in tool_handles {
					if tool_h == {} || tool_h == bh || tool_h == char_root do continue
					if csg_op_boolean_with_other(bh, tool_h, mode, commit_undo = false) {
						any_bone_ok = true
					}
				}
			}
			if any_bone_ok {
				if has_b_sess do undo.edit_session_end(&b_sess)
				if consume_tools {
					for tool_h in tool_handles {
						if tool_h == {} || tool_h == char_root do continue
						if engine.pool_valid(&w.transforms, engine.Handle(tool_h)) {
							del_cmd, del_ok := undo.record_delete_pre(tool_h)
							engine.transform_destroy(tool_h)
							if del_ok do undo.record_commit(&del_cmd)
						}
					}
					_mesh_ed.bool_target_b = {}
					_mesh_ed.csg_bool_target_b = {}
					engine.inspector_request_select(char_root)
				}
				undo.group_commit(&g_ghoul)
				for bh in bone_vols {
					if _, bvol := engine.transform_get_comp(bh, cad_csg.CSGVolume); bvol != nil {
						csg_history_reset(bvol)
					}
				}
			} else if has_b_sess {
				undo.edit_session_abort(&b_sess)
			}
			return any_bone_ok
		}
	}

	if vol_a == nil || !vol_a.enabled do return false

	vol_a_h, _ := engine.transform_get_comp(target_h, cad_csg.CSGVolume)
	tr_a := engine.pool_get(&w.transforms, engine.Handle(target_h))
	g_undo := undo.group_begin("CSG Boolean")
	defer undo.group_end(&g_undo)
	sess: undo.Edit_Session
	has_sess := false
	if tr_a != nil && vol_a_h.handle != {} {
		sess = undo.edit_session_begin({
			undo.edit_target_transform(target_h, &tr_a.position, typeid_of([3]f32)),
			undo.edit_target_whole(vol_a_h.handle),
		}, "CSG Boolean")
		has_sess = true
	}
	any_ok := false
	for tool_h in tool_handles {
		if tool_h == {} || tool_h == target_h do continue
		if !engine.pool_valid(&w.transforms, engine.Handle(tool_h)) do continue
		if csg_op_boolean_with_other(target_h, tool_h, mode, commit_undo = false) {
			any_ok = true
		}
	}
	if has_sess do undo.edit_session_end(&sess)
	if any_ok {
		if consume_tools {
			for tool_h in tool_handles {
				if tool_h == {} || tool_h == target_h do continue
				if engine.pool_valid(&w.transforms, engine.Handle(tool_h)) {
					del_cmd, del_ok := undo.record_delete_pre(tool_h)
					engine.transform_destroy(tool_h)
					if del_ok do undo.record_commit(&del_cmd)
				}
			}
			_mesh_ed.bool_target_b = {}
			_mesh_ed.csg_bool_target_b = {}
			engine.inspector_request_select(target_h)
			if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		}
		undo.group_commit(&g_undo)
		if _, vol_after := engine.transform_get_comp(target_h, cad_csg.CSGVolume); vol_after != nil {
			csg_history_reset(vol_after)
		}
	}
	return any_ok
}
// ============================================================================
// SCENE3D RIGHT-CLICK CONTEXT MENU INTEGRATION (CSG & MESH BOOLEANS + PIVOT)
// ============================================================================

// ============================================================================
// UNREAL-STYLE INTERACTIVE CSG BOOLEAN CONFIRMATION BAR (Confirm / Swap A<->B / Keep B / Cancel)
// ============================================================================

@(phase={key=engine.Phase.ExitingEditMode, order=5, mode=Editor})
_csg_bool_preview_exiting_edit :: proc() {
	if _csg_bool_preview.active {
		_ = csg_bool_preview_cancel()
	}
}

@(phase={key=engine.Phase.Shutdown, order=5, mode=Editor})
_csg_bool_preview_shutdown :: proc() {
	csg_bool_preview_cleanup()
}

is_csg_bool_preview_active :: proc() -> bool {
	return _csg_bool_preview.active
}

csg_bool_preview_consumed_escape :: proc() -> bool {
	return _csg_bool_preview.consumed_escape_frame > 0 && _csg_bool_preview.consumed_escape_frame == gfx.frame_index
}

csg_bool_preview_cleanup :: proc() {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	if _csg_bool_preview.has_snap_a {
		_csg_snapshot_free(&_csg_bool_preview.snap_a)
	}
	if _csg_bool_preview.has_snap_b0 {
		_csg_snapshot_free(&_csg_bool_preview.snap_b0)
	}
	delete(_csg_bool_preview.tools_b)
	delete(_csg_bool_preview.b_was_active)
	esc_frame := _csg_bool_preview.consumed_escape_frame
	_csg_bool_preview = {
		consumed_escape_frame = esc_frame,
	}
}

@(private = "file")
_csg_bool_preview_restore_tool_visibility :: proc() {
	w := engine.ctx_world()
	if w == nil do return
	for th, idx in _csg_bool_preview.tools_b {
		if th == {} || !engine.pool_valid(&w.transforms, engine.Handle(th)) do continue
		if tb := engine.pool_get(&w.transforms, engine.Handle(th)); tb != nil && idx < len(_csg_bool_preview.b_was_active) {
			tb.is_active = _csg_bool_preview.b_was_active[idx]
		}
	}
}

@(private = "file")
_csg_bool_preview_apply_visibility :: proc() {
	w := engine.ctx_world()
	if w == nil do return
	if _csg_bool_preview.target_a != {} && engine.pool_valid(&w.transforms, engine.Handle(_csg_bool_preview.target_a)) {
		if ta := engine.pool_get(&w.transforms, engine.Handle(_csg_bool_preview.target_a)); ta != nil {
			ta.is_active = true
		}
	}
	for th, idx in _csg_bool_preview.tools_b {
		if th == {} || th == _csg_bool_preview.target_a || !engine.pool_valid(&w.transforms, engine.Handle(th)) do continue
		if tb := engine.pool_get(&w.transforms, engine.Handle(th)); tb != nil {
			if _csg_bool_preview.consume_tools {
				tb.is_active = false
			} else if idx < len(_csg_bool_preview.b_was_active) {
				tb.is_active = _csg_bool_preview.b_was_active[idx]
			}
		}
	}
}

csg_bool_preview_begin :: proc(target_h: engine.Transform_Handle, tool_handles: []engine.Transform_Handle, mode: int, consume_tools: bool) -> bool {
	_ensure_mesh_ed_init()
	w := engine.ctx_world()
	if w == nil || target_h == {} || len(tool_handles) == 0 do return false
	if !engine.pool_valid(&w.transforms, engine.Handle(target_h)) do return false

	// Ghoul bone/rig booleans and non-CSG targets execute immediately through csg_op_boolean_multi.
	_, vol_check := engine.transform_get_comp(target_h, cad_csg.CSGVolume)
	adm_ex, _ := hooks.rig_has_armature_mesh(target_h)
	if adm_ex || vol_check == nil || !vol_check.enabled || (vol_check.kind == .Ghoul_Bone) {
		return csg_op_boolean_multi(target_h, tool_handles, mode, consume_tools)
	}

	if _csg_bool_preview.active {
		_ = csg_bool_preview_confirm()
	}

	_, vol_a := engine.transform_get_comp(target_h, cad_csg.CSGVolume)
	if vol_a == nil || !vol_a.enabled do return false

	tools := make([dynamic]engine.Transform_Handle, 0, len(tool_handles), runtime.default_allocator())
	was_act := make([dynamic]bool, 0, len(tool_handles), runtime.default_allocator())
	for th in tool_handles {
		if th == {} || th == target_h || !engine.pool_valid(&w.transforms, engine.Handle(th)) do continue
		tb := engine.pool_get(&w.transforms, engine.Handle(th))
		if tb == nil do continue
		append(&tools, th)
		append(&was_act, tb.is_active)
	}
	if len(tools) == 0 {
		delete(tools)
		delete(was_act)
		return false
	}

	snap_a := _csg_snapshot_take(vol_a)
	has_snap_b0 := false
	snap_b0: CSG_Volume_Snapshot
	if _, vol_b0 := engine.transform_get_comp(tools[0], cad_csg.CSGVolume); vol_b0 != nil && vol_b0.enabled {
		snap_b0 = _csg_snapshot_take(vol_b0)
		has_snap_b0 = true
	}

	any_ok := false
	for th in tools {
		if csg_op_boolean_with_other(target_h, th, mode, commit_undo = false) {
			any_ok = true
		}
	}
	if !any_ok {
		_csg_snapshot_free(&snap_a)
		if has_snap_b0 do _csg_snapshot_free(&snap_b0)
		delete(tools)
		delete(was_act)
		return false
	}

	_csg_bool_preview.active        = true
	_csg_bool_preview.mode          = mode
	_csg_bool_preview.consume_tools = consume_tools
	_csg_bool_preview.target_a      = target_h
	_csg_bool_preview.tools_b       = tools
	_csg_bool_preview.b_was_active  = was_act
	_csg_bool_preview.snap_a        = snap_a
	_csg_bool_preview.has_snap_a    = true
	_csg_bool_preview.snap_b0       = snap_b0
	_csg_bool_preview.has_snap_b0   = has_snap_b0
	_csg_bool_preview.scene_ptr     = rawptr(engine.sm_scene_get_active())

	_csg_bool_preview_apply_visibility()
	engine.inspector_request_select(target_h)
	engine.inspector_set_active_selection(target_h)
	engine.inspector_set_selection_all({target_h})
	return true
}

csg_bool_preview_set_consume :: proc(consume: bool) {
	if !_csg_bool_preview.active do return
	_csg_bool_preview.consume_tools = consume
	_mesh_ed.bool_consume_tools = consume
	_csg_bool_preview_apply_visibility()
}

csg_bool_preview_swap :: proc() -> bool {
	if !_csg_bool_preview.active || !_csg_bool_preview.has_snap_a || !_csg_bool_preview.has_snap_b0 || len(_csg_bool_preview.tools_b) == 0 {
		return false
	}
	w := engine.ctx_world()
	if w == nil do return false
	old_a := _csg_bool_preview.target_a
	old_b0 := _csg_bool_preview.tools_b[0]
	if old_a == {} || old_b0 == {} ||
	   !engine.pool_valid(&w.transforms, engine.Handle(old_a)) ||
	   !engine.pool_valid(&w.transforms, engine.Handle(old_b0)) {
		return false
	}

	_csg_snapshot_restore(_csg_bool_preview.snap_a)
	_csg_snapshot_restore(_csg_bool_preview.snap_b0)
	ta_prev_act := true
	if ta := engine.pool_get(&w.transforms, engine.Handle(old_a)); ta != nil {
		ta_prev_act = ta.is_active
	}
	for th, idx in _csg_bool_preview.tools_b {
		if tb := engine.pool_get(&w.transforms, engine.Handle(th)); tb != nil && idx < len(_csg_bool_preview.b_was_active) {
			tb.is_active = _csg_bool_preview.b_was_active[idx]
		}
	}

	b0_orig_act := _csg_bool_preview.b_was_active[0]
	_csg_bool_preview.target_a = old_b0
	_csg_bool_preview.tools_b[0] = old_a
	tmp_snap := _csg_bool_preview.snap_a
	_csg_bool_preview.snap_a = _csg_bool_preview.snap_b0
	_csg_bool_preview.snap_b0 = tmp_snap
	_csg_bool_preview.b_was_active[0] = ta_prev_act

	any_ok := false
	for th in _csg_bool_preview.tools_b {
		if csg_op_boolean_with_other(_csg_bool_preview.target_a, th, _csg_bool_preview.mode, commit_undo = false) {
			any_ok = true
		}
	}
	if !any_ok {
		_csg_snapshot_restore(_csg_bool_preview.snap_a)
		_csg_snapshot_restore(_csg_bool_preview.snap_b0)
		_csg_bool_preview.target_a = old_a
		_csg_bool_preview.tools_b[0] = old_b0
		tmp_snap = _csg_bool_preview.snap_a
		_csg_bool_preview.snap_a = _csg_bool_preview.snap_b0
		_csg_bool_preview.snap_b0 = tmp_snap
		_csg_bool_preview.b_was_active[0] = b0_orig_act
		for th in _csg_bool_preview.tools_b {
			_ = csg_op_boolean_with_other(_csg_bool_preview.target_a, th, _csg_bool_preview.mode, commit_undo = false)
		}
		_csg_bool_preview_apply_visibility()
		return false
	}

	_csg_bool_preview_apply_visibility()
	engine.inspector_request_select(_csg_bool_preview.target_a)
	engine.inspector_set_active_selection(_csg_bool_preview.target_a)
	engine.inspector_set_selection_all({_csg_bool_preview.target_a})
	return true
}

csg_bool_preview_confirm :: proc() -> bool {
	if !_csg_bool_preview.active do return false
	defer csg_bool_preview_cleanup()

	w := engine.ctx_world()
	if w == nil do return false
	target_h := _csg_bool_preview.target_a

	g_undo := undo.group_begin("CSG Boolean")
	defer undo.group_end(&g_undo)

	if target_h != {} && engine.pool_valid(&w.transforms, engine.Handle(target_h)) {
		if ta := engine.pool_get(&w.transforms, engine.Handle(target_h)); ta != nil {
			ta.is_active = true
			if vol_a_h, vol_a := engine.transform_get_comp(target_h, cad_csg.CSGVolume); vol_a != nil && _csg_bool_preview.has_snap_a && vol_a_h.handle != {} {
				after_snap := _csg_snapshot_take(vol_a)
				defer _csg_snapshot_free(&after_snap)
				_csg_snapshot_restore(_csg_bool_preview.snap_a)
				sess := undo.edit_session_begin({
					undo.edit_target_transform(target_h, &ta.position, typeid_of([3]f32)),
					undo.edit_target_whole(vol_a_h.handle),
				}, "CSG Boolean")
				_csg_snapshot_restore(after_snap)
				undo.edit_session_end(&sess)
				if _, vol_post := engine.transform_get_comp(target_h, cad_csg.CSGVolume); vol_post != nil {
					csg_history_reset(vol_post)
				}
			}
		}
	}

	for th, idx in _csg_bool_preview.tools_b {
		if th == {} || th == target_h || !engine.pool_valid(&w.transforms, engine.Handle(th)) do continue
		if tb := engine.pool_get(&w.transforms, engine.Handle(th)); tb != nil && idx < len(_csg_bool_preview.b_was_active) {
			tb.is_active = _csg_bool_preview.b_was_active[idx]
		}
		if _csg_bool_preview.consume_tools {
			del_cmd, del_ok := undo.record_delete_pre(th)
			engine.transform_destroy(th)
			if del_ok do undo.record_commit(&del_cmd)
		}
	}
	undo.group_commit(&g_undo)

	_mesh_ed.bool_target_b = {}
	_mesh_ed.csg_bool_target_b = {}
	if target_h != {} && engine.pool_valid(&w.transforms, engine.Handle(target_h)) {
		engine.inspector_request_select(target_h)
		engine.inspector_set_active_selection(target_h)
		engine.inspector_set_selection_all({target_h})
	}
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	return true
}

csg_bool_preview_cancel :: proc() -> bool {
	if !_csg_bool_preview.active do return false
	defer csg_bool_preview_cleanup()

	w := engine.ctx_world()
	target_h := _csg_bool_preview.target_a
	first_b := len(_csg_bool_preview.tools_b) > 0 ? _csg_bool_preview.tools_b[0] : engine.Transform_Handle{}

	if _csg_bool_preview.has_snap_a {
		_csg_snapshot_restore(_csg_bool_preview.snap_a)
	}
	if _csg_bool_preview.has_snap_b0 {
		_csg_snapshot_restore(_csg_bool_preview.snap_b0)
	}
	if w != nil {
		if target_h != {} && engine.pool_valid(&w.transforms, engine.Handle(target_h)) {
			if ta := engine.pool_get(&w.transforms, engine.Handle(target_h)); ta != nil {
				ta.is_active = true
			}
			if _, vol_a := engine.transform_get_comp(target_h, cad_csg.CSGVolume); vol_a != nil {
				csg_history_reset(vol_a)
			}
		}
		for th, idx in _csg_bool_preview.tools_b {
			if th == {} || !engine.pool_valid(&w.transforms, engine.Handle(th)) do continue
			if tb := engine.pool_get(&w.transforms, engine.Handle(th)); tb != nil && idx < len(_csg_bool_preview.b_was_active) {
				tb.is_active = _csg_bool_preview.b_was_active[idx]
			}
		}
		if target_h != {} && engine.pool_valid(&w.transforms, engine.Handle(target_h)) {
			if first_b != {} && first_b != target_h && engine.pool_valid(&w.transforms, engine.Handle(first_b)) {
				engine.inspector_request_selection_batch({target_h, first_b})
				engine.inspector_set_active_selection(target_h)
				engine.inspector_set_selection_all({target_h, first_b})
				_mesh_ed.bool_target_b = first_b
			} else {
				engine.inspector_request_select(target_h)
				engine.inspector_set_active_selection(target_h)
				engine.inspector_set_selection_all({target_h})
			}
		}
	}
	return true
}

@(private = "package")
_draw_csg_bool_preview_gizmos :: proc() {
	if !_csg_bool_preview.active do return
	w := engine.ctx_world()
	if w == nil do return

	draw_ab_marker :: proc(w: ^engine.World, h: engine.Transform_Handle, col: [4]f32, prefix: string) {
		if h == {} || !engine.pool_valid(&w.transforms, engine.Handle(h)) do return
		t := engine.pool_get(&w.transforms, engine.Handle(h))
		tw := engine.transform_world(h)
		obj_name := t != nil && len(t.name) > 0 ? t.name : prefix
		lo, hi := [3]f32{-0.5, -0.5, -0.5}, [3]f32{0.5, 0.5, 0.5}
		if _, vol := engine.transform_get_comp(h, cad_csg.CSGVolume); vol != nil {
			if vlo, vhi, ok := cad_csg.csg_volume_local_aabb(vol); ok {
				lo, hi = vlo, vhi
			}
		} else if _, mf := engine.transform_get_comp(h, engine.MeshFilter); mf != nil && mf.mesh != {} {
			if mesh, ok := engine.mesh_load_filter(mf); ok {
				lo, hi = mesh.aabb_min, mesh.aabb_max
			}
		}
		gizmos.in_local_space(h)
		gizmos.with_depth_test(false)
		gizmos.with_color(col)
		gizmos.wire_box((lo + hi) * 0.5, linalg.max(hi - lo, [3]f32{0.05, 0.05, 0.05}))
		top_pt := [3]f32{tw.position.x, tw.position.y + hi.y * max(abs(tw.scale.y), 0.25) + 0.35, tw.position.z}
		_draw_3d_tracked_pill(top_pt, fmt.tprintf("%s: %s", prefix, obj_name), col)
	}

	draw_ab_marker(w, _csg_bool_preview.target_a, {0.22, 0.95, 0.55, 0.95}, "A (Target)")
	if len(_csg_bool_preview.tools_b) > 0 {
		draw_ab_marker(w, _csg_bool_preview.tools_b[0], {1.0, 0.35, 0.90, 0.95}, "B (Tool)")
	}
}

@(private = "package")
_draw_csg_bool_preview_bar :: proc(img_min, img_max: im.Vec2) {
	if !_csg_bool_preview.active do return
	w := engine.ctx_world()
	if w == nil ||
	   rawptr(engine.sm_scene_get_active()) != _csg_bool_preview.scene_ptr ||
	   _csg_bool_preview.target_a == {} ||
	   !engine.pool_valid(&w.transforms, engine.Handle(_csg_bool_preview.target_a)) {
		_csg_bool_preview_restore_tool_visibility()
		csg_bool_preview_cleanup()
		return
	}

	name_a := "Target A"
	if ta := engine.pool_get(&w.transforms, engine.Handle(_csg_bool_preview.target_a)); ta != nil && len(ta.name) > 0 {
		name_a = ta.name
	}
	name_b := "Tool B"
	if len(_csg_bool_preview.tools_b) > 0 && engine.pool_valid(&w.transforms, engine.Handle(_csg_bool_preview.tools_b[0])) {
		if tb := engine.pool_get(&w.transforms, engine.Handle(_csg_bool_preview.tools_b[0])); tb != nil && len(tb.name) > 0 {
			name_b = tb.name
		}
	}

	op_label := "Subtract (A - B)"
	if _csg_bool_preview.mode == 0 {
		op_label = "Union (A + B)"
	} else if _csg_bool_preview.mode == 2 {
		op_label = "Intersect (A & B)"
	}

	avail_w := max(img_max.x - img_min.x, 320.0)
	bar_w := min(avail_w - 16.0, 760.0)
	bar_x := img_min.x + (avail_w - bar_w) * 0.5
	bar_y := img_min.y + 44.0

	im.SetCursorScreenPos({bar_x, bar_y})
	im.PushStyleColorImVec4(.ChildBg, {0.09, 0.11, 0.14, 0.96})
	im.PushStyleColorImVec4(.Border, {0.35, 0.78, 0.98, 0.85})
	im.PushStyleVar(.ChildRounding, 8.0)
	im.PushStyleVar(.ChildBorderSize, 1.5)
	im.PushStyleVarImVec2(.WindowPadding, {10, 7})

	trigger_confirm := false
	trigger_cancel := false
	trigger_swap := false

	if im.BeginChild("##csg_bool_preview_bar", {bar_w, 40.0}, {.Borders}, {.NoScrollbar, .NoScrollWithMouse}) {
		if im.IsWindowHovered(im.HoveredFlags_AllowWhenBlockedByActiveItem | im.HoveredFlags_ChildWindows) {
			_mesh_ed.drawer_hovered = true
		}

		im.AlignTextToFramePadding()
		im.TextColored({0.95, 0.82, 0.32, 1.0}, "%s:", fmt.ctprintf("%s", op_label))
		im.SameLine(0, 5)
		im.TextColored({0.25, 0.95, 0.55, 1.0}, "A:%s", fmt.ctprintf("%s", name_a))
		im.SameLine(0, 4)
		im.TextUnformatted("<-")
		im.SameLine(0, 4)
		im.TextColored({1.0, 0.42, 0.92, 1.0}, "B:%s", fmt.ctprintf("%s", name_b))

		im.SameLine(0, 12)
		im.PushStyleColorImVec4(.Button, {0.16, 0.58, 0.34, 0.98})
		if im.Button("Confirm (Enter)##csg_bp_ok") {
			trigger_confirm = true
		}
		im.PopStyleColor()

		im.SameLine(0, 6)
		can_swap := _csg_bool_preview.has_snap_b0
		if !can_swap do im.BeginDisabled()
		im.PushStyleColorImVec4(.Button, {0.16, 0.48, 0.68, 0.98})
		if im.Button("Swap A <-> B (Tab)##csg_bp_swap") {
			trigger_swap = true
		}
		im.PopStyleColor()
		if !can_swap do im.EndDisabled()
		widgets.tooltip("Preview B operated by A instead (useful when A and B were picked in the opposite order)")

		im.SameLine(0, 8)
		keep_b := !_csg_bool_preview.consume_tools
		if im.Checkbox("Keep B##csg_bp_keep", &keep_b) {
			csg_bool_preview_set_consume(!keep_b)
		}

		im.SameLine(0, 8)
		im.PushStyleColorImVec4(.Button, {0.72, 0.22, 0.20, 0.98})
		if im.Button("Cancel (Esc)##csg_bp_cancel") {
			trigger_cancel = true
		}
		im.PopStyleColor()
	}
	im.EndChild()
	im.PopStyleVar(3)
	im.PopStyleColor(2)

	if !im.GetIO().WantTextInput && im.GetTopMostPopupModal() == nil && !im.IsPopupOpen("##scene_context_menu", {}) {
		if im.IsKeyPressed(.Enter, false) || im.IsKeyPressed(.KeypadEnter, false) {
			trigger_confirm = true
		} else if im.IsKeyPressed(.Escape, false) {
			_csg_bool_preview.consumed_escape_frame = gfx.frame_index
			trigger_cancel = true
		} else if _csg_bool_preview.has_snap_b0 && im.IsKeyPressed(.Tab, false) {
			trigger_swap = true
		}
	}

	if trigger_confirm {
		_ = csg_bool_preview_confirm()
	} else if trigger_cancel {
		_ = csg_bool_preview_cancel()
	} else if trigger_swap {
		_ = csg_bool_preview_swap()
	}
}

@(private = "file")
_CAD_Context_Targets :: struct {
	target_h:                   engine.Transform_Handle,
	target_is_csg:              bool,
	tools:                      [dynamic]engine.Transform_Handle,
	all_tools_have_csg_brushes: bool,
	name_a:                     string,
	name_b:                     string,
	extra_sfx:                  string,
	single_h:                   engine.Transform_Handle,
	single_vol:                 ^cad_csg.CSGVolume,
}

@(private = "file")
_resolve_cad_context_targets :: proc(clicked_target: engine.Transform_Handle, alloc := context.temp_allocator) -> _CAD_Context_Targets {
	res: _CAD_Context_Targets
	w := engine.ctx_world()
	if w == nil do return res

	all_sel := engine.inspector_selection_all()
	sel_candidates := make([dynamic]engine.Transform_Handle, 0, len(all_sel) + 2, alloc)
	for sh in all_sel {
		if sh == {} || !engine.pool_valid(&w.transforms, engine.Handle(sh)) do continue
		_, csg_p := engine.transform_get_comp(sh, cad_csg.CSGVolume)
		_, mf_p  := engine.transform_get_comp(sh, engine.MeshFilter)
		adm_ex, _ := hooks.rig_has_armature_mesh(sh)
		if csg_p != nil || mf_p != nil || adm_ex {
			append(&sel_candidates, sh)
		}
	}
	if len(sel_candidates) == 1 && _mesh_ed.bool_target_b != {} &&
	   _mesh_ed.bool_target_b != sel_candidates[0] &&
	   engine.pool_valid(&w.transforms, engine.Handle(_mesh_ed.bool_target_b)) {
		append(&sel_candidates, _mesh_ed.bool_target_b)
	}

	if len(sel_candidates) >= 2 {
		for sv in sel_candidates {
			if _, csg_v := engine.transform_get_comp(sv, cad_csg.CSGVolume); csg_v != nil && csg_v.enabled {
				res.target_h = sv
				res.target_is_csg = true
				break
			}
		}
		if res.target_h == {} do res.target_h = sel_candidates[0]

		res.tools = make([dynamic]engine.Transform_Handle, 0, len(sel_candidates) - 1, alloc)
		res.all_tools_have_csg_brushes = res.target_is_csg
		for sv in sel_candidates {
			if sv == res.target_h do continue
			append(&res.tools, sv)
			if _, tv := engine.transform_get_comp(sv, cad_csg.CSGVolume); tv == nil || !tv.enabled || len(tv.brushes) == 0 {
				res.all_tools_have_csg_brushes = false
			}
		}

		res.name_a = "Target A"
		if t_a := engine.pool_get(&w.transforms, engine.Handle(res.target_h)); t_a != nil && len(t_a.name) > 0 {
			res.name_a = t_a.name
		}
		res.name_b = "Tool B"
		if len(res.tools) > 0 {
			if t_b := engine.pool_get(&w.transforms, engine.Handle(res.tools[0])); t_b != nil && len(t_b.name) > 0 {
				res.name_b = t_b.name
			}
		}
		res.extra_sfx = len(res.tools) > 1 ? fmt.tprintf(" +%d", len(res.tools) - 1) : ""
		return res
	}

	single_h := clicked_target
	if single_h == {} && len(sel_candidates) == 1 do single_h = sel_candidates[0]
	if single_h != {} && engine.pool_valid(&w.transforms, engine.Handle(single_h)) {
		if _, vol := engine.transform_get_comp(single_h, cad_csg.CSGVolume); vol != nil && vol.enabled {
			res.single_h = single_h
			res.single_vol = vol
		}
	}
	return res
}

@(private = "file")
_CAD_Ctx_Action :: enum {
	Join_Brushes_Consume,
	Bool_Union_Consume,
	Bool_Subtract_Consume,
	Bool_Intersect_Consume,
	Copy_Brushes_Keep,
	Bool_Union_Keep,
	Bool_Subtract_Keep,
	Bool_Intersect_Keep,
	Swap_A_B,
	Center_Pivot,
	Drop_To_Ground,
	Move_Subtracts_End,
	Split_Brushes,
	Smart_Clean_Hulls,
	Bake_To_Static_Mesh,
}

@(private = "file")
_exec_cad_ctx_action :: proc(act: _CAD_Ctx_Action, ctx: ^_CAD_Context_Targets) {
	switch act {
	case .Join_Brushes_Consume:
		_ensure_init()
		_ensure_mesh_ed_init()
		if csg_merge_volumes_non_destructive(ctx.target_h, ctx.tools[:], false, true) {
			_mesh_ed.bool_target_b = {}
			_mesh_ed.csg_bool_target_b = {}
		}
	case .Bool_Union_Consume:
		if ctx.target_is_csg do csg_bool_preview_begin(ctx.target_h, ctx.tools[:], 0, true)
		else                 do mesh_op_boolean_multi(ctx.target_h, ctx.tools[:], 0, true)
	case .Bool_Subtract_Consume:
		if ctx.target_is_csg do csg_bool_preview_begin(ctx.target_h, ctx.tools[:], 1, true)
		else                 do mesh_op_boolean_multi(ctx.target_h, ctx.tools[:], 1, true)
	case .Bool_Intersect_Consume:
		if ctx.target_is_csg do csg_bool_preview_begin(ctx.target_h, ctx.tools[:], 2, true)
		else                 do mesh_op_boolean_multi(ctx.target_h, ctx.tools[:], 2, true)
	case .Copy_Brushes_Keep:
		_ensure_init()
		_ensure_mesh_ed_init()
		_ = csg_merge_volumes_non_destructive(ctx.target_h, ctx.tools[:], false, false)
	case .Bool_Union_Keep:
		if ctx.target_is_csg do csg_bool_preview_begin(ctx.target_h, ctx.tools[:], 0, false)
		else                 do mesh_op_boolean_multi(ctx.target_h, ctx.tools[:], 0, false)
	case .Bool_Subtract_Keep:
		if ctx.target_is_csg do csg_bool_preview_begin(ctx.target_h, ctx.tools[:], 1, false)
		else                 do mesh_op_boolean_multi(ctx.target_h, ctx.tools[:], 1, false)
	case .Bool_Intersect_Keep:
		if ctx.target_is_csg do csg_bool_preview_begin(ctx.target_h, ctx.tools[:], 2, false)
		else                 do mesh_op_boolean_multi(ctx.target_h, ctx.tools[:], 2, false)
	case .Swap_A_B:
		if len(ctx.tools) > 0 {
			_ensure_mesh_ed_init()
			engine.inspector_request_select(ctx.tools[0])
			_mesh_ed.bool_target_b = ctx.target_h
		}
	case .Center_Pivot:
		_ensure_init()
		_ensure_mesh_ed_init()
		if ctx.single_vol != nil {
			owner_cp := engine.Transform_Handle(ctx.single_vol.owner)
			w_cp := engine.ctx_world()
			tr_cp := w_cp != nil ? engine.pool_get(&w_cp.transforms, engine.Handle(owner_cp)) : nil
			vh_cp, _ := engine.transform_get_comp(owner_cp, cad_csg.CSGVolume)
			if tr_cp != nil && vh_cp.handle != {} {
				sess_cp := undo.edit_session_begin({
					undo.edit_target_transform(owner_cp, &tr_cp.position, typeid_of([3]f32)),
					undo.edit_target_whole(vh_cp.handle),
				}, "Center CSG Pivot")
				if csg_volume_recenter_pivot(ctx.single_vol) {
					undo.edit_session_end(&sess_cp)
					csg_history_reset(ctx.single_vol)
				} else {
					undo.edit_session_end(&sess_cp)
				}
			} else {
				_ = csg_volume_recenter_pivot(ctx.single_vol)
			}
		}
	case .Drop_To_Ground:
		_ensure_init()
		_ensure_mesh_ed_init()
		_ = csg_volume_drop_to_ground(ctx.single_vol, 0.0)
	case .Move_Subtracts_End:
		_ensure_init()
		_ensure_mesh_ed_init()
		if ctx.single_vol != nil {
			owner_ms := engine.Transform_Handle(ctx.single_vol.owner)
			vh_ms, _ := engine.transform_get_comp(owner_ms, cad_csg.CSGVolume)
			if vh_ms.handle != {} {
				sess_ms := undo.edit_session_begin({undo.edit_target_whole(vh_ms.handle)}, "Move Subtracts To End")
				if csg_volume_move_subtracts_to_end(ctx.single_vol) > 0 {
					undo.edit_session_end(&sess_ms)
					csg_history_reset(ctx.single_vol)
				} else {
					undo.edit_session_end(&sess_ms)
				}
			} else {
				_ = csg_volume_move_subtracts_to_end(ctx.single_vol)
			}
		}
	case .Split_Brushes:
		_ensure_init()
		_ensure_mesh_ed_init()
		_ = csg_split_all_brushes_to_volumes(ctx.single_vol, false)
		_ed.selected_brush_idx = 0
		deactivate_cad_tool()
	case .Smart_Clean_Hulls:
		_ensure_init()
		_ensure_mesh_ed_init()
		csg_history_ensure_baseline(ctx.single_vol)
		_ = cad_csg.csg_volume_smart_clean_and_simplify(ctx.single_vol)
		csg_history_commit(ctx.single_vol)
	case .Bake_To_Static_Mesh:
		_ = cad_csg.csg_volume_bake_to_static_mesh(ctx.single_vol)
	}
}

draw_scene_context_menu_cad_items_filtered :: proc(
	clicked_target: engine.Transform_Handle,
	terms: []string,
	match_count: ^int,
	trigger_first: bool,
) -> bool {
	if len(terms) == 0 do return false
	ctx := _resolve_cad_context_targets(clicked_target)

	_CAD_Item_Def :: struct {
		label: string,
		act:   _CAD_Ctx_Action,
	}
	items := make([dynamic]_CAD_Item_Def, 0, 12, context.temp_allocator)
	if ctx.target_h != {} {
		if ctx.all_tools_have_csg_brushes {
			append(&items, _CAD_Item_Def{"Join Brushes into CSG A (Keep Editable Stack)", .Join_Brushes_Consume})
		}
		append(&items,
			_CAD_Item_Def{"Boolean Union (A + B) — Join & Delete B", .Bool_Union_Consume},
			_CAD_Item_Def{"Boolean Subtract (A - B) — Carve & Delete B", .Bool_Subtract_Consume},
			_CAD_Item_Def{"Boolean Intersect (A & B) — Overlap & Delete B", .Bool_Intersect_Consume},
		)
		if ctx.all_tools_have_csg_brushes {
			append(&items, _CAD_Item_Def{"Copy Brushes into CSG A (Keep B)", .Copy_Brushes_Keep})
		}
		append(&items,
			_CAD_Item_Def{"Union (A + B) — Keep B", .Bool_Union_Keep},
			_CAD_Item_Def{"Subtract (A - B) — Keep B", .Bool_Subtract_Keep},
			_CAD_Item_Def{"Intersect (A & B) — Keep B", .Bool_Intersect_Keep},
		)
		if len(ctx.tools) > 0 {
			append(&items, _CAD_Item_Def{"Swap Target A <-> Tool B", .Swap_A_B})
		}
	} else if ctx.single_vol != nil {
		append(&items,
			_CAD_Item_Def{"CSG Volume Quick Actions > Center Pivot to Geometry", .Center_Pivot},
			_CAD_Item_Def{"CSG Volume Quick Actions > Drop Bottom to Ground (Y = 0)", .Drop_To_Ground},
		)
		if len(ctx.single_vol.brushes) > 1 {
			append(&items,
				_CAD_Item_Def{"CSG Volume Quick Actions > Move '-' Subtract Cuts to End of Stack", .Move_Subtracts_End},
				_CAD_Item_Def{fmt.tprintf("CSG Volume Quick Actions > Split %d Brushes -> Separate CSG Volumes", len(ctx.single_vol.brushes)), .Split_Brushes},
			)
		}
		append(&items,
			_CAD_Item_Def{"CSG Volume Quick Actions > Smart Clean & Simplify Coplanar Hulls", .Smart_Clean_Hulls},
			_CAD_Item_Def{"CSG Volume Quick Actions > Bake CSG -> Static Mesh Object", .Bake_To_Static_Mesh},
		)
	}

	for item in items {
		if !widgets.search_match(item.label, terms) do continue
		if trigger_first && match_count^ == 0 {
			_exec_cad_ctx_action(item.act, &ctx)
			return true
		}
		match_count^ += 1
		if im.MenuItem(fmt.ctprintf("%s###cad_flt_%d", item.label, int(item.act))) {
			_exec_cad_ctx_action(item.act, &ctx)
		}
	}
	return false
}

// Renders context-sensitive CSG & Mesh Boolean actions at the top of Scene3D's
// right-click popup (`##scene_context_menu`) whenever 2+ CSG/Mesh objects are
// selected (even if the user right-clicks empty space beside them), plus quick
// single-CSG actions when 1 CSG volume is right-clicked or selected.
draw_scene_context_menu_cad_items :: proc(clicked_target: engine.Transform_Handle) {
	ctx := _resolve_cad_context_targets(clicked_target)

	// Case 1: 2+ CSG/Mesh entities selected -> Direct Right-Click Booleans & Non-Destructive Join!
	if ctx.target_h != {} {
		im.TextColored({0.35, 0.95, 0.65, 1.0}, "%s", fmt.ctprintf("CSG / Mesh Booleans: %s  <-  %s%s", ctx.name_a, ctx.name_b, ctx.extra_sfx))

		if ctx.all_tools_have_csg_brushes {
			if im.MenuItem("Join Brushes into CSG A (Keep Editable Stack)") {
				_exec_cad_ctx_action(.Join_Brushes_Consume, &ctx)
			}
		}

		if im.MenuItem("Boolean Union (A + B) — Join & Delete B") {
			_exec_cad_ctx_action(.Bool_Union_Consume, &ctx)
		}
		if im.MenuItem("Boolean Subtract (A - B) — Carve & Delete B") {
			_exec_cad_ctx_action(.Bool_Subtract_Consume, &ctx)
		}
		if im.MenuItem("Boolean Intersect (A & B) — Overlap & Delete B") {
			_exec_cad_ctx_action(.Bool_Intersect_Consume, &ctx)
		}

		if im.BeginMenu("Boolean & Keep Tool B Untouched") {
			if ctx.all_tools_have_csg_brushes {
				if im.MenuItem("Copy Brushes into CSG A (Keep B)") {
					_exec_cad_ctx_action(.Copy_Brushes_Keep, &ctx)
				}
			}
			if im.MenuItem("Union (A + B) — Keep B") {
				_exec_cad_ctx_action(.Bool_Union_Keep, &ctx)
			}
			if im.MenuItem("Subtract (A - B) — Keep B") {
				_exec_cad_ctx_action(.Bool_Subtract_Keep, &ctx)
			}
			if im.MenuItem("Intersect (A & B) — Keep B") {
				_exec_cad_ctx_action(.Bool_Intersect_Keep, &ctx)
			}
			im.EndMenu()
		}

		if len(ctx.tools) > 0 {
			if im.MenuItem("Swap Target A <-> Tool B") {
				_exec_cad_ctx_action(.Swap_A_B, &ctx)
			}
		}
		im.Separator()
		return
	}

	// Case 2: Single CSGVolume right-clicked or selected -> Quick CSG Volume Actions submenu!
	if ctx.single_vol != nil {
		if im.BeginMenu("CSG Volume Quick Actions") {
			if im.MenuItem("Center Pivot to Geometry") {
				_exec_cad_ctx_action(.Center_Pivot, &ctx)
			}
			if im.MenuItem("Drop Bottom to Ground (Y = 0)") {
				_exec_cad_ctx_action(.Drop_To_Ground, &ctx)
			}
			if len(ctx.single_vol.brushes) > 1 {
				if im.MenuItem("Move '-' Subtract Cuts to End of Stack") {
					_exec_cad_ctx_action(.Move_Subtracts_End, &ctx)
				}
				if im.MenuItem(fmt.ctprintf("Split %d Brushes -> Separate CSG Volumes", len(ctx.single_vol.brushes))) {
					_exec_cad_ctx_action(.Split_Brushes, &ctx)
				}
			}
			if im.MenuItem("Smart Clean & Simplify Coplanar Hulls") {
				_exec_cad_ctx_action(.Smart_Clean_Hulls, &ctx)
			}
			im.Separator()
			if im.MenuItem("Bake CSG -> Static Mesh Object") {
				_exec_cad_ctx_action(.Bake_To_Static_Mesh, &ctx)
			}
			im.EndMenu()
		}
		im.Separator()
	}
}
