package physics_sdf

// Bridge between `SDF_World`, Haati `engine`, colliders, voxels, brickmaps, and `.fmesh`.

import "core:math"
import "core:math/linalg"
import "core:simd"
import engine "haati:engine"
import core "haati:engine/core"
import gizmos "haati:engine/gizmos"

PhysicsSDF_Settings :: struct {
	substeps:            int,
	use_multithreading:  bool,
	compliance:          f32,
	contact_margin:      f32,
	draw_debug_contacts: bool,
}

physics_sdf_settings := PhysicsSDF_Settings{
	substeps            = 6,
	use_multithreading  = true,
	compliance          = 0.0,
	contact_margin      = 0.005,
	draw_debug_contacts = true,
}

@(private = "file")
_set_body_mass_and_inertia :: proc(b: ^SDF_Body, mass: f32, inertia_d: [3]f32) {
	m := max(mass, 0.05)
	b.inv_mass = 1.0 / m
	raw_ix := max(inertia_d.x * m, f32(1e-5))
	raw_iy := max(inertia_d.y * m, f32(1e-5))
	raw_iz := max(inertia_d.z * m, f32(1e-5))
	max_raw := max(raw_ix, max(raw_iy, raw_iz))
	i_floor := max(max_raw * 0.08, max(m * 0.015, f32(0.0012)))
	ix := 1.0 / max(raw_ix, i_floor)
	iy := 1.0 / max(raw_iy, i_floor)
	iz := 1.0 / max(raw_iz, i_floor)
	b.inv_inertia_local = {ix, iy, iz}
	max_i := max(ix, max(iy, max(iz, f32(1.0))))
	if abs(ix - iy) <= 1e-3 * max_i && abs(iy - iz) <= 1e-3 * max_i {
		b.is_isotropic_inertia = true
		b.inv_inertia_scalar = (ix + iy + iz) * (1.0 / 3.0)
	} else {
		b.is_isotropic_inertia = false
		b.inv_inertia_scalar = 0
	}
}

@(private = "file")
_alloc_body :: proc(
	w:         ^SDF_World,
	body_type: SDF_Body_Type,
	pos:       [3]f32,
	rot:       quaternion128,
	shape:     SDF_Shape,
	mass:      f32,
	inertia_d: [3]f32,
	channel:   Collision_Channel = .Dynamic_Body,
	com_local: [3]f32 = {0, 0, 0},
) -> u32 {
	id: u32
	if len(w.free_ids) > 0 {
		id = pop(&w.free_ids)
	} else {
		id = u32(len(w.bodies))
		append(&w.bodies, SDF_Body{})
	}

	nq := linalg.normalize(rot)
	if linalg.length2([4]f32{imag(nq), jmag(nq), kmag(nq), real(nq)}) < 1e-6 {
		nq = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
	}
	eff_ch := Collision_Channel.Solid_World if body_type == .Static else channel
	b := &w.bodies[id]
	b^ = SDF_Body{
		id               = id,
		active           = true,
		body_type        = body_type,
		pos              = pos,
		prev_pos         = pos,
		rot              = nq,
		prev_rot         = nq,
		com_local        = com_local,
		channel          = eff_ch,
		blocks_channels  = Collision_Mask(u32(1) << u32(eff_ch)),
		collision_mask   = MASK_ALL,
		static_friction  = 0.5,
		dynamic_friction = 0.4,
		restitution      = 0.1,
		linear_damping   = 0.03,
		angular_damping  = 0.05,
		gravity_scale    = 1.0,
		shape            = shape,
		use_gravity      = (body_type == .Dynamic),
	}
	if body_type == .Dynamic {
		_set_body_mass_and_inertia(b, mass, inertia_d)
	}
	sdf_update_body_inertia_world(b)
	sdf_update_body_world_aabb(b)
	w._sap_dirty = true
	return id
}

sdf_add_sphere :: proc(
	w:         ^SDF_World,
	pos:       [3]f32,
	radius:    f32,
	body_type: SDF_Body_Type = .Dynamic,
	density:   f32 = 1.0,
) -> u32 {
	r := max(radius, 0.01)
	vol := (4.0 / 3.0) * f32(math.PI) * r * r * r
	i_sph := (2.0 / 5.0) * r * r
	sh := SDF_Shape{
		kind           = .Sphere,
		radius         = r,
		local_aabb_min = {-r, -r, -r},
		local_aabb_max = { r,  r,  r},
	}
	return _alloc_body(w, body_type, pos, quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)), sh, vol * density, {i_sph, i_sph, i_sph})
}

sdf_add_box :: proc(
	w:            ^SDF_World,
	pos:          [3]f32,
	half_extents: [3]f32,
	rot:          quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)),
	body_type:    SDF_Body_Type = .Dynamic,
	density:      f32 = 1.0,
) -> u32 {
	he := [3]f32{max(half_extents.x, 0.005), max(half_extents.y, 0.005), max(half_extents.z, 0.005)}
	sx, sy, sz := he.x * 2.0, he.y * 2.0, he.z * 2.0
	vol := sx * sy * sz
	i_diag := [3]f32{(sy*sy + sz*sz) / 12.0, (sx*sx + sz*sz) / 12.0, (sx*sx + sy*sy) / 12.0}
	sh := SDF_Shape{
		kind           = .Box,
		half_extents   = he,
		local_aabb_min = -he,
		local_aabb_max =  he,
	}
	return _alloc_body(w, body_type, pos, rot, sh, vol * density, i_diag)
}

sdf_add_capsule :: proc(
	w:           ^SDF_World,
	pos:         [3]f32,
	radius:      f32,
	half_height: f32,
	rot:         quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)),
	body_type:   SDF_Body_Type = .Dynamic,
	density:     f32 = 1.0,
) -> u32 {
	r := max(radius, 0.01)
	hh := max(half_height, 0.005)
	vol := f32(math.PI) * r * r * (2.0 * hh + (4.0 / 3.0) * r)
	h_tot := 2.0 * (hh + r)
	i_xz := (1.0 / 12.0) * h_tot * h_tot + 0.25 * r * r
	i_y := 0.5 * r * r
	sh := SDF_Shape{
		kind           = .Capsule,
		radius         = r,
		half_height    = hh,
		local_aabb_min = {-r, -(hh + r), -r},
		local_aabb_max = { r,  (hh + r),  r},
	}
	return _alloc_body(w, body_type, pos, rot, sh, vol * density, {i_xz, i_y, i_xz})
}

