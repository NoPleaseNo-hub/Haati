package editor

// =============================================================================
// Scene3D Navigation (2.5D + 3D NavVolume3D) & Async EQS Debug Visualization
// =============================================================================
// - `@(on_draw_gizmos)` / `@(on_scene_handles)` hooks for `NavInvoker` and `NavMeshAgent`.
// - Budgeted, camera-culled Scene3D debug overlays for:
//     * 2.5D Tiled `NavMesh` triangles + 16m Coarse/Fine/Quarantined tile grid
//     * 3D `NavVolume3D` sparse chunks + surface-solid / open-air clearance voxels
//     * Generic Async `EQS` scored/filtered candidate distributions & winning pick
// - Accessible from both the Scene3D toolbar split button (`Grid` strip) and
//   `Scene -> Navigation & EQS` view menu, with one-click Edit-Mode Preview Bake
//   and Test EQS actions.

import "core:fmt"
import "core:math/linalg"
import "../engine"
import hot "haati:engine/hot_api"
import "haati:engine/gizmos"
import "haati:editor/handles"
import "haati:editor/icons"
import "haati:editor/undo"
import "haati:editor/widgets"
import im "haati:external/odin-imgui"

NAV_INVOKER_ICON_COLOR   :: [4]f32{0.22, 0.90, 0.96, 1.0}
NAV_INVOKER_GEN_COLOR    :: [4]f32{0.18, 0.88, 0.95, 0.72}
NAV_INVOKER_REM_COLOR    :: [4]f32{0.96, 0.68, 0.24, 0.35}
NAV_INVOKER_VOL_COLOR    :: [4]f32{0.42, 0.78, 1.00, 0.42}
NAV_INVOKER_HANDLE_COLOR :: [4]f32{0.35, 0.96, 1.00, 1.0}

NAV_AGENT_GROUND_COLOR   :: [4]f32{0.25, 0.96, 0.56, 0.85}
NAV_AGENT_FLYING_COLOR   :: [4]f32{0.62, 0.54, 1.00, 0.90}
NAV_AGENT_PATH_DONE_COL  :: [4]f32{0.55, 0.58, 0.65, 0.45}

Nav3D_Debug_Mode :: enum {
	Chunk_Bounds_Only,
	Solid_Surface,
	Open_Air_Clearance,
	Both_Surface_And_Air,
}

Nav_Debug_Settings :: struct {
	show_navmesh_2d:    bool,
	show_tile_grid:     bool,
	show_nav_volume_3d: bool,
	nav3d_mode:         Nav3D_Debug_Mode,
	nav3d_radius:       f32,
	nav3d_max_voxels:   i32,
	show_eqs:           bool,
	eqs_show_filtered:  bool,
	eqs_show_labels:    bool,
	eqs_max_queries:    i32,
	show_all_invokers:  bool,
	show_agent_paths:   bool,
	show_in_game_view:  bool,
}

nav_debug := Nav_Debug_Settings{
	show_navmesh_2d    = false,
	show_tile_grid     = true,
	show_nav_volume_3d = false,
	nav3d_mode         = .Solid_Surface,
	nav3d_radius       = 20.0,
	nav3d_max_voxels   = 768,
	show_eqs           = false,
	eqs_show_filtered  = true,
	eqs_show_labels    = true,
	eqs_max_queries    = 3,
	show_all_invokers  = false,
	show_agent_paths   = true,
	show_in_game_view  = true,
}

@(private = "file")
_nav_debug_last_preset: struct {
	nav2d: bool,
	nav3d: bool,
	eqs:   bool,
} = {nav2d = true, nav3d = true, eqs = true}

@(private = "file")
_nav_invoker_edit: undo.Edit_Session

@(private = "file")
_icon_nav_invoker :: proc() {
	gizmos.wire_circle({}, {0, 0, 1}, 0.55, segments = 16)
	gizmos.wire_circle({}, {0, 0, 1}, 0.22, segments = 12)
	gizmos.line({-0.75, 0, 0}, {0.75, 0, 0})
	gizmos.line({0, -0.75, 0}, {0, 0.75, 0})
}

