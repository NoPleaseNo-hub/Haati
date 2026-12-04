package physics_sdf

// Substepped Extended Position Based Dynamics (XPBD) Rigid-Body Solver
// (Müller, Macklin et al. 2020 "Detailed Rigid Body Simulation with XPBD")
//
// v1.7 Features:
// - Direct in-place Gauss-Seidel on `w.bodies` (zero body packing copy overhead)
// - Isotropic inertia scalar fast path & hoisted per-substep world inertia updates
// - Zero-barrier single-core solve for small/medium scenes (`sc_n < 1024`)
// - 2-Pass Even/Odd Spatial-Slab Parallel Gauss-Seidel for giant piles (`sc_n >= 1024`):
//   only 2 barriers per iteration with 100% disjoint dynamic body ownership per pass!
// - Substep active-pair pruning + velocity-based adaptive substep tiering

import "core:math"
import "core:math/linalg"
import "core:time"
import core "haati:engine/core"

@(private = "file")
_Predict_Ctx :: struct {
	bodies:         []SDF_Body,
	active_dyn_ids: []u32,
	gravity:        [3]f32,
	h:              f32,
}

_quat_add_scaled :: #force_inline proc(q: quaternion128, dq: quaternion128, s: f32) -> quaternion128 {
	nq := quaternion(
		x = imag(q) + imag(dq) * s,
		y = jmag(q) + jmag(dq) * s,
		z = kmag(q) + kmag(dq) * s,
		w = real(q) + real(dq) * s,
	)
	return linalg.quaternion_normalize(nq)
}

_apply_dof_locks_vec :: #force_inline proc(v: [3]f32, locks: [3]bool) -> [3]f32 {
	out := v
	if locks.x do out.x = 0.0
	if locks.y do out.y = 0.0
	if locks.z do out.z = 0.0
	return out
}

sdf_begin_contact_events :: proc(w: ^SDF_World) {
	if w == nil || !w.config.track_contact_events do return
	clear(&w.contact_begin)
	clear(&w.contact_end)
	clear(&w.sensor_begin)
	clear(&w.sensor_end)
	clear(&w._curr_contact_pairs)
	clear(&w._curr_sensor_pairs)
}

sdf_accumulate_contact_events :: proc(w: ^SDF_World) {
	if w == nil || !w.config.track_contact_events do return
	for &c in w.contacts {
		if int(c.body_a) >= len(w.bodies) || int(c.body_b) >= len(w.bodies) do continue
		ba := &w.bodies[c.body_a]
		bb := &w.bodies[c.body_b]
		if !ba.active || !bb.active do continue
		lo := min(c.body_a, c.body_b)
		hi := max(c.body_a, c.body_b)
		key := (u64(lo + 1) << 32) | u64(hi + 1)
		is_sens := ba.is_trigger || bb.is_trigger
		ev := SDF_Contact_Event{
			body_a  = ba.id,
			body_b  = bb.id,
			owner_a = ba.owner,
			owner_b = bb.owner,
		}
		if is_sens {
			if bb.is_trigger && !ba.is_trigger {
				ev.body_a, ev.body_b = bb.id, ba.id
				ev.owner_a, ev.owner_b = bb.owner, ba.owner
			}
			w._curr_sensor_pairs[key] = ev
		} else {
			w._curr_contact_pairs[key] = ev
		}
	}
}

sdf_finalize_contact_events :: proc(w: ^SDF_World) {
	if w == nil || !w.config.track_contact_events do return
	for key, ev in w._curr_contact_pairs {
		if key not_in w._prev_contact_pairs do append(&w.contact_begin, ev)
	}
	for key, ev in w._prev_contact_pairs {
		if key not_in w._curr_contact_pairs do append(&w.contact_end, ev)
	}
	for key, ev in w._curr_sensor_pairs {
		if key not_in w._prev_sensor_pairs do append(&w.sensor_begin, ev)
	}
	for key, ev in w._prev_sensor_pairs {
		if key not_in w._curr_sensor_pairs do append(&w.sensor_end, ev)
	}

	w._prev_contact_pairs, w._curr_contact_pairs = w._curr_contact_pairs, w._prev_contact_pairs
	w._prev_sensor_pairs, w._curr_sensor_pairs = w._curr_sensor_pairs, w._prev_sensor_pairs
}

sdf_update_contact_events :: proc(w: ^SDF_World) {
	if w == nil || !w.config.track_contact_events do return
	sdf_begin_contact_events(w)
	sdf_accumulate_contact_events(w)
	sdf_finalize_contact_events(w)
}

@(private = "file")
_predict_worker :: proc(s, e: int, raw: rawptr) {
	ctx := cast(^_Predict_Ctx)raw
	h := ctx.h
	for idx in s ..< e {
		bid := ctx.active_dyn_ids[idx]
		b := &ctx.bodies[bid]
		b.prev_pos = b.pos
		b.prev_rot = b.rot

		if b.body_type == .Dynamic {
			if b.use_gravity {
				eff_g := b.custom_gravity if b.has_custom_gravity else ctx.gravity
				b.vel += eff_g * (b.gravity_scale * h)
			}
			lin_damp := math.exp(-max(b.linear_damping, 0.0) * h)
			ang_damp := math.exp(-max(b.angular_damping, 0.0) * h)
			b.vel = _apply_dof_locks_vec(b.vel * lin_damp, b.dof_lock_pos)
			b.ang_vel = _apply_dof_locks_vec(b.ang_vel * ang_damp, b.dof_lock_rot)
			b.pos += b.vel * h
			w_len := linalg.length(b.ang_vel)
			if w_len > 1e-6 {
				dq := quaternion(x = b.ang_vel.x, y = b.ang_vel.y, z = b.ang_vel.z, w = f32(0)) * b.rot
				b.rot = _quat_add_scaled(b.rot, dq, 0.5 * h)
			}
			if !b.is_isotropic_inertia {
				sdf_update_body_inertia_world(b)
			}
		} else if b.body_type == .Kinematic {
			b.pos += b.vel * h
			w_len := linalg.length(b.ang_vel)
			if w_len > 1e-6 {
				dq := quaternion(x = b.ang_vel.x, y = b.ang_vel.y, z = b.ang_vel.z, w = f32(0)) * b.rot
				b.rot = _quat_add_scaled(b.rot, dq, 0.5 * h)
			}
		}
	}
}

