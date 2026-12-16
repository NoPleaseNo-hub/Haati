package physics_sdf

// Macklin Physics — Hybrid Wrappable, Restraining, Cuttable Rope & Chain Solver
//
// Architecture:
// - Decoupled from `w.particles` so scenes with ropes keep rigid bodies 100% on the fast
//   warm-started SIMD SI solver (`sdf_step_world_si`).
// - 8 substeps per tick over pre-filtered AABB obstacles (zero per-step heap allocations).
// - Continuous node + segment-vs-SDF/convex collision prevents sharp box/CSG corner clipping
//   and models capstan wrap friction around obstacles.
// - Wrap-subtracted taut-span two-body restraint traces `[start, wrap_anchors..., end]`,
//   measures true geometric path length around obstacles, and applies analytical position +
//   velocity projection to attached rigid bodies — eliminating rubber-band stretching under load.
// - Supports runtime cutting (segment / point / plane), overload tension breaking, and sleep.

import "core:math"
import "core:math/linalg"

@(private = "file") CABLE_SUBSTEPS :: 8

@(private = "file")
_vec3_finite :: #force_inline proc(v: [3]f32) -> bool {
	return !math.is_nan(v.x) && !math.is_inf(v.x) &&
	       !math.is_nan(v.y) && !math.is_inf(v.y) &&
	       !math.is_nan(v.z) && !math.is_inf(v.z)
}

@(private = "file")
_destroy_cable_storage :: proc(cb: ^SDF_Cable) {
	if cb == nil do return
	for &st in cb.strands {
		delete(st.nodes)
	}
	delete(cb.strands)
	cb.strands = nil
}

@(private = "file")
_body_anchor_world :: #force_inline proc(w: ^SDF_World, body_id: u32, local_pt: [3]f32) -> ([3]f32, ^SDF_Body) {
	if body_id != SDF_INVALID_BODY && int(body_id) < len(w.bodies) {
		b := &w.bodies[body_id]
		if b.active {
			return b.pos + sdf_quat_rotate(b.rot, local_pt), b
		}
	}
	return local_pt, nil
}

@(private = "file")
_recompute_strand_bounds :: proc(st: ^SDF_Cable_Strand, r: f32) -> (bmin, bmax: [3]f32) {
	bmin = { 1e30,  1e30,  1e30}
	bmax = {-1e30, -1e30, -1e30}
	for &nd in st.nodes {
		bmin = linalg.min(bmin, nd.pos - [3]f32{r, r, r})
		bmax = linalg.max(bmax, nd.pos + [3]f32{r, r, r})
	}
	return
}

@(private = "file")
_update_cable_aabb :: proc(cb: ^SDF_Cable) {
	bmin := [3]f32{ 1e30,  1e30,  1e30}
	bmax := [3]f32{-1e30, -1e30, -1e30}
	has_pts := false
	for &st in cb.strands {
		if len(st.nodes) == 0 do continue
		has_pts = true
		smin, smax := _recompute_strand_bounds(&st, cb.radius)
		bmin = linalg.min(bmin, smin)
		bmax = linalg.max(bmax, smax)
	}
	if !has_pts {
		cb.aabb_min = {}
		cb.aabb_max = {}
	} else {
		cb.aabb_min = bmin
		cb.aabb_max = bmax
	}
}

sdf_cable_is_valid :: #force_inline proc(w: ^SDF_World, cable_id: u32) -> bool {
	return w != nil && cable_id != SDF_INVALID_BODY && int(cable_id) < len(w.cables) && w.cables[cable_id].active
}

sdf_cable_wake :: proc(w: ^SDF_World, cable_id: u32) {
	if !sdf_cable_is_valid(w, cable_id) do return
	cb := &w.cables[cable_id]
	cb.sleeping = false
	cb.sleep_timer = 0
}

sdf_cables_wake_in_aabb :: proc(w: ^SDF_World, bmin, bmax: [3]f32) {
	if w == nil do return
	for &cb in w.cables {
		if !cb.active || !cb.sleeping do continue
		if cb.aabb_max.x >= bmin.x && cb.aabb_min.x <= bmax.x &&
		   cb.aabb_max.y >= bmin.y && cb.aabb_min.y <= bmax.y &&
		   cb.aabb_max.z >= bmin.z && cb.aabb_min.z <= bmax.z {
			cb.sleeping = false
			cb.sleep_timer = 0
		}
	}
}

sdf_add_cable :: proc(
	w:                     ^SDF_World,
	start_pos:             [3]f32,
	end_pos:               [3]f32,
	segments:              int = 20,
	total_length:          f32 = 0.0,
	radius:                f32 = 0.035,
	mass_per_meter:        f32 = 0.6,
	start_body:            u32 = SDF_INVALID_BODY,
	end_body:              u32 = SDF_INVALID_BODY,
	pin_start:             bool = true,
	pin_end:               bool = true,
	stretch_compliance:    f32 = 0.0,
	bend_stiffness:        f32 = 0.15,
	damping:               f32 = 0.08,
	wrap_friction:         f32 = 0.5,
	break_tension:         f32 = 0.0,
	collide_with_world:    bool = true,
	enable_wrapping:       bool = true,
	collision_mask:        Collision_Mask = MASK_ALL,
	collide_with_attached: bool = false,
) -> u32 {
	if w == nil do return SDF_INVALID_BODY
	alloc := w.cables.allocator
	if alloc.procedure == nil do alloc = w.bodies.allocator

	segs := clamp(segments, 2, 128)
	r := max(radius, f32(0.005))
	span := linalg.length(end_pos - start_pos)
	eff_len := total_length
	if eff_len <= 1e-4 {
		eff_len = max(span * 1.02, f32(0.1))
	}
	eff_len = max(eff_len, f32(segs) * r * 0.5)
	seg_len := eff_len / f32(segs)
	node_mass := max(mass_per_meter * seg_len, f32(0.015))
	node_inv_mass := 1.0 / node_mass

	id := SDF_INVALID_BODY
	for &existing, i in w.cables {
		if !existing.active {
			_destroy_cable_storage(&existing)
			id = u32(i)
			break
		}
	}
	if id == SDF_INVALID_BODY {
		id = u32(len(w.cables))
		append(&w.cables, SDF_Cable{})
	}

	s_body := start_body if (start_body != SDF_INVALID_BODY && int(start_body) < len(w.bodies) && w.bodies[start_body].active) else SDF_INVALID_BODY
	e_body := end_body   if (end_body   != SDF_INVALID_BODY && int(end_body)   < len(w.bodies) && w.bodies[end_body].active)   else SDF_INVALID_BODY

	s_local := start_pos
	if s_body != SDF_INVALID_BODY {
		bs := &w.bodies[s_body]
		s_local = sdf_quat_inv_rotate(bs.rot, start_pos - bs.pos)
	}
	e_local := end_pos
	if e_body != SDF_INVALID_BODY {
		be := &w.bodies[e_body]
		e_local = sdf_quat_inv_rotate(be.rot, end_pos - be.pos)
	}

	nodes := make([dynamic]SDF_Cable_Node, segs + 1, alloc)
	sag_amp := f32(0.0)
	if eff_len > span + 1e-3 && pin_start && pin_end {
		sag_amp = min(math.sqrt(max(eff_len * eff_len - span * span, 0.0)) * 0.35, eff_len * 0.4)
	}
	for i in 0 ..= segs {
		t := f32(i) / f32(segs)
		p := linalg.lerp(start_pos, end_pos, t)
		if sag_amp > 0.0 {
			p.y -= sag_amp * 4.0 * t * (1.0 - t)
		}
		im := node_inv_mass
		if (i == 0 && pin_start) || (i == segs && pin_end) {
			im = 0.0
		}
		nodes[i] = SDF_Cable_Node{
			pos          = p,
			prev_pos     = p,
			inv_mass     = im,
			contact_body = SDF_INVALID_BODY,
		}
	}

	strands := make([dynamic]SDF_Cable_Strand, 0, 2, alloc)
	append(&strands, SDF_Cable_Strand{
		nodes        = nodes,
		pin_start    = pin_start,
		start_body   = s_body,
		start_local  = s_local,
		pin_end      = pin_end,
		end_body     = e_body,
		end_local    = e_local,
		total_length = eff_len,
		seg_len      = seg_len,
		free_length  = eff_len,
	})

	cb := &w.cables[id]
	cb^ = SDF_Cable{
		id                    = id,
		active                = true,
		strands               = strands,
		radius                = r,
		mass_per_meter        = max(mass_per_meter, f32(0.05)),
		stretch_compliance    = max(stretch_compliance, f32(0.0)),
		bend_stiffness        = clamp(bend_stiffness, f32(0.0), f32(1.0)),
		damping               = max(damping, f32(0.0)),
		wrap_friction         = clamp(wrap_friction, f32(0.0), f32(2.0)),
		break_tension         = max(break_tension, f32(0.0)),
		collide_with_world    = collide_with_world,
		collide_with_attached = collide_with_attached,
		enable_wrapping       = enable_wrapping,
		collision_mask        = collision_mask,
		cached_start_pos      = start_pos,
		cached_end_pos        = end_pos,
		dirty_mesh            = true,
		sim_version           = 1,
	}
	_update_cable_aabb(cb)
	return id
}