sdf_add_cylinder :: proc(
	w:           ^SDF_World,
	pos:         [3]f32,
	radius:      f32,
	half_height: f32,
	rot:         quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)),
	body_type:   SDF_Body_Type = .Dynamic,
	density:     f32 = 1.0,
) -> u32 {
	r := max(radius, 0.01)
	hh := max(half_height, 0.005)
	vol := f32(math.PI) * r * r * (2.0 * hh)
	i_y := 0.5 * r * r
	i_xz := 0.25 * r * r + (1.0 / 3.0) * hh * hh
	sh := SDF_Shape{
		kind           = .Cylinder,
		radius         = r,
		half_height    = hh,
		local_aabb_min = {-r, -hh, -r},
		local_aabb_max = { r,  hh,  r},
	}
	return _alloc_body(w, body_type, pos, rot, sh, vol * density, {i_xz, i_y, i_xz})
}

sdf_add_plane :: proc(w: ^SDF_World, normal: [3]f32, dist: f32, pos: [3]f32 = {0, 0, 0}) -> u32 {
	n := linalg.normalize0(normal)
	if linalg.length2(n) < 0.5 do n = {0, 1, 0}
	sh := SDF_Shape{
		kind         = .Plane,
		plane_normal = n,
		plane_dist   = dist,
	}
	return _alloc_body(w, .Static, pos, quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)), sh, 0, {1, 1, 1}, .Solid_World)
}

sdf_shape_mass_and_inertia :: proc(s: ^SDF_Shape, density: f32 = 1.0) -> (mass: f32, i_diag_unit: [3]f32) {
	d := max(density, 0.01)
	switch s.kind {
	case .Sphere:
		r := max(s.radius, 0.01)
		vol := (4.0 / 3.0) * f32(math.PI) * r * r * r
		i_sph := (2.0 / 5.0) * r * r
		return max(vol * d, 0.01), {i_sph, i_sph, i_sph}
	case .Box:
		sx, sy, sz := max(s.half_extents.x, 0.005) * 2.0, max(s.half_extents.y, 0.005) * 2.0, max(s.half_extents.z, 0.005) * 2.0
		vol := sx * sy * sz
		return max(vol * d, 0.01), {(sy*sy + sz*sz) / 12.0, (sx*sx + sz*sz) / 12.0, (sx*sx + sy*sy) / 12.0}
	case .Capsule:
		r := max(s.radius, 0.01)
		hh := max(s.half_height, 0.005)
		vol := f32(math.PI) * r * r * (2.0 * hh + (4.0 / 3.0) * r)
		h_tot := 2.0 * (hh + r)
		i_xz := (1.0 / 12.0) * h_tot * h_tot + 0.25 * r * r
		i_y := 0.5 * r * r
		return max(vol * d, 0.01), {i_xz, i_y, i_xz}
	case .Cylinder:
		r := max(s.radius, 0.01)
		hh := max(s.half_height, 0.005)
		vol := f32(math.PI) * r * r * (2.0 * hh)
		i_y := 0.5 * r * r
		i_xz := 0.25 * r * r + (1.0 / 3.0) * hh * hh
		return max(vol * d, 0.01), {i_xz, i_y, i_xz}
	case .CSG_Convex:
		if s.convex != nil {
			ext := s.convex.aabb_max - s.convex.aabb_min
			return max(s.convex.volume * d, 0.01), {
				max((ext.y*ext.y + ext.z*ext.z) / 12.0, 1e-4),
				max((ext.x*ext.x + ext.z*ext.z) / 12.0, 1e-4),
				max((ext.x*ext.x + ext.y*ext.y) / 12.0, 1e-4),
			}
		}
	case .Voxel_Grid:
		if sdf_voxel64_solid_view_valid(s.voxel_grid64) {
			span := s.voxel_grid64.voxel_size^ * f32(SDF_VOXEL64_RES)
			vol := max(span * span * span * 0.25, 0.1)
			i_d := (span * span) / 6.0
			return vol * d, {i_d, i_d, i_d}
		}
		if sdf_voxel_view_valid(s.voxel_grid) {
			span := s.voxel_grid.voxel_size^ * f32(SDF_VOXEL_RES)
			vol := max(span * span * span * 0.25, 0.1)
			i_d := (span * span) / 6.0
			return vol * d, {i_d, i_d, i_d}
		}
	case .Mesh_SDF:
		if s.brickmap != nil {
			return max(s.brickmap.volume * d, 0.05), s.brickmap.inertia_diag
		}
	case .Faker_Mesh:
		if s.faker_mesh != nil && s.faker_mesh.mesh_sdf != nil {
			bm := s.faker_mesh.mesh_sdf
			return max(bm.volume * d, 0.05), bm.inertia_diag
		}
	case .Compound:
		if s.compound != nil && len(s.compound.subs) > 0 {
			ext := s.local_aabb_max - s.local_aabb_min
			tot_m := f32(0)
			for &sub in s.compound.subs {
				sm, _ := sdf_shape_mass_and_inertia(&sub.shape, max(sub.density, d))
				tot_m += sm
			}
			return max(tot_m, 0.05), {
				max((ext.y*ext.y + ext.z*ext.z) / 12.0, 1e-4),
				max((ext.x*ext.x + ext.z*ext.z) / 12.0, 1e-4),
				max((ext.x*ext.x + ext.y*ext.y) / 12.0, 1e-4),
			}
		}
	case .Plane:
	}
	return 1.0, {0.1, 0.1, 0.1}
}

sdf_add_convex_proxy :: proc(
	w:         ^SDF_World,
	cp:        ^SDF_Convex_Proxy,
	owns_cp:   bool,
	pos:       [3]f32,
	rot:       quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)),
	body_type: SDF_Body_Type = .Dynamic,
	density:   f32 = 1.0,
) -> u32 {
	ext := cp.aabb_max - cp.aabb_min
	i_diag := [3]f32{
		(ext.y*ext.y + ext.z*ext.z) / 12.0,
		(ext.x*ext.x + ext.z*ext.z) / 12.0,
		(ext.x*ext.x + ext.y*ext.y) / 12.0,
	}
	sh := SDF_Shape{
		kind           = .CSG_Convex,
		convex         = cp,
		owns_convex    = owns_cp,
		local_aabb_min = cp.aabb_min,
		local_aabb_max = cp.aabb_max,
	}
	return _alloc_body(w, body_type, pos, rot, sh, cp.volume * density, i_diag)
}