@(private = "file")
_icon_nav_agent :: proc() {
	gizmos.wire_circle({0, -0.15, 0}, {0, 0, 1}, 0.42, segments = 14)
	gizmos.line({0, -0.15, 0}, {0, 0.72, 0})
	gizmos.line({0, 0.72, 0}, {-0.26, 0.36, 0})
	gizmos.line({0, 0.72, 0}, {0.26, 0.36, 0})
}

@(on_draw_gizmos={component=NavInvoker})
nav_invoker_gizmos :: proc(inv: ^engine.NavInvoker, ctx: handles.Gizmo_Context) {
	tH := engine.Transform_Handle(inv.owner)
	pos := engine.transform_world_position(tH)
	handles.icon(pos, tH, _icon_nav_invoker, NAV_INVOKER_ICON_COLOR)

	if .In_Selection not_in ctx.state && !nav_debug.show_all_invokers do return

	gen_r := max(inv.generation_radius, engine.NAV_TILE_SIZE * 0.5)
	rem_r := max(inv.removal_radius, gen_r + engine.NAV_TILE_SIZE)

	gizmos.with_color(NAV_INVOKER_GEN_COLOR)
	gizmos.wire_circle(pos, {0, 1, 0}, gen_r, segments = 48)

	gizmos.with_color(NAV_INVOKER_REM_COLOR)
	gizmos.wire_circle(pos, {0, 1, 0}, rem_r, segments = 48)

	if inv.enable_3d_volume {
		lo_y := pos.y + inv.volume_min_y
		hi_y := pos.y + inv.volume_max_y
		if hi_y <= lo_y do hi_y = lo_y + 32.0
		gizmos.with_color(NAV_INVOKER_VOL_COLOR)
		gizmos.wire_circle({pos.x, lo_y, pos.z}, {0, 1, 0}, gen_r, segments = 32)
		gizmos.wire_circle({pos.x, hi_y, pos.z}, {0, 1, 0}, gen_r, segments = 32)
		gizmos.line({pos.x + gen_r, lo_y, pos.z}, {pos.x + gen_r, hi_y, pos.z})
		gizmos.line({pos.x - gen_r, lo_y, pos.z}, {pos.x - gen_r, hi_y, pos.z})
		gizmos.line({pos.x, lo_y, pos.z + gen_r}, {pos.x, hi_y, pos.z + gen_r})
		gizmos.line({pos.x, lo_y, pos.z - gen_r}, {pos.x, hi_y, pos.z - gen_r})
	}

	if .Active in ctx.state {
		gizmos.with_color(NAV_INVOKER_ICON_COLOR)
		mode_tag := inv.enable_3d_volume ? "[2.5D+3D]" : "[2.5D]"
		gizmos.label(pos, fmt.tprintf("NavInvoker  Gen %.0fm / Rem %.0fm %s", gen_r, rem_r, mode_tag), offset_px = {0, -24})
	}
}

@(on_scene_handles={component=NavInvoker})
nav_invoker_handles :: proc(inv: ^engine.NavInvoker, ctx: handles.Gizmo_Context) {
	_ = ctx
	h, ok := engine.comp_handle_of(&inv.base)
	if !ok do return
	tH := engine.Transform_Handle(inv.owner)
	pos := engine.transform_world_position(tH)
	gen_r := inv.generation_radius

	d := handles.radius_handle(handles.id_of(h), pos, &gen_r, axes = {.X, .Z}, color = NAV_INVOKER_HANDLE_COLOR)
	if d.started {
		targets := [?]undo.Edit_Target{
			undo.edit_target_pooled(h, &inv.generation_radius, typeid_of(f32)),
			undo.edit_target_pooled(h, &inv.removal_radius, typeid_of(f32)),
		}
		handles.begin_drag_edit(&_nav_invoker_edit, targets[:], "Edit NavInvoker Radius")
	}
	if d.dragging || d.released {
		clamped := max(gen_r, f32(4.0))
		if clamped != inv.generation_radius {
			inv.generation_radius = clamped
			if inv.removal_radius < clamped + 4.0 {
				inv.removal_radius = clamped + 4.0
			}
		}
	}
	if d.released {
		undo.edit_session_end(&_nav_invoker_edit)
	}
}