// Sets body-local anchor offsets directly in rigidbody meter coordinates (zero lagged transform reverse-projection!).
sdf_cable_set_body_local_offsets :: proc(w: ^SDF_World, cable_id: u32, start_local, end_local: [3]f32) {
	if !sdf_cable_is_valid(w, cable_id) do return
	cb := &w.cables[cable_id]
	if len(cb.strands) == 0 do return

	first_st := &cb.strands[0]
	if first_st.pin_start && first_st.start_body != SDF_INVALID_BODY {
		if linalg.length2(start_local - first_st.start_local) > 1e-8 {
			first_st.start_local = start_local
			cb.sim_version += 1
			sdf_cable_wake(w, cable_id)
		}
	}

	last_st := &cb.strands[len(cb.strands) - 1]
	if last_st.pin_end && last_st.end_body != SDF_INVALID_BODY {
		if linalg.length2(end_local - last_st.end_local) > 1e-8 {
			last_st.end_local = end_local
			cb.sim_version += 1
			sdf_cable_wake(w, cable_id)
		}
	}
}

// Updates local anchor offsets on body-attached endpoints when edited live (or via handles).
sdf_cable_set_body_offsets :: proc(w: ^SDF_World, cable_id: u32, start_world, end_world: [3]f32) {
	if !sdf_cable_is_valid(w, cable_id) do return
	cb := &w.cables[cable_id]
	if len(cb.strands) == 0 do return

	first_st := &cb.strands[0]
	if first_st.pin_start && first_st.start_body != SDF_INVALID_BODY && int(first_st.start_body) < len(w.bodies) {
		bs := &w.bodies[first_st.start_body]
		if bs.active {
			nl := sdf_quat_inv_rotate(bs.rot, start_world - bs.pos)
			if linalg.length2(nl - first_st.start_local) > 1e-8 {
				first_st.start_local = nl
				cb.sim_version += 1
				sdf_cable_wake(w, cable_id)
			}
		}
	}

	last_st := &cb.strands[len(cb.strands) - 1]
	if last_st.pin_end && last_st.end_body != SDF_INVALID_BODY && int(last_st.end_body) < len(w.bodies) {
		be := &w.bodies[last_st.end_body]
		if be.active {
			nl := sdf_quat_inv_rotate(be.rot, end_world - be.pos)
			if linalg.length2(nl - last_st.end_local) > 1e-8 {
				last_st.end_local = nl
				cb.sim_version += 1
				sdf_cable_wake(w, cable_id)
			}
		}
	}
}

sdf_remove_cable :: proc(w: ^SDF_World, cable_id: u32) {
	if !sdf_cable_is_valid(w, cable_id) do return
	cb := &w.cables[cable_id]
	_destroy_cable_storage(cb)
	cb.active = false
	cb.sleeping = false
}

sdf_cable_set_length :: proc(w: ^SDF_World, cable_id: u32, new_length: f32) {
	if !sdf_cable_is_valid(w, cable_id) do return
	cb := &w.cables[cable_id]
	if len(cb.strands) == 0 do return
	// Scale length proportionally if the cable was already cut, or set directly on single intact strand
	if len(cb.strands) == 1 {
		st := &cb.strands[0]
		segs := max(len(st.nodes) - 1, 1)
		clamped := max(new_length, f32(segs) * cb.radius * 0.5)
		st.total_length = clamped
		st.seg_len = clamped / f32(segs)
	}
	sdf_cable_wake(w, cable_id)
	cb.dirty_mesh = true
	cb.sim_version += 1
	for &st in cb.strands {
		if st.start_body != SDF_INVALID_BODY && int(st.start_body) < len(w.bodies) {
			sdf_reset_body_sleep_state(&w.bodies[st.start_body])
		}
		if st.end_body != SDF_INVALID_BODY && int(st.end_body) < len(w.bodies) {
			sdf_reset_body_sleep_state(&w.bodies[st.end_body])
		}
	}
}

sdf_cable_update_pins :: proc(
	w:               ^SDF_World,
	cable_id:        u32,
	pin_start:       bool,
	pin_end:         bool,
	start_pos_world: [3]f32,
	end_pos_world:   [3]f32,
) {
	if !sdf_cable_is_valid(w, cable_id) do return
	cb := &w.cables[cable_id]
	if len(cb.strands) == 0 do return
	// Update pins cleanly in BOTH directions (true <-> false) for both world-pinned and body-attached outer ends.
	first_st := &cb.strands[0]
	if first_st.pin_start != pin_start {
		first_st.pin_start = pin_start
		if len(first_st.nodes) > 0 {
			if pin_start {
				first_st.nodes[0].inv_mass = 0.0
				if first_st.start_body == SDF_INVALID_BODY {
					first_st.start_local = start_pos_world
					first_st.nodes[0].pos = start_pos_world
					first_st.nodes[0].prev_pos = start_pos_world
				}
			} else {
				node_mass := max(cb.mass_per_meter * first_st.seg_len, f32(0.015))
				first_st.nodes[0].inv_mass = 1.0 / node_mass
			}
		}
		cb.sim_version += 1
		sdf_cable_wake(w, cable_id)
	} else if first_st.pin_start && first_st.start_body == SDF_INVALID_BODY {
		if linalg.length2(start_pos_world - first_st.start_local) > 1e-8 {
			first_st.start_local = start_pos_world
			cb.sim_version += 1
			sdf_cable_wake(w, cable_id)
		}
	}

	last_st := &cb.strands[len(cb.strands) - 1]
	if last_st.pin_end != pin_end {
		last_st.pin_end = pin_end
		if len(last_st.nodes) > 0 {
			li := len(last_st.nodes) - 1
			if pin_end {
				last_st.nodes[li].inv_mass = 0.0
				if last_st.end_body == SDF_INVALID_BODY {
					last_st.end_local = end_pos_world
					last_st.nodes[li].pos = end_pos_world
					last_st.nodes[li].prev_pos = end_pos_world
				}
			} else {
				node_mass := max(cb.mass_per_meter * last_st.seg_len, f32(0.015))
				last_st.nodes[li].inv_mass = 1.0 / node_mass
			}
		}
		cb.sim_version += 1
		sdf_cable_wake(w, cable_id)
	} else if last_st.pin_end && last_st.end_body == SDF_INVALID_BODY {
		if linalg.length2(end_pos_world - last_st.end_local) > 1e-8 {
			last_st.end_local = end_pos_world
			cb.sim_version += 1
			sdf_cable_wake(w, cable_id)
		}
	}
}

