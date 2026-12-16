package engine

// =============================================================================
// GPU COMPUTE GERSTNER / RIPPLE WATER SURFACE COMPONENT (`component_water_surface.odin`)
// =============================================================================
// First-class reusable engine component (`WaterSurface`):
//   - Subdivided mesh displaced on GPU by `water_wave.comp.glsl` (4 directional Gerstner
//     waves + up to 4 interactive circular expanding ripples, `< 0.03 ms` per surface)
//   - Rendered through built-in PBR `"water"` shader (`water.frag.glsl`) with dual scrolling
//     Voronoi/FBM micro-ripples, World SDF depth absorption & shoreline foam, Fresnel reflection
//     probes, and translucent grazing alpha.

import "core:math"
import "core:math/linalg"
import "core:mem"
import "gfx"

@(component={max=64, menu="Effects/Water Surface"})
@(typ_guid={guid="a7c2e5f1-8b43-4d91-b206-51e9a4c70d38"})
WaterSurface :: struct {
	using base: CompData,

	// Geometry & Waves
	size:           [2]f32 `decor:header("Geometry & Waves")`,
	subdivisions:   [2]i32,
	wave_amplitude: f32    `decor:range(0.0, 0.85)`,
	wave_frequency: f32    `decor:range(0.1, 8.0)`,
	choppiness:     f32    `decor:range(0.0, 0.85)`,
	flow_direction: [2]f32,
	flow_speed:     f32    `decor:range(0.0, 6.0)`,

	// Shading & Shoreline Foam
	shallow_color:    [4]f32 `decor:header("Shading & Shoreline Foam") decor:color()`,
	deep_color:       [4]f32 `decor:color()`,
	clarity:          f32    `decor:range(0.2, 0.96)`,
	foam_strength:    f32    `decor:range(0.0, 2.0)`,
	foam_width:       f32    `decor:range(0.05, 1.5)`,
	ripple_scale:     f32    `decor:range(0.2, 12.0)`,
	ripple_speed:     f32    `decor:range(0.05, 4.0)`,
	roughness:        f32    `decor:range(0.04, 0.55)`,
	caustic_strength: f32    `decor:range(0.0, 2.0)`,
	depth_scale:      f32    `decor:range(0.1, 6.0)`,

	// Runtime GPU state (never serialized or inspected)
	_gpu:          gfx.Water_Wave_Mesh_GPU        `json:"-" inspector:"hidden"`,
	_ripples:      [gfx.WATER_MAX_RIPPLES][4]f32  `json:"-" inspector:"hidden"`, // xy=local xz, z=age (<0 off), w=strength
	_ripple_next:  i32                            `json:"-" inspector:"hidden"`,
	_elapsed:      f32                            `json:"-" inspector:"hidden"`,
	_last_dispatched_frame: u64                   `json:"-" inspector:"hidden"`,
}

reset_WaterSurface :: proc(comp: ^WaterSurface) {
	if comp == nil do return
	if comp._gpu.vbuf != nil || comp._gpu.rest_vbuf != nil || comp._gpu.ibuf != nil {
		gfx.water_wave_mesh_destroy(&comp._gpu)
	}
	comp.size             = {4.4, 7.2}
	comp.subdivisions     = {32, 48}
	comp.wave_amplitude   = 0.055
	comp.wave_frequency   = 1.65
	comp.choppiness       = 0.35
	comp.flow_direction   = {0.0, -1.0}
	comp.flow_speed       = 1.10
	comp.shallow_color    = {0.07, 0.38, 0.46, 1.0}
	comp.deep_color       = {0.015, 0.08, 0.17, 1.0}
	comp.clarity          = 0.52
	comp.foam_strength    = 1.05
	comp.foam_width       = 0.42
	comp.ripple_scale     = 2.15
	comp.ripple_speed     = 1.15
	comp.roughness        = 0.08
	comp.caustic_strength = 0.75
	comp.depth_scale      = 1.35
	comp._ripple_next     = 0
	comp._elapsed         = 0
	comp._last_dispatched_frame = 0
	for i in 0 ..< gfx.WATER_MAX_RIPPLES {
		comp._ripples[i] = {0, 0, -1.0, 0}
	}
}