@(private = "file")
_NP_Job_Ctx :: struct {
	bodies:         []SDF_Body,
	pairs:          []SDF_Body_Pair,
	pair_active:    []u8,
	record_active:  bool,
	margin:         f32,
	spec_margin:    f32,
	max_contacts:   int,
	batch_size:     int,
	allow_inner_mt: bool,
	batches:        [][dynamic]SDF_Contact,
	raw_scratches:  [][dynamic]SDF_Contact,
	raw_cnts:       []int,
}

@(private = "file")
_narrowphase_batch_worker :: proc(batch_idx, batch_end: int, raw: rawptr) {
	ctx := cast(^_NP_Job_Ctx)raw
	for bi in batch_idx ..< batch_end {
		s := bi * ctx.batch_size
		e := min(s + ctx.batch_size, len(ctx.pairs))
		out_list := &ctx.batches[bi]
		raw_scratch := &ctx.raw_scratches[bi]
		clear(out_list)
		rc_sum := 0
		for pi in s ..< e {
			pr := ctx.pairs[pi]
			a := &ctx.bodies[pr.a]
			b := &ctx.bodies[pr.b]
			rc := sdf_collide_pair(a, b, ctx.margin, ctx.max_contacts, raw_scratch, out_list, ctx.spec_margin, ctx.allow_inner_mt)
			rc_sum += rc
			if ctx.record_active {
				if rc > 0 || sdf_pair_is_near(a, b, 0.08) {
					ctx.pair_active[pi] = 1
				} else {
					ctx.pair_active[pi] = 0
				}
			}
		}
		ctx.raw_cnts[bi] = rc_sum
	}
}

sdf_gen_inv_mass :: #force_inline proc(b: ^SDF_Body, r, dir: [3]f32) -> f32 {
	if b == nil || b.body_type != .Dynamic || b.inv_mass <= 0 do return 0.0
	rn := linalg.cross(r, dir)
	if b.is_isotropic_inertia {
		return b.inv_mass + linalg.length2(rn) * b.inv_inertia_scalar
	}
	return b.inv_mass + linalg.dot(rn, b.inv_inertia_world * rn)
}

sdf_apply_pos_impulse :: #force_inline proc(b: ^SDF_Body, r, impulse: [3]f32) {
	if b == nil || b.body_type != .Dynamic || b.inv_mass <= 0 do return
	lin := _apply_dof_locks_vec(impulse * b.inv_mass, b.dof_lock_pos)
	b.pos += lin
	tau := linalg.cross(r, impulse)
	dw := _apply_dof_locks_vec(tau * b.inv_inertia_scalar if b.is_isotropic_inertia else (b.inv_inertia_world * tau), b.dof_lock_rot)
	if linalg.length2(dw) > 1e-16 {
		dq := quaternion(x = dw.x, y = dw.y, z = dw.z, w = f32(0)) * b.rot
		b.rot = _quat_add_scaled(b.rot, dq, 0.5)
	}
}

sdf_apply_ang_pos_impulse :: #force_inline proc(b: ^SDF_Body, ang_impulse: [3]f32) {
	if b == nil || b.body_type != .Dynamic || b.inv_mass <= 0 do return
	dw := _apply_dof_locks_vec(ang_impulse * b.inv_inertia_scalar if b.is_isotropic_inertia else (b.inv_inertia_world * ang_impulse), b.dof_lock_rot)
	if linalg.length2(dw) > 1e-16 {
		dq := quaternion(x = dw.x, y = dw.y, z = dw.z, w = f32(0)) * b.rot
		b.rot = _quat_add_scaled(b.rot, dq, 0.5)
	}
}

sdf_apply_vel_impulse :: #force_inline proc(b: ^SDF_Body, r, impulse: [3]f32) {
	if b == nil || b.body_type != .Dynamic || b.inv_mass <= 0 do return
	b.vel += _apply_dof_locks_vec(impulse * b.inv_mass, b.dof_lock_pos)
	tau := linalg.cross(r, impulse)
	b.ang_vel += _apply_dof_locks_vec(tau * b.inv_inertia_scalar if b.is_isotropic_inertia else (b.inv_inertia_world * tau), b.dof_lock_rot)
}