sdf_cable_cut_segment :: proc(w: ^SDF_World, cable_id: u32, strand_idx, seg_idx: int) -> bool {
	if !sdf_cable_is_valid(w, cable_id) do return false
	cb := &w.cables[cable_id]
	if strand_idx < 0 || strand_idx >= len(cb.strands) do return false

	alloc := w.cables.allocator
	if alloc.procedure == nil do alloc = w.bodies.allocator

	st := &cb.strands[strand_idx]
	n := len(st.nodes)
	if n < 2 || seg_idx < 0 || seg_idx >= n - 1 do return false

	node_mass := max(cb.mass_per_meter * st.seg_len, f32(0.015))
	node_inv := 1.0 / node_mass

	a_node := st.nodes[seg_idx]
	b_node := st.nodes[seg_idx + 1]
	mid_pos := (a_node.pos + b_node.pos) * 0.5
	mid_vel := (a_node.vel + b_node.vel) * 0.5

	// Left half: [0 .. seg_idx] + midpoint (requires >= 2 nodes total, so if seg_idx == 0 we have [0, mid])
	// Right half: midpoint + [seg_idx + 1 .. n - 1]
	right_nodes := make([dynamic]SDF_Cable_Node, 0, n - seg_idx, alloc)
	append(&right_nodes, SDF_Cable_Node{
		pos          = mid_pos,
		prev_pos     = mid_pos,
		vel          = mid_vel,
		inv_mass     = node_inv,
		contact_body = SDF_INVALID_BODY,
	})
	for k in seg_idx + 1 ..< n {
		nd := st.nodes[k]
		if !(k == n - 1 && st.pin_end) {
			nd.inv_mass = node_inv
		}
		append(&right_nodes, nd)
	}

	left_segs := f32(seg_idx) + 0.5
	right_segs := f32(n - 1 - seg_idx) - 0.5
	orig_end_body := st.end_body
	orig_end_local := st.end_local
	orig_pin_end := st.pin_end
	orig_seg_len := st.seg_len

	// Wake attached rigid bodies BEFORE detaching one side so hanging loads drop immediately
	if st.start_body != SDF_INVALID_BODY && int(st.start_body) < len(w.bodies) {
		sdf_reset_body_sleep_state(&w.bodies[st.start_body])
	}
	if orig_end_body != SDF_INVALID_BODY && int(orig_end_body) < len(w.bodies) {
		sdf_reset_body_sleep_state(&w.bodies[orig_end_body])
	}

	// Mutate left strand in-place
	resize(&st.nodes, seg_idx + 1)
	append(&st.nodes, SDF_Cable_Node{
		pos          = mid_pos,
		prev_pos     = mid_pos,
		vel          = mid_vel,
		inv_mass     = node_inv,
		contact_body = SDF_INVALID_BODY,
	})
	st.pin_end = false
	st.end_body = SDF_INVALID_BODY
	st.end_local = {}
	st.total_length = max(left_segs * orig_seg_len, cb.radius * 2.0)
	st.seg_len = st.total_length / f32(max(len(st.nodes) - 1, 1))
	st.last_max_tension = 0

	right_strand := SDF_Cable_Strand{
		nodes        = right_nodes,
		pin_start    = false,
		start_body   = SDF_INVALID_BODY,
		pin_end      = orig_pin_end,
		end_body     = orig_end_body,
		end_local    = orig_end_local,
		total_length = max(right_segs * orig_seg_len, cb.radius * 2.0),
		seg_len      = max(right_segs * orig_seg_len, cb.radius * 2.0) / f32(max(len(right_nodes) - 1, 1)),
		free_length  = max(right_segs * orig_seg_len, cb.radius * 2.0),
	}

	// Update per-node inv_mass to match adjusted seg_len on unpinned endpoints
	if len(st.nodes) > 0 && !st.pin_start {
		st.nodes[0].inv_mass = node_inv
	}

	// Insert right_strand immediately after strand_idx so `strands[0]` stays the start strand
	// and `strands[len-1]` stays the original end strand even across multiple cuts!
	inject_at(&cb.strands, strand_idx + 1, right_strand)
	cb.cut_count += 1
	cb.dirty_mesh = true
	cb.sim_version += 1
	sdf_cable_wake(w, cable_id)
	_update_cable_aabb(cb)
	return true
}

sdf_cable_cut_at_point :: proc(w: ^SDF_World, cable_id: u32, world_pt: [3]f32, cut_radius: f32) -> bool {
	if !sdf_cable_is_valid(w, cable_id) do return false
	cb := &w.cables[cable_id]
	eff_r2 := (max(cut_radius, f32(0.01)) + cb.radius)
	eff_r2 *= eff_r2

	best_d2 := eff_r2
	best_st := -1
	best_seg := -1

	for &st, si in cb.strands {
		n := len(st.nodes)
		for i in 0 ..< n - 1 {
			a := st.nodes[i].pos
			b := st.nodes[i + 1].pos
			ab := b - a
			ab2 := linalg.length2(ab)
			t := clamp(linalg.dot(world_pt - a, ab) / ab2, f32(0.0), f32(1.0)) if ab2 > 1e-10 else f32(0.0)
			cp := a + ab * t
			d2 := linalg.length2(world_pt - cp)
			if d2 < best_d2 {
				best_d2 = d2
				best_st = si
				best_seg = i
			}
		}
	}

	if best_st >= 0 {
		return sdf_cable_cut_segment(w, cable_id, best_st, best_seg)
	}
	return false
}

sdf_cable_cut_by_plane :: proc(
	w:                     ^SDF_World,
	cable_id:              u32,
	plane_point:           [3]f32,
	plane_normal:          [3]f32,
	max_radius_from_point: f32 = 0.0,
) -> int {
	if !sdf_cable_is_valid(w, cable_id) do return 0
	pn := linalg.normalize0(plane_normal)
	if linalg.length2(pn) < 1e-6 do return 0

	cb := &w.cables[cable_id]
	max_r2 := max_radius_from_point * max_radius_from_point
	cuts := 0
	for si := len(cb.strands) - 1; si >= 0; si -= 1 {
		st := &cb.strands[si]
		n := len(st.nodes)
		hit_seg := -1
		for i in 0 ..< n - 1 {
			a := st.nodes[i].pos
			b := st.nodes[i + 1].pos
			da := linalg.dot(a - plane_point, pn)
			db := linalg.dot(b - plane_point, pn)
			if (da <= 0.0 && db > 0.0) || (da >= 0.0 && db < 0.0) || abs(da) <= 1e-4 || abs(db) <= 1e-4 {
				denom := da - db
				t := clamp(da / denom, f32(0.0), f32(1.0)) if abs(denom) > 1e-6 else f32(0.5)
				hit_p := linalg.lerp(a, b, t)
				if max_radius_from_point > 0.0 && linalg.length2(hit_p - plane_point) > max_r2 {
					continue
				}
				hit_seg = i
				break
			}
		}
		if hit_seg >= 0 {
			if sdf_cable_cut_segment(w, cable_id, si, hit_seg) {
				cuts += 1
			}
		}
	}
	return cuts
}

