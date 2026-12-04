package physics_sdf

// Warm-Started Per-Manifold Precomputed-Jacobian Sequential Impulse (SI) + Split-Impulse Solver:
// - Dirty-body bitmask (`w._body_moved_bits`) + cached manifold contact refresh for calm convex pairs.
// - Per-manifold shared Coulomb friction (1 tangent frame per 1..4-pt manifold).
// - Bitmask/bucket-packed 4-wide Horizontal `#simd[4]f32` Manifold Solver (`SDF_SI_Batch4`)
//   that packs 4 conflict-free manifolds into SIMD registers with zero OS thread barriers.

import "base:intrinsics"
import "core:math"
import "core:math/linalg"
import "core:simd"
import "core:time"
import core "haati:engine/core"

@(private = "file")
_si_pair_key :: #force_inline proc(a, b: u32) -> u64 {
	return (u64(a + 1) << 32) | u64(b + 1)
}

@(private = "file")
_si_hash_slot :: #force_inline proc(key: u64, mask: int) -> int {
	h := (key ~ (key >> 30)) * 0xBF58476D1CE4E5B9
	h ~= h >> 27
	return int(h) & mask
}

_si_cache_ensure_cap :: proc(w: ^SDF_World, active_manifolds: int, min_live_stamp: u32) {
	need := min(max(active_manifolds * 2, 2048), 32768)
	cur_cap := len(w._pair_cache)
	if cur_cap >= need do return
	new_cap := max(cur_cap, 2048)
	for new_cap < need do new_cap *= 2
	old := w._pair_cache
	next := make([dynamic]SDF_Pair_Cache_Entry, new_cap, w.bodies.allocator)
	mask := new_cap - 1
	for &e in old {
		if e.key == 0 || e.stamp < min_live_stamp do continue
		slot := _si_hash_slot(e.key, mask)
		for p in 0 ..< 8 {
			idx := (slot + p) & mask
			if next[idx].key == 0 {
				next[idx] = e
				break
			}
		}
	}
	delete(old)
	w._pair_cache = next
}

@(private = "file")
_si_cache_find :: #force_inline proc(cache: []SDF_Pair_Cache_Entry, key: u64, prev_stamp: u32) -> ^SDF_Pair_Cache_Entry {
	n := len(cache)
	if n == 0 do return nil
	mask := n - 1
	slot := _si_hash_slot(key, mask)
	for p in 0 ..< 8 {
		e := &cache[(slot + p) & mask]
		if e.key == key {
			if e.stamp == prev_stamp do return e
			return nil
		}
		if e.key == 0 do return nil
	}
	return nil
}

@(private = "file")
_si_cache_store_entry :: #force_inline proc(
	cache:        []SDF_Pair_Cache_Entry,
	mask:         int,
	body_a:       u32,
	body_b:       u32,
	normal_ref:   [3]f32,
	jt_world:     [3]f32,
	pt_cnt:       int,
	lambdas_n:    []f32,
	orig_ids:     []u32,
	raw_contacts: []SDF_Contact,
	stamp:        u32,
) {
	key := _si_pair_key(body_a, body_b)
	slot := _si_hash_slot(key, mask)
	best_slot := slot
	oldest_stamp := u32(0xFFFFFFFF)
	entry: ^SDF_Pair_Cache_Entry = nil
	for p in 0 ..< 8 {
		idx := (slot + p) & mask
		e := &cache[idx]
		if e.key == key {
			entry = e
			break
		}
		if e.key == 0 {
			best_slot = idx
			break
		}
		if e.stamp < oldest_stamp {
			oldest_stamp = e.stamp
			best_slot = idx
		}
	}
	if entry == nil {
		entry = &cache[best_slot]
		entry.key = key
	}
	entry.stamp = stamp
	entry.normal_ref = normal_ref
	entry.jt_world = jt_world
	cnt_clamped := min(pt_cnt, 4)
	entry.count = u8(cnt_clamped)
	avg_pw := [3]f32{0, 0, 0}
	for pi in 0 ..< cnt_clamped {
		rc := &raw_contacts[orig_ids[pi]]
		avg_pw += rc.point_world
		entry.pts[pi] = SDF_Cached_Pt{
			local_a  = rc.local_a,
			lambda_n = lambdas_n[pi],
			local_b  = rc.local_b,
			pen0     = rc.penetration,
		}
	}
	if cnt_clamped > 0 {
		entry.avg_pw_ref = avg_pw / f32(cnt_clamped)
	}
}

@(private = "file")
_si_cache_store_manifolds :: proc(w: ^SDF_World, manifolds: []SDF_SI_Manifold, raw_contacts: []SDF_Contact, stamp: u32) {
	cache := w._pair_cache[:]
	n := len(cache)
	if n == 0 || len(manifolds) == 0 do return
	mask := n - 1
	lns: [4]f32
	oids: [4]u32
	for &m in manifolds {
		cnt := int(m.count)
		if cnt == 0 do continue
		any_ln := f32(0.0)
		for pi in 0 ..< cnt {
			lns[pi] = m.pts[pi].lambda_n
			oids[pi] = m.pts[pi].orig_idx
			any_ln += lns[pi]
		}
		if any_ln <= 1e-6 do continue
		jt_w := m.t1 * m.lambda_t1 + m.t2 * m.lambda_t2
		_si_cache_store_entry(cache, mask, m.body_a, m.body_b, m.normal, jt_w, cnt, lns[:cnt], oids[:cnt], raw_contacts, stamp)
	}
}

@(private = "file")
_si_cache_store_batches4 :: proc(w: ^SDF_World, batches: []SDF_SI_Batch4, raw_contacts: []SDF_Contact, stamp: u32) {
	cache := w._pair_cache[:]
	n := len(cache)
	if n == 0 || len(batches) == 0 do return
	mask := n - 1
	for &b4 in batches {
		nx := transmute([4]f32)b4.nx
		ny := transmute([4]f32)b4.ny
		nz := transmute([4]f32)b4.nz
		t1x := transmute([4]f32)b4.t1x
		t1y := transmute([4]f32)b4.t1y
		t1z := transmute([4]f32)b4.t1z
		t2x := transmute([4]f32)b4.t2x
		t2y := transmute([4]f32)b4.t2y
		t2z := transmute([4]f32)b4.t2z
		lt1 := transmute([4]f32)b4.lambda_t1
		lt2 := transmute([4]f32)b4.lambda_t2
		ln0 := transmute([4]f32)b4.pts[0].lambda_n
		ln1 := transmute([4]f32)b4.pts[1].lambda_n
		ln2 := transmute([4]f32)b4.pts[2].lambda_n
		ln3 := transmute([4]f32)b4.pts[3].lambda_n

		for lane in 0 ..< 4 {
			cnt := int(b4.pt_cnt[lane])
			if cnt == 0 do continue
			lns := [4]f32{ln0[lane], ln1[lane], ln2[lane], ln3[lane]}
			any_ln := f32(0.0)
			for pi in 0 ..< cnt do any_ln += lns[pi]
			if any_ln <= 1e-6 do continue
			oids := [4]u32{
				b4.pts[0].orig_idx[lane],
				b4.pts[1].orig_idx[lane],
				b4.pts[2].orig_idx[lane],
				b4.pts[3].orig_idx[lane],
			}
			jt_w := [3]f32{t1x[lane], t1y[lane], t1z[lane]} * lt1[lane] + [3]f32{t2x[lane], t2y[lane], t2z[lane]} * lt2[lane]
			_si_cache_store_entry(
				cache, mask,
				b4.body_a[lane], b4.body_b[lane],
				{nx[lane], ny[lane], nz[lane]},
				jt_w,
				cnt, lns[:cnt], oids[:cnt], raw_contacts, stamp,
			)
		}
	}
}

@(private = "file", optimization_mode = "favor_size")
_si_cache_store_batches8 :: proc(w: ^SDF_World, batches: []SDF_SI_Batch8, raw_contacts: []SDF_Contact, stamp: u32) #no_bounds_check {
	cache := w._pair_cache[:]
	n := len(cache)
	if n == 0 || len(batches) == 0 do return
	mask := n - 1
	for &b8 in batches {
		nx := transmute([8]f32)b8.nx
		ny := transmute([8]f32)b8.ny
		nz := transmute([8]f32)b8.nz
		t1x := transmute([8]f32)b8.t1x
		t1y := transmute([8]f32)b8.t1y
		t1z := transmute([8]f32)b8.t1z
		t2x := transmute([8]f32)b8.t2x
		t2y := transmute([8]f32)b8.t2y
		t2z := transmute([8]f32)b8.t2z
		lt1 := transmute([8]f32)b8.lambda_t1
		lt2 := transmute([8]f32)b8.lambda_t2
		ln0 := transmute([8]f32)b8.pts[0].lambda_n
		ln1 := transmute([8]f32)b8.pts[1].lambda_n
		ln2 := transmute([8]f32)b8.pts[2].lambda_n
		ln3 := transmute([8]f32)b8.pts[3].lambda_n

		for lane in 0 ..< 8 {
			cnt := int(b8.pt_cnt[lane])
			if cnt == 0 do continue
			lns := [4]f32{ln0[lane], ln1[lane], ln2[lane], ln3[lane]}
			any_ln := f32(0.0)
			for pi in 0 ..< cnt do any_ln += lns[pi]
			if any_ln <= 1e-6 do continue
			oids := [4]u32{
				b8.pts[0].orig_idx[lane],
				b8.pts[1].orig_idx[lane],
				b8.pts[2].orig_idx[lane],
				b8.pts[3].orig_idx[lane],
			}
			jt_w := [3]f32{t1x[lane], t1y[lane], t1z[lane]} * lt1[lane] + [3]f32{t2x[lane], t2y[lane], t2z[lane]} * lt2[lane]
			_si_cache_store_entry(
				cache, mask,
				b8.body_a[lane], b8.body_b[lane],
				{nx[lane], ny[lane], nz[lane]},
				jt_w,
				cnt, lns[:cnt], oids[:cnt], raw_contacts, stamp,
			)
		}
	}
}

@(private = "file")
_bit_is_set :: #force_inline proc(bits: []u64, id: u32) -> bool {
	return (bits[id >> 6] & (u64(1) << uint(id & 63))) != 0
}

@(private = "file")
_is_fast_refresh_shape :: #force_inline proc(k: SDF_Shape_Kind) -> bool {
	return k == .CSG_Convex || k == .Box || k == .Compound
}

@(private = "file")
_SI_NP_Ctx :: struct {
	bodies:       []SDF_Body,
	pairs:        []SDF_Body_Pair,
	moved_bits:   []u64,
	cache:        []SDF_Pair_Cache_Entry,
	prev_stamp:   u32,
	margin:       f32,
	h:            f32,
	max_contacts: int,
	batch_size:   int,
	batches:      [][dynamic]SDF_Contact,
	raw_scratch:  [][dynamic]SDF_Contact,
	raw_cnts:     []int,
}

@(private = "file", optimization_mode = "favor_size")
_si_narrowphase_worker :: proc(batch_s, batch_e: int, raw: rawptr) #no_bounds_check {
	ctx := cast(^_SI_NP_Ctx)raw
	h := ctx.h
	has_cache := len(ctx.cache) > 0 && len(ctx.moved_bits) > 0
	for bi in batch_s ..< batch_e {
		s := bi * ctx.batch_size
		e := min(s + ctx.batch_size, len(ctx.pairs))
		out_list := &ctx.batches[bi]
		raw_sc := &ctx.raw_scratch[bi]
		clear(out_list)
		rc_sum := 0
		for pi in s ..< e {
			pr := ctx.pairs[pi]
			a := &ctx.bodies[pr.a]
			b := &ctx.bodies[pr.b]

			// Dirty-body bitmask fast contact refresh for calm convex pairs
			if has_cache && !_bit_is_set(ctx.moved_bits, pr.a) && !_bit_is_set(ctx.moved_bits, pr.b) &&
			   _is_fast_refresh_shape(a.shape.kind) && _is_fast_refresh_shape(b.shape.kind) {
				entry := _si_cache_find(ctx.cache, _si_pair_key(pr.a, pr.b), ctx.prev_stamp)
				if entry != nil && entry.count > 0 {
					ref_buf: [4]SDF_Contact
					cnt := int(entry.count)
					all_ok := true
					n := entry.normal_ref
					for k in 0 ..< cnt {
						pt := &entry.pts[k]
						if pt.pen0 <= 0.0 {
							all_ok = false
							break
						}
						pa_w := a.pos + sdf_quat_rotate(a.rot, pt.local_a)
						pb_w := b.pos + sdf_quat_rotate(b.rot, pt.local_b)
						delta := pa_w - pb_w
						dn := linalg.dot(delta, n)
						pen := pt.pen0 - dn
						tan_err2 := linalg.length2(delta - n * dn)
						if pen <= 0.0 || tan_err2 >= 0.006 * 0.006 {
							all_ok = false
							break
						}
						pa_adj := pa_w - n * (dn * 0.5)
						pb_adj := pb_w + n * (dn * 0.5)
						ref_buf[k] = SDF_Contact{
							body_a      = pr.a,
							body_b      = pr.b,
							point_world = (pa_w + pb_w) * 0.5,
							local_a     = sdf_quat_inv_rotate(a.rot, pa_adj - a.pos),
							local_b     = sdf_quat_inv_rotate(b.rot, pb_adj - b.pos),
							normal      = n,
							penetration = pen,
						}
					}
					if all_ok {
						for k in 0 ..< cnt do append(out_list, ref_buf[k])
						rc_sum += cnt
						continue
					}
				}
			}

			rv := a.vel - b.vel
			rv2 := linalg.length2(rv)
			spec_m := f32(0.0)
			if a.continuous_cd || b.continuous_cd {
				if rv2 > 0.25 {
					spec_m = clamp(math.sqrt(rv2) * h * 0.95, f32(0.0), f32(0.35))
				}
			} else if rv2 > 2.0 * 2.0 {
				spec_m = clamp(math.sqrt(rv2) * h * 0.85, f32(0.0), f32(0.28))
			}
			rc_sum += sdf_collide_pair(a, b, ctx.margin, ctx.max_contacts, raw_sc, out_list, spec_m)
		}
		ctx.raw_cnts[bi] = rc_sum
	}
}

@(private = "file")
_apply_inv_i :: #force_inline proc(b: ^SDF_Body, v: [3]f32) -> [3]f32 {
	if b.body_type != .Dynamic || b.inv_mass <= 0.0 || b.sleeping do return {0, 0, 0}
	if b.is_isotropic_inertia do return v * b.inv_inertia_scalar
	return b.inv_inertia_world * v
}

