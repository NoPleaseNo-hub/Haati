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
	len2 := real(nq) * real(nq) + imag(nq) * imag(nq) + jmag(nq) * jmag(nq) + kmag(nq) * kmag(nq)
	if len2 < 1e-12 || math.is_nan(len2) || math.is_inf(len2, 0) {
		return q
	}
	return linalg.quaternion_normalize(nq)
}

// Wakes a sleeping dynamic body during constraint solving, refreshes its previous pose
// & world inertia, and registers `b.id` in `w._active_dyn_ids` so velocity derivation
// and subsequent substeps integrate it cleanly.
sdf_wake_body_active :: proc(w: ^SDF_World, b: ^SDF_Body) {
	if w == nil || b == nil || !b.active || b.body_type != .Dynamic do return
	was_sleeping := b.sleeping
	sdf_reset_body_sleep_state(b)
	if was_sleeping {
		b.prev_pos = b.pos
		b.prev_rot = b.rot
		sdf_update_body_inertia_world(b)
		for existing in w._active_dyn_ids {
			if existing == b.id do return
		}
		append(&w._active_dyn_ids, b.id)
	}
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
		if c.penetration <= 0.0 do continue
		if int(c.body_a) >= len(w.bodies) || int(c.body_b) >= len(w.bodies) do continue
		ba := &w.bodies[c.body_a]
		bb := &w.bodies[c.body_b]
		if !ba.active || !bb.active do continue
		lo := min(c.body_a, c.body_b)
		hi := max(c.body_a, c.body_b)
		key := (u64(lo + 1) << 32) | u64(hi + 1)
		is_sens := c.is_sensor || ba.is_trigger || bb.is_trigger

		ra := c.point_world - ba.pos
		rb := c.point_world - bb.pos
		va := ba.vel + linalg.cross(ba.ang_vel, ra)
		vb := bb.vel + linalg.cross(bb.ang_vel, rb)
		rel_v := va - vb

		ev := SDF_Contact_Event{
			body_a       = ba.id,
			body_b       = bb.id,
			owner_a      = ba.owner,
			owner_b      = bb.owner,
			point        = c.point_world,
			normal       = c.normal,
			rel_velocity = rel_v,
			impulse      = 0.0,
			penetration  = c.penetration,
			channel_a    = u8(ba.channel),
			channel_b    = u8(bb.channel),
		}
		if is_sens {
			swap_ab := c.trigger_is_b || (bb.is_trigger && !ba.is_trigger)
			if swap_ab {
				ev.body_a, ev.body_b = bb.id, ba.id
				ev.owner_a, ev.owner_b = bb.owner, ba.owner
				ev.channel_a, ev.channel_b = u8(bb.channel), u8(ba.channel)
				ev.normal = -ev.normal
				ev.rel_velocity = -ev.rel_velocity
			}
			if prev, exists := w._curr_sensor_pairs[key]; exists {
				if ev.penetration > prev.penetration {
					w._curr_sensor_pairs[key] = ev
				}
			} else {
				w._curr_sensor_pairs[key] = ev
			}
		} else {
			if prev, exists := w._curr_contact_pairs[key]; exists {
				if ev.penetration > prev.penetration {
					ev.impulse = max(ev.impulse, prev.impulse)
					w._curr_contact_pairs[key] = ev
				}
			} else {
				w._curr_contact_pairs[key] = ev
			}
		}
	}
}

sdf_record_contact_impulse :: #force_inline proc(
	w:          ^SDF_World,
	body_a:     u32,
	body_b:     u32,
	impulse_ns: f32,
	point:      [3]f32 = {},
	normal:     [3]f32 = {0, 1, 0},
) {
	if w == nil || !w.config.track_contact_events || impulse_ns <= 0.0 do return
	lo := min(body_a, body_b)
	hi := max(body_a, body_b)
	key := (u64(lo + 1) << 32) | u64(hi + 1)
	if ev, ok := &w._curr_contact_pairs[key]; ok {
		if impulse_ns > ev.impulse {
			ev.impulse = impulse_ns
		}
		return
	}
	// Speculative CCD stops resolve non-zero normal impulse even at `penetration <= 0`:
	// promote them into `_curr_contact_pairs` so high-speed impacts never drop `OnHit`.
	if impulse_ns > 1e-4 && int(body_a) < len(w.bodies) && int(body_b) < len(w.bodies) {
		ba := &w.bodies[body_a]
		bb := &w.bodies[body_b]
		if ba.active && bb.active && !ba.is_trigger && !bb.is_trigger {
			ra := point - ba.pos
			rb := point - bb.pos
			rel_v := (ba.vel + linalg.cross(ba.ang_vel, ra)) - (bb.vel + linalg.cross(bb.ang_vel, rb))
			w._curr_contact_pairs[key] = SDF_Contact_Event{
				body_a       = ba.id,
				body_b       = bb.id,
				owner_a      = ba.owner,
				owner_b      = bb.owner,
				point        = point,
				normal       = normal,
				rel_velocity = rel_v,
				impulse      = impulse_ns,
				penetration  = 0.0,
				channel_a    = u8(ba.channel),
				channel_b    = u8(bb.channel),
			}
		}
	}
}

