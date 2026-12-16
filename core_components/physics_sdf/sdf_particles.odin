package physics_sdf

// Substepped XPBD SDF Particle, Rope & Chain System
// - O(1) per-particle SDF surface detection & self-healing push-out
// - Handles carved `.fmesh` holes cleanly without phantom lids
// - Two-way coupling to dynamic `SDF_Body` anchors (`sdf_attach_particle_to_body`, chains)
// - Parallel particle prediction & surface collision (`core.job_parallel_for`)

import "core:math"
import "core:math/linalg"
import core "haati:engine/core"

sdf_add_particle :: proc(
	w:           ^SDF_World,
	pos:         [3]f32,
	radius:      f32 = 0.04,
	mass:        f32 = 0.15,
	restitution: f32 = 0.25,
	friction:    f32 = 0.45,
) -> u32 {
	if w == nil do return SDF_INVALID_BODY
	id := u32(len(w.particles))
	im := f32(0.0)
	if mass > 1e-6 do im = 1.0 / mass
	append(&w.particles, SDF_Particle{
		active         = true,
		pinned         = false,
		pin_body       = SDF_INVALID_BODY,
		pos            = pos,
		prev_pos       = pos,
		radius         = max(radius, 0.005),
		inv_mass       = im,
		restitution    = clamp(restitution, 0.0, 1.0),
		friction       = clamp(friction, 0.0, 1.0),
		use_gravity    = true,
		collision_mask = Collision_Mask(0xFF),
	})
	return id
}

sdf_attach_particle_to_body :: proc(
	w:            ^SDF_World,
	particle_id:  u32,
	body_id:      u32,
	local_anchor: [3]f32,
) {
	if w == nil || int(particle_id) >= len(w.particles) || int(body_id) >= len(w.bodies) do return
	p := &w.particles[particle_id]
	b := &w.bodies[body_id]
	p.pin_body = body_id
	p.pin_local = local_anchor
	wp := b.pos + sdf_quat_rotate(b.rot, local_anchor)
	p.pos = wp
	p.prev_pos = wp
}

sdf_add_rope :: proc(
	w:             ^SDF_World,
	start_pos:     [3]f32,
	end_pos:       [3]f32,
	segments:      int = 12,
	radius:        f32 = 0.03,
	mass_per_node: f32 = 0.2,
	compliance:    f32 = 1e-5,
	pin_start:     bool = true,
	pin_end:       bool = false,
) -> u32 {
	if w == nil do return SDF_INVALID_BODY
	segs := max(segments, 2)
	first_p := u32(len(w.particles))
	first_l := u32(len(w.rope_links))

	for i in 0 ..= segs {
		t := f32(i) / f32(segs)
		pos := linalg.lerp(start_pos, end_pos, t)
		pid := sdf_add_particle(w, pos, radius, mass_per_node, 0.05, 0.5)
		if (i == 0 && pin_start) || (i == segs && pin_end) {
			w.particles[pid].pinned = true
			w.particles[pid].inv_mass = 0.0
		}
	}

	// Stretch distance links
	for i in 0 ..< segs {
		pa := first_p + u32(i)
		pb := pa + 1
		rest := linalg.length(w.particles[pb].pos - w.particles[pa].pos)
		append(&w.rope_links, SDF_Rope_Link{
			a          = pa,
			b          = pb,
			rest_len   = rest,
			compliance = compliance,
		})
	}

	// Mild bend-resistance skip links (`i .. i+2`) for natural rope curves
	bend_comp := max(compliance * 50.0, f32(2e-4))
	for i in 0 ..< segs - 1 {
		pa := first_p + u32(i)
		pb := pa + 2
		rest := linalg.length(w.particles[pb].pos - w.particles[pa].pos)
		append(&w.rope_links, SDF_Rope_Link{
			a          = pa,
			b          = pb,
			rest_len   = rest,
			compliance = bend_comp,
		})
	}

	rid := u32(len(w.ropes))
	append(&w.ropes, SDF_Rope{
		active         = true,
		first_particle = first_p,
		particle_count = u32(segs + 1),
		first_link     = first_l,
		link_count     = u32(len(w.rope_links)) - first_l,
	})
	return rid
}