sdf_add_voxel_grid :: proc(
	w:         ^SDF_World,
	grid:      SDF_Voxel_Grid_View,
	pos:       [3]f32 = {0, 0, 0},
	rot:       quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)),
	body_type: SDF_Body_Type = .Static,
	density:   f32 = 1.0,
) -> u32 {
	vox_sz := grid.voxel_size^ if grid.voxel_size != nil else f32(0.1)
	orig := grid.origin^ if grid.origin != nil else [3]f32{0, 0, 0}
	span := vox_sz * f32(SDF_VOXEL_RES)
	lmin := orig
	lmax := orig + [3]f32{span, span, span}
	sh := SDF_Shape{
		kind           = .Voxel_Grid,
		voxel_grid     = grid,
		local_aabb_min = lmin,
		local_aabb_max = lmax,
	}
	vol := max(span * span * span * 0.25, 0.1)
	i_d := (span * span) / 6.0
	return _alloc_body(w, body_type, pos, rot, sh, vol * density, {i_d, i_d, i_d})
}

sdf_add_voxel_grid64 :: proc(
	w:         ^SDF_World,
	grid64:    SDF_Voxel_Grid64_View,
	pos:       [3]f32 = {0, 0, 0},
	rot:       quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)),
	body_type: SDF_Body_Type = .Static,
	density:   f32 = 1.0,
) -> u32 {
	vox_sz := grid64.voxel_size^ if grid64.voxel_size != nil else f32(0.05)
	orig := grid64.origin^ if grid64.origin != nil else [3]f32{0, 0, 0}
	span := vox_sz * f32(SDF_VOXEL64_RES)
	lmin := orig
	lmax := orig + [3]f32{span, span, span}
	sh := SDF_Shape{
		kind           = .Voxel_Grid,
		voxel_grid64   = grid64,
		local_aabb_min = lmin,
		local_aabb_max = lmax,
	}
	vol := max(span * span * span * 0.25, 0.1)
	i_d := (span * span) / 6.0
	return _alloc_body(w, body_type, pos, rot, sh, vol * density, {i_d, i_d, i_d})
}

sdf_add_mesh_sdf :: proc(
	w:         ^SDF_World,
	bm:        ^SDF_Brickmap,
	owns_bm:   bool,
	pos:       [3]f32 = {0, 0, 0},
	rot:       quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)),
	body_type: SDF_Body_Type = .Dynamic,
	density:   f32 = 1.0,
) -> u32 {
	sh := SDF_Shape{
		kind           = .Mesh_SDF,
		brickmap       = bm,
		owns_brickmap  = owns_bm,
		local_aabb_min = bm.aabb_min,
		local_aabb_max = bm.aabb_max,
	}
	return _alloc_body(w, body_type, pos, rot, sh, bm.volume * density, bm.inertia_diag)
}