@(private = "file")
_solve_body_contact_pos_direct :: #force_inline proc(
	bodies:      []SDF_Body,
	c:           ^SDF_Solver_Contact,
	alpha_tilde: f32,
) {
	a := &bodies[c.body_a]
	b := &bodies[c.body_b]

	ra := sdf_quat_rotate(a.rot, c.local_a)
	rb := sdf_quat_rotate(b.rot, c.local_b)
	pa := a.pos + ra
	pb := b.pos + rb
	n := c.normal

	pen := c.penetration - linalg.dot(pa - pb, n)
	if pen <= 0.0 do return

	wa := sdf_gen_inv_mass(a, ra, n)
	wb := sdf_gen_inv_mass(b, rb, n)
	w_sum := wa + wb + alpha_tilde
	if w_sum <= 1e-9 do return

	d_lambda := (pen - alpha_tilde * c.lambda_n) / w_sum
	new_lambda := max(c.lambda_n + d_lambda, 0.0)
	d_lambda = new_lambda - c.lambda_n
	c.lambda_n = new_lambda

	if d_lambda > 0.0 {
		max_step_dp := f32(0.025)
		max_dl := max_step_dp / max(wa + wb, 1e-9)
		eff_dl := min(d_lambda, max_dl)
		imp := n * eff_dl
		sdf_apply_pos_impulse(a, ra,  imp)
		sdf_apply_pos_impulse(b, rb, -imp)
		if c.mu_s > 1e-5 {
			ra = sdf_quat_rotate(a.rot, c.local_a)
			rb = sdf_quat_rotate(b.rot, c.local_b)
			pa = a.pos + ra
			pb = b.pos + rb
		}
	}

	if c.mu_s > 1e-5 && c.lambda_n > 0.0 {
		dp := (pa - c.prev_pa) - (pb - c.prev_pb)
		dp_t := dp - n * linalg.dot(dp, n)
		dp_t_len := linalg.length(dp_t)
		if dp_t_len > 1e-6 {
			t_dir := dp_t / dp_t_len
			wt := sdf_gen_inv_mass(a, ra, t_dir) + sdf_gen_inv_mass(b, rb, t_dir)
			if wt > 1e-9 {
				d_lt := dp_t_len / wt
				if d_lt < c.mu_s * c.lambda_n {
					f_imp := -t_dir * d_lt
					sdf_apply_pos_impulse(a, ra,  f_imp)
					sdf_apply_pos_impulse(b, rb, -f_imp)
				}
			}
		}
	}
}

@(private = "file")
_solve_body_contact_vel_direct :: #force_inline proc(
	bodies:      []SDF_Body,
	c:           ^SDF_Solver_Contact,
	h:           f32,
	inv_h:       f32,
	rest_thresh: f32,
) {
	if c.lambda_n <= 0.0 do return
	a := &bodies[c.body_a]
	b := &bodies[c.body_b]

	ra := sdf_quat_rotate(a.rot, c.local_a)
	rb := sdf_quat_rotate(b.rot, c.local_b)
	n := c.normal
	jn := c.lambda_n * inv_h // Normal velocity impulse (kg*m/s) = (lambda_pos / h^2) * h

	v_rel := (a.vel + linalg.cross(a.ang_vel, ra)) - (b.vel + linalg.cross(b.ang_vel, rb))
	vn := linalg.dot(v_rel, n)
	vt := v_rel - n * vn
	vt_len := linalg.length(vt)

	if vt_len > 1e-5 && c.mu_d > 1e-5 {
		t_dir := vt / vt_len
		wt := sdf_gen_inv_mass(a, ra, t_dir) + sdf_gen_inv_mass(b, rb, t_dir)
		if wt > 1e-9 {
			max_jt := c.mu_d * jn
			j_mag := min(vt_len / wt, max_jt)
			f_imp := -t_dir * j_mag
			sdf_apply_vel_impulse(a, ra,  f_imp)
			sdf_apply_vel_impulse(b, rb, -f_imp)
		}
	}

	if c.restitution > 1e-4 && -c.pre_rel_vn > rest_thresh {
		v_rel2 := (a.vel + linalg.cross(a.ang_vel, ra)) - (b.vel + linalg.cross(b.ang_vel, rb))
		vn2 := linalg.dot(v_rel2, n)
		target_vn := -c.restitution * c.pre_rel_vn
		dv_n := target_vn - vn2
		if dv_n > 0.0 {
			wn := sdf_gen_inv_mass(a, ra, n) + sdf_gen_inv_mass(b, rb, n)
			if wn > 1e-9 {
				imp_n := n * (dv_n / wn)
				sdf_apply_vel_impulse(a, ra,  imp_n)
				sdf_apply_vel_impulse(b, rb, -imp_n)
			}
		}
	}
}

@(private = "file")
_MAX_SLABS :: 16

@(private = "file")
_Slab_Job_Ctx :: struct {
	bodies:      []SDF_Body,
	contacts:    []SDF_Solver_Contact,
	offsets:     [_MAX_SLABS]int,
	counts:      [_MAX_SLABS]int,
	parity:      int, // 0 = even slabs (0,2,4..), 1 = odd slabs (1,3,5..)
	alpha_tilde: f32,
	h:           f32,
	inv_h:       f32,
	rest_thresh: f32,
	phase:       int, // 0 = pos, 1 = vel
}

@(private = "file")
_slab_worker :: proc(s_idx, e_idx: int, raw: rawptr) {
	ctx := cast(^_Slab_Job_Ctx)raw
	for k in s_idx ..< e_idx {
		slab := k * 2 + ctx.parity
		cnt := ctx.counts[slab]
		if cnt == 0 do continue
		off := ctx.offsets[slab]
		if ctx.phase == 0 {
			for ci in off ..< off + cnt {
				_solve_body_contact_pos_direct(ctx.bodies, &ctx.contacts[ci], ctx.alpha_tilde)
			}
		} else {
			for ci in off ..< off + cnt {
				_solve_body_contact_vel_direct(ctx.bodies, &ctx.contacts[ci], ctx.h, ctx.inv_h, ctx.rest_thresh)
			}
		}
	}
}