@(private = "file")
_cable_skip_body :: #force_inline proc(cb: ^SDF_Cable, st: ^SDF_Cable_Strand, node_idx: int, body_id: u32) -> bool {
	if !cb.collide_with_attached {
		if (st.pin_start && st.start_body == body_id) || (st.pin_end && st.end_body == body_id) {
			return true
		}
		return false
	}
	n := len(st.nodes)
	if st.pin_start && st.start_body == body_id {
		if node_idx == 0 do return true
		if node_idx == 1 && linalg.length2(st.nodes[1].pos - st.nodes[0].pos) <= st.seg_len * st.seg_len * 1.44 {
			return true
		}
	}
	if st.pin_end && st.end_body == body_id {
		if node_idx == n - 1 do return true
		if node_idx == n - 2 && linalg.length2(st.nodes[n - 2].pos - st.nodes[n - 1].pos) <= st.seg_len * st.seg_len * 1.44 {
			return true
		}
	}
	return false
}

@(private = "file")
_eval_body_with_aabb_reject :: #force_inline proc(b: ^SDF_Body, p: [3]f32, pad: f32) -> (hit: bool, dist: f32, grad: [3]f32) {
	if p.x < b.world_aabb_min.x - pad || p.x > b.world_aabb_max.x + pad ||
	   p.y < b.world_aabb_min.y - pad || p.y > b.world_aabb_max.y + pad ||
	   p.z < b.world_aabb_min.z - pad || p.z > b.world_aabb_max.z + pad {
		return false, 1e6, {0, 1, 0}
	}
	dist, grad = sdf_eval_world(b, p)
	return dist < pad, dist, grad
}

@(private = "file")
_apply_obstacle_node_friction :: #force_inline proc(nd: ^SDF_Cable_Node, obs: ^SDF_Body, normal: [3]f32, pen: f32, mu: f32) {
	if nd.inv_mass <= 0 || pen <= 0 do return
	disp := nd.pos - nd.prev_pos
	_ = obs
	disp_n := normal * linalg.dot(disp, normal)
	disp_t := disp - disp_n
	t_len := linalg.length(disp_t)
	if t_len > 1e-7 {
		max_fric := mu * pen
		if t_len <= max_fric {
			nd.pos = nd.prev_pos + disp_n
		} else {
			nd.pos -= disp_t * (max_fric / t_len)
		}
	}
}

@(private = "file")
_aabb_point_dist :: #force_inline proc(p, bmin, bmax: [3]f32) -> f32 {
	dx := max(bmin.x - p.x, max(f32(0.0), p.x - bmax.x))
	dy := max(bmin.y - p.y, max(f32(0.0), p.y - bmax.y))
	dz := max(bmin.z - p.z, max(f32(0.0), p.z - bmax.z))
	return math.sqrt(dx * dx + dy * dy + dz * dz)
}

@(private = "file")
_collide_cable_strand_obstacles :: proc(
	w:              ^SDF_World,
	cb:             ^SDF_Cable,
	st:             ^SDF_Cable_Strand,
	obs_ids:        []u32,
	h:              f32,
	apply_friction: bool = true,
) {
	_ = h
	n := len(st.nodes)
	r := cb.radius
	if n < 2 || len(obs_ids) == 0 do return

	if len(w._cable_node_dists) < n {
		resize(&w._cable_node_dists, n)
	}
	node_dists := w._cable_node_dists[:n]
	seg_pad := r + 0.08
	ts3 := [3]f32{0.25, 0.50, 0.75}
	ts5 := [5]f32{0.16, 0.33, 0.50, 0.67, 0.84}

	// Iterate obstacles on the outer loop so we can compute valid 1-Lipschitz node distance
	// bounds and skip far segments in O(1) without touching `sdf_eval_world`.
	for oid in obs_ids {
		obs := &w.bodies[oid]
		if !obs.active do continue
		is_plane := obs.shape.kind == .Plane
		mu := clamp(max(cb.wrap_friction, obs.static_friction), f32(0.0), f32(2.0))

		// 1. Node vs Obstacle SDF (+ 1-Lipschitz conservative bound capture)
		for i in 0 ..< n {
			if _cable_skip_body(cb, st, i, oid) {
				node_dists[i] = 1e9
				continue
			}
			nd := &st.nodes[i]
			p := nd.pos
			if !is_plane {
				aabb_d := _aabb_point_dist(p, obs.world_aabb_min, obs.world_aabb_max)
				if aabb_d > r {
					node_dists[i] = aabb_d
					continue
				}
			}
			d, g := sdf_eval_world(obs, p)
			if d < r && nd.inv_mass > 0 {
				pen := r - d
				p += g * pen
				nd.pos = p
				nd.contact_body = oid
				nd.contact_normal = g
				nd.contact_friction = mu
				if apply_friction {
					_apply_obstacle_node_friction(nd, obs, g, pen, mu)
				}
				d = r
			}
			node_dists[i] = d
		}

		// 2. Continuous Segment vs Edge/Corner SDF with 1-Lipschitz early-out & adaptive probe LOD
		lip_thresh := 2.0 * r + 0.02
		for i in 0 ..< n - 1 {
			if _cable_skip_body(cb, st, i, oid) || _cable_skip_body(cb, st, i + 1, oid) do continue
			n0 := &st.nodes[i]
			n1 := &st.nodes[i + 1]
			w0 := f32(0.0) if (i == 0 && st.pin_start) else n0.inv_mass
			w1 := f32(0.0) if (i + 1 == n - 1 && st.pin_end) else n1.inv_mass
			if w0 + w1 <= 1e-12 do continue

			p0 := n0.pos
			p1 := n1.pos
			seg_len := linalg.length(p1 - p0)
			if node_dists[i] + node_dists[i + 1] - seg_len >= lip_thresh {
				continue
			}

			if !is_plane {
				smin := linalg.min(p0, p1) - [3]f32{seg_pad, seg_pad, seg_pad}
				smax := linalg.max(p0, p1) + [3]f32{seg_pad, seg_pad, seg_pad}
				if smax.x < obs.world_aabb_min.x || smin.x > obs.world_aabb_max.x ||
				   smax.y < obs.world_aabb_min.y || smin.y > obs.world_aabb_max.y ||
				   smax.z < obs.world_aabb_min.z || smin.z > obs.world_aabb_max.z {
					continue
				}
			}

			best_t := f32(0.5)
			best_d := f32(1e30)
			best_g := [3]f32{0, 1, 0}

			if seg_len <= r * 2.6 {
				// Short segment: 1 midpoint probe is exact enough; no bisection/verify needed
				best_d, best_g = sdf_eval_world(obs, (p0 + p1) * 0.5)
				if best_d < r {
					pen := r - best_d
					denom := w0 * 0.25 + w1 * 0.25
					if denom > 1e-12 {
						dp := best_g * pen
						if w0 > 0 do n0.pos += dp * min((w0 * 0.5) / denom, f32(1.25))
						if w1 > 0 do n1.pos += dp * min((w1 * 0.5) / denom, f32(1.25))
						if w0 > 0 {
							n0.contact_body = oid
							n0.contact_normal = best_g
							n0.contact_friction = mu
						} else if w1 > 0 {
							n1.contact_body = oid
							n1.contact_normal = best_g
							n1.contact_friction = mu
						}
					}
				}
				continue
			}

			is_med := seg_len <= r * 6.0
			probes := ts3[:] if is_med else ts5[:]
			for t_probe in probes {
				q := linalg.lerp(p0, p1, t_probe)
				dq, gq := sdf_eval_world(obs, q)
				if dq < best_d {
					best_d = dq
					best_t = t_probe
					best_g = gq
				}
			}

			if best_d >= seg_pad do continue

			bisect_steps := 2 if is_med else 3
			step_span := f32(0.24) if is_med else f32(0.17)
			lo_t := max(f32(0.05), best_t - step_span)
			hi_t := min(f32(0.95), best_t + step_span)
			for _ in 0 ..< bisect_steps {
				span_t := (hi_t - lo_t) * 0.25
				if span_t < 1e-4 do break
				tl := max(f32(0.05), best_t - span_t)
				tr := min(f32(0.95), best_t + span_t)
				dl, gl := sdf_eval_world(obs, linalg.lerp(p0, p1, tl))
				dr, gr := sdf_eval_world(obs, linalg.lerp(p0, p1, tr))
				if dl < best_d && dl <= dr {
					hi_t = best_t
					best_d = dl
					best_t = tl
					best_g = gl
				} else if dr < best_d {
					lo_t = best_t
					best_d = dr
					best_t = tr
					best_g = gr
				} else {
					lo_t = tl
					hi_t = tr
				}
			}

			pushed := false
			if best_d < r {
				pen := r - best_d
				omt := 1.0 - best_t
				denom := w0 * omt * omt + w1 * best_t * best_t
				if denom <= 1e-12 do continue
				dp := best_g * pen
				if w0 > 0 {
					k0 := min((w0 * omt) / denom, f32(1.25))
					n0.pos += dp * k0
					p0 = n0.pos
				}
				if w1 > 0 {
					k1 := min((w1 * best_t) / denom, f32(1.25))
					n1.pos += dp * k1
					p1 = n1.pos
				}
				pushed = true
				if best_t <= 0.5 && w0 > 0 {
					n0.contact_body = oid
					n0.contact_normal = best_g
					n0.contact_friction = mu
				} else if w1 > 0 {
					n1.contact_body = oid
					n1.contact_normal = best_g
					n1.contact_friction = mu
				}
			}

			// Only run interior verify probes on long segments that actually required a corner push
			if pushed && !is_med {
				for t_chk in ts5 {
					q_chk := linalg.lerp(p0, p1, t_chk)
					d_chk, g_chk := sdf_eval_world(obs, q_chk)
					if d_chk < r {
						pen_chk := r - d_chk
						omt_c := 1.0 - t_chk
						denom_c := w0 * omt_c * omt_c + w1 * t_chk * t_chk
						if denom_c > 1e-12 {
							dp_c := g_chk * pen_chk
							if w0 > 0 {
								n0.pos += dp_c * min((w0 * omt_c) / denom_c, f32(1.25))
								p0 = n0.pos
							}
							if w1 > 0 {
								n1.pos += dp_c * min((w1 * t_chk) / denom_c, f32(1.25))
								p1 = n1.pos
							}
							if t_chk <= 0.5 && w0 > 0 {
								n0.contact_body = oid
								n0.contact_normal = g_chk
							} else if w1 > 0 {
								n1.contact_body = oid
								n1.contact_normal = g_chk
							}
						}
					}
				}
			}
		}
	}
}