@(on_draw_gizmos={component=NavMeshAgent})
nav_mesh_agent_gizmos :: proc(ag: ^engine.NavMeshAgent, ctx: handles.Gizmo_Context) {
	tH := engine.Transform_Handle(ag.owner)
	pos := engine.transform_world_position(tH)
	col := ag.is_flying ? NAV_AGENT_FLYING_COLOR : NAV_AGENT_GROUND_COLOR
	handles.icon(pos + {0, 0.5, 0}, tH, _icon_nav_agent, col)

	selected := .In_Selection in ctx.state
	if !selected && !nav_debug.show_agent_paths do return

	r := max(ag.radius, f32(0.15))
	{
		gizmos.with_color(col)
		if ag.is_flying {
			gizmos.wire_sphere(pos, r, segments = 20)
		} else {
			gizmos.wire_cylinder(pos, pos + {0, 1.8, 0}, r, segments = 20)
		}
		if selected && ag.invoker_radius > 0 {
			gizmos.with_color({col.r, col.g, col.b, 0.28})
			gizmos.wire_circle(pos, {0, 1, 0}, ag.invoker_radius, segments = 32)
		}
	}

	if ag.has_destination {
		lift := ag.is_flying ? [3]f32{} : [3]f32{0, 0.08, 0}
		goal := ag.target_position + lift

		gizmos.with_color({1.0, 0.85, 0.25, 0.95})
		gizmos.wire_circle(goal, {0, 1, 0}, max(ag.stopping_distance, f32(0.25)), segments = 20)
		gizmos.line_cross(goal, 0.35)

		if len(ag.waypoints) > 0 {
			wi := clamp(ag.waypoint_idx, 0, len(ag.waypoints))
			prev := pos + lift

			if wi > 0 {
				gizmos.with_color(NAV_AGENT_PATH_DONE_COL)
				for i in 0 ..< min(wi, len(ag.waypoints)) {
					wp := ag.waypoints[i] + lift
					if i > 0 {
						gizmos.line(ag.waypoints[i - 1] + lift, wp)
					}
					prev = wp
				}
				prev = pos + lift
			}

			if wi < len(ag.waypoints) {
				gizmos.with_color({0.25, 1.0, 0.85, 0.95})
				first_wp := ag.waypoints[wi] + lift
				gizmos.line_arrow(prev, first_wp, head = 0.22)

				gizmos.with_color(col)
				for i in wi ..< len(ag.waypoints) {
					wp := ag.waypoints[i] + lift
					gizmos.line_cross(wp, 0.16)
					if i + 1 < len(ag.waypoints) {
						gizmos.line(wp, ag.waypoints[i + 1] + lift)
					}
				}
			}
		} else {
			gizmos.with_color({1.0, 0.72, 0.22, 0.75})
			gizmos.line_dashed(pos + lift, goal, 0.35)
		}
	}
}

@(private = "file")
_eqs_score_color :: proc(norm_t: f32) -> [4]f32 {
	t := clamp(norm_t, f32(0.0), f32(1.0))
	if t < 0.5 {
		k := t * 2.0
		return {1.0, 0.18 + 0.74 * k, 0.14, 0.88}
	}
	k := (t - 0.5) * 2.0
	return {1.0 - 0.84 * k, 0.94, 0.16 + 0.16 * k, 0.92}
}