@(private = "file", optimization_mode = "favor_size")
_build_one_manifold :: #force_inline proc(
	bodies:      []SDF_Body,
	vb:          []SDF_Vel_Body,
	contacts:    []SDF_Contact,
	sp:          SDF_SI_Manifold_Span,
	cache:       []SDF_Pair_Cache_Entry,
	prev_stamp:  u32,
	inv_h:       f32,
	baumgarte:   f32,
	rest_thresh: f32,
	slop:        f32,
) -> (m: SDF_SI_Manifold) #no_bounds_check {
	start := int(sp.start)
	cnt := int(sp.count)
	c0 := &contacts[start]
	a := &bodies[c0.body_a]
	b := &bodies[c0.body_b]
	if a.is_trigger || b.is_trigger {
		m.body_a = c0.body_a
		m.body_b = c0.body_b
		return
	}

	n_sum := c0.normal
	for k in 1 ..< cnt {
		n_sum += contacts[start + k].normal
	}
	n := linalg.normalize0(n_sum)
	if linalg.length2(n) < 0.5 do n = c0.normal

	ma := vb[c0.body_a].inv_mass
	mb := vb[c0.body_b].inv_mass
	mu := a.dynamic_friction if a.dynamic_friction == b.dynamic_friction else math.sqrt(max(a.dynamic_friction, 0.0) * max(b.dynamic_friction, 0.0))
	rest := max(a.restitution, b.restitution)
	entry := _si_cache_find(cache, _si_pair_key(c0.body_a, c0.body_b), prev_stamp)

	m.body_a = c0.body_a
	m.body_b = c0.body_b
	m.normal = n
	m.mu = mu

	avg_pw := [3]f32{0, 0, 0}
	out_cnt := 0
	total_ln := f32(0.0)
	vba := &vb[c0.body_a]
	vbb := &vb[c0.body_b]

	for k in 0 ..< cnt {
		ci := start + k
		c := &contacts[ci]
		ra := c.point_world - a.pos
		rb := c.point_world - b.pos
		rn_a := linalg.cross(ra, n)
		rn_b := linalg.cross(rb, n)
		i_rn_a := _apply_inv_i(a, rn_a)
		i_rn_b := _apply_inv_i(b, rn_b)
		k_n := ma + mb + linalg.dot(rn_a, i_rn_a) + linalg.dot(rn_b, i_rn_b)
		if k_n <= 1e-9 do continue

		bias_v := f32(0.0)
		bias_p := f32(0.0)
		if c.penetration > 0.0 {
			if rest > 1e-4 {
				pre_vn := linalg.dot(vba.vel - vbb.vel, n) + linalg.dot(vba.ang_vel, rn_a) - linalg.dot(vbb.ang_vel, rn_b)
				if -pre_vn > rest_thresh {
					bias_v = -rest * pre_vn
				}
			}
			pen_err := max(c.penetration - slop, f32(0.0))
			// Two-regime spring + anti-merge stop:
			//  - 0..1.4cm: soft compliant Baumgarte (`<=0.42`) keeps weighty impact absorption ("boom" feel)
			//  - > 1.4cm: progressively ramps to `0.88` hard split-impulse projection so objects never merge!
			deep_t := clamp((c.penetration - 0.014) * (1.0 / 0.026), f32(0.0), f32(1.0))
			eff_baum := linalg.lerp(min(baumgarte, f32(0.42)), f32(0.88), deep_t)
			bias_p = (eff_baum * inv_h) * pen_err
		} else {
			bias_v = c.penetration * inv_h
		}

		ln := f32(0.0)
		if entry != nil && linalg.dot(entry.normal_ref, n) >= 0.85 {
			best_d2 := f32(0.035 * 0.035)
			best_pi := -1
			for pi in 0 ..< int(entry.count) {
				d2 := linalg.length2(c.local_a - entry.pts[pi].local_a)
				if d2 < best_d2 {
					best_d2 = d2
					best_pi = pi
				}
			}
			if best_pi >= 0 {
				ln = max(entry.pts[best_pi].lambda_n * 0.98, f32(0.0))
			}
		}

		total_ln += ln
		avg_pw += c.point_world
		m.pts[out_cnt] = SDF_SI_Manifold_Pt{
			rn_a      = rn_a,
			inv_eff_n = 1.0 / k_n,
			rn_b      = rn_b,
			bias_v    = bias_v,
			i_rn_a    = i_rn_a,
			bias_p    = bias_p,
			i_rn_b    = i_rn_b,
			lambda_n  = ln,
			lambda_p  = 0.0,
			orig_idx  = u32(ci),
		}
		out_cnt += 1
	}

	if out_cnt == 0 {
		m.count = 0
		return
	}
	m.count = u8(out_cnt)

	avg_pw /= f32(out_cnt)
	ra_c := avg_pw - a.pos
	rb_c := avg_pw - b.pos
	ref := [3]f32{1, 0, 0} if abs(n.x) < 0.57735 else [3]f32{0, 1, 0}
	t1 := linalg.normalize0(linalg.cross(n, ref))
	t2 := linalg.cross(n, t1)
	m.t1 = t1
	m.t2 = t2

	rt1_a := linalg.cross(ra_c, t1)
	rt1_b := linalg.cross(rb_c, t1)
	i_rt1_a := _apply_inv_i(a, rt1_a)
	i_rt1_b := _apply_inv_i(b, rt1_b)
	k_t1 := ma + mb + linalg.dot(rt1_a, i_rt1_a) + linalg.dot(rt1_b, i_rt1_b)
	m.rt1_a = rt1_a
	m.rt1_b = rt1_b
	m.i_rt1_a = i_rt1_a
	m.i_rt1_b = i_rt1_b
	m.inv_eff_t1 = 1.0 / k_t1 if k_t1 > 1e-9 else f32(0.0)

	rt2_a := linalg.cross(ra_c, t2)
	rt2_b := linalg.cross(rb_c, t2)
	i_rt2_a := _apply_inv_i(a, rt2_a)
	i_rt2_b := _apply_inv_i(b, rt2_b)
	k_t2 := ma + mb + linalg.dot(rt2_a, i_rt2_a) + linalg.dot(rt2_b, i_rt2_b)
	m.rt2_a = rt2_a
	m.rt2_b = rt2_b
	m.i_rt2_a = i_rt2_a
	m.i_rt2_b = i_rt2_b
	m.inv_eff_t2 = 1.0 / k_t2 if k_t2 > 1e-9 else f32(0.0)

	// Torsional (twist) friction around contact normal `n` closes the single-anchor yaw nullspace!
	max_patch_r2 := f32(0.0)
	for pi in 0 ..< out_cnt {
		dp := contacts[m.pts[pi].orig_idx].point_world - avg_pw
		r2 := linalg.length2(dp - n * linalg.dot(dp, n))
		if r2 > max_patch_r2 do max_patch_r2 = r2
	}
	m.twist_rad = max(math.sqrt(max_patch_r2) * 0.85, f32(0.055))
	i_n_a := _apply_inv_i(a, n)
	i_n_b := _apply_inv_i(b, n)
	k_tw := linalg.dot(n, i_n_a) + linalg.dot(n, i_n_b)
	m.i_n_a = i_n_a
	m.i_n_b = i_n_b
	m.inv_eff_tw = 1.0 / k_tw if k_tw > 1e-9 else f32(0.0)

	// World-space tangent impulse re-projection + horizontal anchor-jump damping (prevents 14-DOP bevel spin!)
	if entry != nil && total_ln > 0.0 && linalg.dot(entry.normal_ref, n) >= 0.85 {
		dp_w := avg_pw - entry.avg_pw_ref
		dp_tan2 := linalg.length2(dp_w - n * linalg.dot(dp_w, n))
		jump_damp := math.exp(-dp_tan2 / (0.018 * 0.018))
		lim := mu * total_ln
		lt1_proj := linalg.dot(entry.jt_world, t1) * 0.90 * jump_damp
		lt2_proj := linalg.dot(entry.jt_world, t2) * 0.90 * jump_damp
		m.lambda_t1 = clamp(lt1_proj, -lim, lim)
		m.lambda_t2 = clamp(lt2_proj, -lim, lim)
	}
	return
}

@(private = "file")
_SI_Manifold_Setup_Ctx :: struct {
	bodies:      []SDF_Body,
	vb:          []SDF_Vel_Body,
	contacts:    []SDF_Contact,
	spans:       []SDF_SI_Manifold_Span,
	out_m:       []SDF_SI_Manifold,
	cache:       []SDF_Pair_Cache_Entry,
	prev_stamp:  u32,
	inv_h:       f32,
	baumgarte:   f32,
	rest_thresh: f32,
}

@(private = "file")
_si_manifold_setup_worker :: proc(s, e: int, raw: rawptr) {
	ctx := cast(^_SI_Manifold_Setup_Ctx)raw
	for mi in s ..< e {
		ctx.out_m[mi] = _build_one_manifold(
			ctx.bodies, ctx.vb, ctx.contacts, ctx.spans[mi],
			ctx.cache, ctx.prev_stamp, ctx.inv_h, ctx.baumgarte, ctx.rest_thresh, 0.0015,
		)
	}
}

@(private = "file")
_SI_Batch4_Setup_Ctx :: struct {
	bodies:      []SDF_Body,
	vb:          []SDF_Vel_Body,
	contacts:    []SDF_Contact,
	b4_spans:    []SDF_SI_Batch4_Spans,
	out_b4:      []SDF_SI_Batch4,
	cache:       []SDF_Pair_Cache_Entry,
	prev_stamp:  u32,
	inv_h:       f32,
	baumgarte:   f32,
	rest_thresh: f32,
}

@(private = "file", optimization_mode = "favor_size")
_si_batch4_setup_worker :: proc(s, e: int, raw: rawptr) #no_bounds_check {
	ctx := cast(^_SI_Batch4_Setup_Ctx)raw
	for bi in s ..< e {
		sp4 := ctx.b4_spans[bi]
		ms: [4]SDF_SI_Manifold
		max_p := u8(0)
		for lane in 0 ..< 4 {
			m := _build_one_manifold(
				ctx.bodies, ctx.vb, ctx.contacts, sp4.spans[lane],
				ctx.cache, ctx.prev_stamp, ctx.inv_h, ctx.baumgarte, ctx.rest_thresh, 0.0015,
			)
			ms[lane] = m
			if m.count > max_p do max_p = m.count
		}

		b4: SDF_SI_Batch4
		b4.max_pts = max_p
		anx, any, anz, amu: [4]f32
		at1x, at1y, at1z, at2x, at2y, at2z: [4]f32
		art1ax, art1ay, art1az, art1bx, art1by, art1bz: [4]f32
		irt1ax, irt1ay, irt1az, irt1bx, irt1by, irt1bz: [4]f32
		art2ax, art2ay, art2az, art2bx, art2by, art2bz: [4]f32
		irt2ax, irt2ay, irt2az, irt2bx, irt2by, irt2bz: [4]f32
		inax, inay, inaz, inbx, inby, inbz: [4]f32
		iet1, iet2, ietw, lt1, lt2, twr: [4]f32

		for l in 0 ..< 4 {
			m := &ms[l]
			b4.body_a[l] = m.body_a
			b4.body_b[l] = m.body_b
			b4.pt_cnt[l] = m.count
			anx[l], any[l], anz[l], amu[l] = m.normal.x, m.normal.y, m.normal.z, m.mu
			at1x[l], at1y[l], at1z[l] = m.t1.x, m.t1.y, m.t1.z
			at2x[l], at2y[l], at2z[l] = m.t2.x, m.t2.y, m.t2.z
			art1ax[l], art1ay[l], art1az[l] = m.rt1_a.x, m.rt1_a.y, m.rt1_a.z
			art1bx[l], art1by[l], art1bz[l] = m.rt1_b.x, m.rt1_b.y, m.rt1_b.z
			irt1ax[l], irt1ay[l], irt1az[l] = m.i_rt1_a.x, m.i_rt1_a.y, m.i_rt1_a.z
			irt1bx[l], irt1by[l], irt1bz[l] = m.i_rt1_b.x, m.i_rt1_b.y, m.i_rt1_b.z
			art2ax[l], art2ay[l], art2az[l] = m.rt2_a.x, m.rt2_a.y, m.rt2_a.z
			art2bx[l], art2by[l], art2bz[l] = m.rt2_b.x, m.rt2_b.y, m.rt2_b.z
			irt2ax[l], irt2ay[l], irt2az[l] = m.i_rt2_a.x, m.i_rt2_a.y, m.i_rt2_a.z
			irt2bx[l], irt2by[l], irt2bz[l] = m.i_rt2_b.x, m.i_rt2_b.y, m.i_rt2_b.z
			inax[l], inay[l], inaz[l] = m.i_n_a.x, m.i_n_a.y, m.i_n_a.z
			inbx[l], inby[l], inbz[l] = m.i_n_b.x, m.i_n_b.y, m.i_n_b.z
			iet1[l], iet2[l], ietw[l] = m.inv_eff_t1, m.inv_eff_t2, m.inv_eff_tw
			lt1[l], lt2[l], twr[l] = m.lambda_t1, m.lambda_t2, m.twist_rad
		}
		b4.nx = transmute(simd.f32x4)anx; b4.ny = transmute(simd.f32x4)any; b4.nz = transmute(simd.f32x4)anz; b4.mu = transmute(simd.f32x4)amu
		b4.t1x = transmute(simd.f32x4)at1x; b4.t1y = transmute(simd.f32x4)at1y; b4.t1z = transmute(simd.f32x4)at1z
		b4.t2x = transmute(simd.f32x4)at2x; b4.t2y = transmute(simd.f32x4)at2y; b4.t2z = transmute(simd.f32x4)at2z
		b4.rt1_ax = transmute(simd.f32x4)art1ax; b4.rt1_ay = transmute(simd.f32x4)art1ay; b4.rt1_az = transmute(simd.f32x4)art1az
		b4.rt1_bx = transmute(simd.f32x4)art1bx; b4.rt1_by = transmute(simd.f32x4)art1by; b4.rt1_bz = transmute(simd.f32x4)art1bz
		b4.i_rt1_ax = transmute(simd.f32x4)irt1ax; b4.i_rt1_ay = transmute(simd.f32x4)irt1ay; b4.i_rt1_az = transmute(simd.f32x4)irt1az
		b4.i_rt1_bx = transmute(simd.f32x4)irt1bx; b4.i_rt1_by = transmute(simd.f32x4)irt1by; b4.i_rt1_bz = transmute(simd.f32x4)irt1bz
		b4.rt2_ax = transmute(simd.f32x4)art2ax; b4.rt2_ay = transmute(simd.f32x4)art2ay; b4.rt2_az = transmute(simd.f32x4)art2az
		b4.rt2_bx = transmute(simd.f32x4)art2bx; b4.rt2_by = transmute(simd.f32x4)art2by; b4.rt2_bz = transmute(simd.f32x4)art2bz
		b4.i_rt2_ax = transmute(simd.f32x4)irt2ax; b4.i_rt2_ay = transmute(simd.f32x4)irt2ay; b4.i_rt2_az = transmute(simd.f32x4)irt2az
		b4.i_rt2_bx = transmute(simd.f32x4)irt2bx; b4.i_rt2_by = transmute(simd.f32x4)irt2by; b4.i_rt2_bz = transmute(simd.f32x4)irt2bz
		b4.i_n_ax = transmute(simd.f32x4)inax; b4.i_n_ay = transmute(simd.f32x4)inay; b4.i_n_az = transmute(simd.f32x4)inaz
		b4.i_n_bx = transmute(simd.f32x4)inbx; b4.i_n_by = transmute(simd.f32x4)inby; b4.i_n_bz = transmute(simd.f32x4)inbz
		b4.inv_eff_t1 = transmute(simd.f32x4)iet1
		b4.inv_eff_t2 = transmute(simd.f32x4)iet2
		b4.inv_eff_tw = transmute(simd.f32x4)ietw
		b4.lambda_t1  = transmute(simd.f32x4)lt1
		b4.lambda_t2  = transmute(simd.f32x4)lt2
		b4.lambda_tw  = simd.f32x4(0.0)
		b4.twist_rad  = transmute(simd.f32x4)twr

		for pi in 0 ..< int(max_p) {
			rnax, rnay, rnaz, rnbx, rnby, rnbz: [4]f32
			irnax, irnay, irnaz, irnbx, irnby, irnbz: [4]f32
			ien, bv, bp, ln: [4]f32
			oids: [4]u32
			for l in 0 ..< 4 {
				if pi < int(ms[l].count) {
					pt := &ms[l].pts[pi]
					rnax[l], rnay[l], rnaz[l] = pt.rn_a.x, pt.rn_a.y, pt.rn_a.z
					rnbx[l], rnby[l], rnbz[l] = pt.rn_b.x, pt.rn_b.y, pt.rn_b.z
					irnax[l], irnay[l], irnaz[l] = pt.i_rn_a.x, pt.i_rn_a.y, pt.i_rn_a.z
					irnbx[l], irnby[l], irnbz[l] = pt.i_rn_b.x, pt.i_rn_b.y, pt.i_rn_b.z
					ien[l], bv[l], bp[l], ln[l] = pt.inv_eff_n, pt.bias_v, pt.bias_p, pt.lambda_n
					oids[l] = pt.orig_idx
				}
			}
			b4p := &b4.pts[pi]
			b4p.rn_ax = transmute(simd.f32x4)rnax; b4p.rn_ay = transmute(simd.f32x4)rnay; b4p.rn_az = transmute(simd.f32x4)rnaz
			b4p.rn_bx = transmute(simd.f32x4)rnbx; b4p.rn_by = transmute(simd.f32x4)rnby; b4p.rn_bz = transmute(simd.f32x4)rnbz
			b4p.i_rn_ax = transmute(simd.f32x4)irnax; b4p.i_rn_ay = transmute(simd.f32x4)irnay; b4p.i_rn_az = transmute(simd.f32x4)irnaz
			b4p.i_rn_bx = transmute(simd.f32x4)irnbx; b4p.i_rn_by = transmute(simd.f32x4)irnby; b4p.i_rn_bz = transmute(simd.f32x4)irnbz
			b4p.inv_eff_n = transmute(simd.f32x4)ien
			b4p.bias_v = transmute(simd.f32x4)bv
			b4p.bias_p = transmute(simd.f32x4)bp
			b4p.lambda_n = transmute(simd.f32x4)ln
			b4p.lambda_p = simd.f32x4(0.0)
			b4p.orig_idx = oids
		}
		ctx.out_b4[bi] = b4
	}
}

