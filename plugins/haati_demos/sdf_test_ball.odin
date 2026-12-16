package haati_demos

// =============================================================================
// SDFTestBall Mesh Generation, Analytical Slime Squish & Rendering
// =============================================================================
// Builds subdivided geodesic icosahedron meshes (exhibiting hexagonal/pentagonal
// Goldberg dual cells), deforms vertices smoothly against the 3D World SDF in
// world space so intersecting solids squish and bulge the ball like slime, and
// submits draws using the built-in PBR "lit" shader.
//
// Registered cleanly via generic engine hooks (`render_register_overlay_hook`,
// `world_sdf_register_emitter_hook`, `world_sdf_register_reset_hook`) so core
// `haati/engine` carries zero demo components.

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:slice"
import engine "haati:engine"
import gfx "haati:engine/gfx"

@(phase={key=engine.Phase.Init, order=5})
sdf_test_ball_register_runtime_hooks :: proc() {
	@(static) registered := false
	if registered do return
	registered = true
	engine.render_register_overlay_hook(sdf_test_balls_render)
	engine.world_sdf_register_emitter_hook(sdf_test_balls_collect_emitters)
	engine.world_sdf_register_reset_hook(_sdf_test_balls_reset_runtime)
}

@(phase={key=engine.Phase.EditorInit, order=2, mode=Editor})
sdf_test_ball_register_editor_runtime_hooks :: proc() {
	sdf_test_ball_register_runtime_hooks()
}

@(private = "file")
_SDF_Ball_Runtime :: struct {
	gpu_mesh:        gfx.Dynamic_Mesh,
	base_dirs:       [dynamic][3]f32,
	unique_dirs:     [dynamic][3]f32,
	unique_tri_map:  [dynamic]u32,
	unique_pos:      [dynamic][3]f32,
	unique_contact:  [dynamic]u8,
	indices:         [dynamic]u32,
	verts:           [dynamic]gfx.Vertex,
	built_subdiv:    i32,
	built_faceted:   bool,
	last_contact:    f32,
	has_cache:       bool,
	cached_pos:      [3]f32,
	cached_rot:      [4]f32,
	cached_scale:    [3]f32,
	cached_radius:   f32,
	cached_squish:   bool,
	cached_margin:   f32,
	cached_strength: f32,
	cached_sdf_gen:  u64,
}

@(private = "file")
_sdf_ball_rt: map[engine.Transform_Handle]^_SDF_Ball_Runtime

@(private = "file")
_sdf_ball_destroy_runtime_fields :: proc(rt: ^_SDF_Ball_Runtime) {
	if rt == nil do return
	gfx.dynamic_mesh_destroy(&rt.gpu_mesh)
	delete(rt.base_dirs)
	delete(rt.unique_dirs)
	delete(rt.unique_tri_map)
	delete(rt.unique_pos)
	delete(rt.unique_contact)
	delete(rt.indices)
	delete(rt.verts)
	free(rt, runtime.default_allocator())
}

@(private)
_sdf_test_ball_release_runtime :: proc(owner: engine.Transform_Handle) {
	if _sdf_ball_rt == nil || owner == {} do return
	if rt, ok := _sdf_ball_rt[owner]; ok {
		_sdf_ball_destroy_runtime_fields(rt)
		delete_key(&_sdf_ball_rt, owner)
	}
}

@(private)
_sdf_test_balls_reset_runtime :: proc() {
	if _sdf_ball_rt == nil do return
	for _, rt in _sdf_ball_rt {
		_sdf_ball_destroy_runtime_fields(rt)
	}
	delete(_sdf_ball_rt)
	_sdf_ball_rt = nil
}

@(private = "file")
_sdf_ball_ensure_runtime :: proc(owner: engine.Transform_Handle) -> ^_SDF_Ball_Runtime {
	if _sdf_ball_rt == nil {
		_sdf_ball_rt = make(map[engine.Transform_Handle]^_SDF_Ball_Runtime, 8, runtime.default_allocator())
	}
	if rt, ok := _sdf_ball_rt[owner]; ok && rt != nil {
		return rt
	}
	rt := new(_SDF_Ball_Runtime, runtime.default_allocator())
	_sdf_ball_rt[owner] = rt
	return rt
}