sdf_add_faker_mesh :: proc(
	w:           ^SDF_World,
	mesh_bm:     ^SDF_Brickmap,
	cut_grid:    SDF_Voxel_Grid_View,
	pos:         [3]f32 = {0, 0, 0},
	rot:         quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)),
	mesh_offset: [3]f32 = {0, 0, 0},
	mesh_scale:  [3]f32 = {1, 1, 1},
	mesh_rot:    quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)),
	body_type:   SDF_Body_Type = .Static,
	density:     f32 = 1.0,
	cut_grid64:  SDF_Voxel_Grid64_View = {},
	cut_planes:  [][4]f32 = nil,
) -> u32 {
	alloc := w.bodies.allocator
	fm := new(SDF_Faker_Mesh_Data, alloc)
	fm.mesh_sdf = mesh_bm
	fm.mesh_offset = mesh_offset
	fm.mesh_rot = linalg.normalize(mesh_rot)
	fm.mesh_inv_rot = conj(fm.mesh_rot)
	fm.mesh_scale = {max(abs(mesh_scale.x), 1e-3), max(abs(mesh_scale.y), 1e-3), max(abs(mesh_scale.z), 1e-3)}
	fm.mesh_inv_scale = {1.0 / fm.mesh_scale.x, 1.0 / fm.mesh_scale.y, 1.0 / fm.mesh_scale.z}
	fm.cut_grid = cut_grid
	fm.cut_grid64 = cut_grid64
	fm.cut_planes = make([dynamic][4]f32, 0, max(len(cut_planes), 4), alloc)
	for pl in cut_planes {
		n := linalg.normalize0([3]f32{pl.x, pl.y, pl.z})
		if linalg.length2(n) > 0.5 {
			n_raw := linalg.length([3]f32{pl.x, pl.y, pl.z})
			append(&fm.cut_planes, [4]f32{n.x, n.y, n.z, pl.w / max(n_raw, 1e-6)})
		}
	}

	smin := mesh_bm.aabb_min * fm.mesh_scale
	smax := mesh_bm.aabb_max * fm.mesh_scale
	lmin := [3]f32{ 1e30,  1e30,  1e30}
	lmax := [3]f32{-1e30, -1e30, -1e30}
	for cx in 0 ..< 2 {
		for cy in 0 ..< 2 {
			for cz in 0 ..< 2 {
				corner := sdf_quat_rotate(fm.mesh_rot, {
					smin.x if cx == 0 else smax.x,
					smin.y if cy == 0 else smax.y,
					smin.z if cz == 0 else smax.z,
				}) + mesh_offset
				lmin = linalg.min(lmin, corner)
				lmax = linalg.max(lmax, corner)
			}
		}
	}

	raw_com := mesh_offset + sdf_quat_rotate(fm.mesh_rot, mesh_bm.center_of_mass * fm.mesh_scale)
	eff_vol := max(mesh_bm.volume * fm.mesh_scale.x * fm.mesh_scale.y * fm.mesh_scale.z, f32(0.05))
	eff_i := [3]f32{
		max(mesh_bm.inertia_diag.x * (fm.mesh_scale.y * fm.mesh_scale.y + fm.mesh_scale.z * fm.mesh_scale.z) * 0.5, f32(0.01)),
		max(mesh_bm.inertia_diag.y * (fm.mesh_scale.x * fm.mesh_scale.x + fm.mesh_scale.z * fm.mesh_scale.z) * 0.5, f32(0.01)),
		max(mesh_bm.inertia_diag.z * (fm.mesh_scale.x * fm.mesh_scale.x + fm.mesh_scale.y * fm.mesh_scale.y) * 0.5, f32(0.01)),
	}

	// Half-piece AABB, CoM, and mass clipping when cut_planes carve a Faker_Mesh slice
	if len(fm.cut_planes) > 0 {
		step := (lmax - lmin) * (1.0 / 8.0)
		half_step := step * 0.5
		kept_min := [3]f32{ 1e30,  1e30,  1e30}
		kept_max := [3]f32{-1e30, -1e30, -1e30}
		kept_com_sum := [3]f32{0, 0, 0}
		kept_pts := 0
		total_mesh_pts := 0

		for iz in 0 ..< 8 {
			for iy in 0 ..< 8 {
				for ix in 0 ..< 8 {
					q := lmin + [3]f32{f32(ix) + 0.5, f32(iy) + 0.5, f32(iz) + 0.5} * step
					pm := sdf_quat_inv_rotate(fm.mesh_rot, q - mesh_offset) * fm.mesh_inv_scale
					dm, _ := sdf_eval_brickmap(mesh_bm, pm)
					if dm <= 0.0 {
						total_mesh_pts += 1
						inside_cuts := true
						for pl in fm.cut_planes {
							if pl.x * q.x + pl.y * q.y + pl.z * q.z - pl.w > 0.0 {
								inside_cuts = false
								break
							}
						}
						if inside_cuts {
							kept_pts += 1
							kept_com_sum += q
							kept_min = linalg.min(kept_min, q - half_step)
							kept_max = linalg.max(kept_max, q + half_step)
						}
					}
				}
			}
		}

		// Expand clipped bounds using kept baked surface/support points
		pts_slice := fm.mesh_sdf.brick_pts[:] if len(fm.mesh_sdf.brick_pts) > 0 else fm.mesh_sdf.surface_verts[:]
		p_step := 1 if len(fm.mesh_sdf.brick_pts) > 0 else max(len(pts_slice) / 256, 1)
		for i := 0; i < len(pts_slice); i += p_step {
			p_loc := mesh_offset + sdf_quat_rotate(fm.mesh_rot, pts_slice[i] * fm.mesh_scale)
			ok_c := true
			for pl in fm.cut_planes {
				if pl.x * p_loc.x + pl.y * p_loc.y + pl.z * p_loc.z - pl.w > 0.005 {
					ok_c = false
					break
				}
			}
			if ok_c {
				kept_min = linalg.min(kept_min, p_loc)
				kept_max = linalg.max(kept_max, p_loc)
			}
		}

		kept_min = linalg.max(kept_min, lmin)
		kept_max = linalg.min(kept_max, lmax)
		if kept_pts > 0 && kept_max.x > kept_min.x && kept_max.y > kept_min.y && kept_max.z > kept_min.z {
			vol_frac := clamp(f32(kept_pts) / f32(max(total_mesh_pts, 1)), f32(0.08), f32(1.0))
			eff_vol = max(eff_vol * vol_frac, f32(0.02))
			raw_com = kept_com_sum / f32(kept_pts)
			lmin = kept_min
			lmax = kept_max
			ext := lmax - lmin
			eff_i = {
				max((ext.y * ext.y + ext.z * ext.z) / 12.0, f32(0.004)),
				max((ext.x * ext.x + ext.z * ext.z) / 12.0, f32(0.004)),
				max((ext.x * ext.x + ext.y * ext.y) / 12.0, f32(0.004)),
			}
		}
	}

	nq := linalg.normalize(rot)
	if linalg.length2([4]f32{imag(nq), jmag(nq), kmag(nq), real(nq)}) < 1e-6 {
		nq = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
	}

	com_local := [3]f32{0, 0, 0}
	spawn_pos := pos
	if body_type == .Dynamic {
		com_local = raw_com
		fm.mesh_offset -= com_local
		fm.cut_offset   = com_local
		lmin           -= com_local
		lmax           -= com_local
		for &pl in fm.cut_planes {
			pl.w -= pl.x * com_local.x + pl.y * com_local.y + pl.z * com_local.z
		}
		spawn_pos = pos + sdf_quat_rotate(nq, com_local)
	}

	sh := SDF_Shape{
		kind           = .Faker_Mesh,
		faker_mesh     = fm,
		owns_faker     = true,
		local_aabb_min = lmin,
		local_aabb_max = lmax,
	}
	def_ch := Collision_Channel.Solid_World if body_type == .Static else Collision_Channel.Dynamic_Body
	return _alloc_body(w, body_type, spawn_pos, nq, sh, eff_vol * density, eff_i, def_ch, com_local)
}

// Computes exact combined mass, Center of Mass offset (`com_local`), and parallel-axis
// inertia diagonal (`I_diag` normalized by total mass) from compound sub-shapes.
// Shifts `subs[i].local_pos` into CoM-centered local coordinates!
_compute_compound_mass_and_com :: proc(subs: []SDF_Sub_Shape, default_density: f32) -> (com_local: [3]f32, total_mass: f32, i_diag_unit: [3]f32, aabb_min, aabb_max: [3]f32) {
	if len(subs) == 0 {
		return {0, 0, 0}, 1.0, {0.1, 0.1, 0.1}, {-0.5, -0.5, -0.5}, {0.5, 0.5, 0.5}
	}
	masses := make([]f32, len(subs), context.temp_allocator)
	i_units := make([][3]f32, len(subs), context.temp_allocator)
	for &sub, i in subs {
		d := sub.density if sub.density > 0.0 else default_density
		m, iu := sdf_shape_mass_and_inertia(&sub.shape, d)
		// Account for sub.shape intrinsic centroid if CSG_Convex
		masses[i] = m
		i_units[i] = iu
		part_com := sub.local_pos
		if sub.shape.kind == .CSG_Convex && sub.shape.convex != nil {
			part_com += sdf_quat_rotate(sub.local_rot, sub.shape.convex.centroid)
		}
		com_local += part_com * m
		total_mass += m
	}
	total_mass = max(total_mass, 0.05)
	com_local /= total_mass

	for &sub in subs {
		sub.local_pos -= com_local
	}

	ixx, iyy, izz := f32(0), f32(0), f32(0)
	aabb_min = {1e30, 1e30, 1e30}
	aabb_max = {-1e30, -1e30, -1e30}
	for &sub, i in subs {
		m := masses[i]
		iu := i_units[i]
		// Rotate local inertia diag into body frame + add parallel-axis term m * (|r|^2 I - r r^T)
		R := linalg.matrix3_from_quaternion(sub.local_rot)
		ix_part := R[0,0]*R[0,0]*iu.x + R[0,1]*R[0,1]*iu.y + R[0,2]*R[0,2]*iu.z
		iy_part := R[1,0]*R[1,0]*iu.x + R[1,1]*R[1,1]*iu.y + R[1,2]*R[1,2]*iu.z
		iz_part := R[2,0]*R[2,0]*iu.x + R[2,1]*R[2,1]*iu.y + R[2,2]*R[2,2]*iu.z
		r := sub.local_pos
		if sub.shape.kind == .CSG_Convex && sub.shape.convex != nil {
			r += sdf_quat_rotate(sub.local_rot, sub.shape.convex.centroid)
		}
		ixx += m * (ix_part + r.y*r.y + r.z*r.z)
		iyy += m * (iy_part + r.x*r.x + r.z*r.z)
		izz += m * (iz_part + r.x*r.x + r.y*r.y)

		lc := (sub.shape.local_aabb_min + sub.shape.local_aabb_max) * 0.5
		le := (sub.shape.local_aabb_max - sub.shape.local_aabb_min) * 0.5
		sc := sub.local_pos + R * lc
		se := [3]f32{
			abs(R[0,0])*le.x + abs(R[0,1])*le.y + abs(R[0,2])*le.z,
			abs(R[1,0])*le.x + abs(R[1,1])*le.y + abs(R[1,2])*le.z,
			abs(R[2,0])*le.x + abs(R[2,1])*le.y + abs(R[2,2])*le.z,
		}
		aabb_min = linalg.min(aabb_min, sc - se)
		aabb_max = linalg.max(aabb_max, sc + se)
	}
	i_diag_unit = {
		max(ixx / total_mass, 1e-4),
		max(iyy / total_mass, 1e-4),
		max(izz / total_mass, 1e-4),
	}
	return
}