@(private = "file")
_SI_Batch8_Setup_Ctx :: struct {
	bodies:      []SDF_Body,
	vb:          []SDF_Vel_Body,
	contacts:    []SDF_Contact,
	b8_spans:    []SDF_SI_Batch8_Spans,
	out_b8:      []SDF_SI_Batch8,
	cache:       []SDF_Pair_Cache_Entry,
	prev_stamp:  u32,
	inv_h:       f32,
	baumgarte:   f32,
	rest_thresh: f32,
}

@(private = "file", optimization_mode = "favor_size")
_si_batch8_setup_worker :: proc(s, e: int, raw: rawptr) #no_bounds_check {
	ctx := cast(^_SI_Batch8_Setup_Ctx)raw
	for bi in s ..< e {
		sp8 := ctx.b8_spans[bi]
		ms: [8]SDF_SI_Manifold
		max_p := u8(0)
		for lane in 0 ..< 8 {
			m := _build_one_manifold(
				ctx.bodies, ctx.vb, ctx.contacts, sp8.spans[lane],
				ctx.cache, ctx.prev_stamp, ctx.inv_h, ctx.baumgarte, ctx.rest_thresh, 0.0015,
			)
			ms[lane] = m
			if m.count > max_p do max_p = m.count
		}

		b8: SDF_SI_Batch8
		b8.max_pts = max_p
		anx, any, anz, amu: [8]f32
		at1x, at1y, at1z, at2x, at2y, at2z: [8]f32
		art1ax, art1ay, art1az, art1bx, art1by, art1bz: [8]f32
		irt1ax, irt1ay, irt1az, irt1bx, irt1by, irt1bz: [8]f32
		art2ax, art2ay, art2az, art2bx, art2by, art2bz: [8]f32
		irt2ax, irt2ay, irt2az, irt2bx, irt2by, irt2bz: [8]f32
		inax, inay, inaz, inbx, inby, inbz: [8]f32
		iet1, iet2, ietw, lt1, lt2, twr: [8]f32

		for l in 0 ..< 8 {
			m := &ms[l]
			b8.body_a[l] = m.body_a
			b8.body_b[l] = m.body_b
			b8.pt_cnt[l] = m.count
			anx[l], any[l], anz[l], amu[l] = m.normal.x, m.normal.y, m.normal.z, m.mu
			at1x[l], at1y[l], at1z[l] = m.t1.x, m.t1.y, m.t1.z
			at2x[l], at2y[l], at2z[l] = m.t2.x, m.t2.y, m.t2.z
			art1ax[l], art1ay[l], art1az[l] = m.rt1_a.x, m.rt1_a.y, m.rt1_a.z
			art1bx[l], art1by[l], art1bz[l] = m.rt1_b.x, m.rt1_b.y, m.rt1_b.z
			irt1ax[l], irt1ay[l], irt1az[l] = m.i_rt1_a.x, m.i_rt1_a.y, m.i_rt1_a.z
			irt1bx[l], irt1by[l], irt1bz[l] = m.i_rt1_b.x, m.i_rt1_b.y, m.i_rt1_b.z
			art2ax[l], art2ay[l], art2az[l] = m.rt2_a.x, m.rt2_a.y, m.rt2_a.z
			art2bx[l], art2by[l], art2bz[l] = m.rt2_b.x, m.rt2_b.y, m.rt2_b.z
			irt2ax[l], irt2ay[l], irt2az[l] = m.i_rt2_a.x, m.i_rt2_a.y, m.i_rt2_a.z
			irt2bx[l], irt2by[l], irt2bz[l] = m.i_rt2_b.x, m.i_rt2_b.y, m.i_rt2_b.z
			inax[l], inay[l], inaz[l] = m.i_n_a.x, m.i_n_a.y, m.i_n_a.z
			inbx[l], inby[l], inbz[l] = m.i_n_b.x, m.i_n_b.y, m.i_n_b.z
			iet1[l], iet2[l], ietw[l] = m.inv_eff_t1, m.inv_eff_t2, m.inv_eff_tw
			lt1[l], lt2[l], twr[l] = m.lambda_t1, m.lambda_t2, m.twist_rad
		}
		b8.nx = transmute(simd.f32x8)anx; b8.ny = transmute(simd.f32x8)any; b8.nz = transmute(simd.f32x8)anz; b8.mu = transmute(simd.f32x8)amu
		b8.t1x = transmute(simd.f32x8)at1x; b8.t1y = transmute(simd.f32x8)at1y; b8.t1z = transmute(simd.f32x8)at1z
		b8.t2x = transmute(simd.f32x8)at2x; b8.t2y = transmute(simd.f32x8)at2y; b8.t2z = transmute(simd.f32x8)at2z
		b8.rt1_ax = transmute(simd.f32x8)art1ax; b8.rt1_ay = transmute(simd.f32x8)art1ay; b8.rt1_az = transmute(simd.f32x8)art1az
		b8.rt1_bx = transmute(simd.f32x8)art1bx; b8.rt1_by = transmute(simd.f32x8)art1by; b8.rt1_bz = transmute(simd.f32x8)art1bz
		b8.i_rt1_ax = transmute(simd.f32x8)irt1ax; b8.i_rt1_ay = transmute(simd.f32x8)irt1ay; b8.i_rt1_az = transmute(simd.f32x8)irt1az
		b8.i_rt1_bx = transmute(simd.f32x8)irt1bx; b8.i_rt1_by = transmute(simd.f32x8)irt1by; b8.i_rt1_bz = transmute(simd.f32x8)irt1bz
		b8.rt2_ax = transmute(simd.f32x8)art2ax; b8.rt2_ay = transmute(simd.f32x8)art2ay; b8.rt2_az = transmute(simd.f32x8)art2az
		b8.rt2_bx = transmute(simd.f32x8)art2bx; b8.rt2_by = transmute(simd.f32x8)art2by; b8.rt2_bz = transmute(simd.f32x8)art2bz
		b8.i_rt2_ax = transmute(simd.f32x8)irt2ax; b8.i_rt2_ay = transmute(simd.f32x8)irt2ay; b8.i_rt2_az = transmute(simd.f32x8)irt2az
		b8.i_rt2_bx = transmute(simd.f32x8)irt2bx; b8.i_rt2_by = transmute(simd.f32x8)irt2by; b8.i_rt2_bz = transmute(simd.f32x8)irt2bz
		b8.i_n_ax = transmute(simd.f32x8)inax; b8.i_n_ay = transmute(simd.f32x8)inay; b8.i_n_az = transmute(simd.f32x8)inaz
		b8.i_n_bx = transmute(simd.f32x8)inbx; b8.i_n_by = transmute(simd.f32x8)inby; b8.i_n_bz = transmute(simd.f32x8)inbz
		b8.inv_eff_t1 = transmute(simd.f32x8)iet1
		b8.inv_eff_t2 = transmute(simd.f32x8)iet2
		b8.inv_eff_tw = transmute(simd.f32x8)ietw
		b8.lambda_t1  = transmute(simd.f32x8)lt1
		b8.lambda_t2  = transmute(simd.f32x8)lt2
		b8.lambda_tw  = simd.f32x8(0.0)
		b8.twist_rad  = transmute(simd.f32x8)twr

		for pi in 0 ..< int(max_p) {
			rnax, rnay, rnaz, rnbx, rnby, rnbz: [8]f32
			irnax, irnay, irnaz, irnbx, irnby, irnbz: [8]f32
			ien, bv, bp, ln: [8]f32
			oids: [8]u32
			for l in 0 ..< 8 {
				if pi < int(ms[l].count) {
					pt := &ms[l].pts[pi]
					rnax[l], rnay[l], rnaz[l] = pt.rn_a.x, pt.rn_a.y, pt.rn_a.z
					rnbx[l], rnby[l], rnbz[l] = pt.rn_b.x, pt.rn_b.y, pt.rn_b.z
					irnax[l], irnay[l], irnaz[l] = pt.i_rn_a.x, pt.i_rn_a.y, pt.i_rn_a.z
					irnbx[l], irnby[l], irnbz[l] = pt.i_rn_b.x, pt.i_rn_b.y, pt.i_rn_b.z
					ien[l], bv[l], bp[l], ln[l] = pt.inv_eff_n, pt.bias_v, pt.bias_p, pt.lambda_n
					oids[l] = pt.orig_idx
				}
			}
			b8p := &b8.pts[pi]
			b8p.rn_ax = transmute(simd.f32x8)rnax; b8p.rn_ay = transmute(simd.f32x8)rnay; b8p.rn_az = transmute(simd.f32x8)rnaz
			b8p.rn_bx = transmute(simd.f32x8)rnbx; b8p.rn_by = transmute(simd.f32x8)rnby; b8p.rn_bz = transmute(simd.f32x8)rnbz
			b8p.i_rn_ax = transmute(simd.f32x8)irnax; b8p.i_rn_ay = transmute(simd.f32x8)irnay; b8p.i_rn_az = transmute(simd.f32x8)irnaz
			b8p.i_rn_bx = transmute(simd.f32x8)irnbx; b8p.i_rn_by = transmute(simd.f32x8)irnby; b8p.i_rn_bz = transmute(simd.f32x8)irnbz
			b8p.inv_eff_n = transmute(simd.f32x8)ien
			b8p.bias_v = transmute(simd.f32x8)bv
			b8p.bias_p = transmute(simd.f32x8)bp
			b8p.lambda_n = transmute(simd.f32x8)ln
			b8p.lambda_p = simd.f32x8(0.0)
			b8p.orig_idx = oids
		}
		ctx.out_b8[bi] = b8
	}
}

@(private = "file", optimization_mode = "favor_size")
_solve_si_vel_manifold :: #force_inline proc(vb: []SDF_Vel_Body, m: ^SDF_SI_Manifold) #no_bounds_check {
	cnt := int(m.count)
	if cnt == 0 do return
	a := &vb[m.body_a]
	b := &vb[m.body_b]
	va, wa, ma := a.vel, a.ang_vel, a.inv_mass
	vb_v, wb, mb := b.vel, b.ang_vel, b.inv_mass
	n := m.normal

	total_ln := f32(0.0)
	for pi in 0 ..< cnt {
		pt := &m.pts[pi]
		vn := linalg.dot(va - vb_v, n) + linalg.dot(wa, pt.rn_a) - linalg.dot(wb, pt.rn_b)
		dl := (pt.bias_v - vn) * pt.inv_eff_n
		new_l := max(pt.lambda_n + dl, f32(0.0))
		dl = new_l - pt.lambda_n
		pt.lambda_n = new_l
		total_ln += new_l
		if dl != 0.0 {
			if ma > 0.0 {
				va += n * (dl * ma)
				wa += pt.i_rn_a * dl
			}
			if mb > 0.0 {
				vb_v -= n * (dl * mb)
				wb -= pt.i_rn_b * dl
			}
		}
	}

	lim := m.mu * total_ln
	if lim > 0.0 {
		vt1 := linalg.dot(va - vb_v, m.t1) + linalg.dot(wa, m.rt1_a) - linalg.dot(wb, m.rt1_b)
		dl_t1 := -vt1 * m.inv_eff_t1
		new_lt1 := clamp(m.lambda_t1 + dl_t1, -lim, lim)
		dl_t1 = new_lt1 - m.lambda_t1
		m.lambda_t1 = new_lt1
		if dl_t1 != 0.0 {
			if ma > 0.0 { va += m.t1 * (dl_t1 * ma); wa += m.i_rt1_a * dl_t1 }
			if mb > 0.0 { vb_v -= m.t1 * (dl_t1 * mb); wb -= m.i_rt1_b * dl_t1 }
		}

		vt2 := linalg.dot(va - vb_v, m.t2) + linalg.dot(wa, m.rt2_a) - linalg.dot(wb, m.rt2_b)
		dl_t2 := -vt2 * m.inv_eff_t2
		new_lt2 := clamp(m.lambda_t2 + dl_t2, -lim, lim)
		dl_t2 = new_lt2 - m.lambda_t2
		m.lambda_t2 = new_lt2
		if dl_t2 != 0.0 {
			if ma > 0.0 { va += m.t2 * (dl_t2 * ma); wa += m.i_rt2_a * dl_t2 }
			if mb > 0.0 { vb_v -= m.t2 * (dl_t2 * mb); wb -= m.i_rt2_b * dl_t2 }
		}

		// 1D Torsional twist friction around contact normal `n`
		lim_tw := lim * m.twist_rad
		v_tw := linalg.dot(wa - wb, n)
		dl_tw := -v_tw * m.inv_eff_tw
		new_ltw := clamp(m.lambda_tw + dl_tw, -lim_tw, lim_tw)
		dl_tw = new_ltw - m.lambda_tw
		m.lambda_tw = new_ltw
		if dl_tw != 0.0 {
			if ma > 0.0 do wa += m.i_n_a * dl_tw
			if mb > 0.0 do wb -= m.i_n_b * dl_tw
		}
	}

	a.vel, a.ang_vel = va, wa
	b.vel, b.ang_vel = vb_v, wb
}