// Generates a subdivided unit geodesic icosahedron whose vertices form hexagonal
// (and 12 pentagonal) dual cells. When `faceted` is true, vertices are split per
// triangle for sharp crystal facets; barycentric UVs encode dual hexagon borders.
@(private = "file")
_sdf_test_ball_generate_hex_geodesic_impl :: proc(
	subdiv:             i32,
	faceted:            bool,
	out_dirs:           ^[dynamic][3]f32,
	out_indices:        ^[dynamic]u32,
	out_unique_dirs:    ^[dynamic][3]f32,
	out_unique_tri_map: ^[dynamic]u32,
	alloc := context.allocator,
) {
	if out_dirs == nil || out_indices == nil do return
	clear(out_dirs)
	clear(out_indices)
	if out_unique_dirs != nil do clear(out_unique_dirs)
	if out_unique_tri_map != nil do clear(out_unique_tri_map)

	phi := f32((1.0 + math.sqrt(f64(5.0))) * 0.5)
	raw_pos := [12][3]f32{
		{-1,  phi, 0}, { 1,  phi, 0}, {-1, -phi, 0}, { 1, -phi, 0},
		{ 0, -1,  phi}, { 0,  1,  phi}, { 0, -1, -phi}, { 0,  1, -phi},
		{ phi, 0, -1}, { phi, 0,  1}, {-phi, 0, -1}, {-phi, 0,  1},
	}
	dirs := make([dynamic][3]f32, 0, 256, context.temp_allocator)
	for p in raw_pos {
		append(&dirs, linalg.normalize0(p))
	}

	tris := make([dynamic][3]u32, 0, 320, context.temp_allocator)
	base_tris := [20][3]u32{
		{0, 11, 5}, {0, 5, 1}, {0, 1, 7}, {0, 7, 10}, {0, 10, 11},
		{1, 5, 9}, {5, 11, 4}, {11, 10, 2}, {10, 7, 6}, {7, 1, 8},
		{3, 9, 4}, {3, 4, 2}, {3, 2, 6}, {3, 6, 8}, {3, 8, 9},
		{4, 9, 5}, {2, 4, 11}, {6, 2, 10}, {8, 6, 7}, {9, 8, 1},
	}
	for bt in base_tris {
		append(&tris, bt)
	}

	sub_lvl := clamp(subdiv, 1, 3)
	edge_map := make(map[u64]u32, 512, context.temp_allocator)
	midpoint :: proc(a, b: u32, dirs: ^[dynamic][3]f32, edge_map: ^map[u64]u32) -> u32 {
		lo := min(a, b)
		hi := max(a, b)
		key := (u64(lo) << 32) | u64(hi)
		if idx, ok := edge_map^[key]; ok {
			return idx
		}
		m := linalg.normalize0((dirs^[a] + dirs^[b]) * 0.5)
		idx := u32(len(dirs^))
		append(dirs, m)
		edge_map^[key] = idx
		return idx
	}

	for _ in 0 ..< sub_lvl {
		clear(&edge_map)
		next_tris := make([dynamic][3]u32, 0, len(tris) * 4, context.temp_allocator)
		for t in tris {
			a := midpoint(t.x, t.y, &dirs, &edge_map)
			b := midpoint(t.y, t.z, &dirs, &edge_map)
			c := midpoint(t.z, t.x, &dirs, &edge_map)
			append(&next_tris, [3]u32{t.x, a, c})
			append(&next_tris, [3]u32{t.y, b, a})
			append(&next_tris, [3]u32{t.z, c, b})
			append(&next_tris, [3]u32{a, b, c})
		}
		clear(&tris)
		append(&tris, ..next_tris[:])
	}

	if out_unique_dirs != nil {
		append(out_unique_dirs, ..dirs[:])
	}
	if faceted {
		for t in tris {
			base_i := u32(len(out_dirs^))
			append(out_dirs, dirs[t.x], dirs[t.y], dirs[t.z])
			append(out_indices, base_i, base_i + 1, base_i + 2)
			if out_unique_tri_map != nil {
				append(out_unique_tri_map, t.x, t.y, t.z)
			}
		}
	} else {
		append(out_dirs, ..dirs[:])
		for t in tris {
			append(out_indices, t.x, t.y, t.z)
		}
		if out_unique_tri_map != nil {
			for i in 0 ..< len(dirs) {
				append(out_unique_tri_map, u32(i))
			}
		}
	}
	_ = alloc
}