@(private = "file")
_draw_2d_navmesh_overlay :: proc(view: engine.Render_View) {
	MAX_DRAW_POLYS :: 32768
	CULLED_RADIUS  :: f32(320.0)

	nm := engine.navmesh_read_lock()
	if nm != nil && len(nm.polys) > 0 {
		total := len(nm.polys)
		use_dist_cull := total > MAX_DRAW_POLYS
		cull2 := CULLED_RADIUS * CULLED_RADIUS
		drawn := 0
		lift := [3]f32{0, 0.04, 0}

		for i := 0; i < total && drawn < MAX_DRAW_POLYS; i += 1 {
			p := &nm.polys[i]
			if use_dist_cull {
				d := p.center - view.cam_pos
				if d.x * d.x + d.y * d.y + d.z * d.z > cull2 do continue
			}
			a := p.verts[0] + lift
			b := p.verts[1] + lift
			c := p.verts[2] + lift
			if p.walkable {
				gizmos.with_color({0.10, 0.76, 0.72, 0.24})
				gizmos.solid_triangle(a, b, c)
				for ei in 0 ..< 3 {
					// Emphasize exterior/tile boundaries and draw internal seams slightly softer.
					va := p.verts[ei] + lift
					vb := p.verts[(ei + 1) % 3] + lift
					if p.neighbors[ei] < 0 {
						gizmos.with_color({0.18, 0.95, 0.88, 0.85})
					} else {
						gizmos.with_color({0.16, 0.68, 0.74, 0.30})
					}
					gizmos.line(va, vb)
				}
			} else {
				gizmos.with_color({0.92, 0.20, 0.18, 0.26})
				gizmos.solid_triangle(a, b, c)
				gizmos.with_color({1.0, 0.32, 0.28, 0.78})
				gizmos.wire_triangle(a, b, c)
			}
			drawn += 1
		}
	}
	engine.navmesh_read_unlock()

	if nav_debug.show_tile_grid {
		tiles := engine.nav_tiled_collect_debug_info(context.temp_allocator)
		for tile in tiles {
			y := tile.avg_y + 0.07
			col: [4]f32
			switch tile.state {
			case .Pending:     col = {0.95, 0.85, 0.25, 0.65}
			case .Coarse:      col = {1.00, 0.62, 0.15, 0.80}
			case .Fine:        col = {0.20, 0.92, 0.48, 0.80}
			case .Quarantined: col = {1.00, 0.25, 0.25, 0.92}
			}
			p0 := [3]f32{tile.min_xz.x, y, tile.min_xz.y}
			p1 := [3]f32{tile.max_xz.x, y, tile.min_xz.y}
			p2 := [3]f32{tile.max_xz.x, y, tile.max_xz.y}
			p3 := [3]f32{tile.min_xz.x, y, tile.max_xz.y}
			gizmos.with_color(col)
			gizmos.wire_quad({p0, p1, p2, p3})

			if tile.in_flight {
				center := (p0 + p2) * 0.5
				gizmos.line(p0, p2)
				gizmos.line(p1, p3)
				gizmos.label(center, "BAKING", offset_px = {0, -8})
			} else if tile.state == .Quarantined {
				center := (p0 + p2) * 0.5
				gizmos.line(p0, p2)
				gizmos.label(center, "QUARANTINED", offset_px = {0, -8})
			}
		}
	}
}

@(private = "file")
_draw_nav3d_volume_overlay :: proc(view: engine.Render_View) {
	chunks := engine.nav3d_collect_chunk_debug_info(context.temp_allocator)
	if len(chunks) == 0 do return

	for ch in chunks {
		center := (ch.world_min + ch.world_max) * 0.5
		size := ch.world_max - ch.world_min
		col := ch.solid_count > 0 ? [4]f32{0.34, 0.68, 1.0, 0.30} : [4]f32{0.25, 0.45, 0.65, 0.16}
		gizmos.with_color(col)
		gizmos.wire_box(center, size)
	}

	if nav_debug.nav3d_mode == .Chunk_Bounds_Only do return

	want_solid := nav_debug.nav3d_mode == .Solid_Surface || nav_debug.nav3d_mode == .Both_Surface_And_Air
	want_air := nav_debug.nav3d_mode == .Open_Air_Clearance || nav_debug.nav3d_mode == .Both_Surface_And_Air
	voxels := engine.nav3d_collect_debug_voxels(
		view.cam_pos,
		nav_debug.nav3d_radius,
		want_solid,
		want_air,
		air_stride = 2,
		max_samples = int(clamp(nav_debug.nav3d_max_voxels, 64, 4096)),
		allocator = context.temp_allocator,
	)

	for vx in voxels {
		if vx.is_solid {
			gizmos.with_color({1.0, 0.48, 0.14, 0.72})
			gizmos.wire_box(vx.center, {0.92, 0.92, 0.92})
		} else {
			col: [4]f32
			if vx.clearance <= 0.75 {
				col = {0.98, 0.78, 0.20, 0.55}
			} else if vx.clearance <= 1.75 {
				col = {0.26, 0.90, 0.78, 0.52}
			} else {
				col = {0.24, 0.88, 0.36, 0.45}
			}
			gizmos.with_color(col)
			gizmos.line_cross(vx.center, 0.35)
		}
	}
}