@(private = "file", optimization_mode = "favor_size")
_solve_si_pos_manifold :: #force_inline proc(vb: []SDF_Vel_Body, pb: []SDF_Pseudo_Body, m: ^SDF_SI_Manifold) #no_bounds_check {
	cnt := int(m.count)
	if cnt == 0 do return
	pa := &pb[m.body_a]
	pb_b := &pb[m.body_b]
	ma := vb[m.body_a].inv_mass
	mb := vb[m.body_b].inv_mass
	pva, pwa := pa.p_vel, pa.p_ang_vel
	pvb, pwb := pb_b.p_vel, pb_b.p_ang_vel
	n := m.normal

	for pi in 0 ..< cnt {
		pt := &m.pts[pi]
		if pt.bias_p <= 0.0 do continue
		pvn := linalg.dot(pva - pvb, n) + linalg.dot(pwa, pt.rn_a) - linalg.dot(pwb, pt.rn_b)
		dl_p := (pt.bias_p - pvn) * pt.inv_eff_n
		new_lp := max(pt.lambda_p + dl_p, f32(0.0))
		dl_p = new_lp - pt.lambda_p
		pt.lambda_p = new_lp
		if dl_p != 0.0 {
			if ma > 0.0 { pva += n * (dl_p * ma); pwa += pt.i_rn_a * dl_p }
			if mb > 0.0 { pvb -= n * (dl_p * mb); pwb -= pt.i_rn_b * dl_p }
		}
	}

	pa.p_vel, pa.p_ang_vel = pva, pwa
	pb_b.p_vel, pb_b.p_ang_vel = pvb, pwb
}

@(private = "file", optimization_mode = "favor_size")
_solve_si_vel_batch4 :: #force_inline proc(vb: []SDF_Vel_Body, b4: ^SDF_SI_Batch4) #no_bounds_check {
	mp := int(b4.max_pts)
	if mp == 0 do return

	va0, va1, va2, va3 := &vb[b4.body_a[0]], &vb[b4.body_a[1]], &vb[b4.body_a[2]], &vb[b4.body_a[3]]
	vb0, vb1, vb2, vb3 := &vb[b4.body_b[0]], &vb[b4.body_b[1]], &vb[b4.body_b[2]], &vb[b4.body_b[3]]

	vax := simd.f32x4{va0.vel.x, va1.vel.x, va2.vel.x, va3.vel.x}
	vay := simd.f32x4{va0.vel.y, va1.vel.y, va2.vel.y, va3.vel.y}
	vaz := simd.f32x4{va0.vel.z, va1.vel.z, va2.vel.z, va3.vel.z}
	wax := simd.f32x4{va0.ang_vel.x, va1.ang_vel.x, va2.ang_vel.x, va3.ang_vel.x}
	way := simd.f32x4{va0.ang_vel.y, va1.ang_vel.y, va2.ang_vel.y, va3.ang_vel.y}
	waz := simd.f32x4{va0.ang_vel.z, va1.ang_vel.z, va2.ang_vel.z, va3.ang_vel.z}

	vbx := simd.f32x4{vb0.vel.x, vb1.vel.x, vb2.vel.x, vb3.vel.x}
	vby := simd.f32x4{vb0.vel.y, vb1.vel.y, vb2.vel.y, vb3.vel.y}
	vbz := simd.f32x4{vb0.vel.z, vb1.vel.z, vb2.vel.z, vb3.vel.z}
	wbx := simd.f32x4{vb0.ang_vel.x, vb1.ang_vel.x, vb2.ang_vel.x, vb3.ang_vel.x}
	wby := simd.f32x4{vb0.ang_vel.y, vb1.ang_vel.y, vb2.ang_vel.y, vb3.ang_vel.y}
	wbz := simd.f32x4{vb0.ang_vel.z, vb1.ang_vel.z, vb2.ang_vel.z, vb3.ang_vel.z}

	ma := simd.f32x4{va0.inv_mass, va1.inv_mass, va2.inv_mass, va3.inv_mass}
	mb := simd.f32x4{vb0.inv_mass, vb1.inv_mass, vb2.inv_mass, vb3.inv_mass}
	vzero := simd.f32x4(0.0)
	nx, ny, nz := b4.nx, b4.ny, b4.nz

	total_ln := vzero
	for pi in 0 ..< mp {
		pt := &b4.pts[pi]
		vn := (vax - vbx) * nx + (vay - vby) * ny + (vaz - vbz) * nz +
		      (wax * pt.rn_ax + way * pt.rn_ay + waz * pt.rn_az) -
		      (wbx * pt.rn_bx + wby * pt.rn_by + wbz * pt.rn_bz)
		dl := (pt.bias_v - vn) * pt.inv_eff_n
		new_l := simd.max(pt.lambda_n + dl, vzero)
		dl = new_l - pt.lambda_n
		pt.lambda_n = new_l
		total_ln += new_l

		dla := dl * ma
		dlb := dl * mb
		vax += nx * dla; vay += ny * dla; vaz += nz * dla
		wax += pt.i_rn_ax * dl; way += pt.i_rn_ay * dl; waz += pt.i_rn_az * dl
		vbx -= nx * dlb; vby -= ny * dlb; vbz -= nz * dlb
		wbx -= pt.i_rn_bx * dl; wby -= pt.i_rn_by * dl; wbz -= pt.i_rn_bz * dl
	}

	lim := b4.mu * total_ln
	neg_lim := -lim
	t1x, t1y, t1z := b4.t1x, b4.t1y, b4.t1z
	vt1 := (vax - vbx) * t1x + (vay - vby) * t1y + (vaz - vbz) * t1z +
	       (wax * b4.rt1_ax + way * b4.rt1_ay + waz * b4.rt1_az) -
	       (wbx * b4.rt1_bx + wby * b4.rt1_by + wbz * b4.rt1_bz)
	dl_t1 := -vt1 * b4.inv_eff_t1
	new_lt1 := simd.min(simd.max(b4.lambda_t1 + dl_t1, neg_lim), lim)
	dl_t1 = new_lt1 - b4.lambda_t1
	b4.lambda_t1 = new_lt1
	dt1a := dl_t1 * ma
	dt1b := dl_t1 * mb
	vax += t1x * dt1a; vay += t1y * dt1a; vaz += t1z * dt1a
	wax += b4.i_rt1_ax * dl_t1; way += b4.i_rt1_ay * dl_t1; waz += b4.i_rt1_az * dl_t1
	vbx -= t1x * dt1b; vby -= t1y * dt1b; vbz -= t1z * dt1b
	wbx -= b4.i_rt1_bx * dl_t1; wby -= b4.i_rt1_by * dl_t1; wbz -= b4.i_rt1_bz * dl_t1

	t2x, t2y, t2z := b4.t2x, b4.t2y, b4.t2z
	vt2 := (vax - vbx) * t2x + (vay - vby) * t2y + (vaz - vbz) * t2z +
	       (wax * b4.rt2_ax + way * b4.rt2_ay + waz * b4.rt2_az) -
	       (wbx * b4.rt2_bx + wby * b4.rt2_by + wbz * b4.rt2_bz)
	dl_t2 := -vt2 * b4.inv_eff_t2
	new_lt2 := simd.min(simd.max(b4.lambda_t2 + dl_t2, neg_lim), lim)
	dl_t2 = new_lt2 - b4.lambda_t2
	b4.lambda_t2 = new_lt2
	dt2a := dl_t2 * ma
	dt2b := dl_t2 * mb
	vax += t2x * dt2a; vay += t2y * dt2a; vaz += t2z * dt2a
	wax += b4.i_rt2_ax * dl_t2; way += b4.i_rt2_ay * dl_t2; waz += b4.i_rt2_az * dl_t2
	vbx -= t2x * dt2b; vby -= t2y * dt2b; vbz -= t2z * dt2b
	wbx -= b4.i_rt2_bx * dl_t2; wby -= b4.i_rt2_by * dl_t2; wbz -= b4.i_rt2_bz * dl_t2

	// 4-wide SIMD Torsional twist friction around contact normal `n`
	lim_tw := lim * b4.twist_rad
	neg_lim_tw := -lim_tw
	v_tw := (wax - wbx) * nx + (way - wby) * ny + (waz - wbz) * nz
	dl_tw := -v_tw * b4.inv_eff_tw
	new_ltw := simd.min(simd.max(b4.lambda_tw + dl_tw, neg_lim_tw), lim_tw)
	dl_tw = new_ltw - b4.lambda_tw
	b4.lambda_tw = new_ltw
	wax += b4.i_n_ax * dl_tw; way += b4.i_n_ay * dl_tw; waz += b4.i_n_az * dl_tw
	wbx -= b4.i_n_bx * dl_tw; wby -= b4.i_n_by * dl_tw; wbz -= b4.i_n_bz * dl_tw

	avax, avay, avaz := transmute([4]f32)vax, transmute([4]f32)vay, transmute([4]f32)vaz
	awax, away, awaz := transmute([4]f32)wax, transmute([4]f32)way, transmute([4]f32)waz
	avbx, avby, avbz := transmute([4]f32)vbx, transmute([4]f32)vby, transmute([4]f32)vbz
	awbx, awby, awbz := transmute([4]f32)wbx, transmute([4]f32)wby, transmute([4]f32)wbz

	if va0.inv_mass > 0.0 { va0.vel = {avax[0], avay[0], avaz[0]}; va0.ang_vel = {awax[0], away[0], awaz[0]} }
	if va1.inv_mass > 0.0 { va1.vel = {avax[1], avay[1], avaz[1]}; va1.ang_vel = {awax[1], away[1], awaz[1]} }
	if va2.inv_mass > 0.0 { va2.vel = {avax[2], avay[2], avaz[2]}; va2.ang_vel = {awax[2], away[2], awaz[2]} }
	if va3.inv_mass > 0.0 { va3.vel = {avax[3], avay[3], avaz[3]}; va3.ang_vel = {awax[3], away[3], awaz[3]} }

	if vb0.inv_mass > 0.0 { vb0.vel = {avbx[0], avby[0], avbz[0]}; vb0.ang_vel = {awbx[0], awby[0], awbz[0]} }
	if vb1.inv_mass > 0.0 { vb1.vel = {avbx[1], avby[1], avbz[1]}; vb1.ang_vel = {awbx[1], awby[1], awbz[1]} }
	if vb2.inv_mass > 0.0 { vb2.vel = {avbx[2], avby[2], avbz[2]}; vb2.ang_vel = {awbx[2], awby[2], awbz[2]} }
	if vb3.inv_mass > 0.0 { vb3.vel = {avbx[3], avby[3], avbz[3]}; vb3.ang_vel = {awbx[3], awby[3], awbz[3]} }
}

@(private = "file", optimization_mode = "favor_size")
_solve_si_pos_batch4 :: #force_inline proc(vb: []SDF_Vel_Body, pb: []SDF_Pseudo_Body, b4: ^SDF_SI_Batch4) #no_bounds_check {
	mp := int(b4.max_pts)
	if mp == 0 do return

	pa0, pa1, pa2, pa3 := &pb[b4.body_a[0]], &pb[b4.body_a[1]], &pb[b4.body_a[2]], &pb[b4.body_a[3]]
	pb0, pb1, pb2, pb3 := &pb[b4.body_b[0]], &pb[b4.body_b[1]], &pb[b4.body_b[2]], &pb[b4.body_b[3]]
	ma0, ma1, ma2, ma3 := vb[b4.body_a[0]].inv_mass, vb[b4.body_a[1]].inv_mass, vb[b4.body_a[2]].inv_mass, vb[b4.body_a[3]].inv_mass
	mb0, mb1, mb2, mb3 := vb[b4.body_b[0]].inv_mass, vb[b4.body_b[1]].inv_mass, vb[b4.body_b[2]].inv_mass, vb[b4.body_b[3]].inv_mass

	pvax := simd.f32x4{pa0.p_vel.x, pa1.p_vel.x, pa2.p_vel.x, pa3.p_vel.x}
	pvay := simd.f32x4{pa0.p_vel.y, pa1.p_vel.y, pa2.p_vel.y, pa3.p_vel.y}
	pvaz := simd.f32x4{pa0.p_vel.z, pa1.p_vel.z, pa2.p_vel.z, pa3.p_vel.z}
	pwax := simd.f32x4{pa0.p_ang_vel.x, pa1.p_ang_vel.x, pa2.p_ang_vel.x, pa3.p_ang_vel.x}
	pway := simd.f32x4{pa0.p_ang_vel.y, pa1.p_ang_vel.y, pa2.p_ang_vel.y, pa3.p_ang_vel.y}
	pwaz := simd.f32x4{pa0.p_ang_vel.z, pa1.p_ang_vel.z, pa2.p_ang_vel.z, pa3.p_ang_vel.z}

	pvbx := simd.f32x4{pb0.p_vel.x, pb1.p_vel.x, pb2.p_vel.x, pb3.p_vel.x}
	pvby := simd.f32x4{pb0.p_vel.y, pb1.p_vel.y, pb2.p_vel.y, pb3.p_vel.y}
	pvbz := simd.f32x4{pb0.p_vel.z, pb1.p_vel.z, pb2.p_vel.z, pb3.p_vel.z}
	pwbx := simd.f32x4{pb0.p_ang_vel.x, pb1.p_ang_vel.x, pb2.p_ang_vel.x, pb3.p_ang_vel.x}
	pwby := simd.f32x4{pb0.p_ang_vel.y, pb1.p_ang_vel.y, pb2.p_ang_vel.y, pb3.p_ang_vel.y}
	pwbz := simd.f32x4{pb0.p_ang_vel.z, pb1.p_ang_vel.z, pb2.p_ang_vel.z, pb3.p_ang_vel.z}

	ma := simd.f32x4{ma0, ma1, ma2, ma3}
	mb := simd.f32x4{mb0, mb1, mb2, mb3}
	vzero := simd.f32x4(0.0)
	nx, ny, nz := b4.nx, b4.ny, b4.nz

	for pi in 0 ..< mp {
		pt := &b4.pts[pi]
		pvn := (pvax - pvbx) * nx + (pvay - pvby) * ny + (pvaz - pvbz) * nz +
		       (pwax * pt.rn_ax + pway * pt.rn_ay + pwaz * pt.rn_az) -
		       (pwbx * pt.rn_bx + pwby * pt.rn_by + pwbz * pt.rn_bz)
		dl_p := (pt.bias_p - pvn) * pt.inv_eff_n
		new_lp := simd.max(pt.lambda_p + dl_p, vzero)
		dl_p = new_lp - pt.lambda_p
		pt.lambda_p = new_lp

		dla := dl_p * ma
		dlb := dl_p * mb
		pvax += nx * dla; pvay += ny * dla; pvaz += nz * dla
		pwax += pt.i_rn_ax * dl_p; pway += pt.i_rn_ay * dl_p; pwaz += pt.i_rn_az * dl_p
		pvbx -= nx * dlb; pvby -= ny * dlb; pvbz -= nz * dlb
		pwbx -= pt.i_rn_bx * dl_p; pwby -= pt.i_rn_by * dl_p; pwbz -= pt.i_rn_bz * dl_p
	}

	apvax, apvay, apvaz := transmute([4]f32)pvax, transmute([4]f32)pvay, transmute([4]f32)pvaz
	apwax, apway, apwaz := transmute([4]f32)pwax, transmute([4]f32)pway, transmute([4]f32)pwaz
	apvbx, apvby, apvbz := transmute([4]f32)pvbx, transmute([4]f32)pvby, transmute([4]f32)pvbz
	apwbx, apwby, apwbz := transmute([4]f32)pwbx, transmute([4]f32)pwby, transmute([4]f32)pwbz

	if ma0 > 0.0 { pa0.p_vel = {apvax[0], apvay[0], apvaz[0]}; pa0.p_ang_vel = {apwax[0], apway[0], apwaz[0]} }
	if ma1 > 0.0 { pa1.p_vel = {apvax[1], apvay[1], apvaz[1]}; pa1.p_ang_vel = {apwax[1], apway[1], apwaz[1]} }
	if ma2 > 0.0 { pa2.p_vel = {apvax[2], apvay[2], apvaz[2]}; pa2.p_ang_vel = {apwax[2], apway[2], apwaz[2]} }
	if ma3 > 0.0 { pa3.p_vel = {apvax[3], apvay[3], apvaz[3]}; pa3.p_ang_vel = {apwax[3], apway[3], apwaz[3]} }

	if mb0 > 0.0 { pb0.p_vel = {apvbx[0], apvby[0], apvbz[0]}; pb0.p_ang_vel = {apwbx[0], apwby[0], apwbz[0]} }
	if mb1 > 0.0 { pb1.p_vel = {apvbx[1], apvby[1], apvbz[1]}; pb1.p_ang_vel = {apwbx[1], apwby[1], apwbz[1]} }
	if mb2 > 0.0 { pb2.p_vel = {apvbx[2], apvby[2], apvbz[2]}; pb2.p_ang_vel = {apwbx[2], apwby[2], apwbz[2]} }
	if mb3 > 0.0 { pb3.p_vel = {apvbx[3], apvby[3], apvbz[3]}; pb3.p_ang_vel = {apwbx[3], apwby[3], apwbz[3]} }
}