@(private = "file")
_pair_still_sleeping_overlap :: #force_inline proc(w: ^SDF_World, ev: SDF_Contact_Event) -> bool {
	if int(ev.body_a) >= len(w.bodies) || int(ev.body_b) >= len(w.bodies) do return false
	ba := &w.bodies[ev.body_a]
	bb := &w.bodies[ev.body_b]
	if !ba.active || !bb.active do return false
	a_still := (ba.body_type == .Static) || (ba.body_type == .Dynamic && ba.sleeping)
	b_still := (bb.body_type == .Static) || (bb.body_type == .Dynamic && bb.sleeping)
	if !a_still || !b_still do return false
	pad :: f32(0.02)
	return ba.world_aabb_min.x - pad <= bb.world_aabb_max.x && ba.world_aabb_max.x + pad >= bb.world_aabb_min.x &&
	       ba.world_aabb_min.y - pad <= bb.world_aabb_max.y && ba.world_aabb_max.y + pad >= bb.world_aabb_min.y &&
	       ba.world_aabb_min.z - pad <= bb.world_aabb_max.z && ba.world_aabb_max.z + pad >= bb.world_aabb_min.z
}

sdf_finalize_contact_events :: proc(w: ^SDF_World) {
	if w == nil || !w.config.track_contact_events do return
	// Preserve sleeping pairs that broadphase intentionally skipped so bodies resting inside a
	// trigger volume or asleep on a static floor NEVER emit phantom exit/end events.
	for key, prev_ev in w._prev_contact_pairs {
		if key not_in w._curr_contact_pairs && _pair_still_sleeping_overlap(w, prev_ev) {
			w._curr_contact_pairs[key] = prev_ev
		}
	}
	for key, prev_ev in w._prev_sensor_pairs {
		if key not_in w._curr_sensor_pairs && _pair_still_sleeping_overlap(w, prev_ev) {
			w._curr_sensor_pairs[key] = prev_ev
		}
	}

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

	for ev in w._pending_contact_end {
		append(&w.contact_end, ev)
	}
	clear(&w._pending_contact_end)
	for ev in w._pending_sensor_end {
		append(&w.sensor_end, ev)
	}
	clear(&w._pending_sensor_end)

	w._prev_contact_pairs, w._curr_contact_pairs = w._curr_contact_pairs, w._prev_contact_pairs
	w._prev_sensor_pairs, w._curr_sensor_pairs = w._curr_sensor_pairs, w._prev_sensor_pairs
}

sdf_is_overlapping :: proc(w: ^SDF_World, body_a, body_b: u32) -> bool {
	if w == nil || body_a == SDF_INVALID_BODY || body_b == SDF_INVALID_BODY do return false
	lo := min(body_a, body_b)
	hi := max(body_a, body_b)
	key := (u64(lo + 1) << 32) | u64(hi + 1)
	if key in w._prev_sensor_pairs do return true
	if key in w._prev_contact_pairs do return true
	return false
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
	bodies:          []SDF_Body,
	pairs:           []SDF_Body_Pair,
	pair_active:     []u8,
	record_active:   bool,
	active_pad_dt:   f32,
	active_grav_pad: f32,
	margin:          f32,
	spec_margin:     f32,
	max_contacts:    int,
	batch_size:      int,
	allow_inner_mt:  bool,
	batches:         [][dynamic]SDF_Contact,
	raw_scratches:   [][dynamic]SDF_Contact,
	raw_cnts:        []int,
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
				rel_disp := linalg.length(a.vel - b.vel) * ctx.active_pad_dt
				grav_pad := ctx.active_grav_pad if (a.body_type != b.body_type) else f32(0.0)
				pair_pad := f32(0.08) + rel_disp + grav_pad
				if rc > 0 || sdf_pair_is_near(a, b, pair_pad) {
					ctx.pair_active[pi] = 1
				} else {
					ctx.pair_active[pi] = 0
				}
			}
		}
		ctx.raw_cnts[bi] = rc_sum
	}
}

sdf_apply_inv_inertia :: #force_inline proc(b: ^SDF_Body, v: [3]f32) -> [3]f32 {
	if b == nil || b.body_type != .Dynamic || b.inv_mass <= 0 || b.sleeping do return {0, 0, 0}
	if b.dof_lock_rot.x && b.dof_lock_rot.y && b.dof_lock_rot.z do return {0, 0, 0}
	vl := _apply_dof_locks_vec(v, b.dof_lock_rot)
	res := vl * b.inv_inertia_scalar if b.is_isotropic_inertia else (b.inv_inertia_world * vl)
	return _apply_dof_locks_vec(res, b.dof_lock_rot)
}

sdf_ang_inv_mass :: #force_inline proc(b: ^SDF_Body, axis: [3]f32) -> f32 {
	if b == nil || b.body_type != .Dynamic || b.inv_mass <= 0 || b.sleeping do return 0.0
	return linalg.dot(axis, sdf_apply_inv_inertia(b, axis))
}

sdf_gen_inv_mass :: #force_inline proc(b: ^SDF_Body, r, dir: [3]f32) -> f32 {
	if b == nil || b.body_type != .Dynamic || b.inv_mass <= 0 || b.sleeping do return 0.0
	d_lin := _apply_dof_locks_vec(dir, b.dof_lock_pos)
	w_lin := linalg.length2(d_lin) * b.inv_mass
	rn := linalg.cross(r, dir)
	return w_lin + sdf_ang_inv_mass(b, rn)
}