// Populates the 8-wide AVX2 Cube_Array SoA lanes when `cd.subs` consists of 1..8 axis-aligned local Boxes.
sdf_compound_build_cube_array :: proc(cd: ^SDF_Compound_Data) {
	if cd == nil do return
	cd.is_cube_array = false
	cd.cube_count = 0
	cd.valid_mask = 0
	cd.bound_radius = 0
	n := len(cd.subs)
	if n < 1 || n > SDF_CUBE_ARRAY_MAX do return

	for &sub in cd.subs {
		if sub.shape.kind != .Box do return
		if abs(real(sub.local_rot)) < 0.9998 do return
	}

	cx, cy, cz: [8]f32
	hx, hy, hz: [8]f32
	rhx, rhy, rhz: [8]f32
	for i in 0 ..< 8 {
		cx[i], cy[i], cz[i] = 1e6, 1e6, 1e6
		hx[i], hy[i], hz[i] = 0.0, 0.0, 0.0
		rhx[i], rhy[i], rhz[i] = -1e6, -1e6, -1e6
	}
	max_r := f32(0.0)
	bev := f32(0.0)
	for i in 0 ..< n {
		sub := &cd.subs[i]
		he := sub.shape.half_extents
		r_sub := f32(0.0)
		if sub.shape.radius > 1e-5 {
			min_he := min(he.x, min(he.y, he.z))
			r_sub = min(sub.shape.radius, min_he * 0.90)
			if i == 0 {
				bev = r_sub
			} else {
				bev = min(bev, r_sub)
			}
		}
		cx[i], cy[i], cz[i] = sub.local_pos.x, sub.local_pos.y, sub.local_pos.z
		rhx[i], rhy[i], rhz[i] = he.x, he.y, he.z
		far_c := [3]f32{abs(sub.local_pos.x) + he.x, abs(sub.local_pos.y) + he.y, abs(sub.local_pos.z) + he.z}
		r := linalg.length(far_c)
		if r > max_r do max_r = r
	}
	for i in 0 ..< n {
		he := cd.subs[i].shape.half_extents
		hx[i], hy[i], hz[i] = max(he.x - bev, f32(1e-4)), max(he.y - bev, f32(1e-4)), max(he.z - bev, f32(1e-4))
	}

	cd.cube_cx = transmute(simd.f32x8)cx
	cd.cube_cy = transmute(simd.f32x8)cy
	cd.cube_cz = transmute(simd.f32x8)cz
	cd.cube_hx = transmute(simd.f32x8)hx
	cd.cube_hy = transmute(simd.f32x8)hy
	cd.cube_hz = transmute(simd.f32x8)hz
	cd.cube_raw_hx = transmute(simd.f32x8)rhx
	cd.cube_raw_hy = transmute(simd.f32x8)rhy
	cd.cube_raw_hz = transmute(simd.f32x8)rhz
	cd.cube_bevel = bev
	cd.cube_count = u8(n)
	cd.valid_mask = u8((u32(1) << uint(n)) - 1)
	cd.bound_radius = max_r
	cd.is_cube_array = true
}

// Adds a Compound rigid/static body from multiple sub-shapes, computing exact CoM and parallel-axis inertia.
// `origin_pos` is the Transform world position; `b.pos` will be set cleanly to `origin_pos + rot * com_local`.
sdf_add_compound :: proc(
	w:          ^SDF_World,
	subs:       []SDF_Sub_Shape,
	origin_pos: [3]f32,
	rot:        quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)),
	body_type:  SDF_Body_Type = .Dynamic,
	density:    f32 = 1.0,
	channel:    Collision_Channel = .Dynamic_Body,
) -> u32 {
	if w == nil || len(subs) == 0 do return SDF_INVALID_BODY
	alloc := w.bodies.allocator
	cd := new(SDF_Compound_Data, alloc)
	cd.subs = make([dynamic]SDF_Sub_Shape, len(subs), alloc)
	for s, i in subs {
		cd.subs[i] = s
	}
	com_loc, tot_m, i_unit, lmin, lmax := _compute_compound_mass_and_com(cd.subs[:], density)
	if body_type == .Static {
		// Static bodies need zero CoM shift; unshift sub-positions cleanly
		for &sub in cd.subs do sub.local_pos += com_loc
		lmin += com_loc
		lmax += com_loc
		com_loc = {0, 0, 0}
	}
	sdf_compound_build_cube_array(cd)
	sh := SDF_Shape{
		kind           = .Compound,
		local_aabb_min = lmin,
		local_aabb_max = lmax,
		compound       = cd,
		owns_compound  = true,
	}
	nq := linalg.normalize(rot)
	if linalg.length2([4]f32{imag(nq), jmag(nq), kmag(nq), real(nq)}) < 1e-6 {
		nq = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
	}
	com_world := origin_pos + sdf_quat_rotate(nq, com_loc)
	return _alloc_body(w, body_type, com_world, nq, sh, tot_m, i_unit, channel, com_loc)
}