@(private = "file")
_draw_eqs_debug_overlay :: proc() {
	recs := engine.eqs_debug_records(context.temp_allocator)
	if len(recs) == 0 do return

	draw_q := min(len(recs), int(clamp(nav_debug.eqs_max_queries, 1, 8)))
	for qi in 0 ..< draw_q {
		rec := recs[qi]
		fade := qi == 0 ? f32(1.0) : max(1.0 - f32(qi) * 0.28, f32(0.32))

		// Origin & search bounds
		gizmos.with_color({0.25, 0.88, 1.0, 0.75 * fade})
		gizmos.wire_circle(rec.origin, {0, 1, 0}, 0.45, segments = 16)
		gizmos.wire_circle(rec.origin, {0, 1, 0}, max(rec.radius, f32(0.5)), segments = 36)
		if linalg.length2(rec.target_pos - rec.origin) > 0.04 {
			gizmos.with_color({1.0, 0.55, 0.25, 0.45 * fade})
			gizmos.line_dashed(rec.origin, rec.target_pos, 0.4)
			gizmos.wire_circle(rec.target_pos, {0, 1, 0}, 0.35, segments = 12)
		}

		// Find kept min/max score for clean relative color ramp, falling back to [0..1].
		min_s := f32(1e30)
		max_s := f32(-1e30)
		kept_seen := 0
		for c in rec.candidates {
			if !c.kept do continue
			min_s = min(min_s, c.score)
			max_s = max(max_s, c.score)
			kept_seen += 1
		}
		if kept_seen == 0 {
			min_s = 0.0
			max_s = 1.0
		}
		span := max_s - min_s

		for c in rec.candidates {
			if c.kept {
				t := span > 1e-4 ? clamp((c.score - min_s) / span, f32(0.0), f32(1.0)) : clamp(c.score, f32(0.0), f32(1.0))
				col := _eqs_score_color(t)
				col.a *= fade
				gizmos.with_color(col)
				gizmos.solid_box(c.pos, {0.18, 0.18, 0.18})
			} else if nav_debug.eqs_show_filtered {
				gizmos.with_color({0.58, 0.16, 0.20, 0.45 * fade})
				gizmos.line_cross(c.pos, 0.20)
			}
		}

		if rec.has_best {
			gizmos.with_color({0.18, 1.0, 0.45, 0.96 * fade})
			gizmos.wire_sphere(rec.best_pos, 0.38, segments = 16)
			gizmos.wire_circle(rec.best_pos + {0, 0.03, 0}, {0, 1, 0}, 0.56, segments = 24)
			gizmos.with_color({0.25, 0.92, 1.0, 0.82 * fade})
			gizmos.line_arrow(rec.origin, rec.best_pos, head = 0.25)

			if qi == 0 && nav_debug.eqs_show_labels {
				gizmos.with_color({0.20, 1.0, 0.45, 1.0})
				gizmos.label(rec.best_pos + {0, 0.35, 0}, fmt.tprintf("BEST %.2f (%d/%d)", rec.best_score, rec.total_kept, rec.total_generated), offset_px = {0, -14})

				// Candidates are sorted best-first when captured via kept branch; label up to 7 runner-ups.
				labeled := 0
				for c in rec.candidates {
					if !c.kept do continue
					if linalg.length2(c.pos - rec.best_pos) < 0.05 * 0.05 do continue
					if labeled >= 7 do break
					t := span > 1e-4 ? clamp((c.score - min_s) / span, f32(0.0), f32(1.0)) : clamp(c.score, f32(0.0), f32(1.0))
					gizmos.with_color(_eqs_score_color(t))
					gizmos.label(c.pos + {0, 0.22, 0}, fmt.tprintf("%.2f", c.score), scale = 0.85)
					labeled += 1
				}
			}
		} else if qi == 0 && nav_debug.eqs_show_labels {
			gizmos.with_color({1.0, 0.32, 0.30, 1.0})
			gizmos.label(rec.origin + {0, 0.6, 0}, fmt.tprintf("EQS No Result (0/%d)", rec.total_generated), offset_px = {0, -12})
		}
	}
}