sdf_add_chain_between_bodies :: proc(
	w:             ^SDF_World,
	body_a:        u32,
	local_a:       [3]f32,
	body_b:        u32,
	local_b:       [3]f32,
	segments:      int = 10,
	radius:        f32 = 0.03,
	mass_per_node: f32 = 0.15,
	compliance:    f32 = 1e-6,
) -> u32 {
	if w == nil || int(body_a) >= len(w.bodies) || int(body_b) >= len(w.bodies) do return SDF_INVALID_BODY
	ba := &w.bodies[body_a]
	bb := &w.bodies[body_b]
	pa := ba.pos + sdf_quat_rotate(ba.rot, local_a)
	pb := bb.pos + sdf_quat_rotate(bb.rot, local_b)
	rid := sdf_add_rope(w, pa, pb, segments, radius, mass_per_node, compliance, false, false)
	if rid != SDF_INVALID_BODY {
		r := &w.ropes[rid]
		sdf_attach_particle_to_body(w, r.first_particle, body_a, local_a)
		sdf_attach_particle_to_body(w, r.first_particle + r.particle_count - 1, body_b, local_b)
	}
	return rid
}

@(private = "file")
_P_Predict_Ctx :: struct {
	particles: []SDF_Particle,
	bodies:    []SDF_Body,
	gravity:   [3]f32,
	h:         f32,
}

@(private = "file")
_p_predict_worker :: proc(s, e: int, raw: rawptr) {
	ctx := cast(^_P_Predict_Ctx)raw
	h := ctx.h
	damp := math.exp(-0.25 * h)
	for i in s ..< e {
		p := &ctx.particles[i]
		if !p.active do continue
		p.had_hit = false
		p.prev_pos = p.pos
		if p.pinned do continue
		if p.pin_body != SDF_INVALID_BODY && int(p.pin_body) < len(ctx.bodies) {
			b := &ctx.bodies[p.pin_body]
			if b.active && b.body_type != .Dynamic {
				p.pos = b.pos + sdf_quat_rotate(b.rot, p.pin_local)
				p.vel = {0, 0, 0}
				continue
			}
		}
		if p.use_gravity {
			p.vel += ctx.gravity * h
		}
		p.vel *= damp
		p.pos += p.vel * h
	}
}

sdf_particles_predict :: proc(w: ^SDF_World, h: f32) {
	n := len(w.particles)
	if n == 0 do return
	ctx := _P_Predict_Ctx{
		particles = w.particles[:],
		bodies    = w.bodies[:],
		gravity   = w.config.gravity,
		h         = h,
	}
	if w.config.use_multithreading && n >= 128 {
		core.job_parallel_for(n, 64, _p_predict_worker, &ctx)
	} else {
		_p_predict_worker(0, n, &ctx)
	}
}

@(private = "file")
_resolve_particle_vs_faker_mesh :: proc(p: ^SDF_Particle, b: ^SDF_Body) {
	fm := b.shape.faker_mesh
	if fm == nil || fm.mesh_sdf == nil do return
	p_loc := sdf_quat_inv_rotate(b.rot, p.pos - b.pos)
	pm := sdf_quat_inv_rotate(fm.mesh_rot, p_loc - fm.mesh_offset) * fm.mesh_inv_scale
	d_mesh, g_ml := sdf_eval_brickmap(fm.mesh_sdf, pm)
	min_s := _fm_min_abs_scale(fm)
	d_mesh *= min_s
	g_mesh := linalg.normalize0(sdf_quat_rotate(fm.mesh_rot, g_ml * fm.mesh_inv_scale))
	if linalg.length2(g_mesh) < 1e-6 do g_mesh = {0, 1, 0}
	if d_mesh >= p.radius do return

	d_cut, g_cut, has_cut := sdf_eval_faker_mesh_cut_only(fm, p_loc)
	if has_cut && d_cut >= p.radius do return

	hit_n := [3]f32{0, 0, 0}
	pen := f32(0.0)

	p_m := p_loc - g_mesh * d_mesh
	cut_pm, _, pm_cut := sdf_eval_faker_mesh_cut_only(fm, p_m)
	if !pm_cut || cut_pm <= 0.002 {
		pen = p.radius - d_mesh
		hit_n = g_mesh
	} else if has_cut && d_cut < p.radius {
		p_c := p_loc - g_cut * d_cut
		pmc := sdf_quat_inv_rotate(fm.mesh_rot, p_c - fm.mesh_offset) * fm.mesh_inv_scale
		dmc, _ := sdf_eval_brickmap(fm.mesh_sdf, pmc)
		if dmc * min_s <= 0.002 {
			pen = p.radius - d_cut
			hit_n = g_cut
		}
	}

	if pen > 0.0 {
		nw := linalg.normalize0(sdf_quat_rotate(b.rot, hit_n))
		p.pos += nw * pen
		// Surface friction slip arrest
		dp := p.pos - p.prev_pos
		dp_t := dp - nw * linalg.dot(dp, nw)
		p.pos -= dp_t * clamp(p.friction, 0.0, 0.9)
		p.hit_normal = nw
		p.had_hit = true
	}
}