sdf_wake_bodies_overlapping_aabb :: proc(w: ^SDF_World, bmin, bmax: [3]f32, pad: f32 = 0.08) {
	if w == nil do return
	pmin := bmin - [3]f32{pad, pad, pad}
	pmax := bmax + [3]f32{pad, pad, pad}
	for &b in w.bodies {
		if !b.active || b.body_type != .Dynamic || !b.sleeping do continue
		if b.world_aabb_max.x >= pmin.x && b.world_aabb_min.x <= pmax.x &&
		   b.world_aabb_max.y >= pmin.y && b.world_aabb_min.y <= pmax.y &&
		   b.world_aabb_max.z >= pmin.z && b.world_aabb_min.z <= pmax.z {
			sdf_reset_body_sleep_state(&b)
		}
	}
}

sdf_body_is_valid :: #force_inline proc(w: ^SDF_World, id: u32) -> bool {
	return w != nil && id != SDF_INVALID_BODY && int(id) < len(w.bodies) && w.bodies[id].active
}

sdf_remove_body :: proc(w: ^SDF_World, id: u32) {
	if !sdf_body_is_valid(w, id) do return
	b := &w.bodies[id]
	old_min, old_max := b.world_aabb_min, b.world_aabb_max
	sdf_shape_destroy(&b.shape, w.bodies.allocator)
	b.active = false
	b.sleeping = true
	b.inv_mass = 0
	b.owner = {}
	w._sap_dirty = true
	append(&w.free_ids, id)
	sdf_wake_bodies_overlapping_aabb(w, old_min, old_max, 0.08)
}

// Returns the body's Transform-origin pose (converting automatically from CoM world `b.pos`).
sdf_body_get_pose :: #force_inline proc(w: ^SDF_World, id: u32) -> (origin_pos: [3]f32, rot: quaternion128, ok: bool) {
	if !sdf_body_is_valid(w, id) do return {}, quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)), false
	b := &w.bodies[id]
	if b.com_local == {} {
		return b.pos, b.rot, true
	}
	return b.pos - sdf_quat_rotate(b.rot, b.com_local), b.rot, true
}

sdf_body_set_pose :: proc(w: ^SDF_World, id: u32, origin_pos: [3]f32, rot: quaternion128, wake := true) {
	if !sdf_body_is_valid(w, id) do return
	b := &w.bodies[id]
	old_min, old_max := b.world_aabb_min, b.world_aabb_max
	old_pos := b.pos
	nq := linalg.normalize(rot)
	if linalg.length2([4]f32{imag(nq), jmag(nq), kmag(nq), real(nq)}) < 1e-6 {
		nq = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
	}
	com_w := origin_pos + sdf_quat_rotate(nq, b.com_local)
	moved := linalg.length2(com_w - old_pos) > 1e-8
	b.pos = com_w
	b.prev_pos = com_w
	b.rot = nq
	b.prev_rot = nq
	b.np_anchor_valid = false
	if wake && b.body_type == .Dynamic {
		sdf_reset_body_sleep_state(b)
	}
	sdf_update_body_inertia_world(b)
	sdf_update_body_world_aabb(b)
	if wake && moved {
		sdf_wake_bodies_overlapping_aabb(w, old_min, old_max, 0.08)
	}
}

// Sets kinematic linear & angular velocity so a kinematic body sweeps cleanly from its
// current pose to `(target_origin_pos, target_rot)` over `dt` seconds.
sdf_body_move_kinematic :: proc(w: ^SDF_World, id: u32, target_origin_pos: [3]f32, target_rot: quaternion128, dt: f32) {
	if !sdf_body_is_valid(w, id) || dt <= 1e-6 do return
	b := &w.bodies[id]
	nq := linalg.normalize(target_rot)
	if linalg.length2([4]f32{imag(nq), jmag(nq), kmag(nq), real(nq)}) < 1e-6 {
		nq = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
	}
	target_com := target_origin_pos + sdf_quat_rotate(nq, b.com_local)
	inv_dt := 1.0 / dt
	b.vel = (target_com - b.pos) * inv_dt
	dq := nq * conj(b.rot)
	if real(dq) < 0 do dq = -dq
	b.ang_vel = [3]f32{imag(dq), jmag(dq), kmag(dq)} * (2.0 * inv_dt)
	b.kinematic_target_pos = target_com
	b.kinematic_target_rot = nq
	b.has_kinematic_target = true
	sdf_reset_body_sleep_state(b)
}

sdf_body_set_velocity :: proc(w: ^SDF_World, id: u32, lin_vel: [3]f32, ang_vel: [3]f32) {
	if !sdf_body_is_valid(w, id) do return
	b := &w.bodies[id]
	b.vel = lin_vel
	b.ang_vel = ang_vel
	if linalg.length2(lin_vel) > 1e-6 || linalg.length2(ang_vel) > 1e-6 {
		sdf_reset_body_sleep_state(b)
	}
}

sdf_body_get_velocity :: proc(w: ^SDF_World, id: u32) -> (lin_vel, ang_vel: [3]f32, ok: bool) {
	if !sdf_body_is_valid(w, id) do return {}, {}, false
	b := &w.bodies[id]
	return b.vel, b.ang_vel, true
}

sdf_body_add_impulse :: proc(w: ^SDF_World, id: u32, impulse: [3]f32) {
	if !sdf_body_is_valid(w, id) do return
	b := &w.bodies[id]
	if b.body_type != .Dynamic || b.inv_mass <= 0.0 do return
	b.vel += impulse * b.inv_mass
	sdf_reset_body_sleep_state(b)
}

sdf_body_add_impulse_at_point :: proc(w: ^SDF_World, id: u32, impulse, world_point: [3]f32) {
	if !sdf_body_is_valid(w, id) do return
	b := &w.bodies[id]
	if b.body_type != .Dynamic || b.inv_mass <= 0.0 do return
	b.vel += impulse * b.inv_mass
	tau := linalg.cross(world_point - b.pos, impulse)
	b.ang_vel += tau * b.inv_inertia_scalar if b.is_isotropic_inertia else (b.inv_inertia_world * tau)
	sdf_reset_body_sleep_state(b)
}

sdf_body_add_force :: proc(w: ^SDF_World, id: u32, force: [3]f32, dt: f32) {
	sdf_body_add_impulse(w, id, force * dt)
}

sdf_body_add_force_at_point :: proc(w: ^SDF_World, id: u32, force, world_point: [3]f32, dt: f32) {
	sdf_body_add_impulse_at_point(w, id, force * dt, world_point)
}

sdf_body_add_torque :: proc(w: ^SDF_World, id: u32, torque: [3]f32, dt: f32) {
	if !sdf_body_is_valid(w, id) do return
	b := &w.bodies[id]
	if b.body_type != .Dynamic || b.inv_mass <= 0.0 do return
	ang_imp := torque * dt
	b.ang_vel += ang_imp * b.inv_inertia_scalar if b.is_isotropic_inertia else (b.inv_inertia_world * ang_imp)
	sdf_reset_body_sleep_state(b)
}