// Draws enabled Navigation & EQS debug overlays into the active gizmo channel.
nav_debug_draw_overlay :: proc(view: engine.Render_View, is_scene_view: bool) {
	if is_scene_view {
		engine.eqs_set_debug_capture(nav_debug.show_eqs && scene_gizmos)
		if !sim_is_active() {
			w_cur := engine.ctx_world()
			if engine.nav_tiled_has_pending_work() {
				engine.nav_tiled_poll_preview(w_cur)
			} else if engine.nav_tiled_active_tile_count() > 0 {
				engine.nav_tiled_sync_dynamic_obstacles(w_cur)
				if engine.nav_tiled_has_pending_work() {
					engine.nav_tiled_poll_preview(w_cur)
				}
			}
			if engine.eqs_pending_count() > 0 {
				engine.eqs_update(0)
			}
		}
	}

	if !nav_debug.show_navmesh_2d && !nav_debug.show_nav_volume_3d && !nav_debug.show_eqs do return

	if nav_debug.show_navmesh_2d {
		_draw_2d_navmesh_overlay(view)
	}
	if nav_debug.show_nav_volume_3d {
		_draw_nav3d_volume_overlay(view)
	}
	if nav_debug.show_eqs {
		_draw_eqs_debug_overlay()
	}
}

@(private = "file")
_nav_debug_trigger_test_eqs :: proc() {
	scene_gizmos = true
	nav_debug.show_eqs = true
	engine.eqs_set_debug_capture(true)

	fwd := scene_cam_forward()
	origin := scene_cam_pos + fwd * 6.0
	if engine.nav3d_chunk_count() == 0 {
		origin.y = 0.2
	}
	has_3d := engine.nav3d_chunk_count() > 0

	desc := hot.Hot_EQS_Query_Desc{
		generator     = has_3d ? .Air3D_Grid : .Nav2D_Grid,
		run_mode      = .All_Sorted,
		origin        = origin,
		target_pos    = origin + fwd * 4.0,
		forward_dir   = fwd,
		radius        = 8.0,
		step_size     = 2.0,
		vertical_span = 2.0,
		vertical_step = 2.0,
		scorer_count  = 2,
	}
	desc.scorers[0] = {kind = .Wall_Clearance_3D, weight = 0.7}
	desc.scorers[1] = {kind = .Distance_To_Origin, weight = 0.6, max_val = 8.0}
	if !has_3d {
		desc.scorers[0] = {kind = .Nav2D_Path_Reachable, weight = 0.8}
	}
	_ = engine.eqs_submit_query(desc)
}

@(private = "file")
_nav3d_mode_label :: proc(m: Nav3D_Debug_Mode) -> cstring {
	switch m {
	case .Chunk_Bounds_Only:    return "Chunk Bounds Only"
	case .Solid_Surface:        return "Solid Boundary Voxels"
	case .Open_Air_Clearance:   return "Open-Air Clearance Samples"
	case .Both_Surface_And_Air: return "Solid + Open-Air Clearance"
	}
	return "Solid Boundary Voxels"
}