@(private = "file")
_solve_strand_links_gs :: #force_inline proc(st: ^SDF_Cable_Strand, compliance, bend_stiff, h: f32, solve_bend: bool, gs_sweeps: int = 2) {
	n := len(st.nodes)
	if n < 2 do return
	h_safe := max(h, f32(1e-5))
	alpha := max(compliance, f32(0.0)) / (h_safe * h_safe)
	rest := st.seg_len

	// Symmetric Gauss-Seidel sweeps per substep (2 default, 1 for heavy chain LOD)
	for _ in 0 ..< max(gs_sweeps, 1) {
		for i in 0 ..< n - 1 {
			n0 := &st.nodes[i]
			n1 := &st.nodes[i + 1]
			w0 := f32(0.0) if (i == 0 && st.pin_start) else n0.inv_mass
			w1 := f32(0.0) if (i + 1 == n - 1 && st.pin_end) else n1.inv_mass
			w_sum := w0 + w1 + alpha
			if w_sum <= 1e-12 do continue
			delta := n1.pos - n0.pos
			dist := linalg.length(delta)
			if dist <= 1e-7 do continue
			corr := ((dist - rest) / (dist * w_sum)) * delta
			if w0 > 0 do n0.pos += corr * w0
			if w1 > 0 do n1.pos -= corr * w1
		}

		for i := n - 2; i >= 0; i -= 1 {
			n0 := &st.nodes[i]
			n1 := &st.nodes[i + 1]
			w0 := f32(0.0) if (i == 0 && st.pin_start) else n0.inv_mass
			w1 := f32(0.0) if (i + 1 == n - 1 && st.pin_end) else n1.inv_mass
			w_sum := w0 + w1 + alpha
			if w_sum <= 1e-12 do continue
			delta := n1.pos - n0.pos
			dist := linalg.length(delta)
			if dist <= 1e-7 do continue
			corr := ((dist - rest) / (dist * w_sum)) * delta
			if w0 > 0 do n0.pos += corr * w0
			if w1 > 0 do n1.pos -= corr * w1
		}
	}

	if solve_bend && bend_stiff > 0.01 && n >= 3 {
		bend_alpha := (0.0025 / clamp(bend_stiff, f32(0.01), f32(1.0))) / (h_safe * h_safe)
		bend_min := rest * 1.75
		for i in 0 ..< n - 2 {
			n0 := &st.nodes[i]
			n2 := &st.nodes[i + 2]
			w0 := f32(0.0) if (i == 0 && st.pin_start) else n0.inv_mass
			w2 := f32(0.0) if (i + 2 == n - 1 && st.pin_end) else n2.inv_mass
			w_sum := w0 + w2 + bend_alpha
			if w_sum <= 1e-12 do continue
			delta := n2.pos - n0.pos
			dist := linalg.length(delta)
			if dist <= 1e-7 || dist >= bend_min do continue
			corr := ((dist - bend_min) / (dist * w_sum)) * delta
			if w0 > 0 do n0.pos += corr * w0
			if w2 > 0 do n2.pos -= corr * w2
		}
	}
}

@(private = "file")
_sync_strand_pinned_endpoints :: #force_inline proc(w: ^SDF_World, st: ^SDF_Cable_Strand) -> (b_start, b_end: ^SDF_Body) {
	n := len(st.nodes)
	if st.pin_start && n > 0 {
		wp, bs := _body_anchor_world(w, st.start_body, st.start_local)
		if st.start_body != SDF_INVALID_BODY && bs == nil {
			// Attached body was destroyed — release strand end smoothly
			st.pin_start = false
			st.start_body = SDF_INVALID_BODY
			st.nodes[0].inv_mass = st.nodes[min(1, n - 1)].inv_mass
		} else {
			st.nodes[0].pos = wp
			st.nodes[0].prev_pos = wp
			st.nodes[0].vel = {}
			b_start = bs
		}
	}
	if st.pin_end && n > 0 {
		wp, be := _body_anchor_world(w, st.end_body, st.end_local)
		if st.end_body != SDF_INVALID_BODY && be == nil {
			st.pin_end = false
			st.end_body = SDF_INVALID_BODY
			st.nodes[n - 1].inv_mass = st.nodes[max(n - 2, 0)].inv_mass
		} else {
			st.nodes[n - 1].pos = wp
			st.nodes[n - 1].prev_pos = wp
			st.nodes[n - 1].vel = {}
			b_end = be
		}
	}
	return
}