cleanup_WaterSurface :: proc(comp: ^WaterSurface) {
	if comp == nil do return
	on_destroy_WaterSurface(comp)
	comp_zero(comp)
}

on_destroy_WaterSurface :: proc(comp: ^WaterSurface) {
	if comp == nil do return
	if comp._gpu.vbuf != nil || comp._gpu.rest_vbuf != nil || comp._gpu.ibuf != nil {
		gfx.water_wave_mesh_destroy(&comp._gpu)
	}
}

// Injects an expanding damped circular wave ripple into a `WaterSurface` entity at `world_pos`.
water_surface_add_ripple :: proc(target: Transform_Handle, world_pos: [3]f32, strength: f32 = 0.08) -> bool {
	w := ctx_world()
	if w == nil || target == {} || !pool_valid(&w.transforms, Handle(target)) do return false
	if math.is_nan(world_pos.x) || math.is_inf(world_pos.x, 0) ||
	   math.is_nan(world_pos.y) || math.is_inf(world_pos.y, 0) ||
	   math.is_nan(world_pos.z) || math.is_inf(world_pos.z, 0) ||
	   math.is_nan(strength)    || math.is_inf(strength, 0) {
		return false
	}
	_, comp := transform_get_comp(target, WaterSurface)
	if comp == nil do return false
	tw := transform_world(target)
	model := trs_matrix(tw.position, tw.rotation, tw.scale)
	det := linalg.determinant(model)
	if math.is_nan(det) || math.is_inf(det, 0) || abs(det) < 1e-8 do return false
	inv_m := linalg.inverse(model)
	local_p := inv_m * [4]f32{world_pos.x, world_pos.y, world_pos.z, 1.0}
	idx := int(comp._ripple_next) % gfx.WATER_MAX_RIPPLES
	comp._ripple_next = i32((idx + 1) % gfx.WATER_MAX_RIPPLES)
	comp._ripples[idx] = {local_p.x, local_p.z, 0.0, clamp(strength, 0.005, 0.35)}
	return true
}

// Advances elapsed time & interactive ripples on all active `WaterSurface` components.
water_surfaces_tick :: proc(dt: f32) {
	w := ctx_world()
	if w == nil do return
	pool := water_surfaces(w)
	if pool == nil do return
	step_dt := clamp(dt, f32(0), f32(0.05))
	it := pool_iterator(pool)
	for ws, _ in pool_next(&it) {
		if !ws.enabled do continue
		ws._elapsed += step_dt
		for i in 0 ..< gfx.WATER_MAX_RIPPLES {
			if ws._ripples[i].z >= 0.0 {
				ws._ripples[i].z += step_dt
				if ws._ripples[i].z > 5.0 {
					ws._ripples[i].z = -1.0
					ws._ripples[i].w = 0.0
				}
			}
		}
	}
}