sdf_body_set_gravity_scale :: proc(w: ^SDF_World, id: u32, scale: f32) {
	if !sdf_body_is_valid(w, id) do return
	w.bodies[id].gravity_scale = scale
}

sdf_body_set_custom_gravity :: proc(w: ^SDF_World, id: u32, g: [3]f32, enabled: bool) {
	if !sdf_body_is_valid(w, id) do return
	b := &w.bodies[id]
	changed := (b.has_custom_gravity != enabled) || (enabled && linalg.length2(b.custom_gravity - g) > 1e-4)
	b.custom_gravity = g
	b.has_custom_gravity = enabled
	if changed && b.body_type == .Dynamic {
		sdf_reset_body_sleep_state(b)
	}
}

sdf_body_set_dof_locks :: proc(w: ^SDF_World, id: u32, freeze_pos, freeze_rot: [3]bool) {
	if !sdf_body_is_valid(w, id) do return
	b := &w.bodies[id]
	b.dof_lock_pos = freeze_pos
	b.dof_lock_rot = freeze_rot
}

sdf_body_wake :: proc(w: ^SDF_World, id: u32) {
	if !sdf_body_is_valid(w, id) do return
	b := &w.bodies[id]
	if b.body_type == .Dynamic {
		sdf_reset_body_sleep_state(b)
	}
}

sdf_body_reset_sleep_timer :: proc(w: ^SDF_World, id: u32) {
	if !sdf_body_is_valid(w, id) do return
	w.bodies[id].sleep_timer = 0
}

sdf_body_set_layer :: proc(w: ^SDF_World, id: u32, channel: Collision_Channel, blocks: Collision_Mask, mask: Collision_Mask) {
	if !sdf_body_is_valid(w, id) do return
	b := &w.bodies[id]
	b.channel = channel
	b.blocks_channels = blocks
	b.collision_mask = mask
}

// Recomputes total mass, CoM shift, and parallel-axis inertia after mutating a body's
// compound sub-shapes or geometric parts at runtime without moving its visual origin!
sdf_recompute_body_mass_inertia :: proc(w: ^SDF_World, id: u32, density: f32 = 1.0) {
	if !sdf_body_is_valid(w, id) do return
	b := &w.bodies[id]
	if b.body_type != .Dynamic do return
	origin_w, rot_w, _ := sdf_body_get_pose(w, id)
	if b.shape.kind == .Compound && b.shape.compound != nil && len(b.shape.compound.subs) > 0 {
		for &sub in b.shape.compound.subs {
			sub.local_pos += b.com_local
		}
		new_com, tot_m, i_unit, lmin, lmax := _compute_compound_mass_and_com(b.shape.compound.subs[:], density)
		b.com_local = new_com
		b.shape.local_aabb_min = lmin
		b.shape.local_aabb_max = lmax
		_set_body_mass_and_inertia(b, tot_m, i_unit)
	} else {
		tot_m, iu := sdf_shape_mass_and_inertia(&b.shape, density)
		_set_body_mass_and_inertia(b, tot_m, iu)
	}
	b.pos = origin_w + sdf_quat_rotate(rot_w, b.com_local)
	b.prev_pos = b.pos
	b.np_anchor_valid = false
	sdf_update_body_inertia_world(b)
	sdf_update_body_world_aabb(b)
}

// Gets or bakes a cached `SDF_Brickmap` for a `MeshFilter` asset GUID.
sdf_get_or_bake_mesh_asset :: proc(w: ^SDF_World, guid: engine.Asset_GUID, target_res := 32, alloc := context.allocator) -> ^SDF_Brickmap {
	if w == nil || engine.asset_guid_is_empty(guid) do return nil
	if bm, ok := w.brickmap_cache[guid]; ok {
		return bm
	}
	tmp_mf := engine.MeshFilter{mesh = {guid = guid}}
	verts, inds, ok := engine.mesh_read_cpu_geometry(&tmp_mf, context.temp_allocator)
	if !ok || len(verts) < 3 || len(inds) < 3 do return nil
	pos_buf := make([][3]f32, len(verts), context.temp_allocator)
	for v, i in verts do pos_buf[i] = v.position
	bm := sdf_bake_mesh_brickmap(pos_buf, inds, target_res, 3.0, true, alloc)
	if bm != nil {
		w.brickmap_cache[guid] = bm
	}
	return bm
}

// Replaces an existing body's shape cleanly (preserving body ID, owner, velocity, and layers).
sdf_body_set_shape :: proc(w: ^SDF_World, id: u32, new_shape: SDF_Shape, recompute_inertia := true, density: f32 = 1.0) {
	if !sdf_body_is_valid(w, id) do return
	b := &w.bodies[id]
	sdf_shape_destroy(&b.shape, w.bodies.allocator)
	b.shape = new_shape
	b.com_local = {0, 0, 0}
	if recompute_inertia && b.body_type == .Dynamic {
		sdf_recompute_body_mass_inertia(w, id, density)
	} else {
		sdf_update_body_world_aabb(b)
	}
	b.np_anchor_valid = false
}

// Instant destruction wake-up: ZERO shape/collider rebuilds needed!
sdf_notify_csg_carved :: proc(w: ^SDF_World, world_center: [3]f32, radius: f32) {
	if w == nil do return
	w._pair_cache_stamp += 2
	pad := max(radius, 0.1) + 0.35
	bmin := world_center - {pad, pad, pad}
	bmax := world_center + {pad, pad, pad}
	sdf_world_wake_in_aabb(w, bmin, bmax)
	sdf_cables_wake_in_aabb(w, bmin, bmax)
}

// Writes active dynamic/kinematic SDF body poses back to owned Haati scene transforms.
sdf_sync_world_to_scene_transforms :: proc(w: ^SDF_World) {
	world := engine.ctx_world()
	if w == nil || world == nil do return
	for &b in w.bodies {
		if !b.active || b.body_type == .Static || b.owner == {} do continue
		tr := engine.pool_get(&world.transforms, engine.Handle(b.owner))
		if tr == nil do continue
		tr.position = b.pos - sdf_quat_rotate(b.rot, b.com_local)
		tr.rotation = core.quat_from_native(b.rot)
	}
}