@(private = "file")
_derive_vel_worker :: proc(s, e: int, raw: rawptr) {
	ctx := cast(^_Predict_Ctx)raw
	inv_h := 1.0 / ctx.h
	for idx in s ..< e {
		bid := ctx.active_dyn_ids[idx]
		b := &ctx.bodies[bid]
		if b.body_type != .Dynamic do continue
		dv := (b.pos - b.prev_pos) * inv_h
		max_v :: f32(120.0)
		if linalg.length2(dv) > max_v * max_v {
			dv = linalg.normalize0(dv) * max_v
		}
		b.vel = dv
		dq := b.rot * conj(b.prev_rot)
		w_xyz := [3]f32{imag(dq), jmag(dq), kmag(dq)}
		if real(dq) < 0 {
			w_xyz = -w_xyz
		}
		ang := w_xyz * (2.0 * inv_h)
		max_w :: f32(48.0)
		if linalg.length2(ang) > max_w * max_w {
			ang = linalg.normalize0(ang) * max_w
		}
		b.ang_vel = ang
	}
}

@(private = "file")
_build_solver_contacts :: proc(w: ^SDF_World) {
	clear(&w._solver_contacts)
	for &c in w.contacts {
		a := &w.bodies[c.body_a]
		b := &w.bodies[c.body_b]
		if a.is_trigger || b.is_trigger do continue
		if a.sleeping && a.body_type == .Dynamic do sdf_reset_body_sleep_state(a)
		if b.sleeping && b.body_type == .Dynamic do sdf_reset_body_sleep_state(b)
		if c.penetration > -0.002 {
			a.sleep_in_contact = true
			b.sleep_in_contact = true
		}

		ra := sdf_quat_rotate(a.rot, c.local_a)
		rb := sdf_quat_rotate(b.rot, c.local_b)
		va := a.vel + linalg.cross(a.ang_vel, ra)
		vb := b.vel + linalg.cross(b.ang_vel, rb)

		append(&w._solver_contacts, SDF_Solver_Contact{
			body_a      = c.body_a,
			body_b      = c.body_b,
			local_a     = c.local_a,
			local_b     = c.local_b,
			normal      = c.normal,
			penetration = c.penetration,
			prev_pa     = a.prev_pos + sdf_quat_rotate(a.prev_rot, c.local_a),
			prev_pb     = b.prev_pos + sdf_quat_rotate(b.prev_rot, c.local_b),
			lambda_n    = 0.0,
			pre_rel_vn  = linalg.dot(va - vb, c.normal),
			mu_s        = math.sqrt(max(a.static_friction, 0.0) * max(b.static_friction, 0.0)),
			mu_d        = math.sqrt(max(a.dynamic_friction, 0.0) * max(b.dynamic_friction, 0.0)),
			restitution = max(a.restitution, b.restitution),
		})
	}
}

@(private = "file")
_body_bound_radius :: #force_inline proc(b: ^SDF_Body) -> f32 {
	r := f32(0.0)
	#partial switch b.shape.kind {
	case .Sphere:
		r = b.shape.radius
	case .Box:
		r = linalg.length(b.shape.half_extents)
	case .CSG_Convex:
		if b.shape.convex != nil && b.shape.convex.bound_radius > 1e-4 {
			r = b.shape.convex.bound_radius
		} else {
			r = 0.5 * linalg.length(b.shape.local_aabb_max - b.shape.local_aabb_min)
		}
	case:
		r = 0.5 * linalg.length(b.shape.local_aabb_max - b.shape.local_aabb_min)
	}
	return max(r, f32(0.05))
}

@(private = "file")
_quat_angle_between :: #force_inline proc(a, b: quaternion128) -> f32 {
	dq := a * conj(b)
	v := [3]f32{imag(dq), jmag(dq), kmag(dq)}
	return 2.0 * math.atan2(linalg.length(v), abs(real(dq)))
}