sdf_apply_pos_impulse :: #force_inline proc(b: ^SDF_Body, r, impulse: [3]f32) {
	if b == nil || b.body_type != .Dynamic || b.inv_mass <= 0 || b.sleeping do return
	lin := _apply_dof_locks_vec(impulse * b.inv_mass, b.dof_lock_pos)
	b.pos += lin
	dw := sdf_apply_inv_inertia(b, linalg.cross(r, impulse))
	if linalg.length2(dw) > 1e-16 {
		dq := quaternion(x = dw.x, y = dw.y, z = dw.z, w = f32(0)) * b.rot
		b.rot = _quat_add_scaled(b.rot, dq, 0.5)
	}
}

sdf_apply_ang_pos_impulse :: #force_inline proc(b: ^SDF_Body, ang_impulse: [3]f32) {
	if b == nil || b.body_type != .Dynamic || b.inv_mass <= 0 || b.sleeping do return
	dw := sdf_apply_inv_inertia(b, ang_impulse)
	if linalg.length2(dw) > 1e-16 {
		dq := quaternion(x = dw.x, y = dw.y, z = dw.z, w = f32(0)) * b.rot
		b.rot = _quat_add_scaled(b.rot, dq, 0.5)
	}
}

sdf_apply_vel_impulse :: #force_inline proc(b: ^SDF_Body, r, impulse: [3]f32) {
	if b == nil || b.body_type != .Dynamic || b.inv_mass <= 0 || b.sleeping do return
	b.vel += _apply_dof_locks_vec(impulse * b.inv_mass, b.dof_lock_pos)
	b.ang_vel += sdf_apply_inv_inertia(b, linalg.cross(r, impulse))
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
		v_lim := f32(400.0) if b.continuous_cd else f32(120.0)
		dv2 := linalg.length2(dv)
		if math.is_nan(dv2) || math.is_inf(dv2, 0) {
			dv = {}
		} else if dv2 > v_lim * v_lim {
			dv = linalg.normalize0(dv) * v_lim
		}
		b.vel = _apply_dof_locks_vec(dv, b.dof_lock_pos)
		dq := b.rot * conj(b.prev_rot)
		w_xyz := [3]f32{imag(dq), jmag(dq), kmag(dq)}
		if real(dq) < 0 {
			w_xyz = -w_xyz
		}
		ang := w_xyz * (2.0 * inv_h)
		max_w :: f32(48.0)
		ang2 := linalg.length2(ang)
		if math.is_nan(ang2) || math.is_inf(ang2, 0) {
			ang = {}
		} else if ang2 > max_w * max_w {
			ang = linalg.normalize0(ang) * max_w
		}
		b.ang_vel = _apply_dof_locks_vec(ang, b.dof_lock_rot)
	}
}

@(private = "file")
_xpbd_should_wake_from_other :: #force_inline proc(other: ^SDF_Body, pen: f32) -> bool {
	WAKE_LIN_VEL_SQ    :: f32(0.40 * 0.40)
	WAKE_ANG_VEL_SQ    :: f32(1.20 * 1.20)
	WAKE_PEN_HARD      :: f32(0.045)
	WAKE_PEN_MOVING    :: f32(0.015)
	WAKE_MOVING_LIN_SQ :: f32(0.12 * 0.12)
	WAKE_MOVING_ANG_SQ :: f32(0.30 * 0.30)

	if other.body_type == .Kinematic do return true
	if other.sleeping || other.body_type != .Dynamic do return false
	if pen <= 0.0 do return false
	v2 := linalg.length2(other.vel)
	w2 := linalg.length2(other.ang_vel)
	return v2 > WAKE_LIN_VEL_SQ || w2 > WAKE_ANG_VEL_SQ ||
	       pen > WAKE_PEN_HARD ||
	       (pen > WAKE_PEN_MOVING && (v2 > WAKE_MOVING_LIN_SQ || w2 > WAKE_MOVING_ANG_SQ))
}

