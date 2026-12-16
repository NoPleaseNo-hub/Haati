package cad_csg

// Raycasting, Play-Mode Geo-Mod Blaster, Automatic Deserialization Rebuild,
// and CSG Brush Construction Utilities.

import "core:math/linalg"
import "core:strings"
import engine "haati:engine"
import input "haati:engine/input"

// Computes (and caches in O(1)) the combined local-space AABB of all chunks in `vol`.
csg_volume_local_aabb :: proc(vol: ^CSGVolume) -> (lo, hi: [3]f32, ok: bool) {
	if vol == nil do return {}, {}, false
	if (.Compiled not_in vol.runtime_flags) {
		csg_volume_rebuild(vol)
	}
	if (.Has_Cached_Local_AABB in vol.runtime_flags) {
		return vol.cached_local_aabb_min, vol.cached_local_aabb_max, true
	}
	first := true
	for _, ch in vol.chunks {
		if ch == nil do continue
		has_verts := len(ch.verts) > 0
		has_hulls := len(ch.destructible_hulls) > 0 || len(ch.indestructible_hulls) > 0
		if !has_verts && !has_hulls do continue
		c_lo := ch.aabb_min
		c_hi := ch.aabb_max
		if !has_verts && c_lo.x > c_hi.x {
			c_lo = { 1e30,  1e30,  1e30}
			c_hi = {-1e30, -1e30, -1e30}
			for &h in ch.destructible_hulls {
				c_lo = linalg.min(c_lo, h.aabb_min)
				c_hi = linalg.max(c_hi, h.aabb_max)
			}
			for &h in ch.indestructible_hulls {
				c_lo = linalg.min(c_lo, h.aabb_min)
				c_hi = linalg.max(c_hi, h.aabb_max)
			}
		}
		if c_lo.x > c_hi.x do continue
		if first {
			lo = c_lo
			hi = c_hi
			first = false
		} else {
			lo.x = min(lo.x, c_lo.x)
			lo.y = min(lo.y, c_lo.y)
			lo.z = min(lo.z, c_lo.z)
			hi.x = max(hi.x, c_hi.x)
			hi.y = max(hi.y, c_hi.y)
			hi.z = max(hi.z, c_hi.z)
		}
	}
	if !first {
		vol.cached_local_aabb_min = lo
		vol.cached_local_aabb_max = hi
		vol.runtime_flags += {.Has_Cached_Local_AABB}
	}
	return lo, hi, !first
}

_ray_hit_convex_planes :: proc(ray: engine.Ray, hull: ^CSG_Convex) -> (t_hit: f32, normal: [3]f32, hit: bool) {
	if hull == nil || len(hull.planes) < 4 do return
	if _, aabb_hit := engine.ray_hit_aabb(ray, hull.aabb_min, hull.aabb_max); !aabb_hit {
		return
	}
	t_enter: f32 = 0.001
	t_exit: f32 = 1e9
	enter_n: [3]f32
	for p in hull.planes {
		denom := linalg.dot(p.normal, ray.direction)
		signed_o := linalg.dot(p.normal, ray.origin) - p.dist
		if abs(denom) < 1e-6 {
			if signed_o > 1e-4 do return
			continue
		}
		t := -signed_o / denom
		if denom < 0.0 {
			if t > t_enter {
				t_enter = t
				enter_n = p.normal
			}
		} else {
			if t < t_exit do t_exit = t
		}
		if t_enter > t_exit do return
	}
	if t_enter <= t_exit && t_enter > 0.001 && linalg.length2(enter_n) > 0.25 {
		return t_enter, linalg.normalize0(enter_n), true
	}
	return
}