@(private = "file")
_draw_nav_debug_controls :: proc() {
	tiles := engine.nav_tiled_collect_debug_info(context.temp_allocator)
	chunks := engine.nav3d_collect_chunk_debug_info(context.temp_allocator)
	recs := engine.eqs_debug_records(context.temp_allocator)
	in_flight := engine.nav_tiled_in_flight_count()

	poly_total := 0
	nm := engine.navmesh_read_lock()
	if nm != nil {
		poly_total = len(nm.polys)
	}
	engine.navmesh_read_unlock()

	bake_note := in_flight > 0 ? "  [Baking...]" : ""
	im.TextUnformatted(fmt.ctprintf("2.5D: %d tiles / %d polys   |   3D: %d chunks   |   EQS: %d%s", len(tiles), poly_total, len(chunks), len(recs), bake_note))
	im.Separator()

	if im.Checkbox("Show 2.5D NavMesh", &nav_debug.show_navmesh_2d) && nav_debug.show_navmesh_2d {
		scene_gizmos = true
	}
	widgets.tooltip("Render walkable 2.5D NavMesh polygons and non-walkable crater triangles")

	if nav_debug.show_navmesh_2d {
		im.Indent(14)
		im.Checkbox("Show 16m Tile Grid (Coarse / Fine / Quarantined)", &nav_debug.show_tile_grid)
		im.Unindent(14)
	}

	if im.Checkbox("Show 3D NavVolume3D", &nav_debug.show_nav_volume_3d) && nav_debug.show_nav_volume_3d {
		scene_gizmos = true
	}
	widgets.tooltip("Render sparse 16m 3D chunks and distance-culled voxel occupancy around the camera")

	if nav_debug.show_nav_volume_3d {
		im.Indent(14)
		im.SetNextItemWidth(205)
		if im.BeginCombo("3D Mode##nav3d_mode", _nav3d_mode_label(nav_debug.nav3d_mode)) {
			for m in Nav3D_Debug_Mode {
				if im.Selectable(_nav3d_mode_label(m), nav_debug.nav3d_mode == m) {
					nav_debug.nav3d_mode = m
				}
			}
			im.EndCombo()
		}
		if nav_debug.nav3d_mode != .Chunk_Bounds_Only {
			im.SetNextItemWidth(160)
			widgets.slider_float("Radius##nav3d_rad", &nav_debug.nav3d_radius, 8, 48, "%.0f m", 160)
			im.SetNextItemWidth(160)
			im.SliderInt("Voxel Budget##nav3d_budget", &nav_debug.nav3d_max_voxels, 128, 2048)
		}
		im.Unindent(14)
	}

	if im.Checkbox("Show EQS Debug", &nav_debug.show_eqs) {
		if nav_debug.show_eqs {
			scene_gizmos = true
		}
		engine.eqs_set_debug_capture(nav_debug.show_eqs && scene_gizmos)
	}
	widgets.tooltip("Record and visualize recent async EQS candidate scores (red -> yellow -> green) and winning picks")

	if nav_debug.show_eqs {
		im.Indent(14)
		im.Checkbox("Show Filtered Candidates", &nav_debug.eqs_show_filtered)
		im.Checkbox("Show Score Labels", &nav_debug.eqs_show_labels)
		im.SetNextItemWidth(160)
		im.SliderInt("Queries Shown##eqs_max_q", &nav_debug.eqs_max_queries, 1, engine.EQS_DEBUG_HISTORY)
		im.TextDisabledUnformatted("EQS Colors: Green = Best  |  Yellow = Mid  |  Red = Low  |  X = Filtered")
		im.Unindent(14)
	}

	im.Separator()
	im.Checkbox("Show All Invoker Radii", &nav_debug.show_all_invokers)
	im.Checkbox("Show All Agent Paths", &nav_debug.show_agent_paths)
	im.Checkbox("Mirror Overlays in Game View", &nav_debug.show_in_game_view)

	im.Separator()
	if im.Button("Bake Whole Scene") {
		scene_gizmos = true
		if !nav_debug.show_navmesh_2d {
			nav_debug.show_navmesh_2d = true
		}
		_ = engine.nav_tiled_preview_bake_scene_bounds(engine.ctx_world(), scene_cam_pos)
	}
	widgets.tooltip("Non-blocking Edit-Mode bake across the entire level's static geometry bounds (automatically tracks moved obstacles!)")

	im.SameLine()
	if im.Button("Bake Invokers") {
		scene_gizmos = true
		if !nav_debug.show_navmesh_2d && !nav_debug.show_nav_volume_3d {
			nav_debug.show_navmesh_2d = true
			nav_debug.show_nav_volume_3d = true
		}
		_ = engine.nav_tiled_preview_bake_invokers(engine.ctx_world(), scene_cam_pos)
	}
	widgets.tooltip("Non-blocking Edit-Mode bake around active NavInvokers (or around the Scene camera when none are present)")

	if im.Button("Test EQS Here") {
		_nav_debug_trigger_test_eqs()
	}
	widgets.tooltip("Run an async sample EQS query ahead of the Scene camera")

	if im.Button("Clear Nav Cache") {
		engine.nav_tiled_reset()
	}
	im.SameLine()
	if im.Button("Clear EQS History") {
		engine.eqs_clear_debug_history()
	}
}