// Shared anti-tilt & chatter-settling sleep evaluation used by both SI and XPBD solvers.
// Prevents mid-air sleep, prevents slow-tipping monoliths from freezing mid-tilt via bounding-radius
// surface speed, displacement anchors, and angular-acceleration checks, and damps zero-net-motion
// micro-oscillations on thin slivers inside their rest pocket.
sdf_update_world_sleep_states :: proc(w: ^SDF_World, eff_dt, substep_h: f32, is_si: bool) -> (active_cnt, sleep_cnt: int) {
	grav_len := linalg.length(w.config.gravity)
	lin_lim := math.sqrt(max(w.config.sleep_lin_vel_sq, f32(1e-6)))
	ang_lim := math.sqrt(max(w.config.sleep_ang_vel_sq, f32(1e-6)))
	inv_h := 1.0 / max(substep_h, f32(1e-4))
	inv_h2 := inv_h * inv_h

	for &b in w.bodies {
		if !b.active || b.body_type != .Dynamic do continue
		if b.sleeping {
			sleep_cnt += 1
			continue
		}
		active_cnt += 1
		v2 := linalg.length2(b.vel)
		w2 := linalg.length2(b.ang_vel)
		eff_v2 := v2
		eff_w2 := w2
		if is_si && b.sleep_in_contact {
			disp_v2 := linalg.length2(b.pos - b.prev_pos) * inv_h2
			eff_v2 = min(v2, disp_v2)
			step_ang := _quat_angle_between(b.rot, b.prev_rot)
			disp_w := step_ang * inv_h
			eff_w2 = min(w2, disp_w * disp_w)
		}

		r_body := _body_bound_radius(&b)
		surf_spd := math.sqrt(eff_v2) + math.sqrt(eff_w2) * r_body
		max_surf := lin_lim + ang_lim * min(r_body, f32(0.75))
		eff_grav_len := linalg.length(b.custom_gravity) if b.has_custom_gravity else grav_len
		needs_support := b.use_gravity && b.gravity_scale > 0.01 && eff_grav_len > 0.1

		if !b.sleep_anchor_valid {
			b.sleep_anchor_pos = b.pos
			b.sleep_anchor_rot = b.rot
			b.sleep_anchor_valid = true
			b.sleep_timer = 0
		} else {
			pos_disp := linalg.length(b.pos - b.sleep_anchor_pos)
			ang_disp := _quat_angle_between(b.rot, b.sleep_anchor_rot)
			max_pt_disp := pos_disp + ang_disp * r_body
			anchor_tol := clamp(lin_lim * w.config.sleep_delay, f32(0.015), f32(0.025))
			inside_anchor := max_pt_disp <= anchor_tol && ang_disp <= 0.045

			w_same_dir := linalg.dot(b.ang_vel, b.sleep_prev_w) > 0.0
			ang_accel := w_same_dir && eff_w2 > max(b.sleep_prev_w2 * 1.08, w.config.sleep_ang_vel_sq * 0.85)
			lin_accel := eff_v2 > max(b.sleep_prev_v2 * 1.15, w.config.sleep_lin_vel_sq)
			accelerating := ang_accel || lin_accel

			if !inside_anchor || surf_spd > max_surf * 3.0 {
				b.sleep_timer = 0
				b.sleep_anchor_pos = b.pos
				b.sleep_anchor_rot = b.rot
			} else if needs_support && !b.sleep_in_contact {
				if eff_v2 > w.config.sleep_lin_vel_sq {
					b.sleep_timer = 0
					b.sleep_anchor_pos = b.pos
					b.sleep_anchor_rot = b.rot
				}
			} else if !accelerating && eff_v2 < w.config.sleep_lin_vel_sq && eff_w2 < w.config.sleep_ang_vel_sq && surf_spd < max_surf {
				if is_si && b.sleep_in_contact && w2 > eff_w2 * 4.0 && !w_same_dir {
					b.vel *= 0.85
					b.ang_vel *= 0.75
				}
				b.sleep_timer += eff_dt
			} else if is_si && b.sleep_in_contact && eff_v2 < w.config.sleep_lin_vel_sq * 6.0 && surf_spd < max_surf * 2.5 {
				if linalg.dot(b.ang_vel, b.sleep_prev_w) <= 0.0 {
					b.vel *= 0.80
					b.ang_vel *= 0.65
					b.sleep_timer += eff_dt * 0.75
				}
			} else if !is_si && b.sleep_in_contact && eff_v2 < w.config.sleep_lin_vel_sq * 4.0 && surf_spd < max_surf * 2.0 {
				if !accelerating && linalg.dot(b.ang_vel, b.sleep_prev_w) <= 0.05 {
					b.vel *= 0.85
					b.ang_vel *= 0.78
					b.sleep_timer += eff_dt * 0.75
				}
			} else {
				b.sleep_timer = 0
			}

			if b.sleep_timer >= w.config.sleep_delay && (!needs_support || b.sleep_in_contact) {
				b.sleeping = true
				b.vel = {0, 0, 0}
				b.ang_vel = {0, 0, 0}
				b.sleep_anchor_valid = false
				sleep_cnt += 1
				active_cnt -= 1
			}
		}

		b.sleep_prev_v2 = eff_v2
		b.sleep_prev_w2 = eff_w2
		b.sleep_prev_w = b.ang_vel
	}
	return
}