// Exact raycast against all compiled `CSGVolume` spatial chunks in the active world.
// Uses O(1) rotated world-AABB ray rejection BEFORE matrix inversion so 1,000+ sliced pieces cost microseconds.
csg_raycast_world :: proc(ray: engine.Ray) -> (hit_pos: [3]f32, hit_normal: [3]f32, hit_t: f32, hit_vol: ^CSGVolume, hit_brush_idx: int, ok: bool) {
	w := engine.ctx_world()
	if w == nil do return {}, {0, 1, 0}, 0, nil, -1, false

	best_t := max(f32)
	hit_brush_idx = -1

	it := engine.pool_iterator(csg_volumes(w))
	for vol, _ in engine.pool_next(&it) {
		if !vol.enabled || !engine.transform_active_in_hierarchy(vol.owner) do continue
		if (.Compiled not_in vol.runtime_flags) || len(vol.brush_aabbs) != len(vol.brushes) {
			csg_volume_rebuild(vol)
		}
		if len(vol.chunks) == 0 do continue

		tw := engine.transform_world(vol.owner)
		if vlo, vhi, vok := csg_volume_local_aabb(vol); vok {
			lc := (vlo + vhi) * 0.5 * tw.scale
			he := (vhi - vlo) * 0.5
			le := [3]f32{abs(he.x * tw.scale.x), abs(he.y * tw.scale.y), abs(he.z * tw.scale.z)}
			rm := linalg.matrix3_from_quaternion_f32(engine.quat_to_native(tw.rotation))
			wc := tw.position + rm * lc
			we := [3]f32{
				abs(rm[0, 0])*le.x + abs(rm[0, 1])*le.y + abs(rm[0, 2])*le.z + 0.02,
				abs(rm[1, 0])*le.x + abs(rm[1, 1])*le.y + abs(rm[1, 2])*le.z + 0.02,
				abs(rm[2, 0])*le.x + abs(rm[2, 1])*le.y + abs(rm[2, 2])*le.z + 0.02,
			}
			t_box, box_ok := engine.ray_hit_aabb(ray, wc - we, wc + we)
			if !box_ok || t_box > best_t do continue
		}

		model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
		if abs(linalg.determinant(model)) < 1e-8 do continue
		inv_m := linalg.inverse(model)
		inv_t := linalg.transpose(inv_m)
		lo4 := inv_m * [4]f32{ray.origin.x, ray.origin.y, ray.origin.z, 1.0}
		ld4 := inv_m * [4]f32{ray.direction.x, ray.direction.y, ray.direction.z, 0.0}
		local_ray := engine.Ray{origin = lo4.xyz, direction = ld4.xyz}

		for _, ch in vol.chunks {
			if _, aabb_hit := engine.ray_hit_aabb(local_ray, ch.aabb_min, ch.aabb_max); !aabb_hit {
				continue
			}

			if len(ch.indices) < 3 {
				// Hidden-outer-shell .fmesh volumes skip outer triangulation; intersect convex hull planes directly.
				record_hull_hit :: proc(
					h: ^CSG_Convex,
					local_ray: engine.Ray,
					model: matrix[4, 4]f32,
					inv_t: matrix[4, 4]f32,
					vol: ^CSGVolume,
					best_t: ^f32,
					hit_pos: ^[3]f32,
					hit_normal: ^[3]f32,
					hit_t: ^f32,
					hit_vol: ^^CSGVolume,
					hit_brush_idx: ^int,
					ok: ^bool,
				) {
					tt, ln, th := _ray_hit_convex_planes(local_ray, h)
					if !th || tt >= best_t^ do return
					best_t^ = tt
					local_hit := local_ray.origin + local_ray.direction * tt
					wh4 := model * [4]f32{local_hit.x, local_hit.y, local_hit.z, 1.0}
					hit_pos^ = wh4.xyz
					wn4 := inv_t * [4]f32{ln.x, ln.y, ln.z, 0.0}
					hit_normal^ = linalg.normalize0(wn4.xyz)
					hit_t^ = tt
					hit_vol^ = vol
					hit_brush_idx^ = -1
					ok^ = true
				}
				for &h in ch.destructible_hulls {
					record_hull_hit(&h, local_ray, model, inv_t, vol, &best_t, &hit_pos, &hit_normal, &hit_t, &hit_vol, &hit_brush_idx, &ok)
				}
				for &h in ch.indestructible_hulls {
					record_hull_hit(&h, local_ray, model, inv_t, vol, &best_t, &hit_pos, &hit_normal, &hit_t, &hit_vol, &hit_brush_idx, &ok)
				}
				continue
			}

			tri_count := len(ch.indices) / 3
			for ti in 0 ..< tri_count {
				i0 := ch.indices[ti * 3 + 0]
				i1 := ch.indices[ti * 3 + 1]
				i2 := ch.indices[ti * 3 + 2]
				v0 := ch.verts[i0].position
				v1 := ch.verts[i1].position
				v2 := ch.verts[i2].position
				ln := linalg.normalize0(linalg.cross(v1 - v0, v2 - v0))
				if linalg.length2(ln) < 0.25 {
					ln = ch.verts[i0].normal
				}
				// Skip back-facing triangles so clicking an exterior face never picks an interior/opposite face
				if linalg.dot(ln, local_ray.direction) > 0.15 do continue

				if tt, th := engine.ray_hit_triangle(local_ray, v0, v1, v2); th && tt > 0.001 && tt < best_t {
					best_t = tt
					local_hit := local_ray.origin + local_ray.direction * tt
					wh4 := model * [4]f32{local_hit.x, local_hit.y, local_hit.z, 1.0}
					hit_pos = wh4.xyz
					wn4 := inv_t * [4]f32{ln.x, ln.y, ln.z, 0.0}
					hit_normal = linalg.normalize0(wn4.xyz)
					hit_t = tt
					hit_vol = vol
					ok = true

					// Identify which authored brush in `brush_aabbs` owns this surface face
					hit_brush_idx = -1
					best_face_err := f32(1e9)
					max_b := min(len(vol.brush_aabbs), len(vol.brushes))
					for b_idx := max_b - 1; b_idx >= 0; b_idx -= 1 {
						b_aabb := vol.brush_aabbs[b_idx]
						if local_hit.x < b_aabb[0].x - 0.12 || local_hit.x > b_aabb[1].x + 0.12 ||
						   local_hit.y < b_aabb[0].y - 0.12 || local_hit.y > b_aabb[1].y + 0.12 ||
						   local_hit.z < b_aabb[0].z - 0.12 || local_hit.z > b_aabb[1].z + 0.12 {
							continue
						}
						// Prefer the additive brush whose boundary plane in direction `ln` is closest to `local_hit`
						face_err: f32 = 0.25
						if abs(ln.x) > 0.6 {
							target_x := b_aabb[1].x if ln.x > 0 else b_aabb[0].x
							face_err = abs(local_hit.x - target_x)
						} else if abs(ln.y) > 0.6 {
							target_y := b_aabb[1].y if ln.y > 0 else b_aabb[0].y
							face_err = abs(local_hit.y - target_y)
						} else if abs(ln.z) > 0.6 {
							target_z := b_aabb[1].z if ln.z > 0 else b_aabb[0].z
							face_err = abs(local_hit.z - target_z)
						}
						if vol.brushes[b_idx].op != .Add {
							face_err += 0.5 // Prefer additive brushes for Push/Pull unless only a subtractive brush matches
						}
						if face_err < best_face_err {
							best_face_err = face_err
							hit_brush_idx = b_idx
						}
					}
				}
			}
		}
	}
	return
}