sdf_test_ball_generate_hex_geodesic :: proc(
	subdiv:      i32,
	faceted:     bool,
	out_dirs:    ^[dynamic][3]f32,
	out_indices: ^[dynamic]u32,
	alloc := context.allocator,
) {
	_sdf_test_ball_generate_hex_geodesic_impl(subdiv, faceted, out_dirs, out_indices, nil, nil, alloc)
}

// Evaluates World SDF slime displacement on a slice of unit directions (unique vertices in runtime
// so faceted crystal meshes never duplicate expensive SDF queries across triangle corners).
@(private = "file")
_sdf_deform_dirs_and_bulge :: proc(
	comp:        ^SDFTestBall,
	tw:          engine.Transform_World,
	dirs:        [][3]f32,
	out_pos:     [][3]f32,
	out_contact: []u8,
) -> (max_contact: f32) {
	r := clamp(comp.radius, 0.15, 5.0)
	scl := [3]f32{
		max(abs(tw.scale.x), f32(0.05)) * r,
		max(abs(tw.scale.y), f32(0.05)) * r,
		max(abs(tw.scale.z), f32(0.05)) * r,
	}
	rot := engine.quat_to_matrix3(tw.rotation)
	margin := max(comp.squish_margin, 0.0)
	strength := clamp(comp.squish_strength, 0.0, 2.0)

	// Bounding-sphere + local primitive pre-filtering so deformation never walks 500+ distant shapes per vertex.
	max_r := max(scl.x, max(scl.y, scl.z))
	need_vertex_sdf := comp.slime_squish_enabled && strength > 1e-4
	use_phys := false
	local_obbs: [dynamic]gfx.SDF_OBB
	local_hulls: [dynamic]gfx.SDF_Hull
	local_cuts: [dynamic]gfx.SDF_Cut_Sphere
	local_planes: []gfx.SDF_Plane
	if need_vertex_sdf {
		local_obbs = make([dynamic]gfx.SDF_OBB, 0, 16, context.temp_allocator)
		local_hulls = make([dynamic]gfx.SDF_Hull, 0, 32, context.temp_allocator)
		local_cuts = make([dynamic]gfx.SDF_Cut_Sphere, 0, 8, context.temp_allocator)
		bound_r := max_r + margin + 0.15
		use_phys, local_planes = engine.world_sdf_gather_local_primitives(tw.position, bound_r, &local_obbs, &local_hulls, &local_cuts)
		if use_phys {
			if engine.world_sdf_query_distance(tw.position) > max_r + margin + 0.05 {
				need_vertex_sdf = false
			}
		} else if len(local_obbs) == 0 && len(local_hulls) == 0 {
			need_vertex_sdf = false
		}
	}

	peak_push := f32(0.0)
	peak_grad := [3]f32{0, 1, 0}
	for i in 0 ..< len(dirs) {
		ldir := dirs[i]
		w_offset := rot * [3]f32{ldir.x * scl.x, ldir.y * scl.y, ldir.z * scl.z}
		wp := tw.position + w_offset

		contact := f32(0.0)
		if need_vertex_sdf {
			d: f32
			grad: [3]f32
			if use_phys {
				d, grad = engine.world_sdf_query_distance_and_grad(wp)
			} else {
				d, grad = engine.world_sdf_eval_primitives_analytical(wp, local_obbs[:], local_hulls[:], local_planes, local_cuts[:])
			}
			pen := margin - d
			if pen > 0.0 {
				push := (d < 0.0) ? (-d + margin * 0.45) : (pen * pen / max(margin, 0.04) * 0.45)
				push = min(push * strength, r * 1.15)
				wp += grad * push
				if push > peak_push {
					peak_push = push
					peak_grad = grad
				}

				lat := w_offset - grad * linalg.dot(w_offset, grad)
				lat_len := linalg.length(lat)
				if lat_len > 1e-4 {
					bulge := min(push * 0.25 * strength, r * 0.40)
					wp += (lat / lat_len) * bulge
				}
				contact = clamp(pen / max(r * 0.65, 0.12), 0.0, 1.0)
				if contact > max_contact do max_contact = contact
			}
		}

		out_pos[i] = wp
		out_contact[i] = u8(clamp(int(math.round(contact * 255.0)), 0, 255))
	}

	// Global volume-preserving slime waist bulge perpendicular to the primary compression axis.
	if peak_push > 1e-4 && comp.slime_squish_enabled && strength > 1e-4 {
		for i in 0 ..< len(out_pos) {
			w_off := out_pos[i] - tw.position
			along := linalg.dot(w_off, peak_grad)
			lat := w_off - peak_grad * along
			lat_len := linalg.length(lat)
			if lat_len > 1e-4 {
				belly_t := along / max(r, 0.25) + 0.15
				belly := math.exp(-belly_t * belly_t * 1.4)
				out_pos[i] += (lat / lat_len) * min(peak_push * 0.38 * belly * strength, r * 0.55)
			}
		}
	}
	return max_contact
}