@(private = "file")
_solve_strand_wrap_taut_restraint :: proc(
	w:        ^SDF_World,
	cb:       ^SDF_Cable,
	st:       ^SDF_Cable_Strand,
	b_start:  ^SDF_Body,
	b_end:    ^SDF_Body,
	h:        f32,
	grav_len: f32,
) -> (did_pull: bool) {
	n := len(st.nodes)
	if n < 2 do return

	// 1. Collect wrap-anchor chain: [0, contacting interior nodes..., n - 1]
	clear(&w._cable_anchors)
	append(&w._cable_anchors, 0)
	if cb.enable_wrapping {
		last_pos := st.nodes[0].pos
		for i in 1 ..< n - 1 {
			nd := &st.nodes[i]
			if nd.contact_body != SDF_INVALID_BODY {
				if linalg.length2(nd.pos - last_pos) > 1e-6 {
					append(&w._cable_anchors, i)
					last_pos = nd.pos
				}
			}
		}
	}
	if linalg.length2(st.nodes[n - 1].pos - st.nodes[w._cable_anchors[len(w._cable_anchors) - 1]].pos) > 1e-6 || len(w._cable_anchors) == 1 {
		append(&w._cable_anchors, n - 1)
	} else if w._cable_anchors[len(w._cable_anchors) - 1] != n - 1 {
		w._cable_anchors[len(w._cable_anchors) - 1] = n - 1
	}

	// 2. Measure true polyline length across anchors and obstacle-wrapped length
	anchors := w._cable_anchors[:]
	path_len := f32(0.0)
	for ai in 0 ..< len(anchors) - 1 {
		path_len += linalg.length(st.nodes[anchors[ai + 1]].pos - st.nodes[anchors[ai]].pos)
	}

	wrapped := f32(0.0)
	for i in 0 ..< n - 1 {
		ca := st.nodes[i].contact_body != SDF_INVALID_BODY
		cb_hit := st.nodes[i + 1].contact_body != SDF_INVALID_BODY
		if ca && cb_hit {
			wrapped += linalg.length(st.nodes[i + 1].pos - st.nodes[i].pos)
		} else if ca || cb_hit {
			wrapped += 0.5 * linalg.length(st.nodes[i + 1].pos - st.nodes[i].pos)
		}
	}
	st.wrapped_length = wrapped
	st.free_length = max(st.total_length - wrapped, f32(0.0))

	if !st.pin_start || !st.pin_end do return false
	if st.start_body != SDF_INVALID_BODY && st.start_body == st.end_body do return false

	excess := path_len - st.total_length
	if excess <= 0.0 do return false

	next_from_start := anchors[1] if len(anchors) >= 2 else (n - 1)
	prev_from_end := anchors[len(anchors) - 2] if len(anchors) >= 2 else 0
	dir_start := linalg.normalize0(st.nodes[next_from_start].pos - st.nodes[0].pos)
	dir_end := linalg.normalize0(st.nodes[prev_from_end].pos - st.nodes[n - 1].pos)

	r_start: [3]f32
	r_end: [3]f32
	w_s := f32(0.0)
	w_e := f32(0.0)
	dyn_s := b_start != nil && b_start.body_type == .Dynamic && b_start.inv_mass > 0
	dyn_e := b_end   != nil && b_end.body_type   == .Dynamic && b_end.inv_mass   > 0
	// Wake sleeping endpoints BEFORE querying `sdf_gen_inv_mass` or applying impulses
	// (both return 0 / no-op on sleeping bodies).
	if dyn_s && b_start.sleeping && excess > 2e-3 {
		sdf_reset_body_sleep_state(b_start)
		b_start.prev_pos = b_start.pos
		b_start.prev_rot = b_start.rot
		sdf_update_body_inertia_world(b_start)
	}
	if dyn_e && b_end.sleeping && excess > 2e-3 {
		sdf_reset_body_sleep_state(b_end)
		b_end.prev_pos = b_end.pos
		b_end.prev_rot = b_end.rot
		sdf_update_body_inertia_world(b_end)
	}
	if dyn_s {
		r_start = sdf_quat_rotate(b_start.rot, st.start_local)
		w_s = sdf_gen_inv_mass(b_start, r_start, dir_start)
	}
	if dyn_e {
		r_end = sdf_quat_rotate(b_end.rot, st.end_local)
		w_e = sdf_gen_inv_mass(b_end, r_end, dir_end)
	}
	w_sum := w_s + w_e
	if w_sum <= 1e-9 do return false

	h_safe := max(h, f32(1e-5))
	alpha := max(cb.stretch_compliance, f32(0.0)) / (h_safe * h_safe)
	lambda_p := excess / (w_sum + alpha)

	if dyn_s {
		old_p := b_start.pos
		sdf_apply_pos_impulse(b_start, r_start, dir_start * lambda_p)
		// Keep `prev_pos` synchronized with constraint projection so SI sleep displacement isn't poisoned.
		b_start.prev_pos += b_start.pos - old_p
		sdf_update_body_inertia_world(b_start)
		sdf_update_body_world_aabb(b_start)
		if grav_len > 0.1 && dir_start.y > 0.2 {
			b_start.sleep_in_contact = true
		}
	}
	if dyn_e {
		old_p := b_end.pos
		sdf_apply_pos_impulse(b_end, r_end, dir_end * lambda_p)
		b_end.prev_pos += b_end.pos - old_p
		sdf_update_body_inertia_world(b_end)
		sdf_update_body_world_aabb(b_end)
		if grav_len > 0.1 && dir_end.y > 0.2 {
			b_end.sleep_in_contact = true
		}
	}

	// Re-sync endpoint nodes cleanly to the corrected body anchors
	_, _ = _sync_strand_pinned_endpoints(w, st)

	// Velocity projection: cancel outward separation speed along rope spans (including Kinematic endpoints!)
	v_s := [3]f32{0, 0, 0}
	v_e := [3]f32{0, 0, 0}
	if b_start != nil && (b_start.body_type == .Dynamic || b_start.body_type == .Kinematic) {
		rs := dyn_s ? r_start : sdf_quat_rotate(b_start.rot, st.start_local)
		v_s = b_start.vel + linalg.cross(b_start.ang_vel, rs)
	}
	if b_end != nil && (b_end.body_type == .Dynamic || b_end.body_type == .Kinematic) {
		re := dyn_e ? r_end : sdf_quat_rotate(b_end.rot, st.end_local)
		v_e = b_end.vel + linalg.cross(b_end.ang_vel, re)
	}
	v_sep := -linalg.dot(v_s, dir_start) - linalg.dot(v_e, dir_end)
	j_v := f32(0.0)
	if v_sep > 0.0 {
		woke_any := false
		if dyn_s && b_start.sleeping {
			sdf_reset_body_sleep_state(b_start)
			b_start.prev_pos = b_start.pos
			b_start.prev_rot = b_start.rot
			sdf_update_body_inertia_world(b_start)
			woke_any = true
		}
		if dyn_e && b_end.sleeping {
			sdf_reset_body_sleep_state(b_end)
			b_end.prev_pos = b_end.pos
			b_end.prev_rot = b_end.rot
			sdf_update_body_inertia_world(b_end)
			woke_any = true
		}
		if woke_any {
			w_s = dyn_s ? sdf_gen_inv_mass(b_start, r_start, dir_start) : 0.0
			w_e = dyn_e ? sdf_gen_inv_mass(b_end, r_end, dir_end) : 0.0
			w_sum = w_s + w_e
		}
		if w_sum > 1e-9 {
			j_v = v_sep / (w_sum + alpha * 0.25)
			if dyn_s {
				sdf_apply_vel_impulse(b_start, r_start, dir_start * j_v)
			}
			if dyn_e {
				sdf_apply_vel_impulse(b_end, r_end, dir_end * j_v)
			}
		}
	}

	tension_n := (lambda_p / (h_safe * h_safe)) + (j_v / h_safe)
	if tension_n > st.last_max_tension {
		st.last_max_tension = tension_n
	}

	// Dynamic obstacle coupling: wrap turns around a dynamic crate/pillar exert a lateral pull impulse
	if len(anchors) > 2 && j_v > 0.0 {
		for ai in 1 ..< len(anchors) - 1 {
			k := anchors[ai]
			oid := st.nodes[k].contact_body
			if oid == SDF_INVALID_BODY || int(oid) >= len(w.bodies) do continue
			obs := &w.bodies[oid]
			if !obs.active || obs.body_type != .Dynamic || obs.inv_mass <= 0 do continue
			d_prev := linalg.normalize0(st.nodes[anchors[ai - 1]].pos - st.nodes[k].pos)
			d_next := linalg.normalize0(st.nodes[anchors[ai + 1]].pos - st.nodes[k].pos)
			turn := d_prev + d_next
			if linalg.length2(turn) > 1e-4 {
				if obs.sleeping {
					sdf_reset_body_sleep_state(obs)
					obs.prev_pos = obs.pos
					obs.prev_rot = obs.rot
					sdf_update_body_inertia_world(obs)
				}
				r_obs := st.nodes[k].pos - obs.pos
				sdf_apply_vel_impulse(obs, r_obs, turn * (j_v * 0.5))
			}
		}
	}

	// One crisp symmetric pass keeps interior nodes smoothly seated along the corrected taut path
	_solve_strand_links_gs(st, cb.stretch_compliance, cb.bend_stiffness, h, false, 1)
	return excess > 1e-4
}