@(private = "file", optimization_mode = "favor_size")
_solve_si_vel_batch8 :: #force_inline proc(vb: []SDF_Vel_Body, b8: ^SDF_SI_Batch8) #no_bounds_check {
	mp := int(b8.max_pts)
	if mp == 0 do return

	va0, va1, va2, va3 := &vb[b8.body_a[0]], &vb[b8.body_a[1]], &vb[b8.body_a[2]], &vb[b8.body_a[3]]
	va4, va5, va6, va7 := &vb[b8.body_a[4]], &vb[b8.body_a[5]], &vb[b8.body_a[6]], &vb[b8.body_a[7]]
	vb0, vb1, vb2, vb3 := &vb[b8.body_b[0]], &vb[b8.body_b[1]], &vb[b8.body_b[2]], &vb[b8.body_b[3]]
	vb4, vb5, vb6, vb7 := &vb[b8.body_b[4]], &vb[b8.body_b[5]], &vb[b8.body_b[6]], &vb[b8.body_b[7]]

	vax := simd.f32x8{va0.vel.x, va1.vel.x, va2.vel.x, va3.vel.x, va4.vel.x, va5.vel.x, va6.vel.x, va7.vel.x}
	vay := simd.f32x8{va0.vel.y, va1.vel.y, va2.vel.y, va3.vel.y, va4.vel.y, va5.vel.y, va6.vel.y, va7.vel.y}
	vaz := simd.f32x8{va0.vel.z, va1.vel.z, va2.vel.z, va3.vel.z, va4.vel.z, va5.vel.z, va6.vel.z, va7.vel.z}
	wax := simd.f32x8{va0.ang_vel.x, va1.ang_vel.x, va2.ang_vel.x, va3.ang_vel.x, va4.ang_vel.x, va5.ang_vel.x, va6.ang_vel.x, va7.ang_vel.x}
	way := simd.f32x8{va0.ang_vel.y, va1.ang_vel.y, va2.ang_vel.y, va3.ang_vel.y, va4.ang_vel.y, va5.ang_vel.y, va6.ang_vel.y, va7.ang_vel.y}
	waz := simd.f32x8{va0.ang_vel.z, va1.ang_vel.z, va2.ang_vel.z, va3.ang_vel.z, va4.ang_vel.z, va5.ang_vel.z, va6.ang_vel.z, va7.ang_vel.z}

	vbx := simd.f32x8{vb0.vel.x, vb1.vel.x, vb2.vel.x, vb3.vel.x, vb4.vel.x, vb5.vel.x, vb6.vel.x, vb7.vel.x}
	vby := simd.f32x8{vb0.vel.y, vb1.vel.y, vb2.vel.y, vb3.vel.y, vb4.vel.y, vb5.vel.y, vb6.vel.y, vb7.vel.y}
	vbz := simd.f32x8{vb0.vel.z, vb1.vel.z, vb2.vel.z, vb3.vel.z, vb4.vel.z, vb5.vel.z, vb6.vel.z, vb7.vel.z}
	wbx := simd.f32x8{vb0.ang_vel.x, vb1.ang_vel.x, vb2.ang_vel.x, vb3.ang_vel.x, vb4.ang_vel.x, vb5.ang_vel.x, vb6.ang_vel.x, vb7.ang_vel.x}
	wby := simd.f32x8{vb0.ang_vel.y, vb1.ang_vel.y, vb2.ang_vel.y, vb3.ang_vel.y, vb4.ang_vel.y, vb5.ang_vel.y, vb6.ang_vel.y, vb7.ang_vel.y}
	wbz := simd.f32x8{vb0.ang_vel.z, vb1.ang_vel.z, vb2.ang_vel.z, vb3.ang_vel.z, vb4.ang_vel.z, vb5.ang_vel.z, vb6.ang_vel.z, vb7.ang_vel.z}

	ma := simd.f32x8{va0.inv_mass, va1.inv_mass, va2.inv_mass, va3.inv_mass, va4.inv_mass, va5.inv_mass, va6.inv_mass, va7.inv_mass}
	mb := simd.f32x8{vb0.inv_mass, vb1.inv_mass, vb2.inv_mass, vb3.inv_mass, vb4.inv_mass, vb5.inv_mass, vb6.inv_mass, vb7.inv_mass}
	vzero := simd.f32x8(0.0)
	nx, ny, nz := b8.nx, b8.ny, b8.nz

	total_ln := vzero
	for pi in 0 ..< mp {
		pt := &b8.pts[pi]
		vn := (vax - vbx) * nx + (vay - vby) * ny + (vaz - vbz) * nz +
		      (wax * pt.rn_ax + way * pt.rn_ay + waz * pt.rn_az) -
		      (wbx * pt.rn_bx + wby * pt.rn_by + wbz * pt.rn_bz)
		dl := (pt.bias_v - vn) * pt.inv_eff_n
		new_l := simd.max(pt.lambda_n + dl, vzero)
		dl = new_l - pt.lambda_n
		pt.lambda_n = new_l
		total_ln += new_l

		dla := dl * ma
		dlb := dl * mb
		vax += nx * dla; vay += ny * dla; vaz += nz * dla
		wax += pt.i_rn_ax * dl; way += pt.i_rn_ay * dl; waz += pt.i_rn_az * dl
		vbx -= nx * dlb; vby -= ny * dlb; vbz -= nz * dlb
		wbx -= pt.i_rn_bx * dl; wby -= pt.i_rn_by * dl; wbz -= pt.i_rn_bz * dl
	}

	lim := b8.mu * total_ln
	neg_lim := -lim
	t1x, t1y, t1z := b8.t1x, b8.t1y, b8.t1z
	vt1 := (vax - vbx) * t1x + (vay - vby) * t1y + (vaz - vbz) * t1z +
	       (wax * b8.rt1_ax + way * b8.rt1_ay + waz * b8.rt1_az) -
	       (wbx * b8.rt1_bx + wby * b8.rt1_by + wbz * b8.rt1_bz)
	dl_t1 := -vt1 * b8.inv_eff_t1
	new_lt1 := simd.min(simd.max(b8.lambda_t1 + dl_t1, neg_lim), lim)
	dl_t1 = new_lt1 - b8.lambda_t1
	b8.lambda_t1 = new_lt1
	dt1a := dl_t1 * ma
	dt1b := dl_t1 * mb
	vax += t1x * dt1a; vay += t1y * dt1a; vaz += t1z * dt1a
	wax += b8.i_rt1_ax * dl_t1; way += b8.i_rt1_ay * dl_t1; waz += b8.i_rt1_az * dl_t1
	vbx -= t1x * dt1b; vby -= t1y * dt1b; vbz -= t1z * dt1b
	wbx -= b8.i_rt1_bx * dl_t1; wby -= b8.i_rt1_by * dl_t1; wbz -= b8.i_rt1_bz * dl_t1

	t2x, t2y, t2z := b8.t2x, b8.t2y, b8.t2z
	vt2 := (vax - vbx) * t2x + (vay - vby) * t2y + (vaz - vbz) * t2z +
	       (wax * b8.rt2_ax + way * b8.rt2_ay + waz * b8.rt2_az) -
	       (wbx * b8.rt2_bx + wby * b8.rt2_by + wbz * b8.rt2_bz)
	dl_t2 := -vt2 * b8.inv_eff_t2
	new_lt2 := simd.min(simd.max(b8.lambda_t2 + dl_t2, neg_lim), lim)
	dl_t2 = new_lt2 - b8.lambda_t2
	b8.lambda_t2 = new_lt2
	dt2a := dl_t2 * ma
	dt2b := dl_t2 * mb
	vax += t2x * dt2a; vay += t2y * dt2a; vaz += t2z * dt2a
	wax += b8.i_rt2_ax * dl_t2; way += b8.i_rt2_ay * dl_t2; waz += b8.i_rt2_az * dl_t2
	vbx -= t2x * dt2b; vby -= t2y * dt2b; vbz -= t2z * dt2b
	wbx -= b8.i_rt2_bx * dl_t2; wby -= b8.i_rt2_by * dl_t2; wbz -= b8.i_rt2_bz * dl_t2

	lim_tw := lim * b8.twist_rad
	neg_lim_tw := -lim_tw
	v_tw := (wax - wbx) * nx + (way - wby) * ny + (waz - wbz) * nz
	dl_tw := -v_tw * b8.inv_eff_tw
	new_ltw := simd.min(simd.max(b8.lambda_tw + dl_tw, neg_lim_tw), lim_tw)
	dl_tw = new_ltw - b8.lambda_tw
	b8.lambda_tw = new_ltw
	wax += b8.i_n_ax * dl_tw; way += b8.i_n_ay * dl_tw; waz += b8.i_n_az * dl_tw
	wbx -= b8.i_n_bx * dl_tw; wby -= b8.i_n_by * dl_tw; wbz -= b8.i_n_bz * dl_tw

	avax, avay, avaz := transmute([8]f32)vax, transmute([8]f32)vay, transmute([8]f32)vaz
	awax, away, awaz := transmute([8]f32)wax, transmute([8]f32)way, transmute([8]f32)waz
	avbx, avby, avbz := transmute([8]f32)vbx, transmute([8]f32)vby, transmute([8]f32)vbz
	awbx, awby, awbz := transmute([8]f32)wbx, transmute([8]f32)wby, transmute([8]f32)wbz

	if va0.inv_mass > 0.0 { va0.vel = {avax[0], avay[0], avaz[0]}; va0.ang_vel = {awax[0], away[0], awaz[0]} }
	if va1.inv_mass > 0.0 { va1.vel = {avax[1], avay[1], avaz[1]}; va1.ang_vel = {awax[1], away[1], awaz[1]} }
	if va2.inv_mass > 0.0 { va2.vel = {avax[2], avay[2], avaz[2]}; va2.ang_vel = {awax[2], away[2], awaz[2]} }
	if va3.inv_mass > 0.0 { va3.vel = {avax[3], avay[3], avaz[3]}; va3.ang_vel = {awax[3], away[3], awaz[3]} }
	if va4.inv_mass > 0.0 { va4.vel = {avax[4], avay[4], avaz[4]}; va4.ang_vel = {awax[4], away[4], awaz[4]} }
	if va5.inv_mass > 0.0 { va5.vel = {avax[5], avay[5], avaz[5]}; va5.ang_vel = {awax[5], away[5], awaz[5]} }
	if va6.inv_mass > 0.0 { va6.vel = {avax[6], avay[6], avaz[6]}; va6.ang_vel = {awax[6], away[6], awaz[6]} }
	if va7.inv_mass > 0.0 { va7.vel = {avax[7], avay[7], avaz[7]}; va7.ang_vel = {awax[7], away[7], awaz[7]} }

	if vb0.inv_mass > 0.0 { vb0.vel = {avbx[0], avby[0], avbz[0]}; vb0.ang_vel = {awbx[0], awby[0], awbz[0]} }
	if vb1.inv_mass > 0.0 { vb1.vel = {avbx[1], avby[1], avbz[1]}; vb1.ang_vel = {awbx[1], awby[1], awbz[1]} }
	if vb2.inv_mass > 0.0 { vb2.vel = {avbx[2], avby[2], avbz[2]}; vb2.ang_vel = {awbx[2], awby[2], awbz[2]} }
	if vb3.inv_mass > 0.0 { vb3.vel = {avbx[3], avby[3], avbz[3]}; vb3.ang_vel = {awbx[3], awby[3], awbz[3]} }
	if vb4.inv_mass > 0.0 { vb4.vel = {avbx[4], avby[4], avbz[4]}; vb4.ang_vel = {awbx[4], awby[4], awbz[4]} }
	if vb5.inv_mass > 0.0 { vb5.vel = {avbx[5], avby[5], avbz[5]}; vb5.ang_vel = {awbx[5], awby[5], awbz[5]} }
	if vb6.inv_mass > 0.0 { vb6.vel = {avbx[6], avby[6], avbz[6]}; vb6.ang_vel = {awbx[6], awby[6], awbz[6]} }
	if vb7.inv_mass > 0.0 { vb7.vel = {avbx[7], avby[7], avbz[7]}; vb7.ang_vel = {awbx[7], awby[7], awbz[7]} }
}