@(private = "file")
_sdf_ball_recompute_normals :: proc(faceted: bool, indices: []u32, verts: []gfx.Vertex) {
	tri_cnt := len(indices) / 3
	if faceted {
		for ti in 0 ..< tri_cnt {
			i0 := indices[ti * 3 + 0]
			i1 := indices[ti * 3 + 1]
			i2 := indices[ti * 3 + 2]
			if int(i2) >= len(verts) do continue
			p0 := verts[i0].position
			p1 := verts[i1].position
			p2 := verts[i2].position
			fn := linalg.normalize0(linalg.cross(p1 - p0, p2 - p0))
			if linalg.length2(fn) < 1e-10 do continue
			verts[i0].normal = fn
			verts[i1].normal = fn
			verts[i2].normal = fn
		}
	} else {
		for &v in verts do v.normal = {}
		for ti in 0 ..< tri_cnt {
			i0 := indices[ti * 3 + 0]
			i1 := indices[ti * 3 + 1]
			i2 := indices[ti * 3 + 2]
			if int(i0) >= len(verts) || int(i1) >= len(verts) || int(i2) >= len(verts) do continue
			p0 := verts[i0].position
			p1 := verts[i1].position
			p2 := verts[i2].position
			fn := linalg.cross(p1 - p0, p2 - p0)
			verts[i0].normal += fn
			verts[i1].normal += fn
			verts[i2].normal += fn
		}
		for &v in verts {
			n := linalg.normalize0(v.normal)
			v.normal = linalg.length2(n) > 1e-10 ? n : [3]f32{0, 1, 0}
		}
	}
}

// Analytical slime deformation of `comp` against the active World SDF primitives.
// Pushes vertices entering solids or within `squish_margin` out along the SDF gradient,
// applies a volume-preserving lateral bulge perpendicular to the push, and returns the
// maximum normalized contact pressure `[0..1]`.
sdf_test_ball_deform_vertices :: proc(
	comp:      ^SDFTestBall,
	tw:        engine.Transform_World,
	base_dirs: [][3]f32,
	indices:   []u32,
	out_verts: ^[dynamic]gfx.Vertex,
) -> (max_contact: f32) {
	if comp == nil || out_verts == nil || len(base_dirs) == 0 do return 0.0
	resize(out_verts, len(base_dirs))

	tmp_pos := make([][3]f32, len(base_dirs), context.temp_allocator)
	tmp_c := make([]u8, len(base_dirs), context.temp_allocator)
	max_contact = _sdf_deform_dirs_and_bulge(comp, tw, base_dirs, tmp_pos, tmp_c)

	for i in 0 ..< len(base_dirs) {
		corner := i % 3
		uv := [2]f32{0.3333, 0.3333}
		if comp.faceted_hex_look {
			uv = (corner == 1) ? [2]f32{1, 0} : ((corner == 2) ? [2]f32{0, 1} : [2]f32{0, 0})
		}
		c_byte := tmp_c[i]
		wn := linalg.normalize0(tmp_pos[i] - tw.position)
		if linalg.length2(wn) < 1e-8 do wn = {0, 1, 0}
		out_verts^[i] = gfx.Vertex{
			position = tmp_pos[i],
			normal   = wn,
			uv       = uv,
			color    = {c_byte, c_byte, 255, 255},
		}
	}
	_sdf_ball_recompute_normals(comp.faceted_hex_look, indices, out_verts^[:])
	return max_contact
}