@(private = "file")
_cable_should_wake_from_sleep :: proc(w: ^SDF_World, cb: ^SDF_Cable) -> bool {
	if len(cb.strands) == 0 do return false
	first_st := &cb.strands[0]
	last_st := &cb.strands[len(cb.strands) - 1]

	if first_st.pin_start {
		wp, bs := _body_anchor_world(w, first_st.start_body, first_st.start_local)
		if bs != nil && (!bs.sleeping && bs.body_type == .Dynamic) do return true
		if linalg.length2(wp - cb.cached_start_pos) > 1e-8 do return true
	}
	if last_st.pin_end {
		wp, be := _body_anchor_world(w, last_st.end_body, last_st.end_local)
		if be != nil && (!be.sleeping && be.body_type == .Dynamic) do return true
		if linalg.length2(wp - cb.cached_end_pos) > 1e-8 do return true
	}
	for &st in cb.strands {
		if st.start_body != SDF_INVALID_BODY && int(st.start_body) < len(w.bodies) {
			b := &w.bodies[st.start_body]
			if !b.active || (!b.sleeping && b.body_type == .Dynamic) do return true
		}
		if st.end_body != SDF_INVALID_BODY && int(st.end_body) < len(w.bodies) {
			b := &w.bodies[st.end_body]
			if !b.active || (!b.sleeping && b.body_type == .Dynamic) do return true
		}
	}

	// Wake if an active dynamic body enters/moves inside the sleeping cable's AABB
	for &b in w.bodies {
		if !b.active || b.sleeping || b.body_type != .Dynamic do continue
		if b.world_aabb_max.x >= cb.aabb_min.x && b.world_aabb_min.x <= cb.aabb_max.x &&
		   b.world_aabb_max.y >= cb.aabb_min.y && b.world_aabb_min.y <= cb.aabb_max.y &&
		   b.world_aabb_max.z >= cb.aabb_min.z && b.world_aabb_min.z <= cb.aabb_max.z {
			if linalg.length2(b.vel) > 1e-4 || linalg.length2(b.ang_vel) > 1e-4 {
				return true
			}
		}
	}
	return false
}

// Counts active/wakeable cables (waking any whose attached bodies or obstacles started moving).
sdf_count_active_cables :: proc(w: ^SDF_World) -> int {
	if w == nil || len(w.cables) == 0 do return 0
	cnt := 0
	for &cb in w.cables {
		if !cb.active do continue
		if cb.sleeping {
			if _cable_should_wake_from_sleep(w, &cb) {
				cb.sleeping = false
				cb.sleep_timer = 0
				cnt += 1
			}
		} else {
			cnt += 1
		}
	}
	return cnt
}