@(private = "file")
_build_solver_contacts :: proc(w: ^SDF_World) -> (woke_any: bool) {
	clear(&w._solver_contacts)
	for &c in w.contacts {
		a := &w.bodies[c.body_a]
		b := &w.bodies[c.body_b]
		if c.is_sensor || a.is_trigger || b.is_trigger do continue
		if a.sleeping && a.body_type == .Dynamic && _xpbd_should_wake_from_other(b, c.penetration) {
			sdf_reset_body_sleep_state(a)
			a.prev_pos = a.pos
			a.prev_rot = a.rot
			if !a.is_isotropic_inertia do sdf_update_body_inertia_world(a)
			append(&w._active_dyn_ids, a.id)
			woke_any = true
		}
		if b.sleeping && b.body_type == .Dynamic && _xpbd_should_wake_from_other(a, c.penetration) {
			sdf_reset_body_sleep_state(b)
			b.prev_pos = b.pos
			b.prev_rot = b.rot
			if !b.is_isotropic_inertia do sdf_update_body_inertia_world(b)
			append(&w._active_dyn_ids, b.id)
			woke_any = true
		}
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
	return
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
sdf_update_world_sleep_states :: proc(
	w:            ^SDF_World,
	eff_dt:       f32,
	substep_h:    f32,
	is_si:        bool,
	si_mask:      []bool = nil,
	si_substep_h: f32 = 0.0,
) -> (active_cnt, sleep_cnt: int) {
	grav_len := linalg.length(w.config.gravity)
	lin_lim := math.sqrt(max(w.config.sleep_lin_vel_sq, f32(1e-6)))
	ang_lim := math.sqrt(max(w.config.sleep_ang_vel_sq, f32(1e-6)))
	has_si_mask := len(si_mask) >= len(w.bodies)
	base_inv_h := 1.0 / max(substep_h, f32(1e-4))
	si_inv_h := 1.0 / max(si_substep_h if si_substep_h > 0.0 else substep_h, f32(1e-4))

	for &b, bi in w.bodies {
		if !b.active || b.body_type != .Dynamic do continue
		if b.sleeping {
			sleep_cnt += 1
			continue
		}
		active_cnt += 1
		body_is_si := si_mask[bi] if has_si_mask else is_si
		inv_h := si_inv_h if (has_si_mask && body_is_si) else base_inv_h
		inv_h2 := inv_h * inv_h
		v2 := linalg.length2(b.vel)
		w2 := linalg.length2(b.ang_vel)
		eff_v2 := v2
		eff_w2 := w2
		if body_is_si && b.sleep_in_contact {
			disp_v2 := linalg.length2(b.pos - b.prev_pos) * inv_h2
			eff_v2 = min(v2, disp_v2)
			step_ang := _quat_angle_between(b.rot, b.prev_rot)
			disp_w := step_ang * inv_h
			eff_w2 = min(w2, disp_w * disp_w)
		}

		r_body := _body_bound_radius(&b)
		surf_spd := math.sqrt(eff_v2) + math.sqrt(eff_w2) * r_body
		max_surf := lin_lim + ang_lim * min(r_body, f32(1.5))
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
				if body_is_si && b.sleep_in_contact && w2 > eff_w2 * 4.0 && !w_same_dir {
					d60 := eff_dt * 60.0
					b.vel     *= math.pow(f32(0.85), d60)
					b.ang_vel *= math.pow(f32(0.75), d60)
				}
				b.sleep_timer += eff_dt
			} else if body_is_si && b.sleep_in_contact && eff_v2 < w.config.sleep_lin_vel_sq * 8.0 && surf_spd < max_surf * 2.8 {
				// Deep resting piles experience small multi-contact SI solver jitter:
				// damp sign-reversing chatter OR strictly decaying micro-spin inside the rest pocket
				// using dt-independent exponential decay (`pow(f60, eff_dt * 60)`), while NEVER
				// damping sustained/accelerating same-direction rotation (preserves tipping monoliths!).
				d60 := eff_dt * 60.0
				if linalg.dot(b.ang_vel, b.sleep_prev_w) <= 0.0 {
					b.vel     *= math.pow(f32(0.78), d60)
					b.ang_vel *= math.pow(f32(0.62), d60)
					b.sleep_timer += eff_dt * 0.85
				} else if !accelerating && eff_w2 < b.sleep_prev_w2 * 0.99 && ang_disp <= 0.035 {
					b.vel     *= math.pow(f32(0.88), d60)
					b.ang_vel *= math.pow(f32(0.84), d60)
					b.sleep_timer += eff_dt * 0.60
				} else {
					b.sleep_timer = max(b.sleep_timer - eff_dt * 0.5, f32(0.0))
				}
			} else if !body_is_si && b.sleep_in_contact && eff_v2 < w.config.sleep_lin_vel_sq * 4.0 && surf_spd < max_surf * 2.0 {
				if !accelerating && linalg.dot(b.ang_vel, b.sleep_prev_w) <= 0.05 {
					d60 := eff_dt * 60.0
					b.vel     *= math.pow(f32(0.85), d60)
					b.ang_vel *= math.pow(f32(0.78), d60)
					b.sleep_timer += eff_dt * 0.75
				} else {
					b.sleep_timer = max(b.sleep_timer - eff_dt * 0.5, f32(0.0))
				}
			} else if b.sleep_in_contact && !accelerating && !w_same_dir {
				b.sleep_timer = max(b.sleep_timer - eff_dt * 0.5, f32(0.0))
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

@(private = "file")
_body_is_concave_shape :: #force_inline proc(b: ^SDF_Body) -> (is_concave, is_faker, is_non_faker: bool) {
	k := b.shape.kind
	if k == .Faker_Mesh {
		return true, true, false
	} else if k == .Mesh_SDF || k == .Voxel_Grid {
		return true, false, true
	} else if k == .Compound && b.shape.compound != nil {
		for &sub in b.shape.compound.subs {
			sk := sub.shape.kind
			if sk == .Faker_Mesh {
				is_concave = true
				is_faker = true
			} else if sk == .Mesh_SDF || sk == .Voxel_Grid {
				return true, is_faker, true
			}
		}
	}
	return
}

@(private = "file")
_uf_find_u32 :: #force_inline proc(parent: []u32, x: u32) -> u32 #no_bounds_check {
	r := x
	for parent[r] != r {
		r = parent[r]
	}
	c := x
	for parent[c] != r {
		nxt := parent[c]
		parent[c] = r
		c = nxt
	}
	return r
}

// Advances `SDF_World` by `dt` seconds using Per-Island SI + Substepped XPBD.
sdf_world_step :: proc(w: ^SDF_World, dt: f32) {
	if w == nil || dt <= 0 do return
	t_step0 := time.tick_now()

	eff_dt := min(dt, 1.0 / 30.0)
	base_substeps := max(w.config.substeps, 1)
	grav_len := linalg.length(w.config.gravity)
	n_bodies := len(w.bodies)

	// Transitive partner-aware joint wake: sleeping jointed islands stay asleep (zero CPU cost)
	// until actuated or at least one non-static endpoint is awake, then propagate wake across the full chain.
	active_joints := 0
	for &j in w.joints {
		if !j.active || j.broken do continue
		active_joints += 1
		if int(j.body_a) >= n_bodies || !w.bodies[j.body_a].active do continue
		ba := &w.bodies[j.body_a]
		bb: ^SDF_Body = nil
		if j.body_b != SDF_INVALID_BODY && int(j.body_b) < n_bodies && w.bodies[j.body_b].active {
			bb = &w.bodies[j.body_b]
		}
		if j.use_motor || (j.use_spring && j.spring_stiffness > 1e-5) {
			if ba.sleeping && ba.body_type == .Dynamic do sdf_reset_body_sleep_state(ba)
			if bb != nil && bb.sleeping && bb.body_type == .Dynamic do sdf_reset_body_sleep_state(bb)
		}
	}
	for woke_any := true; woke_any && active_joints > 0; {
		woke_any = false
		for &j in w.joints {
			if !j.active || j.broken do continue
			if int(j.body_a) >= n_bodies || !w.bodies[j.body_a].active do continue
			ba := &w.bodies[j.body_a]
			bb: ^SDF_Body = nil
			if j.body_b != SDF_INVALID_BODY && int(j.body_b) < n_bodies && w.bodies[j.body_b].active {
				bb = &w.bodies[j.body_b]
			}
			a_awake := !ba.sleeping && ba.body_type != .Static
			b_awake := bb != nil && !bb.sleeping && bb.body_type != .Static
			if a_awake && bb != nil && bb.sleeping && bb.body_type == .Dynamic {
				sdf_reset_body_sleep_state(bb)
				woke_any = true
			} else if b_awake && ba.sleeping && ba.body_type == .Dynamic {
				sdf_reset_body_sleep_state(ba)
				woke_any = true
			}
		}
	}
	awake_joints := 0
	if active_joints > 0 {
		for &j in w.joints {
			if !j.active || j.broken do continue
			if int(j.body_a) >= n_bodies || !w.bodies[j.body_a].active do continue
			ba := &w.bodies[j.body_a]
			bb: ^SDF_Body = nil
			if j.body_b != SDF_INVALID_BODY && int(j.body_b) < n_bodies && w.bodies[j.body_b].active {
				bb = &w.bodies[j.body_b]
			}
			if (!ba.sleeping && ba.body_type != .Static) || (bb != nil && !bb.sleeping && bb.body_type != .Static) {
				awake_joints += 1
			}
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
		ic, ifk, infk := _body_is_concave_shape(&b)
		if ic do has_concave_dyn = true
		if ifk do has_faker_dyn = true
		if infk do has_non_faker_concave_dyn = true
		v2 := linalg.length2(b.vel)
		if v2 > max_v2 do max_v2 = v2
	}
	act_n := len(w._active_dyn_ids)
	active_cables := sdf_count_active_cables(w)

	// Zero-cost all-sleeping world early-out
	if act_n == 0 && awake_joints == 0 && len(w.particles) == 0 && active_cables == 0 {
		clear(&w.broadphase_pairs)
		clear(&w.contacts)
		clear(&w.contact_begin)
		clear(&w.contact_end)
		clear(&w.sensor_begin)
		clear(&w.sensor_end)
		// Always drain exit events queued by bodies/triggers destroyed or disabled while asleep!
		if len(w._pending_contact_end) > 0 {
			for ev in w._pending_contact_end do append(&w.contact_end, ev)
			clear(&w._pending_contact_end)
		}
		if len(w._pending_sensor_end) > 0 {
			for ev in w._pending_sensor_end do append(&w.sensor_end, ev)
			clear(&w._pending_sensor_end)
		}
		w.stats = SDF_Step_Stats{
			step_ms          = time.duration_milliseconds(time.tick_since(t_step0)),
			active_bodies    = 0,
			sleeping_bodies  = sleep_cnt_scan,
			active_particles = 0,
			active_joints    = active_joints,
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
	total_bp_pairs := len(w.broadphase_pairs)

	// Detect if any awake mover's broadphase pair touches a sleeping jointed body so it never
	// runs unconstrained through pure-SI on its wake frame (which would snap/break hinges).
	has_sleeping_joint_in_pairs := false
	if active_joints > 0 && awake_joints == 0 && len(w.broadphase_pairs) > 0 && n_bodies > 0 {
		j_mask := make([]bool, n_bodies, context.temp_allocator)
		for &j in w.joints {
			if !j.active || j.broken do continue
			if int(j.body_a) < n_bodies && w.bodies[j.body_a].active && w.bodies[j.body_a].body_type != .Static {
				j_mask[j.body_a] = true
			}
			if j.body_b != SDF_INVALID_BODY && int(j.body_b) < n_bodies && w.bodies[j.body_b].active && w.bodies[j.body_b].body_type != .Static {
				j_mask[j.body_b] = true
			}
		}
		for pr in w.broadphase_pairs {
			if j_mask[pr.a] || j_mask[pr.b] {
				has_sleeping_joint_in_pairs = true
				break
			}
		}
	}

	// Fast pure-SI path when no concave dynamic shapes, awake/contacted joints, or particles exist.
	if w.config.use_linearized_solver && !has_concave_dyn && awake_joints == 0 && !has_sleeping_joint_in_pairs && len(w.particles) == 0 {
		_, _, _, _, _ = sdf_step_world_si(w, eff_dt, bp_ms, active_joints, t_step0)
		return
	}

	// Per-Island SI/XPBD Partitioning:
	// Never let one awake concave body or jointed island drag hundreds of unrelated convex
	// bodies out of 1-substep AVX2 SI into multi-substep XPBD!
	np_ms := f64(0)
	sol_ms := f64(0)
	last_raw_contacts := 0
	last_reduced_contacts := 0
	last_islands := 0
	spec_reused := false
	did_si_partition := false
	si_sleep_mask: []bool = nil
	si_substep_h := eff_dt

	if w.config.use_linearized_solver && act_n >= 12 && n_bodies > 0 {
		uf := make([]u32, n_bodies, context.temp_allocator)
		for i in 0 ..< n_bodies do uf[i] = u32(i)
		for pr in w.broadphase_pairs {
			a := &w.bodies[pr.a]
			b := &w.bodies[pr.b]
			if a.body_type != .Static && b.body_type != .Static {
				ra := _uf_find_u32(uf, pr.a)
				rb := _uf_find_u32(uf, pr.b)
				if ra != rb do uf[ra] = rb
			}
		}
		for &j in w.joints {
			if !j.active || j.broken do continue
			if int(j.body_a) >= n_bodies || !w.bodies[j.body_a].active do continue
			if j.body_b != SDF_INVALID_BODY && int(j.body_b) < n_bodies && w.bodies[j.body_b].active {
				if w.bodies[j.body_a].body_type != .Static && w.bodies[j.body_b].body_type != .Static {
					ra := _uf_find_u32(uf, j.body_a)
					rb := _uf_find_u32(uf, j.body_b)
					if ra != rb do uf[ra] = rb
				}
			}
		}
		root_has_awake := make([]bool, n_bodies, context.temp_allocator)
		root_xpbd := make([]bool, n_bodies, context.temp_allocator)
		for bid in w._active_dyn_ids {
			r := _uf_find_u32(uf, bid)
			root_has_awake[r] = true
			ic, _, _ := _body_is_concave_shape(&w.bodies[bid])
			if ic {
				root_xpbd[r] = true
			}
		}
		for &j in w.joints {
			if !j.active || j.broken do continue
			if int(j.body_a) >= n_bodies || !w.bodies[j.body_a].active do continue
			ba := &w.bodies[j.body_a]
			bb: ^SDF_Body = nil
			if j.body_b != SDF_INVALID_BODY && int(j.body_b) < n_bodies && w.bodies[j.body_b].active {
				bb = &w.bodies[j.body_b]
			}
			ra := _uf_find_u32(uf, j.body_a) if ba.body_type != .Static else u32(0)
			rb := _uf_find_u32(uf, j.body_b) if (bb != nil && bb.body_type != .Static) else u32(0)
			island_awake := (ba.body_type != .Static && root_has_awake[ra]) || (bb != nil && bb.body_type != .Static && root_has_awake[rb])
			if island_awake {
				if ba.body_type != .Static do root_xpbd[ra] = true
				if bb != nil && bb.body_type != .Static do root_xpbd[rb] = true
			}
		}

		body_is_xpbd := make([]bool, n_bodies, context.temp_allocator)
		si_cnt := 0
		xpbd_cnt := 0
		for bid in w._active_dyn_ids {
			if root_xpbd[_uf_find_u32(uf, bid)] {
				body_is_xpbd[bid] = true
				xpbd_cnt += 1
			} else {
				si_cnt += 1
			}
		}
		if xpbd_cnt == 0 && len(w.particles) == 0 {
			_, _, _, _, _ = sdf_step_world_si(w, eff_dt, bp_ms, active_joints, t_step0)
			return
		}
		if si_cnt >= 8 {
			did_si_partition = true
			si_sleep_mask = make([]bool, n_bodies, context.temp_allocator)
			si_dyns := make([dynamic]u32, 0, si_cnt, context.temp_allocator)
			xpbd_dyns := make([dynamic]u32, 0, xpbd_cnt, context.temp_allocator)
			xpbd_max_v2 := f32(0.0)
			for bid in w._active_dyn_ids {
				if body_is_xpbd[bid] {
					append(&xpbd_dyns, bid)
					v2 := linalg.length2(w.bodies[bid].vel)
					if v2 > xpbd_max_v2 do xpbd_max_v2 = v2
				} else {
					si_sleep_mask[bid] = true
					append(&si_dyns, bid)
				}
			}
			si_pairs := make([dynamic]SDF_Body_Pair, 0, len(w.broadphase_pairs), context.temp_allocator)
			xpbd_pairs := make([dynamic]SDF_Body_Pair, 0, len(w.broadphase_pairs) / 4 + 8, context.temp_allocator)
			for pr in w.broadphase_pairs {
				if body_is_xpbd[pr.a] || body_is_xpbd[pr.b] {
					append(&xpbd_pairs, pr)
				} else {
					append(&si_pairs, pr)
				}
			}

			sdf_begin_contact_events(w)

			// Solve pure-convex islands in 1-substep AVX2 SI
			clear(&w._active_dyn_ids)
			append(&w._active_dyn_ids, ..si_dyns[:])
			clear(&w.broadphase_pairs)
			append(&w.broadphase_pairs, ..si_pairs[:])
			si_raw, si_red, si_np, si_sol, si_h := sdf_step_world_si(w, eff_dt, 0, 0, t_step0, subset_mode = true, skip_mask = body_is_xpbd)
			last_raw_contacts += si_raw
			last_reduced_contacts += si_red
			np_ms += si_np
			sol_ms += si_sol
			si_substep_h = si_h
			// Any sleeping non-XPBD body woken inside the SI subset step must also use `si_substep_h` for sleep evaluation.
			for bid in w._active_dyn_ids {
				if int(bid) < len(si_sleep_mask) && !body_is_xpbd[bid] {
					si_sleep_mask[bid] = true
				}
			}

			// Restore XPBD-only islands for substepped XPBD below
			clear(&w._active_dyn_ids)
			append(&w._active_dyn_ids, ..xpbd_dyns[:])
			clear(&w.broadphase_pairs)
			append(&w.broadphase_pairs, ..xpbd_pairs[:])
			act_n = len(w._active_dyn_ids)
			max_v2 = xpbd_max_v2
		}
	}

	eff_substeps := base_substeps
	if w.config.adaptive_substeps && !has_concave_dyn && awake_joints == 0 && len(w.particles) == 0 && len(w.broadphase_pairs) > 0 {
		if max_v2 < 0.35 * 0.35 {
			eff_substeps = max(base_substeps / 2, 2)
		} else if max_v2 < 1.5 * 1.5 {
			eff_substeps = max(base_substeps - 1, 2)
		}
	} else if has_faker_dyn && !has_non_faker_concave_dyn && awake_joints == 0 && len(w.particles) == 0 && len(w.broadphase_pairs) > 0 {
		if max_v2 < 0.5 * 0.5 {
			eff_substeps = min(base_substeps, 3)
		} else if max_v2 < 2.0 * 2.0 {
			eff_substeps = min(base_substeps, 4)
		}
	}
	h := eff_dt / f32(eff_substeps)

	spec_m := w.config.speculative_margin if w.config.speculative_narrowphase else f32(0.0)
	if !did_si_partition {
		sdf_begin_contact_events(w)
	}

	run_xpbd := act_n > 0 || len(w.particles) > 0 || awake_joints > 0
	refresh_bp := false
	for sub in 0 ..< (eff_substeps if run_xpbd else 0) {
		// 1. Predict poses (active bodies + particles)
		t_s0 := time.tick_now()
		act_n = len(w._active_dyn_ids)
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
			// True swept TOI CCD pass for fast `continuous_cd` projectiles in XPBD
			sdf_sweep_resolve_fast_ccd_bodies(w, h)
		}
		sdf_particles_predict(w, h)
		sol_ms += time.duration_milliseconds(time.tick_since(t_s0))

		// If sleeping bodies woke up on the previous substep, refresh broadphase pairs
		// now that their predicted poses and world AABBs are current so they immediately
		// receive floor/wall/neighbor contacts on all remaining substeps.
		if refresh_bp {
			t_bp_sub := time.tick_now()
			sdf_broadphase_collect_pairs(w, h * f32(max(eff_substeps - sub, 1)))
			if did_si_partition && len(si_sleep_mask) > 0 {
				// `sdf_broadphase_collect_pairs` repopulates `w._active_dyn_ids` with all awake
				// bodies in the world; strip SI-partitioned bodies from BOTH `w._active_dyn_ids`
				// and `w.broadphase_pairs` so they are never double-integrated or velocity-derived
				// at `eff_substeps`x in XPBD!
				d_idx := 0
				for bid in w._active_dyn_ids {
					if int(bid) < len(si_sleep_mask) && si_sleep_mask[bid] {
						continue
					}
					w._active_dyn_ids[d_idx] = bid
					d_idx += 1
				}
				resize(&w._active_dyn_ids, d_idx)
				act_n = len(w._active_dyn_ids)
				pred_ctx.active_dyn_ids = w._active_dyn_ids[:]

				w_idx := 0
				for pr in w.broadphase_pairs {
					if (int(pr.a) < len(si_sleep_mask) && si_sleep_mask[pr.a]) ||
					   (int(pr.b) < len(si_sleep_mask) && si_sleep_mask[pr.b]) {
						continue
					}
					w.broadphase_pairs[w_idx] = pr
					w_idx += 1
				}
				resize(&w.broadphase_pairs, w_idx)
			}
			bp_ms += time.duration_milliseconds(time.tick_since(t_bp_sub))
		}

		// 2. Narrowphase contact generation with substep active-pair pruning
		t_np0 := time.tick_now()
		run_np := !w.config.speculative_narrowphase || sub == 0 || refresh_bp
		if run_np {
			clear(&w.contacts)
			use_full_bp := (sub == 0) || refresh_bp
			pairs_slice := w.broadphase_pairs[:] if use_full_bp else w._np_active_pairs[:]
			pair_n := len(pairs_slice)
			raw_sum := 0
			record_act := use_full_bp && !w.config.speculative_narrowphase && (sub + 1 < eff_substeps) && (pair_n > 0)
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
				rem_dt := h * f32(max(eff_substeps - 1 - sub, 0))
				np_ctx := _NP_Job_Ctx{
					bodies          = w.bodies[:],
					pairs           = pairs_slice,
					pair_active     = w._np_pair_active[:],
					record_active   = record_act,
					active_pad_dt   = rem_dt,
					active_grav_pad = 0.5 * linalg.length(w.config.gravity) * rem_dt * rem_dt,
					margin          = w.config.contact_margin,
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
			} else if use_full_bp {
				clear(&w._np_active_pairs)
			}
			refresh_bp = false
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
			if _build_solver_contacts(w) && (sub + 1 < eff_substeps) {
				refresh_bp = true
			}
			// Refresh active list count & slice in case _build_solver_contacts woke sleeping bodies and reallocated `_active_dyn_ids`.
			act_n = len(w._active_dyn_ids)
			pred_ctx.active_dyn_ids = w._active_dyn_ids[:]
			sc_n := len(w._solver_contacts)
			if sc_n > 0 {
				bodies := w.bodies[:]
				h_safe := max(h, f32(1e-5))
				alpha_tilde := max(w.config.compliance, f32(0.0)) / (h_safe * h_safe)
				pos_iters := max(w.config.pos_iterations, 1)
				inv_h := 1.0 / h_safe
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

							act_n = len(w._active_dyn_ids)
							pred_ctx.active_dyn_ids = w._active_dyn_ids[:]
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
							if w.config.track_contact_events {
								for ci in 0 ..< sc_n {
									if cc[ci].lambda_n > 0.0 {
										sdf_record_contact_impulse(w, cc[ci].body_a, cc[ci].body_b, cc[ci].lambda_n * inv_h, 0.5 * (cc[ci].prev_pa + cc[ci].prev_pb), cc[ci].normal)
									}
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
					act_n = len(w._active_dyn_ids)
					pred_ctx.active_dyn_ids = w._active_dyn_ids[:]
					if act_n > 0 {
						_derive_vel_worker(0, act_n, &pred_ctx)
					}
					sdf_particles_derive_vel(w, h)
					for ci in 0 ..< sc_n {
						_solve_body_contact_vel_direct(bodies, &sc[ci], h, inv_h, rest_thresh)
					}
					if w.config.track_contact_events {
						for ci in 0 ..< sc_n {
							if sc[ci].lambda_n > 0.0 {
								sdf_record_contact_impulse(w, sc[ci].body_a, sc[ci].body_b, sc[ci].lambda_n * inv_h, 0.5 * (sc[ci].prev_pa + sc[ci].prev_pb), sc[ci].normal)
							}
						}
					}
				}
			} else {
				sdf_solve_joints_positional(w, h)
				sdf_particles_solve(w, h)
				act_n = len(w._active_dyn_ids)
				pred_ctx.active_dyn_ids = w._active_dyn_ids[:]
				if act_n > 0 do _derive_vel_worker(0, act_n, &pred_ctx)
				sdf_particles_derive_vel(w, h)
			}
		} else {
			sdf_solve_joints_positional(w, h)
			sdf_particles_solve(w, h)
			act_n = len(w._active_dyn_ids)
			pred_ctx.active_dyn_ids = w._active_dyn_ids[:]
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

	// 4. Emit contact events, finalize kinematic targets, refresh awake world AABBs & update sleeping state
	sdf_finalize_contact_events(w)
	for &b in w.bodies {
		if !b.active || b.body_type == .Static do continue
		if b.body_type == .Kinematic && b.has_kinematic_target {
			b.pos = b.kinematic_target_pos
			b.rot = b.kinematic_target_rot
			b.vel = {0, 0, 0}
			b.ang_vel = {0, 0, 0}
			b.has_kinematic_target = false
			sdf_update_body_world_aabb(&b)
		} else if !b.sleeping {
			sdf_update_body_world_aabb(&b)
		}
	}
	active_cables = sdf_step_cables(w, eff_dt)
	active_cnt, sleep_cnt := sdf_update_world_sleep_states(w, eff_dt, h, false, si_sleep_mask, si_substep_h)

	active_p := 0
	for &p in w.particles {
		if p.active do active_p += 1
	}

	w.stats = SDF_Step_Stats{
		step_ms            = time.duration_milliseconds(time.tick_since(t_step0)),
		broadphase_ms      = bp_ms,
		narrowphase_ms     = np_ms,
		solver_ms          = sol_ms,
		broadphase_pairs   = total_bp_pairs,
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