@(private = "file")
_P_Collide_Ctx :: struct {
	particles: []SDF_Particle,
	bodies:    []SDF_Body,
}

@(private = "file")
_p_collide_worker :: proc(s, e: int, raw: rawptr) {
	ctx := cast(^_P_Collide_Ctx)raw
	for i in s ..< e {
		p := &ctx.particles[i]
		if !p.active || p.pinned do continue
		r := p.radius
		for bi in 0 ..< len(ctx.bodies) {
			b := &ctx.bodies[bi]
			if !b.active || b.is_trigger do continue
			if b.body_type != .Static && b.id == p.pin_body do continue
			ch_bit := Collision_Mask(1 << u32(b.channel))
			if (p.collision_mask & ch_bit) == 0 && (p.collision_mask & b.blocks_channels) == 0 do continue

			if b.shape.kind != .Plane {
				if p.pos.x + r < b.world_aabb_min.x || p.pos.x - r > b.world_aabb_max.x ||
				   p.pos.y + r < b.world_aabb_min.y || p.pos.y - r > b.world_aabb_max.y ||
				   p.pos.z + r < b.world_aabb_min.z || p.pos.z - r > b.world_aabb_max.z {
					continue
				}
			}

			if b.shape.kind == .Faker_Mesh {
				_resolve_particle_vs_faker_mesh(p, b)
				continue
			}

			d, g := sdf_eval_world(b, p.pos)
			if d < r {
				pen := r - d
				p.pos += g * pen
				dp := p.pos - p.prev_pos
				dp_t := dp - g * linalg.dot(dp, g)
				p.pos -= dp_t * clamp(p.friction, 0.0, 0.9)
				p.hit_normal = g
				p.had_hit = true
			}
		}
	}
}

@(private = "file")
_solve_particle_self_collisions :: proc(w: ^SDF_World) {
	n := len(w.particles)
	if n < 2 do return

	max_r := f32(0.02)
	for &p in w.particles {
		if p.active && p.radius > max_r do max_r = p.radius
	}
	cell_sz := clamp(max_r * 2.2, 0.05, 1.0)
	inv_cell := 1.0 / cell_sz

	req := max(2048, n * 4)
	pow2 := 2048
	for pow2 < req do pow2 <<= 1
	if len(w._p_cell_head) < pow2 {
		resize(&w._p_cell_head, pow2)
		resize(&w._p_cell_stamp, pow2)
	}
	mask := len(w._p_cell_head) - 1
	if len(w._p_node_next) < n do resize(&w._p_node_next, n)

	w._p_cur_stamp += 1
	if w._p_cur_stamp == 0 {
		for i in 0 ..< len(w._p_cell_stamp) do w._p_cell_stamp[i] = 0
		w._p_cur_stamp = 1
	}
	stamp := w._p_cur_stamp

	hash_c :: #force_inline proc(cx, cy, cz, m: int) -> int {
		h := (u32(cx) * 73856093) ~ (u32(cy) * 19349663) ~ (u32(cz) * 83492791)
		return int(h) & m
	}

	for i in 0 ..< n {
		p := &w.particles[i]
		if !p.active {
			w._p_node_next[i] = -1
			continue
		}
		cx := int(math.floor(p.pos.x * inv_cell))
		cy := int(math.floor(p.pos.y * inv_cell))
		cz := int(math.floor(p.pos.z * inv_cell))
		bi := hash_c(cx, cy, cz, mask)
		prev := i32(-1)
		if w._p_cell_stamp[bi] == stamp {
			prev = w._p_cell_head[bi]
		} else {
			w._p_cell_stamp[bi] = stamp
		}
		w._p_node_next[i] = prev
		w._p_cell_head[bi] = i32(i)
	}

	for i in 0 ..< n {
		pa := &w.particles[i]
		if !pa.active do continue
		cx := int(math.floor(pa.pos.x * inv_cell))
		cy := int(math.floor(pa.pos.y * inv_cell))
		cz := int(math.floor(pa.pos.z * inv_cell))

		for dz in -1 ..= 1 {
			for dy in -1 ..= 1 {
				for dx in -1 ..= 1 {
					bi := hash_c(cx + dx, cy + dy, cz + dz, mask)
					if w._p_cell_stamp[bi] != stamp do continue
					cur := w._p_cell_head[bi]
					for cur >= 0 {
						j := int(cur)
						cur = w._p_node_next[j]
						if j <= i do continue
						pb := &w.particles[j]
						if !pb.active || (pa.pinned && pb.pinned) do continue
						diff := pa.pos - pb.pos
						r_sum := pa.radius + pb.radius
						d2 := linalg.length2(diff)
						if d2 < r_sum * r_sum && d2 > 1e-10 {
							d := math.sqrt(d2)
							wa := f32(0.0) if pa.pinned else pa.inv_mass
							wb := f32(0.0) if pb.pinned else pb.inv_mass
							w_sum := wa + wb
							if w_sum > 1e-8 {
								corr := (diff / d) * ((r_sum - d) / w_sum)
								if !pa.pinned do pa.pos += corr * wa
								if !pb.pinned do pb.pos -= corr * wb
							}
						}
					}
				}
			}
		}
	}
}