// Dispatches GPU compute Gerstner waves once per frame and draws all active `WaterSurface` meshes
// in the current render pass using the built-in `"water"` PBR shader with `Alpha_Blend`.
water_surfaces_render_view :: proc(view: Render_View) {
	if gfx.device() == nil do return
	w := ctx_world()
	if w == nil do return
	pool := water_surfaces(w)
	if pool == nil do return

	cur_frame := gfx.frame_index
	it := pool_iterator(pool)
	for ws, _ in pool_next(&it) {
		if !ws.enabled do continue
		if ws.owner == {} || !transform_active_in_hierarchy(ws.owner) do continue
		if t := pool_get(&w.transforms, Handle(ws.owner)); t == nil || (t.render_layer & view.layer_mask) == 0 {
			continue
		}

		want_sx := max(ws.size.x, 0.2)
		want_sz := max(ws.size.y, 0.2)
		want_nx := clamp(ws.subdivisions.x > 0 ? ws.subdivisions.x : 32, 2, 128)
		want_nz := clamp(ws.subdivisions.y > 0 ? ws.subdivisions.y : 48, 2, 128)

		need_rebuild := ws._gpu.vbuf == nil ||
			ws._gpu.subdiv_x != want_nx ||
			ws._gpu.subdiv_z != want_nz ||
			abs(ws._gpu.size_x - want_sx) > 1e-3 ||
			abs(ws._gpu.size_z - want_sz) > 1e-3
		if need_rebuild {
			if ws._gpu.vbuf != nil {
				gfx.water_wave_mesh_destroy(&ws._gpu)
			}
			ws._gpu = gfx.water_wave_mesh_create(want_sx, want_sz, want_nx, want_nz)
			if ws._gpu.vbuf == nil do continue
		}

		fdir := ws.flow_direction
		flen := math.sqrt(fdir.x * fdir.x + fdir.y * fdir.y)
		if flen > 1e-4 {
			fdir /= flen
		} else {
			fdir = {0, -1}
		}

		// Dispatch GPU wave compute at most once per GPU frame even when multiple viewports render!
		if ws._last_dispatched_frame != cur_frame || cur_frame == 0 {
			ws._last_dispatched_frame = cur_frame
			wparams := gfx.Water_Wave_Params_GPU{
				time_amp_freq_chop = {ws._elapsed, max(ws.wave_amplitude, 0.0), max(ws.wave_frequency, 0.05), clamp(ws.choppiness, 0.0, 0.85)},
				flow_dir_speed_cnt = {fdir.x, fdir.y, max(ws.flow_speed, 0.05), f32(ws._gpu.vertex_count)},
				ripples            = ws._ripples,
			}
			gfx.water_wave_mesh_dispatch(&ws._gpu, wparams)
		}

		ubo := gfx.Water_Material_UBO{
			shallow_col = {ws.shallow_color.r, ws.shallow_color.g, ws.shallow_color.b, clamp(ws.clarity, 0.20, 0.96)},
			deep_col    = {ws.deep_color.r, ws.deep_color.g, ws.deep_color.b, clamp(ws.foam_strength, 0.0, 2.0)},
			wave_params = {max(ws.ripple_scale, 0.2), max(ws.ripple_speed, 0.05), max(ws.foam_width, 0.05), clamp(ws.roughness, 0.04, 0.55)},
			flow_params = {fdir.x, fdir.y, max(ws.caustic_strength, 0.0), max(ws.depth_scale, 0.1)},
		}
		// Copy UBO into per-frame temp memory so `_pass.draws` stays valid through `pass_end()` across all surfaces!
		ubo_bytes := make([]u8, size_of(gfx.Water_Material_UBO), context.temp_allocator)
		mem.copy_non_overlapping(raw_data(ubo_bytes), &ubo, size_of(gfx.Water_Material_UBO))
		tw := transform_world(ws.owner)
		model := trs_matrix(tw.position, tw.rotation, tw.scale)
		center := tw.position
		max_s := max(abs(tw.scale.x), max(abs(tw.scale.y), abs(tw.scale.z)))
		radius := (math.sqrt(want_sx * want_sx + want_sz * want_sz) * 0.55 + max(ws.wave_amplitude, 0.0) + 0.25) * max(max_s, f32(0.01))

		gfx.draw_mesh(
			ws._gpu.mesh, nil, model, {1, 1, 1, 1}, "water",
			0, ws._gpu.index_count, ubo_bytes, nil,
			no_shadow = true, bounds_center = center, bounds_radius = radius,
			double_sided = true, blend_mode = .Alpha_Blend,
		)
	}
}