@(private = "file", optimization_mode = "favor_size")
_solve_si_pos_batch8 :: #force_inline proc(vb: []SDF_Vel_Body, pb: []SDF_Pseudo_Body, b8: ^SDF_SI_Batch8) #no_bounds_check {
	mp := int(b8.max_pts)
	if mp == 0 do return

	pa0, pa1, pa2, pa3 := &pb[b8.body_a[0]], &pb[b8.body_a[1]], &pb[b8.body_a[2]], &pb[b8.body_a[3]]
	pa4, pa5, pa6, pa7 := &pb[b8.body_a[4]], &pb[b8.body_a[5]], &pb[b8.body_a[6]], &pb[b8.body_a[7]]
	pb0, pb1, pb2, pb3 := &pb[b8.body_b[0]], &pb[b8.body_b[1]], &pb[b8.body_b[2]], &pb[b8.body_b[3]]
	pb4, pb5, pb6, pb7 := &pb[b8.body_b[4]], &pb[b8.body_b[5]], &pb[b8.body_b[6]], &pb[b8.body_b[7]]

	ma0, ma1, ma2, ma3 := vb[b8.body_a[0]].inv_mass, vb[b8.body_a[1]].inv_mass, vb[b8.body_a[2]].inv_mass, vb[b8.body_a[3]].inv_mass
	ma4, ma5, ma6, ma7 := vb[b8.body_a[4]].inv_mass, vb[b8.body_a[5]].inv_mass, vb[b8.body_a[6]].inv_mass, vb[b8.body_a[7]].inv_mass
	mb0, mb1, mb2, mb3 := vb[b8.body_b[0]].inv_mass, vb[b8.body_b[1]].inv_mass, vb[b8.body_b[2]].inv_mass, vb[b8.body_b[3]].inv_mass
	mb4, mb5, mb6, mb7 := vb[b8.body_b[4]].inv_mass, vb[b8.body_b[5]].inv_mass, vb[b8.body_b[6]].inv_mass, vb[b8.body_b[7]].inv_mass

	pvax := simd.f32x8{pa0.p_vel.x, pa1.p_vel.x, pa2.p_vel.x, pa3.p_vel.x, pa4.p_vel.x, pa5.p_vel.x, pa6.p_vel.x, pa7.p_vel.x}
	pvay := simd.f32x8{pa0.p_vel.y, pa1.p_vel.y, pa2.p_vel.y, pa3.p_vel.y, pa4.p_vel.y, pa5.p_vel.y, pa6.p_vel.y, pa7.p_vel.y}
	pvaz := simd.f32x8{pa0.p_vel.z, pa1.p_vel.z, pa2.p_vel.z, pa3.p_vel.z, pa4.p_vel.z, pa5.p_vel.z, pa6.p_vel.z, pa7.p_vel.z}
	pwax := simd.f32x8{pa0.p_ang_vel.x, pa1.p_ang_vel.x, pa2.p_ang_vel.x, pa3.p_ang_vel.x, pa4.p_ang_vel.x, pa5.p_ang_vel.x, pa6.p_ang_vel.x, pa7.p_ang_vel.x}
	pway := simd.f32x8{pa0.p_ang_vel.y, pa1.p_ang_vel.y, pa2.p_ang_vel.y, pa3.p_ang_vel.y, pa4.p_ang_vel.y, pa5.p_ang_vel.y, pa6.p_ang_vel.y, pa7.p_ang_vel.y}
	pwaz := simd.f32x8{pa0.p_ang_vel.z, pa1.p_ang_vel.z, pa2.p_ang_vel.z, pa3.p_ang_vel.z, pa4.p_ang_vel.z, pa5.p_ang_vel.z, pa6.p_ang_vel.z, pa7.p_ang_vel.z}

	pvbx := simd.f32x8{pb0.p_vel.x, pb1.p_vel.x, pb2.p_vel.x, pb3.p_vel.x, pb4.p_vel.x, pb5.p_vel.x, pb6.p_vel.x, pb7.p_vel.x}
	pvby := simd.f32x8{pb0.p_vel.y, pb1.p_vel.y, pb2.p_vel.y, pb3.p_vel.y, pb4.p_vel.y, pb5.p_vel.y, pb6.p_vel.y, pb7.p_vel.y}
	pvbz := simd.f32x8{pb0.p_vel.z, pb1.p_vel.z, pb2.p_vel.z, pb3.p_vel.z, pb4.p_vel.z, pb5.p_vel.z, pb6.p_vel.z, pb7.p_vel.z}
	pwbx := simd.f32x8{pb0.p_ang_vel.x, pb1.p_ang_vel.x, pb2.p_ang_vel.x, pb3.p_ang_vel.x, pb4.p_ang_vel.x, pb5.p_ang_vel.x, pb6.p_ang_vel.x, pb7.p_ang_vel.x}
	pwby := simd.f32x8{pb0.p_ang_vel.y, pb1.p_ang_vel.y, pb2.p_ang_vel.y, pb3.p_ang_vel.y, pb4.p_ang_vel.y, pb5.p_ang_vel.y, pb6.p_ang_vel.y, pb7.p_ang_vel.y}
	pwbz := simd.f32x8{pb0.p_ang_vel.z, pb1.p_ang_vel.z, pb2.p_ang_vel.z, pb3.p_ang_vel.z, pb4.p_ang_vel.z, pb5.p_ang_vel.z, pb6.p_ang_vel.z, pb7.p_ang_vel.z}

	ma := simd.f32x8{ma0, ma1, ma2, ma3, ma4, ma5, ma6, ma7}
	mb := simd.f32x8{mb0, mb1, mb2, mb3, mb4, mb5, mb6, mb7}
	vzero := simd.f32x8(0.0)
	nx, ny, nz := b8.nx, b8.ny, b8.nz

	for pi in 0 ..< mp {
		pt := &b8.pts[pi]
		pvn := (pvax - pvbx) * nx + (pvay - pvby) * ny + (pvaz - pvbz) * nz +
		       (pwax * pt.rn_ax + pway * pt.rn_ay + pwaz * pt.rn_az) -
		       (pwbx * pt.rn_bx + pwby * pt.rn_by + pwbz * pt.rn_bz)
		dl_p := (pt.bias_p - pvn) * pt.inv_eff_n
		new_lp := simd.max(pt.lambda_p + dl_p, vzero)
		dl_p = new_lp - pt.lambda_p
		pt.lambda_p = new_lp

		dla := dl_p * ma
		dlb := dl_p * mb
		pvax += nx * dla; pvay += ny * dla; pvaz += nz * dla
		pwax += pt.i_rn_ax * dl_p; pway += pt.i_rn_ay * dl_p; pwaz += pt.i_rn_az * dl_p
		pvbx -= nx * dlb; pvby -= ny * dlb; pvbz -= nz * dlb
		pwbx -= pt.i_rn_bx * dl_p; pwby -= pt.i_rn_by * dl_p; pwbz -= pt.i_rn_bz * dl_p
	}

	apvax, apvay, apvaz := transmute([8]f32)pvax, transmute([8]f32)pvay, transmute([8]f32)pvaz
	apwax, apway, apwaz := transmute([8]f32)pwax, transmute([8]f32)pway, transmute([8]f32)pwaz
	apvbx, apvby, apvbz := transmute([8]f32)pvbx, transmute([8]f32)pvby, transmute([8]f32)pvbz
	apwbx, apwby, apwbz := transmute([8]f32)pwbx, transmute([8]f32)pwby, transmute([8]f32)pwbz

	if ma0 > 0.0 { pa0.p_vel = {apvax[0], apvay[0], apvaz[0]}; pa0.p_ang_vel = {apwax[0], apway[0], apwaz[0]} }
	if ma1 > 0.0 { pa1.p_vel = {apvax[1], apvay[1], apvaz[1]}; pa1.p_ang_vel = {apwax[1], apway[1], apwaz[1]} }
	if ma2 > 0.0 { pa2.p_vel = {apvax[2], apvay[2], apvaz[2]}; pa2.p_ang_vel = {apwax[2], apway[2], apwaz[2]} }
	if ma3 > 0.0 { pa3.p_vel = {apvax[3], apvay[3], apvaz[3]}; pa3.p_ang_vel = {apwax[3], apway[3], apwaz[3]} }
	if ma4 > 0.0 { pa4.p_vel = {apvax[4], apvay[4], apvaz[4]}; pa4.p_ang_vel = {apwax[4], apway[4], apwaz[4]} }
	if ma5 > 0.0 { pa5.p_vel = {apvax[5], apvay[5], apvaz[5]}; pa5.p_ang_vel = {apwax[5], apway[5], apwaz[5]} }
	if ma6 > 0.0 { pa6.p_vel = {apvax[6], apvay[6], apvaz[6]}; pa6.p_ang_vel = {apwax[6], apway[6], apwaz[6]} }
	if ma7 > 0.0 { pa7.p_vel = {apvax[7], apvay[7], apvaz[7]}; pa7.p_ang_vel = {apwax[7], apway[7], apwaz[7]} }

	if mb0 > 0.0 { pb0.p_vel = {apvbx[0], apvby[0], apvbz[0]}; pb0.p_ang_vel = {apwbx[0], apwby[0], apwbz[0]} }
	if mb1 > 0.0 { pb1.p_vel = {apvbx[1], apvby[1], apvbz[1]}; pb1.p_ang_vel = {apwbx[1], apwby[1], apwbz[1]} }
	if mb2 > 0.0 { pb2.p_vel = {apvbx[2], apvby[2], apvbz[2]}; pb2.p_ang_vel = {apwbx[2], apwby[2], apwbz[2]} }
	if mb3 > 0.0 { pb3.p_vel = {apvbx[3], apvby[3], apvbz[3]}; pb3.p_ang_vel = {apwbx[3], apwby[3], apwbz[3]} }
	if mb4 > 0.0 { pb4.p_vel = {apvbx[4], apvby[4], apvbz[4]}; pb4.p_ang_vel = {apwbx[4], apwby[4], apwbz[4]} }
	if mb5 > 0.0 { pb5.p_vel = {apvbx[5], apvby[5], apvbz[5]}; pb5.p_ang_vel = {apwbx[5], apwby[5], apwbz[5]} }
	if mb6 > 0.0 { pb6.p_vel = {apvbx[6], apvby[6], apvbz[6]}; pb6.p_ang_vel = {apwbx[6], apwby[6], apwbz[6]} }
	if mb7 > 0.0 { pb7.p_vel = {apvbx[7], apvby[7], apvbz[7]}; pb7.p_ang_vel = {apwbx[7], apwby[7], apwbz[7]} }
}

@(private = "file")
_SI_Pack_Ctx :: struct {
	bodies:  []SDF_Body,
	vb:      []SDF_Vel_Body,
	pb:      []SDF_Pseudo_Body,
	gravity: [3]f32,
	h:       f32,
}

@(private = "file", optimization_mode = "favor_size")
_si_pack_worker :: proc(s, e: int, raw: rawptr) #no_bounds_check {
	ctx := cast(^_SI_Pack_Ctx)raw
	h := ctx.h
	for bi in s ..< e {
		b := &ctx.bodies[bi]
		ctx.pb[bi] = {}
		if !b.active || b.body_type != .Dynamic || b.inv_mass <= 0.0 || b.sleeping {
			ctx.vb[bi] = SDF_Vel_Body{vel = {0, 0, 0}, inv_mass = 0.0, ang_vel = {0, 0, 0}}
			continue
		}
		if b.use_gravity {
			eff_g := b.custom_gravity if b.has_custom_gravity else ctx.gravity
			b.vel += eff_g * (b.gravity_scale * h)
		}
		lin_d := max(1.0 - max(b.linear_damping, 0.0) * h, f32(0.0))
		ang_d := max(1.0 - max(b.angular_damping, 0.0) * h, f32(0.0))
		b.vel = _apply_dof_locks_vec(b.vel * lin_d, b.dof_lock_pos)
		b.ang_vel = _apply_dof_locks_vec(b.ang_vel * ang_d, b.dof_lock_rot)
		if !b.is_isotropic_inertia {
			sdf_update_body_inertia_world(b)
		}
		ctx.vb[bi] = SDF_Vel_Body{vel = b.vel, inv_mass = b.inv_mass, ang_vel = b.ang_vel}
	}
}

@(private = "file")
_SI_Integrate_Ctx :: struct {
	bodies:         []SDF_Body,
	vb:             []SDF_Vel_Body,
	pb:             []SDF_Pseudo_Body,
	active_dyn_ids: []u32,
	h:              f32,
	final_sub:      bool,
}

@(private = "file", optimization_mode = "favor_size")
_si_integrate_worker :: proc(s, e: int, raw: rawptr) #no_bounds_check {
	ctx := cast(^_SI_Integrate_Ctx)raw
	h := ctx.h
	max_v :: f32(120.0)
	max_w :: f32(48.0)
	max_pv := f32(0.28) / h
	for idx in s ..< e {
		bid := ctx.active_dyn_ids[idx]
		b := &ctx.bodies[bid]
		b.prev_pos = b.pos
		b.prev_rot = b.rot
		if b.body_type == .Dynamic {
			vb := &ctx.vb[bid]
			pb := &ctx.pb[bid]
			v := _apply_dof_locks_vec(vb.vel, b.dof_lock_pos)
			if linalg.length2(v) > max_v * max_v {
				v = linalg.normalize0(v) * max_v
			}
			w_ang := _apply_dof_locks_vec(vb.ang_vel, b.dof_lock_rot)
			if linalg.length2(w_ang) > max_w * max_w {
				w_ang = linalg.normalize0(w_ang) * max_w
			}
			pv := _apply_dof_locks_vec(pb.p_vel, b.dof_lock_pos)
			if linalg.length2(pv) > max_pv * max_pv {
				pv = linalg.normalize0(pv) * max_pv
			}
			b.vel = v
			b.ang_vel = w_ang
			b.pos += (v + pv) * h
			eff_w := _apply_dof_locks_vec(w_ang + pb.p_ang_vel, b.dof_lock_rot)
			if linalg.length2(eff_w) > 1e-12 {
				dq := quaternion(x = eff_w.x, y = eff_w.y, z = eff_w.z, w = f32(0)) * b.rot
				b.rot = _quat_add_scaled(b.rot, dq, 0.5 * h)
			}
		} else if b.body_type == .Kinematic {
			if b.has_kinematic_target && ctx.final_sub {
				b.pos = b.kinematic_target_pos
				b.rot = b.kinematic_target_rot
				b.vel = {0, 0, 0}
				b.ang_vel = {0, 0, 0}
				b.has_kinematic_target = false
				sdf_update_body_world_aabb(b)
			} else {
				b.pos += b.vel * h
				if linalg.length2(b.ang_vel) > 1e-12 {
					dq := quaternion(x = b.ang_vel.x, y = b.ang_vel.y, z = b.ang_vel.z, w = f32(0)) * b.rot
					b.rot = _quat_add_scaled(b.rot, dq, 0.5 * h)
				}
			}
		}
	}
}

@(private = "file")
_SI_B8_Wave_Ctx :: struct {
	vb:    []SDF_Vel_Body,
	pb:    []SDF_Pseudo_Body,
	b8s:   []SDF_SI_Batch8,
	off:   int,
	is_pos:bool,
}

@(private = "file", optimization_mode = "favor_size")
_si_b8_wave_worker :: proc(s, e: int, raw: rawptr) #no_bounds_check {
	ctx := cast(^_SI_B8_Wave_Ctx)raw
	base := ctx.off
	if ctx.is_pos {
		for i in s ..< e {
			_solve_si_pos_batch8(ctx.vb, ctx.pb, &ctx.b8s[base + i])
		}
	} else {
		for i in s ..< e {
			_solve_si_vel_batch8(ctx.vb, &ctx.b8s[base + i])
		}
	}
}

@(private = "file")
_SI_B4_Wave_Ctx :: struct {
	vb:    []SDF_Vel_Body,
	pb:    []SDF_Pseudo_Body,
	b4s:   []SDF_SI_Batch4,
	off:   int,
	is_pos:bool,
}

@(private = "file")
_si_b4_wave_worker :: proc(s, e: int, raw: rawptr) {
	ctx := cast(^_SI_B4_Wave_Ctx)raw
	base := ctx.off
	if ctx.is_pos {
		for i in s ..< e {
			_solve_si_pos_batch4(ctx.vb, ctx.pb, &ctx.b4s[base + i])
		}
	} else {
		for i in s ..< e {
			_solve_si_vel_batch4(ctx.vb, &ctx.b4s[base + i])
		}
	}
}