// Opt-in dev hotkey flag (default FALSE so real games never trigger craters on G / Middle-Click).
csg_debug_blast_hotkey_enabled: bool = false

// Runtime Update Hook:
// 1. Automatically compiles any uncompiled `CSGVolume` loaded from a `.scene` file.
// 2. Optionally allows pressing `G` (or Middle-Click) in Play mode ONLY when `csg_debug_blast_hotkey_enabled` is enabled.
@(update={order=100})
csg_runtime_update :: proc(dt: f32) {
	_ = dt
	w := engine.ctx_world()
	if w == nil do return

	// Swap CSG destruction events once per frame (so multi-substep fixed_updates never drop events before @(update) readers).
	csg_destruction_events_swap()

	it := engine.pool_iterator(csg_volumes(w))
	for vol, _ in engine.pool_next(&it) {
		if !vol.enabled || (.Compiled in vol.runtime_flags) do continue
		if !engine.transform_active_in_hierarchy(vol.owner) do continue
		csg_volume_rebuild(vol)
	}

	if csg_debug_blast_hotkey_enabled && (input.key_pressed(.G) || input.mouse_pressed(.Middle)) {
		if cam := engine.camera_active(); cam != nil {
			vp := engine.canvas_game_viewport()
			mp := input.mouse_position()
			ray := engine.camera_screen_ray(cam, mp, vp)
			if hp, hn, _, _, _, hit := csg_raycast_world(ray); hit {
				destruct_mesh_stamp_impact({}, hp, hn, 14.0, 1.65, 160)
			}
		}
	}
}