// Runtime cached deformation + mesh rebuild check for `SDFTestBall`: skips SDF queries and GPU
// vertex uploads completely when transform, squish settings, and World SDF generation are unchanged,
// and deforms only unique geodesic vertices when active.
sdf_test_ball_sync_runtime :: proc(comp: ^SDFTestBall, tw: engine.Transform_World) -> (max_contact: f32, recomputed: bool) {
	if comp == nil || comp.owner == {} do return 0.0, false
	rt := _sdf_ball_ensure_runtime(comp.owner)
	sub_lvl := clamp(i32(comp.hex_subdivisions), 1, 3)

	if rt.built_subdiv != sub_lvl || rt.built_faceted != comp.faceted_hex_look || len(rt.base_dirs) == 0 {
		gfx.dynamic_mesh_destroy(&rt.gpu_mesh)
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		_sdf_test_ball_generate_hex_geodesic_impl(
			sub_lvl, comp.faceted_hex_look,
			&rt.base_dirs, &rt.indices, &rt.unique_dirs, &rt.unique_tri_map,
			runtime.default_allocator(),
		)
		delete(rt.unique_pos)
		delete(rt.unique_contact)
		delete(rt.verts)
		rt.unique_pos = make([dynamic][3]f32, len(rt.unique_dirs), len(rt.unique_dirs))
		rt.unique_contact = make([dynamic]u8, len(rt.unique_dirs), len(rt.unique_dirs))
		rt.verts = make([dynamic]gfx.Vertex, len(rt.base_dirs), len(rt.base_dirs))
		context.allocator = prev_a
		rt.built_subdiv = sub_lvl
		rt.built_faceted = comp.faceted_hex_look
		rt.has_cache = false
	}

	sdf_gen := engine.world_sdf_generation()
	dirty := !rt.has_cache ||
		rt.cached_sdf_gen != sdf_gen ||
		rt.cached_pos != tw.position ||
		rt.cached_rot != tw.rotation ||
		rt.cached_scale != tw.scale ||
		rt.cached_radius != comp.radius ||
		rt.cached_squish != comp.slime_squish_enabled ||
		rt.cached_margin != comp.squish_margin ||
		rt.cached_strength != comp.squish_strength

	if !dirty {
		return rt.last_contact, false
	}

	max_contact = _sdf_deform_dirs_and_bulge(comp, tw, rt.unique_dirs[:], rt.unique_pos[:], rt.unique_contact[:])
	for i in 0 ..< len(rt.base_dirs) {
		ui := int(rt.unique_tri_map[i])
		wp := rt.unique_pos[ui]
		c_byte := rt.unique_contact[ui]
		corner := i % 3
		uv := [2]f32{0.3333, 0.3333}
		if comp.faceted_hex_look {
			uv = (corner == 1) ? [2]f32{1, 0} : ((corner == 2) ? [2]f32{0, 1} : [2]f32{0, 0})
		}
		rt.verts[i] = gfx.Vertex{
			position = wp,
			uv       = uv,
			color    = {c_byte, c_byte, 255, 255},
		}
	}
	_sdf_ball_recompute_normals(comp.faceted_hex_look, rt.indices[:], rt.verts[:])

	rt.last_contact = max_contact
	rt.has_cache = true
	rt.cached_sdf_gen = sdf_gen
	rt.cached_pos = tw.position
	rt.cached_rot = tw.rotation
	rt.cached_scale = tw.scale
	rt.cached_radius = comp.radius
	rt.cached_squish = comp.slime_squish_enabled
	rt.cached_margin = comp.squish_margin
	rt.cached_strength = comp.squish_strength
	return max_contact, true
}