// Visualizes rigid bodies, ropes/chains, particles, joints, and optional contacts in the 3D viewport.
sdf_debug_draw_world :: proc(w: ^SDF_World, draw_contacts: bool = false) {
	if w == nil do return

	for &b in w.bodies {
		if !b.active do continue
		if b.shape.kind == .Plane do continue

		col := [4]f32{0.35, 0.85, 0.95, 1.0}
		if b.body_type == .Static {
			col = {0.55, 0.62, 0.70, 0.85}
		} else if b.sleeping {
			col = {0.40, 0.55, 0.45, 0.75}
		}
		gizmos.with_color(col)

		switch b.shape.kind {
		case .Sphere:
			gizmos.wire_sphere(b.pos, b.shape.radius)
		case .Box:
			m := linalg.matrix4_translate(b.pos) * linalg.matrix4_from_quaternion(b.rot)
			gizmos.with_matrix(m)
			gizmos.wire_box({0, 0, 0}, b.shape.half_extents * 2.0)
		case .Capsule:
			p0 := b.pos + sdf_quat_rotate(b.rot, {0, -b.shape.half_height, 0})
			p1 := b.pos + sdf_quat_rotate(b.rot, {0,  b.shape.half_height, 0})
			gizmos.wire_capsule(p0, p1, b.shape.radius)
		case .Cylinder:
			p0 := b.pos + sdf_quat_rotate(b.rot, {0, -b.shape.half_height, 0})
			p1 := b.pos + sdf_quat_rotate(b.rot, {0,  b.shape.half_height, 0})
			gizmos.wire_cylinder(p0, p1, b.shape.radius)
		case .CSG_Convex:
			if cp := b.shape.convex; cp != nil {
				for e in cp.edges {
					pa := b.pos + sdf_quat_rotate(b.rot, cp.verts[e[0]])
					pb := b.pos + sdf_quat_rotate(b.rot, cp.verts[e[1]])
					gizmos.line(pa, pb)
				}
			}
		case .Voxel_Grid, .Mesh_SDF, .Faker_Mesh:
			m := linalg.matrix4_translate(b.pos) * linalg.matrix4_from_quaternion(b.rot)
			gizmos.with_matrix(m)
			c := (b.shape.local_aabb_min + b.shape.local_aabb_max) * 0.5
			sz := b.shape.local_aabb_max - b.shape.local_aabb_min
			gizmos.wire_box(c, sz)
			if b.shape.kind == .Mesh_SDF && b.shape.brickmap != nil {
				bm := b.shape.brickmap
				step := max(len(bm.surface_edges) / 400, 1)
				for i := 0; i < len(bm.surface_edges); i += step {
					e := bm.surface_edges[i]
					gizmos.line(bm.surface_verts[e[0]], bm.surface_verts[e[1]])
				}
			} else if b.shape.kind == .Faker_Mesh && b.shape.faker_mesh != nil && b.shape.faker_mesh.mesh_sdf != nil {
				fm := b.shape.faker_mesh
				bm := fm.mesh_sdf
				step := max(len(bm.surface_edges) / 400, 1)
				for i := 0; i < len(bm.surface_edges); i += step {
					e := bm.surface_edges[i]
					va := fm.mesh_offset + sdf_quat_rotate(fm.mesh_rot, bm.surface_verts[e[0]] * fm.mesh_scale)
					vb := fm.mesh_offset + sdf_quat_rotate(fm.mesh_rot, bm.surface_verts[e[1]] * fm.mesh_scale)
					gizmos.line(va, vb)
				}
			}
		case .Compound:
			m := linalg.matrix4_translate(b.pos) * linalg.matrix4_from_quaternion(b.rot)
			gizmos.with_matrix(m)
			c := (b.shape.local_aabb_min + b.shape.local_aabb_max) * 0.5
			sz := b.shape.local_aabb_max - b.shape.local_aabb_min
			gizmos.wire_box(c, sz)
		case .Plane:
		}
	}

	// Draw ropes & chains
	if len(w.rope_links) > 0 {
		gizmos.with_color({1.0, 0.80, 0.25, 1.0})
		for &lnk in w.rope_links {
			// Skip secondary bending links (only consecutive links `b == a + 1` form visible rope segments)
			if lnk.b != lnk.a + 1 do continue
			pa := &w.particles[lnk.a]
			pb := &w.particles[lnk.b]
			if pa.active && pb.active {
				gizmos.line(pa.pos, pb.pos)
			}
		}
	}

	// Draw wrappable hybrid cables & wrap anchors
	if len(w.cables) > 0 {
		for &cb in w.cables {
			if !cb.active do continue
			gizmos.with_color({0.95, 0.78, 0.30, 1.0} if !cb.sleeping else {0.55, 0.50, 0.35, 0.85})
			for &st in cb.strands {
				n := len(st.nodes)
				for i in 0 ..< n - 1 {
					gizmos.line(st.nodes[i].pos, st.nodes[i + 1].pos)
				}
				for i in 0 ..< n {
					if st.nodes[i].contact_body != SDF_INVALID_BODY {
						gizmos.with_color({1.0, 0.45, 0.15, 1.0})
						gizmos.wire_sphere(st.nodes[i].pos, max(cb.radius * 1.25, f32(0.02)))
						gizmos.with_color({0.95, 0.78, 0.30, 1.0} if !cb.sleeping else {0.55, 0.50, 0.35, 0.85})
					}
				}
			}
		}
	}

	// Draw free particles (cap at 512 spheres for crisp viewport framerate)
	if len(w.particles) > 0 {
		gizmos.with_color({0.25, 0.95, 0.70, 1.0})
		step := max(len(w.particles) / 512, 1)
		for i := 0; i < len(w.particles); i += step {
			p := &w.particles[i]
			if p.active do gizmos.wire_sphere(p.pos, p.radius)
		}
	}

	// Draw joints
	if len(w.joints) > 0 {
		gizmos.with_color({0.95, 0.35, 0.95, 1.0})
		for &j in w.joints {
			if !j.active || j.broken || int(j.body_a) >= len(w.bodies) do continue
			ba := &w.bodies[j.body_a]
			pa := ba.pos + sdf_quat_rotate(ba.rot, j.local_a)
			pb := j.local_b
			if j.body_b != SDF_INVALID_BODY && int(j.body_b) < len(w.bodies) {
				bb := &w.bodies[j.body_b]
				pb = bb.pos + sdf_quat_rotate(bb.rot, j.local_b)
			}
			gizmos.line(pa, pb)
			gizmos.wire_sphere(pa, 0.04)
		}
	}

	if draw_contacts && len(w.contacts) > 0 {
		gizmos.with_color({1.0, 0.25, 0.25, 1.0})
		cap_c := min(len(w.contacts), 256)
		for ci in 0 ..< cap_c {
			c := &w.contacts[ci]
			gizmos.line(c.point_world, c.point_world + c.normal * 0.12)
		}
	}
}