// Advances all active cables in `w.cables` over `dt` seconds. Returns number of awake cables.
sdf_step_cables :: proc(w: ^SDF_World, dt: f32) -> int {
	if w == nil || len(w.cables) == 0 || dt < 1e-5 || math.is_nan(dt) || math.is_inf(dt, 0) do return 0

	eff_dt := min(dt, f32(1.0 / 30.0))
	grav := w.config.gravity
	grav_len := linalg.length(grav)
	sleep_speed_sq := max(w.config.sleep_lin_vel_sq, f32(0.05 * 0.05))
	awake_count := 0

	// Count total awake cable nodes upfront so heavy multi-rope/long-chain scenes scale substeps cleanly
	total_awake_nodes := 0
	for &cb in w.cables {
		if !cb.active do continue
		if cb.sleeping {
			if _cable_should_wake_from_sleep(w, &cb) {
				cb.sleeping = false
				cb.sleep_timer = 0
			} else {
				cb.dirty_mesh = false
				continue
			}
		}
		for &st in cb.strands {
			total_awake_nodes += len(st.nodes)
		}
	}
	if total_awake_nodes == 0 do return 0
	heavy_scene := total_awake_nodes > 160

	for &cb in w.cables {
		if !cb.active || cb.sleeping do continue
		awake_count += 1

		cb_nodes := 0
		any_taut_pinned := false
		for &st in cb.strands {
			cb_nodes += len(st.nodes)
			if st.pin_start && st.pin_end do any_taut_pinned = true
		}
		c_substeps := CABLE_SUBSTEPS
		gs_sweeps := 2
		if heavy_scene || cb_nodes > 48 {
			c_substeps = 6 if any_taut_pinned else 4
			gs_sweeps = 1
		}
		h := eff_dt / f32(c_substeps)
		inv_h := 1.0 / h

		// Refresh AABB first in case pins or nodes moved before step, then collect overlapping obstacles once
		_update_cable_aabb(&cb)
		clear(&w._cable_obs_ids)
		if cb.collide_with_world {
			pad := cb.radius + 0.45
			qmin := cb.aabb_min - [3]f32{pad, pad, pad}
			qmax := cb.aabb_max + [3]f32{pad, pad, pad}
			cmask := u32(cb.collision_mask)
			for &obs in w.bodies {
				if !obs.active || obs.is_trigger do continue
				if (u32(obs.blocks_channels) & cmask) == 0 do continue
				if obs.shape.kind != .Plane {
					if obs.world_aabb_max.x < qmin.x || obs.world_aabb_min.x > qmax.x ||
					   obs.world_aabb_max.y < qmin.y || obs.world_aabb_min.y > qmax.y ||
					   obs.world_aabb_max.z < qmin.z || obs.world_aabb_min.z > qmax.z {
						continue
					}
				}
				append(&w._cable_obs_ids, obs.id)
			}
		}

		for &st in cb.strands {
			st.last_max_tension = 0.0
			for &nd in st.nodes {
				nd.frame_pos = nd.pos
			}
		}

		damp_factor := math.exp(-cb.damping * h)
		max_node_spd2 := f32(0.0)

		for _ in 0 ..< c_substeps {
			for &st in cb.strands {
				n := len(st.nodes)
				if n < 2 do continue

				b_start, b_end := _sync_strand_pinned_endpoints(w, &st)

				// 1. Predict unpinned nodes
				for i in 0 ..< n {
					nd := &st.nodes[i]
					nd.contact_body = SDF_INVALID_BODY
					if (i == 0 && st.pin_start) || (i == n - 1 && st.pin_end) || nd.inv_mass <= 0 {
						continue
					}
					nd.prev_pos = nd.pos
					nd.vel = (nd.vel + grav * h) * damp_factor
					nd.pos += nd.vel * h
				}

				// 2. Local XPBD segment + bend solve
				_solve_strand_links_gs(&st, cb.stretch_compliance, cb.bend_stiffness, h, true, gs_sweeps)

				// 3. Node + continuous segment obstacle collision & capstan wrap friction
				if cb.collide_with_world && len(w._cable_obs_ids) > 0 {
					_collide_cable_strand_obstacles(w, &cb, &st, w._cable_obs_ids[:], h)
				}

				// 4. Wrap-subtracted taut-span two-body restraint using full body step `eff_dt`
				// (bodies integrate over `eff_dt`, NOT cable substep `h = eff_dt/8`, preventing 64x tension inflation!)
				if st.pin_start && st.pin_end {
					did_pull := _solve_strand_wrap_taut_restraint(w, &cb, &st, b_start, b_end, eff_dt, grav_len)
					if did_pull && cb.collide_with_world && len(w._cable_obs_ids) > 0 {
						_collide_cable_strand_obstacles(w, &cb, &st, w._cable_obs_ids[:], h, false)
					}
				}

				// 5. Update velocities cleanly
				for i in 0 ..< n {
					nd := &st.nodes[i]
					if (i == 0 && st.pin_start) || (i == n - 1 && st.pin_end) || nd.inv_mass <= 0 {
						continue
					}
					v := (nd.pos - nd.prev_pos) * inv_h
					if !_vec3_finite(nd.pos) || !_vec3_finite(v) {
						nd.pos = nd.prev_pos
						nd.vel = {}
						continue
					}
					spd2 := linalg.length2(v)
					if spd2 > 50.0 * 50.0 {
						v *= 50.0 / math.sqrt(spd2)
					}
					nd.vel = v
				}

				// 6. Momentum-conserving internal fiber + shear wave damping
				for i in 0 ..< n - 1 {
					n0 := &st.nodes[i]
					n1 := &st.nodes[i + 1]
					w0 := f32(0.0) if (i == 0 && st.pin_start) else n0.inv_mass
					w1 := f32(0.0) if (i + 1 == n - 1 && st.pin_end) else n1.inv_mass
					w_sum := w0 + w1
					if w_sum <= 1e-12 do continue
					dir := linalg.normalize0(n1.pos - n0.pos)
					if linalg.length2(dir) < 1e-8 do continue
					dv := n1.vel - n0.vel
					dv_axial := dir * linalg.dot(dv, dir)
					dv_shear := dv - dv_axial
					corr := (dv_axial * 0.18 + dv_shear * 0.06) / w_sum
					if w0 > 0 do n0.vel += corr * w0
					if w1 > 0 do n1.vel -= corr * w1
				}
			}
		}

		// Measure net macroscopic displacement over `eff_dt` (avoids substep GS jitter false wakes)
		inv_eff_dt2 := 1.0 / max(eff_dt * eff_dt, f32(1e-6))
		for &st in cb.strands {
			for &nd in st.nodes {
				d2 := linalg.length2(nd.pos - nd.frame_pos) * inv_eff_dt2
				if d2 > max_node_spd2 do max_node_spd2 = d2
			}
		}

		// Optional tension snapping (reverse iteration so `inject_at(si + 1)` never shifts unvisited strands)
		if cb.break_tension > 0.0 {
			for si := len(cb.strands) - 1; si >= 0; si -= 1 {
				st := &cb.strands[si]
				if st.last_max_tension > cb.break_tension && len(st.nodes) >= 2 {
					best_seg := 0
					best_d2 := f32(-1.0)
					for i in 0 ..< len(st.nodes) - 1 {
						d2 := linalg.length2(st.nodes[i + 1].pos - st.nodes[i].pos)
						if d2 > best_d2 {
							best_d2 = d2
							best_seg = i
						}
					}
					sdf_cable_cut_segment(w, cb.id, si, best_seg)
				}
			}
		}

		_update_cable_aabb(&cb)

		// Cache latest pin endpoints + check if attached bodies moved
		endpoints_calm := true
		if len(cb.strands) > 0 {
			first_st := &cb.strands[0]
			last_st := &cb.strands[len(cb.strands) - 1]
			if first_st.pin_start {
				wp, bs := _body_anchor_world(w, first_st.start_body, first_st.start_local)
				if linalg.length2(wp - cb.cached_start_pos) > 1e-8 do endpoints_calm = false
				if bs != nil && bs.body_type == .Dynamic && linalg.length2(bs.vel) > sleep_speed_sq {
					endpoints_calm = false
				}
				cb.cached_start_pos = wp
			}
			if last_st.pin_end {
				wp, be := _body_anchor_world(w, last_st.end_body, last_st.end_local)
				if linalg.length2(wp - cb.cached_end_pos) > 1e-8 do endpoints_calm = false
				if be != nil && be.body_type == .Dynamic && linalg.length2(be.vel) > sleep_speed_sq {
					endpoints_calm = false
				}
				cb.cached_end_pos = wp
			}
		}

		if endpoints_calm && max_node_spd2 <= sleep_speed_sq {
			cb.sleep_timer += eff_dt
			if cb.sleep_timer >= w.config.sleep_delay {
				cb.sleeping = true
				for &st in cb.strands {
					for &nd in st.nodes do nd.vel = {}
				}
			}
			cb.dirty_mesh = true
			cb.sim_version += 1
		} else if endpoints_calm && max_node_spd2 <= sleep_speed_sq * 9.0 {
			for &st in cb.strands {
				for &nd in st.nodes {
					nd.vel *= 0.85
				}
			}
			cb.sleep_timer += eff_dt * 0.5
			if cb.sleep_timer >= w.config.sleep_delay {
				cb.sleeping = true
				for &st in cb.strands {
					for &nd in st.nodes do nd.vel = {}
				}
			}
			cb.dirty_mesh = true
			cb.sim_version += 1
		} else {
			cb.sleep_timer = 0
			cb.dirty_mesh = true
			cb.sim_version += 1
		}
	}

	return awake_count
}