// Injects active SDFTestBall direct/reflection emitters into the World SDF GI emitter list.
sdf_test_balls_collect_emitters :: proc(cam_pos: [3]f32, out: ^[dynamic]gfx.Lumen_Emitter) {
	w := engine.ctx_world()
	if w == nil || out == nil do return
	sb_pool := s_d_f_test_balls(w)
	if sb_pool == nil do return
	it_sb := engine.pool_iterator(sb_pool)
	for sb, _ in engine.pool_next(&it_sb) {
		if len(out^) >= gfx.LUMEN_MAX_EMITTERS do break
		if !sb.enabled || !engine.transform_active_in_hierarchy(sb.owner) do continue
		has_direct_em := sb.emissive_enabled && sb.emissive_intensity > 0.05
		has_refl_em   := sb.reflections_enabled && sb.emit_reflection_as_emissive && sb.reflection_emissive_boost > 0.05
		if !has_direct_em && !has_refl_em do continue
		tw := engine.transform_world(sb.owner)
		if linalg.length2(tw.position - cam_pos) > 48.0 * 48.0 do continue
		eff_r := max(sb.radius * max(abs(tw.scale.x), max(abs(tw.scale.y), abs(tw.scale.z))), 0.25)
		em_col: [3]f32
		if has_direct_em {
			em_col += engine.srgb_to_linear_rgb(sb.emissive_color.rgb) * (sb.emissive_intensity * 2.0)
		}
		if has_refl_em {
			bc := engine.srgb_to_linear_rgb({
				max(sb.base_color.r, 0.1),
				max(sb.base_color.g, 0.1),
				max(sb.base_color.b, 0.1),
			})
			em_col += bc * sb.reflection_strength * sb.reflection_emissive_boost * 0.85
		}
		if em_col.r + em_col.g + em_col.b <= 0.05 do continue
		append(out, gfx.Lumen_Emitter{
			pos_radius = {tw.position.x, tw.position.y, tw.position.z, max(eff_r * 7.0 + 6.0, 8.0)},
			rad_kind   = {em_col.x, em_col.y, em_col.z, eff_r},
		})
	}
}

// Updates and draws all active SDFTestBall instances at the end of the scene pass
// so see-through rainbow lenses alpha-blend cleanly over opaque geometry behind them.
sdf_test_balls_render :: proc(view: engine.Render_View) {
	w := engine.ctx_world()
	if w == nil do return
	_ = view

	if sb_pool := s_d_f_test_balls(w); sb_pool != nil {
	it := engine.pool_iterator(sb_pool)
	for comp, _ in engine.pool_next(&it) {
		if !comp.enabled || !engine.transform_active_in_hierarchy(comp.owner) do continue
		tw := engine.transform_world(comp.owner)
		_, recomputed := sdf_test_ball_sync_runtime(comp, tw)
		rt := _sdf_ball_ensure_runtime(comp.owner)

		if gfx.device() == nil do continue
		created_now := false
		if rt.gpu_mesh.mesh.vbuf == nil && len(rt.verts) > 0 && len(rt.indices) > 0 {
			rt.gpu_mesh = gfx.dynamic_mesh_create(len(rt.verts), rt.indices[:])
			created_now = rt.gpu_mesh.mesh.vbuf != nil
		}
		if rt.gpu_mesh.mesh.vbuf != nil {
			if recomputed || created_now {
				gfx.dynamic_mesh_update(&rt.gpu_mesh, rt.verts[:])
			}
		} else {
			continue
		}

		em_intensity := comp.emissive_enabled ? max(comp.emissive_intensity, 0.0) : 0.0
		em_lin       := engine.srgb_to_linear_rgb(comp.emissive_color.rgb) * em_intensity
		ubo := engine.Lit_Material_UBO{
			emission = {em_lin.x, em_lin.y, em_lin.z, em_intensity},
			pbr      = {0.0, clamp(comp.roughness, 0.04, 1.0), 1.0, 1.0},
			flags    = {0.0, 0.0, 0.0, 0.0},
		}
		ubo_bytes := make([]u8, size_of(engine.Lit_Material_UBO), context.temp_allocator)
		src_bytes := slice.bytes_from_ptr(&ubo, size_of(engine.Lit_Material_UBO))
		copy(ubo_bytes, src_bytes)

		tint := [4]f32{
			comp.base_color.r,
			comp.base_color.g,
			comp.base_color.b,
			comp.see_through_lens ? clamp(comp.lens_opacity, 0.05, 1.0) : 1.0,
		}
		eff_r := clamp(comp.radius, 0.15, 5.0) * max(abs(tw.scale.x), max(abs(tw.scale.y), abs(tw.scale.z))) * 1.65
		gfx.draw_mesh(
			rt.gpu_mesh.mesh,
			nil,
			linalg.MATRIX4F32_IDENTITY,
			tint,
			"lit",
			0,
			rt.gpu_mesh.mesh.index_count,
			ubo_bytes,
			nil,
			no_shadow     = comp.see_through_lens,
			bounds_center = tw.position,
			bounds_radius = eff_r,
			double_sided  = false,
			transparent   = comp.see_through_lens,
		)
	}
	}
}