@(scene_overlay={id="Grid", order=220})
draw_nav_debug_overlay_button :: proc(vertical: bool) {
	if !vertical do im.SameLine()
	any_on := nav_debug.show_navmesh_2d || nav_debug.show_nav_volume_3d || nav_debug.show_eqs
	toggled, arrow := overlay_split_button("nav_debug", icons.ICON_MD_ROUTE, "Toggle Navigation (2.5D / 3D) & EQS Debug Overlays", any_on)
	if toggled {
		if any_on {
			_nav_debug_last_preset = {
				nav2d = nav_debug.show_navmesh_2d,
				nav3d = nav_debug.show_nav_volume_3d,
				eqs   = nav_debug.show_eqs,
			}
			nav_debug.show_navmesh_2d = false
			nav_debug.show_nav_volume_3d = false
			nav_debug.show_eqs = false
		} else {
			scene_gizmos = true
			p := _nav_debug_last_preset
			if !p.nav2d && !p.nav3d && !p.eqs {
				p = {nav2d = true, nav3d = true, eqs = true}
			}
			nav_debug.show_navmesh_2d = p.nav2d
			nav_debug.show_nav_volume_3d = p.nav3d
			nav_debug.show_eqs = p.eqs
		}
		engine.eqs_set_debug_capture(nav_debug.show_eqs && scene_gizmos)
	}
	if arrow do im.OpenPopup("##nav_debug_settings")
	im.SetNextWindowPos({im.GetItemRectMin().x - overlay_button_size() - OVERLAY_SPLIT_GAP, im.GetItemRectMax().y + 2}, .Appearing)
	if im.BeginPopup("##nav_debug_settings") {
		_draw_nav_debug_controls()
		im.EndPopup()
	}
}

@(phase={key=engine.Phase.EditorInit, order=2, mode=Editor})
nav_debug_menu_install :: proc() {
	view_menu_add_dynamic("Scene", "Navigation & EQS", _draw_nav_debug_controls, order = 2)
}

@(menu_item={path="GameObject/AI/Nav Invoker", order=30})
create_nav_invoker_menu :: proc() {
	scene := engine.sm_scene_get_active()
	if scene == nil do return
	parent := _hierarchy_active_or_root()
	if parent == {} do parent = engine.Transform_Handle(scene.root.handle)

	g := undo.group_begin("Create Nav Invoker")
	defer undo.group_end(&g)

	tH := undo.record_create_child("Nav Invoker", parent)
	if tH == {} do return

	engine.transform_set_world_position(tH, {0, 1.0, 0})
	owned, ptr := engine.transform_add_comp(tH, .NavInvoker)
	if ptr != nil {
		w := engine.ctx_world()
		if t := engine.pool_get(&w.transforms, engine.Handle(tH)); t != nil && len(t.components) > 0 {
			undo.record_add_component(tH, owned.handle, len(t.components) - 1)
		}
	}
	undo.group_commit(&g)
	sel_scene_only(tH)
	engine.inspector_request_select(tH)
}