@(private = "file")
_wake_pair_if_sleeping :: #force_inline proc(
	w:            ^SDF_World,
	any_sleeping: bool,
	ba, bb:       u32,
	pen0:         f32,
) {
	if !any_sleeping do return
	WAKE_LIN_VEL_SQ :: f32(0.65 * 0.65)
	WAKE_ANG_VEL_SQ :: f32(1.5 * 1.5)
	WAKE_PEN_THRESH :: f32(0.025)

	a := &w.bodies[ba]
	b := &w.bodies[bb]
	if a.sleeping && a.body_type == .Dynamic {
		should_wake := b.body_type == .Kinematic ||
		               (!b.sleeping && b.body_type == .Dynamic &&
		                (linalg.length2(b.vel) > WAKE_LIN_VEL_SQ || linalg.length2(b.ang_vel) > WAKE_ANG_VEL_SQ || pen0 > WAKE_PEN_THRESH))
		if should_wake {
			sdf_reset_body_sleep_state(a)
			append(&w._active_dyn_ids, a.id)
			if !a.is_isotropic_inertia do sdf_update_body_inertia_world(a)
			if int(a.id) < len(w._vel_bodies) do w._vel_bodies[a.id].inv_mass = a.inv_mass
		}
	}
	if b.sleeping && b.body_type == .Dynamic {
		should_wake := a.body_type == .Kinematic ||
		               (!a.sleeping && a.body_type == .Dynamic &&
		                (linalg.length2(a.vel) > WAKE_LIN_VEL_SQ || linalg.length2(a.ang_vel) > WAKE_ANG_VEL_SQ || pen0 > WAKE_PEN_THRESH))
		if should_wake {
			sdf_reset_body_sleep_state(b)
			append(&w._active_dyn_ids, b.id)
			if !b.is_isotropic_inertia do sdf_update_body_inertia_world(b)
			if int(b.id) < len(w._vel_bodies) do w._vel_bodies[b.id].inv_mass = b.inv_mass
		}
	}
}