sdf_particles_solve :: proc(w: ^SDF_World, h: f32) {
	if w == nil || len(w.particles) == 0 || h <= 0.0 do return
	inv_h2 := 1.0 / (h * h)

	// 1. Solve rope distance / bend links + two-way rigid-body pins (2 iterations)
	for _ in 0 ..< 2 {
		for &lnk in w.rope_links {
			pa := &w.particles[lnk.a]
			pb := &w.particles[lnk.b]
			if !pa.active || !pb.active do continue
			w_sum := pa.inv_mass + pb.inv_mass + lnk.compliance * inv_h2
			if w_sum <= 1e-9 do continue
			diff := pb.pos - pa.pos
			dist := linalg.length(diff)
			if dist < 1e-7 do continue
			err := dist - lnk.rest_len
			corr := (diff / dist) * (err / w_sum)
			pa.pos += corr * pa.inv_mass
			pb.pos -= corr * pb.inv_mass
		}

		for &p in w.particles {
			if !p.active || p.pin_body == SDF_INVALID_BODY || int(p.pin_body) >= len(w.bodies) do continue
			b := &w.bodies[p.pin_body]
			if !b.active do continue
			if b.body_type != .Dynamic {
				p.pos = b.pos + sdf_quat_rotate(b.rot, p.pin_local)
				continue
			}
			if b.sleeping {
				sdf_wake_body_active(w, b)
			}
			rb := sdf_quat_rotate(b.rot, p.pin_local)
			anchor := b.pos + rb
			diff := anchor - p.pos
			d2 := linalg.length2(diff)
			if d2 < 1e-12 do continue
			dist := math.sqrt(d2)
			dir := diff / dist
			wb := sdf_gen_inv_mass(b, rb, dir)
			w_sum := p.inv_mass + wb
			if w_sum <= 1e-9 do continue
			dl := dist / w_sum
			p.pos += dir * (dl * p.inv_mass)
			sdf_apply_pos_impulse(b, rb, -dir * dl)
		}
	}

	// 2. O(1) SDF surface collisions (parallelized when batch is large)
	c_ctx := _P_Collide_Ctx{
		particles = w.particles[:],
		bodies    = w.bodies[:],
	}
	if w.config.use_multithreading && len(w.particles) >= 64 {
		core.job_parallel_for(len(w.particles), 32, _p_collide_worker, &c_ctx)
	} else {
		_p_collide_worker(0, len(w.particles), &c_ctx)
	}

	// 3. Optional particle-particle separation
	if w.config.particle_self_collision {
		_solve_particle_self_collisions(w)
	}
}

@(private = "file")
_P_Vel_Ctx :: struct {
	particles: []SDF_Particle,
	inv_h:     f32,
}

@(private = "file")
_p_vel_worker :: proc(s, e: int, raw: rawptr) {
	ctx := cast(^_P_Vel_Ctx)raw
	inv_h := ctx.inv_h
	MAX_V :: f32(20.0)
	for i in s ..< e {
		p := &ctx.particles[i]
		if !p.active || p.pinned do continue
		v_pre := p.vel
		v := (p.pos - p.prev_pos) * inv_h
		v2 := linalg.length2(v)
		if v2 > MAX_V * MAX_V {
			v = v * (MAX_V / math.sqrt(v2))
		}
		if p.had_hit && p.restitution > 1e-3 {
			vn_pre := linalg.dot(v_pre, p.hit_normal)
			if vn_pre < -0.15 {
				vn_cur := linalg.dot(v, p.hit_normal)
				target_vn := -p.restitution * vn_pre
				if target_vn > vn_cur {
					v += p.hit_normal * (target_vn - vn_cur)
				}
			}
		}
		p.vel = v
	}
}

sdf_particles_derive_vel :: proc(w: ^SDF_World, h: f32) {
	n := len(w.particles)
	if n == 0 || h <= 0.0 do return
	ctx := _P_Vel_Ctx{
		particles = w.particles[:],
		inv_h     = 1.0 / h,
	}
	if w.config.use_multithreading && n >= 128 {
		core.job_parallel_for(n, 64, _p_vel_worker, &ctx)
	} else {
		_p_vel_worker(0, n, &ctx)
	}
}