// Advances `SDF_World` by `dt` seconds using Substepped XPBD.
sdf_world_step :: proc(w: ^SDF_World, dt: f32) {
	if w == nil || dt <= 0 do return
	t_step0 := time.tick_now()

	eff_dt := min(dt, 1.0 / 30.0)
	base_substeps := max(w.config.substeps, 1)
	grav_len := linalg.length(w.config.gravity)
	n_bodies := len(w.bodies)

	// Ensure joints wake connected bodies before building active indirection list
	active_joints := 0
	for &j in w.joints {
		if !j.active || j.broken do continue
		active_joints += 1
		if int(j.body_a) < n_bodies && w.bodies[j.body_a].sleeping && w.bodies[j.body_a].body_type == .Dynamic {
			sdf_reset_body_sleep_state(&w.bodies[j.body_a])
		}
		if j.body_b != SDF_INVALID_BODY && int(j.body_b) < n_bodies && w.bodies[j.body_b].sleeping && w.bodies[j.body_b].body_type == .Dynamic {
			sdf_reset_body_sleep_state(&w.bodies[j.body_b])
		}
	}

	// Build contiguous active dynamic/kinematic indirection slice + compute max speed for adaptive substeps
	clear(&w._active_dyn_ids)
	max_v2 := f32(0.0)
	has_concave_dyn := false
	has_faker_dyn := false
	has_non_faker_concave_dyn := false
	sleep_cnt_scan := 0
	for &b in w.bodies {
		if !b.active || b.body_type == .Static do continue
		if b.sleeping {
			if b.body_type == .Dynamic do sleep_cnt_scan += 1
			continue
		}
		b.sleep_in_contact = false
		append(&w._active_dyn_ids, b.id)
		k := b.shape.kind
		if k == .Faker_Mesh {
			has_concave_dyn = true
			has_faker_dyn = true
		} else if k == .Mesh_SDF || k == .Voxel_Grid {
			has_concave_dyn = true
			has_non_faker_concave_dyn = true
		} else if k == .Compound && b.shape.compound != nil {
			for &sub in b.shape.compound.subs {
				sk := sub.shape.kind
				if sk == .Faker_Mesh {
					has_concave_dyn = true
					has_faker_dyn = true
				} else if sk == .Mesh_SDF || sk == .Voxel_Grid {
					has_concave_dyn = true
					has_non_faker_concave_dyn = true
					break
				}
			}
		}
		v2 := linalg.length2(b.vel)
		if v2 > max_v2 do max_v2 = v2
	}
	act_n := len(w._active_dyn_ids)
	active_cables := sdf_count_active_cables(w)

	// Zero-cost all-sleeping world early-out
	if act_n == 0 && active_joints == 0 && len(w.particles) == 0 && active_cables == 0 {
		clear(&w.broadphase_pairs)
		clear(&w.contacts)
		clear(&w.contact_begin)
		clear(&w.contact_end)
		clear(&w.sensor_begin)
		clear(&w.sensor_end)
		w.stats = SDF_Step_Stats{
			step_ms          = time.duration_milliseconds(time.tick_since(t_step0)),
			active_bodies    = 0,
			sleeping_bodies  = sleep_cnt_scan,
			active_particles = 0,
			active_joints    = 0,
			active_cables    = 0,
		}
		return
	}

	use_burst := w.config.use_multithreading && act_n >= 64
	if use_burst do core.job_burst_begin()
	defer if use_burst do core.job_burst_end()

	t_bp0 := time.tick_now()
	sdf_broadphase_collect_pairs(w, eff_dt)
	bp_ms := time.duration_milliseconds(time.tick_since(t_bp0))

	if w.config.use_linearized_solver && !has_concave_dyn && active_joints == 0 && len(w.particles) == 0 {
		sdf_step_world_si(w, eff_dt, bp_ms, active_joints, t_step0)
		return
	}

	eff_substeps := base_substeps
	if w.config.adaptive_substeps && !has_concave_dyn && active_joints == 0 && len(w.particles) == 0 && len(w.broadphase_pairs) > 0 {
		if max_v2 < 0.35 * 0.35 {
			eff_substeps = max(base_substeps / 2, 2)
		} else if max_v2 < 1.5 * 1.5 {
			eff_substeps = max(base_substeps - 1, 2)
		}
	} else if has_faker_dyn && !has_non_faker_concave_dyn && active_joints == 0 && len(w.particles) == 0 && len(w.broadphase_pairs) > 0 {
		if max_v2 < 0.5 * 0.5 {
			eff_substeps = min(base_substeps, 3)
		} else if max_v2 < 2.0 * 2.0 {
			eff_substeps = min(base_substeps, 4)
		}
	}
	h := eff_dt / f32(eff_substeps)

	np_ms := f64(0)
	sol_ms := f64(0)
	last_raw_contacts := 0
	last_reduced_contacts := 0
	last_islands := 0
	spec_reused := false

	spec_m := w.config.speculative_margin if w.config.speculative_narrowphase else f32(0.0)
	sdf_begin_contact_events(w)

	for sub in 0 ..< eff_substeps {
		// 1. Predict poses (active bodies + particles)
		t_s0 := time.tick_now()
		pred_ctx := _Predict_Ctx{
			bodies         = w.bodies[:],
			active_dyn_ids = w._active_dyn_ids[:],
			gravity        = w.config.gravity,
			h              = h,
		}
		if act_n > 0 {
			if w.config.use_multithreading && act_n >= 64 {
				core.job_parallel_for(act_n, 32, _predict_worker, &pred_ctx)
			} else {
				_predict_worker(0, act_n, &pred_ctx)
			}
		}
		sdf_particles_predict(w, h)
		sol_ms += time.duration_milliseconds(time.tick_since(t_s0))

		// 2. Narrowphase contact generation with substep active-pair pruning
		t_np0 := time.tick_now()
		run_np := !w.config.speculative_narrowphase || sub == 0
		if run_np {
			clear(&w.contacts)
			pairs_slice := w.broadphase_pairs[:] if sub == 0 else w._np_active_pairs[:]
			pair_n := len(pairs_slice)
			raw_sum := 0
			record_act := (sub == 0) && !w.config.speculative_narrowphase && (eff_substeps > 1) && (pair_n > 0)
			if record_act && len(w._np_pair_active) < pair_n {
				resize(&w._np_pair_active, pair_n)
			}
			if pair_n > 0 {
				batch_sz := pair_n
				if w.config.use_multithreading && pair_n >= 16 {
					batch_sz = clamp(pair_n / 16, 4, 64)
				}
				num_batches := (pair_n + batch_sz - 1) / batch_sz
				for len(w._np_batches) < num_batches {
					append(&w._np_batches, make([dynamic]SDF_Contact, 0, 128, w.bodies.allocator))
				}
				for len(w._np_raw_scratch) < num_batches {
					append(&w._np_raw_scratch, make([dynamic]SDF_Contact, 0, 64, w.bodies.allocator))
				}
				if len(w._np_raw_cnts) < num_batches {
					resize(&w._np_raw_cnts, num_batches)
				}
				np_ctx := _NP_Job_Ctx{
					bodies         = w.bodies[:],
					pairs          = pairs_slice,
					pair_active    = w._np_pair_active[:],
					record_active  = record_act,
					margin         = w.config.contact_margin,
					spec_margin    = spec_m,
					max_contacts   = w.config.max_contacts_per_pair,
					batch_size     = batch_sz,
					allow_inner_mt = (num_batches == 1 && w.config.use_multithreading),
					batches        = w._np_batches[:num_batches],
					raw_scratches  = w._np_raw_scratch[:num_batches],
					raw_cnts       = w._np_raw_cnts[:num_batches],
				}
				if w.config.use_multithreading && num_batches >= 2 {
					core.job_parallel_for(num_batches, 1, _narrowphase_batch_worker, &np_ctx)
				} else {
					_narrowphase_batch_worker(0, num_batches, &np_ctx)
				}
				for bi in 0 ..< num_batches {
					raw_sum += w._np_raw_cnts[bi]
					append(&w.contacts, ..w._np_batches[bi][:])
				}
				if record_act {
					clear(&w._np_active_pairs)
					for pi in 0 ..< pair_n {
						if w._np_pair_active[pi] != 0 {
							append(&w._np_active_pairs, pairs_slice[pi])
						}
					}
				}
			} else if sub == 0 {
				clear(&w._np_active_pairs)
			}
			last_raw_contacts = raw_sum
			last_reduced_contacts = len(w.contacts)
		} else {
			spec_reused = true
		}
		sdf_accumulate_contact_events(w)
		np_ms += time.duration_milliseconds(time.tick_since(t_np0))

		// 3. Direct Zero-Copy XPBD Solver
		//    - Serial direct Gauss-Seidel when `sc_n < 1024` (0 thread barriers, 0 copies)
		//    - 2-Pass Even/Odd Spatial-Slab Parallel Gauss-Seidel when `sc_n >= 1024` (only 2 barriers/iter!)
		t_sol0 := time.tick_now()
		if len(w.contacts) > 0 {
			_build_solver_contacts(w)
			sc_n := len(w._solver_contacts)
			if sc_n > 0 {
				bodies := w.bodies[:]
				alpha_tilde := w.config.compliance / (h * h)
				pos_iters := max(w.config.pos_iterations, 1)
				inv_h := 1.0 / h
				rest_thresh := 2.0 * grav_len * h

				used_slabs := false
				if w.config.use_multithreading && sc_n >= 1024 && act_n >= 64 {
					ax := w._sap_axis
					min_ax := f32(1e30)
					max_ax := f32(-1e30)
					max_diam := f32(0.1)
					for bid in w._active_dyn_ids {
						b := &bodies[bid]
						p := b.pos[ax]
						if p < min_ax do min_ax = p
						if p > max_ax do max_ax = p
						d := b.world_aabb_max[ax] - b.world_aabb_min[ax]
						if d > max_diam do max_diam = d
					}
					span := max_ax - min_ax
					if span > max_diam * 2.8 {
						slab_h := max(max_diam * 1.35, span / f32(_MAX_SLABS - 1))
						num_slabs := clamp(int(math.ceil(span / slab_h)) + 1, 2, _MAX_SLABS - 1)
						overflow_slab := num_slabs // max index <= _MAX_SLABS - 1
						if num_slabs >= 4 {
							used_slabs = true
							if len(w._contact_color) < sc_n do resize(&w._contact_color, sc_n)
							if len(w._colored_contacts) < sc_n do resize(&w._colored_contacts, sc_n)

							slab_counts: [_MAX_SLABS]int
							sc := w._solver_contacts[:]
							inv_slab := 1.0 / slab_h
							for ci in 0 ..< sc_n {
								c := &sc[ci]
								ba := &bodies[c.body_a]
								bb := &bodies[c.body_b]
								da := ba.body_type == .Dynamic && ba.inv_mass > 0.0
								db := bb.body_type == .Dynamic && bb.inv_mass > 0.0
								slab_id := overflow_slab
								if da && db {
									sa := clamp(int((ba.pos[ax] - min_ax) * inv_slab), 0, num_slabs - 1)
									sb := clamp(int((bb.pos[ax] - min_ax) * inv_slab), 0, num_slabs - 1)
									diff_s := sa - sb
									if diff_s >= -1 && diff_s <= 1 {
										slab_id = min(sa, sb)
									}
								} else if da {
									slab_id = clamp(int((ba.pos[ax] - min_ax) * inv_slab), 0, num_slabs - 1)
								} else if db {
									slab_id = clamp(int((bb.pos[ax] - min_ax) * inv_slab), 0, num_slabs - 1)
								}
								w._contact_color[ci] = u8(slab_id)
								slab_counts[slab_id] += 1
							}

							slab_offsets: [_MAX_SLABS]int
							slab_cursor: [_MAX_SLABS]int
							off := 0
							for si in 0 ..= overflow_slab {
								slab_offsets[si] = off
								slab_cursor[si] = off
								off += slab_counts[si]
							}
							last_islands = num_slabs

							cc := w._colored_contacts[:sc_n]
							for ci in 0 ..< sc_n {
								si := w._contact_color[ci]
								dst_i := slab_cursor[si]
								cc[dst_i] = sc[ci]
								slab_cursor[si] = dst_i + 1
							}

							even_cnt := (num_slabs + 1) / 2
							odd_cnt := num_slabs / 2
							slab_ctx := _Slab_Job_Ctx{
								bodies      = bodies,
								contacts    = cc,
								offsets     = slab_offsets,
								counts      = slab_counts,
								alpha_tilde = alpha_tilde,
								h           = h,
								inv_h       = inv_h,
								rest_thresh = rest_thresh,
								phase       = 0,
							}

							for _ in 0 ..< pos_iters {
								slab_ctx.parity = 0
								if even_cnt >= 2 {
									core.job_parallel_for(even_cnt, 1, _slab_worker, &slab_ctx)
								} else {
									_slab_worker(0, even_cnt, &slab_ctx)
								}
								slab_ctx.parity = 1
								if odd_cnt >= 2 {
									core.job_parallel_for(odd_cnt, 1, _slab_worker, &slab_ctx)
								} else {
									_slab_worker(0, odd_cnt, &slab_ctx)
								}
								if slab_counts[overflow_slab] > 0 {
									ov_o := slab_offsets[overflow_slab]
									for ci in ov_o ..< ov_o + slab_counts[overflow_slab] {
										_solve_body_contact_pos_direct(bodies, &cc[ci], alpha_tilde)
									}
								}
							}

							sdf_solve_joints_positional(w, h)
							sdf_particles_solve(w, h)

							if act_n > 0 {
								if act_n >= 64 {
									core.job_parallel_for(act_n, 32, _derive_vel_worker, &pred_ctx)
								} else {
									_derive_vel_worker(0, act_n, &pred_ctx)
								}
							}
							sdf_particles_derive_vel(w, h)

							slab_ctx.phase = 1
							slab_ctx.parity = 0
							if even_cnt >= 2 {
								core.job_parallel_for(even_cnt, 1, _slab_worker, &slab_ctx)
							} else {
								_slab_worker(0, even_cnt, &slab_ctx)
							}
							slab_ctx.parity = 1
							if odd_cnt >= 2 {
								core.job_parallel_for(odd_cnt, 1, _slab_worker, &slab_ctx)
							} else {
								_slab_worker(0, odd_cnt, &slab_ctx)
							}
							if slab_counts[overflow_slab] > 0 {
								ov_o := slab_offsets[overflow_slab]
								for ci in ov_o ..< ov_o + slab_counts[overflow_slab] {
									_solve_body_contact_vel_direct(bodies, &cc[ci], h, inv_h, rest_thresh)
								}
							}
						}
					}
				}

				if !used_slabs {
					last_islands = 1
					sc := w._solver_contacts[:sc_n]
					for _ in 0 ..< pos_iters {
						for ci in 0 ..< sc_n {
							_solve_body_contact_pos_direct(bodies, &sc[ci], alpha_tilde)
						}
					}
					sdf_solve_joints_positional(w, h)
					sdf_particles_solve(w, h)
					if act_n > 0 {
						_derive_vel_worker(0, act_n, &pred_ctx)
					}
					sdf_particles_derive_vel(w, h)
					for ci in 0 ..< sc_n {
						_solve_body_contact_vel_direct(bodies, &sc[ci], h, inv_h, rest_thresh)
					}
				}
			} else {
				sdf_solve_joints_positional(w, h)
				sdf_particles_solve(w, h)
				if act_n > 0 do _derive_vel_worker(0, act_n, &pred_ctx)
				sdf_particles_derive_vel(w, h)
			}
		} else {
			sdf_solve_joints_positional(w, h)
			sdf_particles_solve(w, h)
			if act_n > 0 {
				if w.config.use_multithreading && act_n >= 64 {
					core.job_parallel_for(act_n, 32, _derive_vel_worker, &pred_ctx)
				} else {
					_derive_vel_worker(0, act_n, &pred_ctx)
				}
			}
			sdf_particles_derive_vel(w, h)
		}
		sol_ms += time.duration_milliseconds(time.tick_since(t_sol0))
	}

	// 4. Emit contact events & finalize kinematic targets & update sleeping state
	sdf_finalize_contact_events(w)
	for &b in w.bodies {
		if b.active && b.body_type == .Kinematic && b.has_kinematic_target {
			b.pos = b.kinematic_target_pos
			b.rot = b.kinematic_target_rot
			b.vel = {0, 0, 0}
			b.ang_vel = {0, 0, 0}
			b.has_kinematic_target = false
			sdf_update_body_world_aabb(&b)
		}
	}
	active_cables = sdf_step_cables(w, eff_dt)
	active_cnt, sleep_cnt := sdf_update_world_sleep_states(w, eff_dt, h, false)

	active_p := 0
	for &p in w.particles {
		if p.active do active_p += 1
	}

	w.stats = SDF_Step_Stats{
		step_ms            = time.duration_milliseconds(time.tick_since(t_step0)),
		broadphase_ms      = bp_ms,
		narrowphase_ms     = np_ms,
		solver_ms          = sol_ms,
		broadphase_pairs   = len(w.broadphase_pairs),
		raw_contacts       = last_raw_contacts,
		reduced_contacts   = last_reduced_contacts,
		active_bodies      = active_cnt,
		sleeping_bodies    = sleep_cnt,
		active_particles   = active_p,
		active_joints      = active_joints,
		active_cables      = active_cables,
		islands            = last_islands,
		speculative_reused = spec_reused,
	}
}

sdf_world_wake_in_aabb :: proc(w: ^SDF_World, bmin, bmax: [3]f32) {
	if w == nil do return
	for &b in w.bodies {
		if !b.active || b.body_type != .Dynamic || !b.sleeping do continue
		if b.world_aabb_max.x >= bmin.x && b.world_aabb_min.x <= bmax.x &&
		   b.world_aabb_max.y >= bmin.y && b.world_aabb_min.y <= bmax.y &&
		   b.world_aabb_max.z >= bmin.z && b.world_aabb_min.z <= bmax.z {
			sdf_reset_body_sleep_state(&b)
		}
	}
}

sdf_world_total_kinetic_energy :: proc(w: ^SDF_World) -> f32 {
	if w == nil do return 0
	ke := f32(0)
	for &b in w.bodies {
		if !b.active || b.body_type != .Dynamic || b.inv_mass <= 0 do continue
		m := 1.0 / b.inv_mass
		ke += 0.5 * m * linalg.length2(b.vel)
	}
	return ke
}