@(optimization_mode = "favor_size")
sdf_step_world_si :: proc(
	w:             ^SDF_World,
	eff_dt:        f32,
	bp_ms_in:      f64,
	active_joints: int,
	t_step0:       time.Tick,
) #no_bounds_check {
	bp_ms := bp_ms_in
	np_ms := f64(0)
	sol_ms := f64(0)
	n_bodies := len(w.bodies)
	substeps := max(w.config.si_substeps, 1)
	if substeps == 1 && eff_dt > 1e-5 {
		// Automatic CCD 2x substep only on frames with high-speed dynamic impacts (`|v|*dt > 0.16m`, i.e. > 9.6 m/s @ 60Hz).
		fast_thresh_sq := (f32(0.16) / eff_dt) * (f32(0.16) / eff_dt)
		for bid in w._active_dyn_ids {
			b := &w.bodies[bid]
			if b.active && b.body_type == .Dynamic && !b.sleeping && linalg.length2(b.vel) > fast_thresh_sq {
				substeps = 2
				break
			}
		}
	}
	vel_iters := max(w.config.si_vel_iterations, 1)
	pos_iters := max(w.config.si_pos_iterations, 0)
	h := eff_dt / f32(substeps)
	grav_len := linalg.length(w.config.gravity)
	rest_thresh := 2.0 * grav_len * h

	if len(w._vel_bodies) < n_bodies do resize(&w._vel_bodies, n_bodies)
	if len(w._pseudo_bodies) < n_bodies do resize(&w._pseudo_bodies, n_bodies)
	words := (n_bodies + 63) / 64
	if len(w._body_moved_bits) < words do resize(&w._body_moved_bits, words)

	last_raw_contacts := 0
	last_reduced_contacts := 0
	last_islands := 1
	sdf_begin_contact_events(w)

	for sub in 0 ..< substeps {
		if sub > 0 {
			clear(&w._active_dyn_ids)
			for &b in w.bodies {
				if b.active && b.body_type != .Static && !b.sleeping {
					append(&w._active_dyn_ids, b.id)
				}
			}
			t_bp := time.tick_now()
			sdf_broadphase_collect_pairs(w, h)
			bp_ms += time.duration_milliseconds(time.tick_since(t_bp))
		}

		// 1. Pack 32-byte L1 solver arrays, update dirty-body bitmask, & integrate forces
		t_s0 := time.tick_now()
		vb := w._vel_bodies[:n_bodies]
		pb := w._pseudo_bodies[:n_bodies]
		for wi in 0 ..< words do w._body_moved_bits[wi] = 0
		for bi in 0 ..< n_bodies {
			b := &w.bodies[bi]
			if !b.active || b.body_type == .Static do continue
			if !b.np_anchor_valid {
				w._body_moved_bits[bi >> 6] |= (u64(1) << uint(bi & 63))
				b.np_anchor_pos = b.pos
				b.np_anchor_rot = b.rot
				b.np_anchor_valid = true
			} else if !b.sleeping {
				qdot := abs(real(b.rot)*real(b.np_anchor_rot) + imag(b.rot)*imag(b.np_anchor_rot) + jmag(b.rot)*jmag(b.np_anchor_rot) + kmag(b.rot)*kmag(b.np_anchor_rot))
				if linalg.length2(b.pos - b.np_anchor_pos) > 0.0025 * 0.0025 || qdot < 0.999992 {
					w._body_moved_bits[bi >> 6] |= (u64(1) << uint(bi & 63))
					b.np_anchor_pos = b.pos
					b.np_anchor_rot = b.rot
				}
			}
		}

		pack_ctx := _SI_Pack_Ctx{
			bodies  = w.bodies[:],
			vb      = vb,
			pb      = pb,
			gravity = w.config.gravity,
			h       = h,
		}
		if w.config.use_multithreading && len(w._active_dyn_ids) >= 128 {
			core.job_parallel_for(n_bodies, 32, _si_pack_worker, &pack_ctx)
		} else {
			_si_pack_worker(0, n_bodies, &pack_ctx)
		}
		any_sleeping := w.stats.sleeping_bodies > 0
		sol_ms += time.duration_milliseconds(time.tick_since(t_s0))

		prev_stamp := w._pair_cache_stamp
		cur_stamp := prev_stamp + 1
		w._pair_cache_stamp = cur_stamp

		// 2. Narrowphase (dirty-body bitmask refresh + 2-plane SAT + AVX2 convex)
		t_np0 := time.tick_now()
		clear(&w.contacts)
		pair_n := len(w.broadphase_pairs)
		raw_sum := 0
		if pair_n > 0 {
			batch_sz := pair_n
			if w.config.use_multithreading && pair_n >= 48 {
				batch_sz = max((pair_n + 31) / 32, 8)
			}
			num_batches := (pair_n + batch_sz - 1) / batch_sz
			for len(w._np_batches) < num_batches {
				append(&w._np_batches, make([dynamic]SDF_Contact, 0, 256, w.bodies.allocator))
			}
			for len(w._np_raw_scratch) < num_batches {
				append(&w._np_raw_scratch, make([dynamic]SDF_Contact, 0, 64, w.bodies.allocator))
			}
			if len(w._np_raw_cnts) < num_batches {
				resize(&w._np_raw_cnts, num_batches)
			}
			np_ctx := _SI_NP_Ctx{
				bodies       = w.bodies[:],
				pairs        = w.broadphase_pairs[:],
				moved_bits   = w._body_moved_bits[:words],
				cache        = w._pair_cache[:],
				prev_stamp   = prev_stamp,
				margin       = w.config.contact_margin,
				h            = h,
				max_contacts = w.config.max_contacts_per_pair,
				batch_size   = batch_sz,
				batches      = w._np_batches[:num_batches],
				raw_scratch  = w._np_raw_scratch[:num_batches],
				raw_cnts     = w._np_raw_cnts[:num_batches],
			}
			if w.config.use_multithreading && num_batches >= 2 {
				core.job_parallel_for(num_batches, 1, _si_narrowphase_worker, &np_ctx)
			} else {
				_si_narrowphase_worker(0, num_batches, &np_ctx)
			}
			for bi in 0 ..< num_batches {
				raw_sum += w._np_raw_cnts[bi]
				append(&w.contacts, ..w._np_batches[bi][:])
			}
		}
		last_raw_contacts = raw_sum
		last_reduced_contacts = len(w.contacts)
		np_ms += time.duration_milliseconds(time.tick_since(t_np0))

		// 3. Accumulate contact/sensor events, group contacts into Manifolds & Pack 4-Wide Conflict-Free SIMD Batches
		t_sol0 := time.tick_now()
		sdf_accumulate_contact_events(w)
		sc_n := len(w.contacts)
		if sc_n > 0 {
			clear(&w._si_spans)
			contacts := w.contacts[:sc_n]
			ci := 0
			for ci < sc_n {
				c0 := &contacts[ci]
				ba := c0.body_a
				bb := c0.body_b
				n0 := c0.normal
				start := ci
				ci += 1
				for ci < sc_n && (ci - start) < 4 {
					ck := &contacts[ci]
					if ck.body_a != ba || ck.body_b != bb do break
					if linalg.dot(ck.normal, n0) < 0.90 do break
					ci += 1
				}
				if !w.bodies[ba].is_trigger && !w.bodies[bb].is_trigger {
					append(&w._si_spans, SDF_SI_Manifold_Span{start = u32(start), count = u8(ci - start)})
					for k in start ..< ci {
						if contacts[k].penetration > -0.002 {
							w.bodies[ba].sleep_in_contact = true
							w.bodies[bb].sleep_in_contact = true
							break
						}
					}
				}
			}

			if any_sleeping {
				for sp in w._si_spans {
					c0_sp := &contacts[sp.start]
					_wake_pair_if_sleeping(w, true, c0_sp.body_a, c0_sp.body_b, c0_sp.penetration)
				}
			}

			num_m := len(w._si_spans)
			baum := f32(0.50) if pos_iters <= 1 else f32(0.28)

			clear(&w._si_b8_spans)
			clear(&w._si_b4_spans)
			clear(&w._si_tail_spans)
			if num_m >= 16 {
				_Pack_Bucket8 :: struct {
					spans: [8]SDF_SI_Manifold_Span,
					cnt:   int,
					dyns:  [16]u32,
					dyn_n: int,
				}
				bks: [16]_Pack_Bucket8
				body_bkt_mask := make([]u16, n_bodies, context.temp_allocator)
				for sp in w._si_spans {
					c0 := &contacts[sp.start]
					ba, bb := c0.body_a, c0.body_b
					da := vb[ba].inv_mass > 0.0
					db := vb[bb].inv_mass > 0.0
					used := (body_bkt_mask[ba] if da else u16(0)) | (body_bkt_mask[bb] if db else u16(0))
					avail := ~used
					if avail != 0 {
						bi := int(intrinsics.count_trailing_zeros(avail))
						bit := u16(1) << uint(bi)
						bk := &bks[bi]
						bk.spans[bk.cnt] = sp
						bk.cnt += 1
						if da { body_bkt_mask[ba] |= bit; bk.dyns[bk.dyn_n] = ba; bk.dyn_n += 1 }
						if db { body_bkt_mask[bb] |= bit; bk.dyns[bk.dyn_n] = bb; bk.dyn_n += 1 }
						if bk.cnt == 8 {
							append(&w._si_b8_spans, SDF_SI_Batch8_Spans{spans = bk.spans})
							for di in 0 ..< bk.dyn_n {
								body_bkt_mask[bk.dyns[di]] &~= bit
							}
							bk.cnt = 0
							bk.dyn_n = 0
						}
					} else {
						append(&w._si_tail_spans, sp)
					}
				}
				for bi in 0 ..< 16 {
					cnt := bks[bi].cnt
					k := 0
					if cnt >= 4 {
						append(&w._si_b4_spans, SDF_SI_Batch4_Spans{
							spans = {bks[bi].spans[0], bks[bi].spans[1], bks[bi].spans[2], bks[bi].spans[3]},
						})
						k = 4
					}
					for k < cnt {
						append(&w._si_tail_spans, bks[bi].spans[k])
						k += 1
					}
				}
			} else {
				append(&w._si_tail_spans, ..w._si_spans[:])
			}

			b8_n := len(w._si_b8_spans)
			b4_n := len(w._si_b4_spans)
			tail_n := len(w._si_tail_spans)
			resize(&w._si_batches8, b8_n)
			resize(&w._si_batches4, b4_n)
			resize(&w._si_manifolds, tail_n)

			if b8_n > 0 {
				b8_ctx := _SI_Batch8_Setup_Ctx{
					bodies      = w.bodies[:],
					vb          = vb,
					contacts    = contacts,
					b8_spans    = w._si_b8_spans[:b8_n],
					out_b8      = w._si_batches8[:b8_n],
					cache       = w._pair_cache[:],
					prev_stamp  = prev_stamp,
					inv_h       = 1.0 / h,
					baumgarte   = baum,
					rest_thresh = rest_thresh,
				}
				if w.config.use_multithreading && b8_n >= 12 {
					core.job_parallel_for(b8_n, max(b8_n / 16, 4), _si_batch8_setup_worker, &b8_ctx)
				} else {
					_si_batch8_setup_worker(0, b8_n, &b8_ctx)
				}
			}

			if b4_n > 0 {
				b4_ctx := _SI_Batch4_Setup_Ctx{
					bodies      = w.bodies[:],
					vb          = vb,
					contacts    = contacts,
					b4_spans    = w._si_b4_spans[:b4_n],
					out_b4      = w._si_batches4[:b4_n],
					cache       = w._pair_cache[:],
					prev_stamp  = prev_stamp,
					inv_h       = 1.0 / h,
					baumgarte   = baum,
					rest_thresh = rest_thresh,
				}
				if w.config.use_multithreading && b4_n >= 24 {
					core.job_parallel_for(b4_n, max(b4_n / 16, 6), _si_batch4_setup_worker, &b4_ctx)
				} else {
					_si_batch4_setup_worker(0, b4_n, &b4_ctx)
				}
			}

			if tail_n > 0 {
				t_ctx := _SI_Manifold_Setup_Ctx{
					bodies      = w.bodies[:],
					vb          = vb,
					contacts    = contacts,
					spans       = w._si_tail_spans[:tail_n],
					out_m       = w._si_manifolds[:tail_n],
					cache       = w._pair_cache[:],
					prev_stamp  = prev_stamp,
					inv_h       = 1.0 / h,
					baumgarte   = baum,
					rest_thresh = rest_thresh,
				}
				if w.config.use_multithreading && tail_n >= 64 {
					core.job_parallel_for(tail_n, max(tail_n / 16, 16), _si_manifold_setup_worker, &t_ctx)
				} else {
					_si_manifold_setup_worker(0, tail_n, &t_ctx)
				}
			}

			// Warm-start scatter for AVX2 SIMD-8 batches + SIMD-4 batches + scalar tail
			b8s := w._si_batches8[:b8_n]
			for &b8 in b8s {
				if b8.max_pts == 0 do continue
				nx, ny, nz := transmute([8]f32)b8.nx, transmute([8]f32)b8.ny, transmute([8]f32)b8.nz
				t1x, t1y, t1z := transmute([8]f32)b8.t1x, transmute([8]f32)b8.t1y, transmute([8]f32)b8.t1z
				t2x, t2y, t2z := transmute([8]f32)b8.t2x, transmute([8]f32)b8.t2y, transmute([8]f32)b8.t2z
				lt1, lt2 := transmute([8]f32)b8.lambda_t1, transmute([8]f32)b8.lambda_t2
				irt1ax, irt1ay, irt1az := transmute([8]f32)b8.i_rt1_ax, transmute([8]f32)b8.i_rt1_ay, transmute([8]f32)b8.i_rt1_az
				irt1bx, irt1by, irt1bz := transmute([8]f32)b8.i_rt1_bx, transmute([8]f32)b8.i_rt1_by, transmute([8]f32)b8.i_rt1_bz
				irt2ax, irt2ay, irt2az := transmute([8]f32)b8.i_rt2_ax, transmute([8]f32)b8.i_rt2_ay, transmute([8]f32)b8.i_rt2_az
				irt2bx, irt2by, irt2bz := transmute([8]f32)b8.i_rt2_bx, transmute([8]f32)b8.i_rt2_by, transmute([8]f32)b8.i_rt2_bz

				for l in 0 ..< 8 {
					cnt := int(b8.pt_cnt[l])
					if cnt == 0 do continue
					vba := &vb[b8.body_a[l]]
					vbb := &vb[b8.body_b[l]]
					n_v := [3]f32{nx[l], ny[l], nz[l]}
					total_ln := f32(0.0)
					for pi in 0 ..< cnt {
						pt := &b8.pts[pi]
						ln := (transmute([8]f32)pt.lambda_n)[l]
						if ln > 0.0 {
							total_ln += ln
							if vba.inv_mass > 0.0 {
								ira := [3]f32{(transmute([8]f32)pt.i_rn_ax)[l], (transmute([8]f32)pt.i_rn_ay)[l], (transmute([8]f32)pt.i_rn_az)[l]}
								vba.vel += n_v * (ln * vba.inv_mass)
								vba.ang_vel += ira * ln
							}
							if vbb.inv_mass > 0.0 {
								irb := [3]f32{(transmute([8]f32)pt.i_rn_bx)[l], (transmute([8]f32)pt.i_rn_by)[l], (transmute([8]f32)pt.i_rn_bz)[l]}
								vbb.vel -= n_v * (ln * vbb.inv_mass)
								vbb.ang_vel -= irb * ln
							}
						}
					}
					if total_ln > 0.0 && (lt1[l] != 0.0 || lt2[l] != 0.0) {
						f_imp := [3]f32{t1x[l], t1y[l], t1z[l]} * lt1[l] + [3]f32{t2x[l], t2y[l], t2z[l]} * lt2[l]
						if vba.inv_mass > 0.0 {
							vba.vel += f_imp * vba.inv_mass
							vba.ang_vel += [3]f32{irt1ax[l], irt1ay[l], irt1az[l]} * lt1[l] + [3]f32{irt2ax[l], irt2ay[l], irt2az[l]} * lt2[l]
						}
						if vbb.inv_mass > 0.0 {
							vbb.vel -= f_imp * vbb.inv_mass
							vbb.ang_vel -= [3]f32{irt1bx[l], irt1by[l], irt1bz[l]} * lt1[l] + [3]f32{irt2bx[l], irt2by[l], irt2bz[l]} * lt2[l]
						}
					}
				}
			}

			b4s := w._si_batches4[:b4_n]
			for &b4 in b4s {
				if b4.max_pts == 0 do continue
				nx, ny, nz := transmute([4]f32)b4.nx, transmute([4]f32)b4.ny, transmute([4]f32)b4.nz
				t1x, t1y, t1z := transmute([4]f32)b4.t1x, transmute([4]f32)b4.t1y, transmute([4]f32)b4.t1z
				t2x, t2y, t2z := transmute([4]f32)b4.t2x, transmute([4]f32)b4.t2y, transmute([4]f32)b4.t2z
				lt1, lt2 := transmute([4]f32)b4.lambda_t1, transmute([4]f32)b4.lambda_t2
				irt1ax, irt1ay, irt1az := transmute([4]f32)b4.i_rt1_ax, transmute([4]f32)b4.i_rt1_ay, transmute([4]f32)b4.i_rt1_az
				irt1bx, irt1by, irt1bz := transmute([4]f32)b4.i_rt1_bx, transmute([4]f32)b4.i_rt1_by, transmute([4]f32)b4.i_rt1_bz
				irt2ax, irt2ay, irt2az := transmute([4]f32)b4.i_rt2_ax, transmute([4]f32)b4.i_rt2_ay, transmute([4]f32)b4.i_rt2_az
				irt2bx, irt2by, irt2bz := transmute([4]f32)b4.i_rt2_bx, transmute([4]f32)b4.i_rt2_by, transmute([4]f32)b4.i_rt2_bz

				for l in 0 ..< 4 {
					cnt := int(b4.pt_cnt[l])
					if cnt == 0 do continue
					vba := &vb[b4.body_a[l]]
					vbb := &vb[b4.body_b[l]]
					n_v := [3]f32{nx[l], ny[l], nz[l]}
					total_ln := f32(0.0)
					for pi in 0 ..< cnt {
						pt := &b4.pts[pi]
						ln := (transmute([4]f32)pt.lambda_n)[l]
						if ln > 0.0 {
							total_ln += ln
							if vba.inv_mass > 0.0 {
								ira := [3]f32{(transmute([4]f32)pt.i_rn_ax)[l], (transmute([4]f32)pt.i_rn_ay)[l], (transmute([4]f32)pt.i_rn_az)[l]}
								vba.vel += n_v * (ln * vba.inv_mass)
								vba.ang_vel += ira * ln
							}
							if vbb.inv_mass > 0.0 {
								irb := [3]f32{(transmute([4]f32)pt.i_rn_bx)[l], (transmute([4]f32)pt.i_rn_by)[l], (transmute([4]f32)pt.i_rn_bz)[l]}
								vbb.vel -= n_v * (ln * vbb.inv_mass)
								vbb.ang_vel -= irb * ln
							}
						}
					}
					if total_ln > 0.0 && (lt1[l] != 0.0 || lt2[l] != 0.0) {
						f_imp := [3]f32{t1x[l], t1y[l], t1z[l]} * lt1[l] + [3]f32{t2x[l], t2y[l], t2z[l]} * lt2[l]
						if vba.inv_mass > 0.0 {
							vba.vel += f_imp * vba.inv_mass
							vba.ang_vel += [3]f32{irt1ax[l], irt1ay[l], irt1az[l]} * lt1[l] + [3]f32{irt2ax[l], irt2ay[l], irt2az[l]} * lt2[l]
						}
						if vbb.inv_mass > 0.0 {
							vbb.vel -= f_imp * vbb.inv_mass
							vbb.ang_vel -= [3]f32{irt1bx[l], irt1by[l], irt1bz[l]} * lt1[l] + [3]f32{irt2bx[l], irt2by[l], irt2bz[l]} * lt2[l]
						}
					}
				}
			}

			ms := w._si_manifolds[:tail_n]
			for &m in ms {
				if m.count == 0 do continue
				vba := &vb[m.body_a]
				vbb := &vb[m.body_b]
				total_ln := f32(0.0)
				for pi in 0 ..< int(m.count) {
					pt := &m.pts[pi]
					ln := pt.lambda_n
					if ln > 0.0 {
						total_ln += ln
						if vba.inv_mass > 0.0 {
							vba.vel += m.normal * (ln * vba.inv_mass)
							vba.ang_vel += pt.i_rn_a * ln
						}
						if vbb.inv_mass > 0.0 {
							vbb.vel -= m.normal * (ln * vbb.inv_mass)
							vbb.ang_vel -= pt.i_rn_b * ln
						}
					}
				}
				if total_ln > 0.0 && (m.lambda_t1 != 0.0 || m.lambda_t2 != 0.0) {
					f_imp := m.t1 * m.lambda_t1 + m.t2 * m.lambda_t2
					if vba.inv_mass > 0.0 {
						vba.vel += f_imp * vba.inv_mass
						vba.ang_vel += m.i_rt1_a * m.lambda_t1 + m.i_rt2_a * m.lambda_t2
					}
					if vbb.inv_mass > 0.0 {
						vbb.vel -= f_imp * vbb.inv_mass
						vbb.ang_vel -= m.i_rt1_b * m.lambda_t1 + m.i_rt2_b * m.lambda_t2
					}
				}
			}

			// 4. Solve Velocity & Split-Impulse Position Constraints (8-wide AVX2 + LargeIslandSplitter multi-core waves + 4-wide/scalar tail)
			used_mt_waves := false
			if w.config.use_multithreading && b8_n >= 40 {
				MAX_WAVES :: 24
				body_mask := make([]u32, n_bodies, context.temp_allocator)
				wave_of := make([]u8, b8_n, context.temp_allocator)
				w_cnts: [MAX_WAVES + 1]int
				max_w_idx := 0

				for bi in 0 ..< b8_n {
					b8 := &b8s[bi]
					used_bits := u32(0)
					for l in 0 ..< 8 {
						if b8.pt_cnt[l] == 0 do continue
						ba := b8.body_a[l]
						bb := b8.body_b[l]
						if vb[ba].inv_mass > 0.0 do used_bits |= body_mask[ba]
						if vb[bb].inv_mass > 0.0 do used_bits |= body_mask[bb]
					}
					wv := MAX_WAVES
					avail := ~used_bits & ((u32(1) << MAX_WAVES) - 1)
					if avail != 0 {
						wv = int(intrinsics.count_trailing_zeros(avail))
					}
					wave_of[bi] = u8(wv)
					w_cnts[wv] += 1
					if wv < MAX_WAVES && wv > max_w_idx do max_w_idx = wv
					if wv < MAX_WAVES {
						bit := u32(1) << uint(wv)
						for l in 0 ..< 8 {
							if b8.pt_cnt[l] == 0 do continue
							ba := b8.body_a[l]
							bb := b8.body_b[l]
							if vb[ba].inv_mass > 0.0 do body_mask[ba] |= bit
							if vb[bb].inv_mass > 0.0 do body_mask[bb] |= bit
						}
					}
				}

				if max_w_idx >= 0 && b8_n - w_cnts[MAX_WAVES] >= 28 {
					used_mt_waves = true
					resize(&w._si_b8_reordered, b8_n)
					w_offs: [MAX_WAVES + 1]int
					w_cur: [MAX_WAVES + 1]int
					acc := 0
					for wi in 0 ..< MAX_WAVES {
						w_offs[wi] = acc
						w_cur[wi] = acc
						acc += w_cnts[wi]
					}
					w_offs[MAX_WAVES] = acc
					w_cur[MAX_WAVES] = acc

					for bi in 0 ..< b8_n {
						wv := int(wave_of[bi])
						dst_i := w_cur[wv]
						w._si_b8_reordered[dst_i] = b8s[bi]
						w_cur[wv] = dst_i + 1
					}
					copy(b8s, w._si_b8_reordered[:b8_n])

					wctx := _SI_B8_Wave_Ctx{vb = vb, pb = pb, b8s = b8s}
					wctx.is_pos = false
					for _ in 0 ..< vel_iters {
						for wi in 0 ..< MAX_WAVES {
							cnt := w_cnts[wi]
							if cnt == 0 do continue
							off := w_offs[wi]
							if cnt >= 16 {
								wctx.off = off
								core.job_parallel_for(cnt, 4, _si_b8_wave_worker, &wctx)
							} else {
								for bi in off ..< off + cnt {
									_solve_si_vel_batch8(vb, &b8s[bi])
								}
							}
						}
						if w_cnts[MAX_WAVES] > 0 {
							off := w_offs[MAX_WAVES]
							for bi in off ..< off + w_cnts[MAX_WAVES] {
								_solve_si_vel_batch8(vb, &b8s[bi])
							}
						}
						for bi in 0 ..< b4_n {
							_solve_si_vel_batch4(vb, &b4s[bi])
						}
						for mi in 0 ..< tail_n {
							_solve_si_vel_manifold(vb, &ms[mi])
						}
					}
					wctx.is_pos = true
					for _ in 0 ..< pos_iters {
						for wi in 0 ..< MAX_WAVES {
							cnt := w_cnts[wi]
							if cnt == 0 do continue
							off := w_offs[wi]
							if cnt >= 16 {
								wctx.off = off
								core.job_parallel_for(cnt, 4, _si_b8_wave_worker, &wctx)
							} else {
								for bi in off ..< off + cnt {
									_solve_si_pos_batch8(vb, pb, &b8s[bi])
								}
							}
						}
						if w_cnts[MAX_WAVES] > 0 {
							off := w_offs[MAX_WAVES]
							for bi in off ..< off + w_cnts[MAX_WAVES] {
								_solve_si_pos_batch8(vb, pb, &b8s[bi])
							}
						}
						for bi in 0 ..< b4_n {
							_solve_si_pos_batch4(vb, pb, &b4s[bi])
						}
						for mi in 0 ..< tail_n {
							_solve_si_pos_manifold(vb, pb, &ms[mi])
						}
					}
				}
			}
			if !used_mt_waves {
				for _ in 0 ..< vel_iters {
					for bi in 0 ..< b8_n {
						_solve_si_vel_batch8(vb, &b8s[bi])
					}
					for bi in 0 ..< b4_n {
						_solve_si_vel_batch4(vb, &b4s[bi])
					}
					for mi in 0 ..< tail_n {
						_solve_si_vel_manifold(vb, &ms[mi])
					}
				}
				for _ in 0 ..< pos_iters {
					for bi in 0 ..< b8_n {
						_solve_si_pos_batch8(vb, pb, &b8s[bi])
					}
					for bi in 0 ..< b4_n {
						_solve_si_pos_batch4(vb, pb, &b4s[bi])
					}
					for mi in 0 ..< tail_n {
						_solve_si_pos_manifold(vb, pb, &ms[mi])
					}
				}
			}

			// 5. Persist solved manifolds into Pair Cache
			_si_cache_ensure_cap(w, num_m, prev_stamp)
			_si_cache_store_batches8(w, b8s, contacts, cur_stamp)
			_si_cache_store_batches4(w, b4s, contacts, cur_stamp)
			_si_cache_store_manifolds(w, ms, contacts, cur_stamp)
		}

		// 6. Integrate poses ONCE using velocity + split-impulse pseudo-velocity
		act_n := len(w._active_dyn_ids)
		if act_n > 0 {
			int_ctx := _SI_Integrate_Ctx{
				bodies         = w.bodies[:],
				vb             = vb,
				pb             = pb,
				active_dyn_ids = w._active_dyn_ids[:],
				h              = h,
				final_sub      = (sub == substeps - 1),
			}
			if w.config.use_multithreading && act_n >= 128 {
				core.job_parallel_for(act_n, 32, _si_integrate_worker, &int_ctx)
			} else {
				_si_integrate_worker(0, act_n, &int_ctx)
			}
		}
		sol_ms += time.duration_milliseconds(time.tick_since(t_sol0))
	}

	active_cables := sdf_step_cables(w, eff_dt)

	sdf_finalize_contact_events(w)
	// 7. Sleeping & stats update
	active_cnt, sleep_cnt := sdf_update_world_sleep_states(w, eff_dt, h, true)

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
		speculative_reused = false,
	}
}