// Helper to append a primitive brush to a `CSGVolume`
csg_volume_add_brush :: proc(
	vol:          ^CSGVolume,
	name:         string,
	op:           Brush_Op,
	primitive:    Brush_Primitive,
	center:       [3]f32,
	size:         [3]f32,
	yaw_deg:      f32 = 0,
	color:        [4]u8 = {210, 216, 224, 255},
	destructible: bool = true,
	anchored:     bool = false,
	uv_scale:     f32 = 0.5,
) -> int {
	if vol == nil do return -1
	if vol.next_brush_id == 0 do vol.next_brush_id = 1
	id := vol.next_brush_id
	vol.next_brush_id += 1

	b := CSG_Brush{
		id           = id,
		name         = strings.clone(name),
		op           = op,
		primitive    = primitive,
		center       = center,
		size         = size,
		yaw_deg      = yaw_deg,
		uv_scale     = uv_scale,
		color        = color,
		destructible = destructible,
		anchored     = anchored,
	}
	append(&vol.brushes, b)
	return len(vol.brushes) - 1
}

// Helper to append a 2D Polyline / Catmull-Rom Spline extrusion brush (`Brush_Primitive.Profile_2D`) to a `CSGVolume`
csg_volume_add_profile_brush :: proc(
	vol:            ^CSGVolume,
	name:           string,
	op:             Brush_Op,
	plane_origin:   [3]f32,
	plane_u:        [3]f32,
	plane_v:        [3]f32,
	plane_normal:   [3]f32,
	points:         []CSG_Profile_Point,
	extrude_height: f32,
	color:          [4]u8 = {210, 216, 224, 255},
	destructible:   bool = true,
	anchored:       bool = false,
	uv_scale:       f32 = 0.5,
) -> int {
	if vol == nil || len(points) < 3 do return -1
	if vol.next_brush_id == 0 do vol.next_brush_id = 1
	id := vol.next_brush_id
	vol.next_brush_id += 1

	pts_copy := make([dynamic]CSG_Profile_Point, len(points))
	copy(pts_copy[:], points)

	// Compute approximate size AABB for inspector display
	min_uv := points[0].uv
	max_uv := points[0].uv
	for p in points[1:] {
		min_uv.x = min(min_uv.x, p.uv.x)
		min_uv.y = min(min_uv.y, p.uv.y)
		max_uv.x = max(max_uv.x, p.uv.x)
		max_uv.y = max(max_uv.y, p.uv.y)
	}
	span_u := max(max_uv.x - min_uv.x, 0.2)
	span_v := max(max_uv.y - min_uv.y, 0.2)

	b := CSG_Brush{
		id             = id,
		name           = strings.clone(name),
		op             = op,
		primitive      = .Profile_2D,
		center         = plane_origin,
		size           = {span_u, abs(extrude_height), span_v},
		uv_scale       = uv_scale,
		color          = color,
		destructible   = destructible,
		anchored       = anchored,
		profile_points = pts_copy,
		plane_normal   = plane_normal,
		plane_u        = plane_u,
		plane_v        = plane_v,
		extrude_height = extrude_height,
	}
	append(&vol.brushes, b)
	return len(vol.brushes) - 1
}
