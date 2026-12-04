package editor

// =============================================================================
// Scene3D Dynamic Reflection Probes & GI Gizmos, Handles & Debug Overlay
// =============================================================================
// - `@(on_draw_gizmos={component=ReflectionProbe})` & 6 draggable box extent
//   handles (`±X, ±Y, ±Z` sliders with Undo/Redo).
// - Scene3D live debug visualizer color-coded by 3-tier hybrid placement:
//     * Gold  = Manual `ReflectionProbe` (Tier 1)
//     * Cyan  = Async EQS Open-Space Probe (Tier 2)
//     * Slate = Fixed Grid Fallback Probe (Tier 3)
//     * Amber = Dirty / Currently Capturing
// - Toolbar split button & `Scene -> Reflection Probes & GI` view menu +
//   `GameObject/Light/Reflection Probe` creator menu item.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "../engine"
import "haati:engine/gizmos"
import "haati:editor/handles"
import "haati:editor/icons"
import "haati:editor/undo"
import "haati:editor/widgets"
import im "haati:external/odin-imgui"

PROBE_MANUAL_COLOR :: [4]f32{1.00, 0.80, 0.22, 0.95}
PROBE_EQS_COLOR    :: [4]f32{0.20, 0.92, 0.96, 0.88}
PROBE_GRID_COLOR   :: [4]f32{0.58, 0.68, 0.82, 0.72}
PROBE_DIRTY_COLOR  :: [4]f32{1.00, 0.45, 0.16, 0.95}

Probe_Debug_Settings :: struct {
	show_probes:           bool,
	show_parallax_boxes:   bool,
	show_influence_radii:  bool,
	show_labels:           bool,
	show_in_game_view:     bool,
	show_cached_probes:    bool,
}

probe_debug := Probe_Debug_Settings{
	show_probes          = false,
	show_parallax_boxes  = true,
	show_influence_radii = false,
	show_labels          = true,
	show_in_game_view    = true,
	show_cached_probes   = false,
}

@(private = "file") _probe_edit: undo.Edit_Session
@(private = "file") _probe_drag_start_ext: f32

@(private = "file")
_icon_reflection_probe :: proc() {
	gizmos.wire_circle({}, {0, 0, 1}, 0.40, segments = 18)
	gizmos.wire_circle({}, {0, 1, 0}, 0.40, segments = 14)
	gizmos.wire_circle({}, {1, 0, 0}, 0.40, segments = 14)
	gizmos.wire_circle({}, {0, 0, 1}, 0.16, segments = 12)
}

@(on_draw_gizmos={component=ReflectionProbe})
reflection_probe_gizmos :: proc(rp: ^engine.ReflectionProbe, ctx: handles.Gizmo_Context) {
	tH := engine.Transform_Handle(rp.owner)
	pos := engine.transform_world_position(tH)
	handles.icon(pos, tH, _icon_reflection_probe, PROBE_MANUAL_COLOR)

	selected := .In_Selection in ctx.state
	if !selected && !probe_debug.show_probes do return

	ext := [3]f32{max(rp.box_extents.x, 0.5), max(rp.box_extents.y, 0.5), max(rp.box_extents.z, 0.5)}
	box_col := PROBE_MANUAL_COLOR
	box_col.a = selected ? (rp.box_projection ? 0.85 : 0.45) : 0.28
	gizmos.with_color(box_col)
	gizmos.wire_box(pos, ext * 2.0)

	rad := max(rp.influence_radius, 0.5)
	if selected || probe_debug.show_influence_radii {
		rad_col := PROBE_MANUAL_COLOR
		rad_col.a = selected ? 0.35 : 0.18
		gizmos.with_color(rad_col)
		gizmos.wire_circle(pos, {0, 1, 0}, rad, segments = 32)
		gizmos.wire_circle(pos, {1, 0, 0}, rad, segments = 24)
		gizmos.wire_circle(pos, {0, 0, 1}, rad, segments = 24)
	}

	if .Active in ctx.state {
		gizmos.with_color(PROBE_MANUAL_COLOR)
		proj_tag := rp.box_projection ? "BoxProj" : "Sphere"
		gizmos.label(pos, fmt.tprintf("ReflectionProbe [%s]  Box %.1fx%.1fx%.1fm  R=%.1fm", proj_tag, ext.x * 2, ext.y * 2, ext.z * 2, rad), offset_px = {0, -24})
	}
}

@(on_scene_handles={component=ReflectionProbe})
reflection_probe_handles :: proc(rp: ^engine.ReflectionProbe, ctx: handles.Gizmo_Context) {
	_ = ctx
	h, ok := engine.comp_handle_of(&rp.base)
	if !ok do return
	tH := engine.Transform_Handle(rp.owner)
	pos := engine.transform_world_position(tH)

	Face_Spec :: struct {
		dir:  [3]f32,
		axis: int,
	}
	faces := [6]Face_Spec{
		{{ 1,  0,  0}, 0},
		{{-1,  0,  0}, 0},
		{{ 0,  1,  0}, 1},
		{{ 0, -1,  0}, 1},
		{{ 0,  0,  1}, 2},
		{{ 0,  0, -1}, 2},
	}

	for f, fi in faces {
		cur_ext := max(rp.box_extents[f.axis], 0.5)
		d := handles.slider(handles.id_of(h, u64(fi + 1)), pos + f.dir * cur_ext, f.dir, size_px = 7, color = PROBE_MANUAL_COLOR)
		if d.started {
			_probe_drag_start_ext = cur_ext
			targets := [?]undo.Edit_Target{
				undo.edit_target_pooled(h, &rp.box_extents, typeid_of([3]f32)),
				undo.edit_target_pooled(h, &rp.influence_radius, typeid_of(f32)),
			}
			handles.begin_drag_edit(&_probe_edit, targets[:], "Edit ReflectionProbe Box")
		}
		if d.dragging || d.released {
			new_ext := max(_probe_drag_start_ext + linalg.dot(d.delta, f.dir), f32(0.5))
			if new_ext != rp.box_extents[f.axis] {
				rp.box_extents[f.axis] = new_ext
				max_e := max(rp.box_extents.x, max(rp.box_extents.y, rp.box_extents.z))
				if rp.influence_radius < max_e {
					rp.influence_radius = max_e
				}
				engine.reflection_probes_mark_all_dirty()
			}
		}
		if d.released {
			undo.edit_session_end(&_probe_edit)
		}
	}
}

probe_debug_draw_overlay :: proc(view: engine.Render_View, is_scene_view: bool) {
	_ = view
	if !probe_debug.show_probes do return
	if !is_scene_view && !probe_debug.show_in_game_view do return

	infos := engine.reflection_probes_collect_debug_info(context.temp_allocator)
	for info in infos {
		if !info.in_active_set && !probe_debug.show_cached_probes {
			continue
		}
		col := PROBE_GRID_COLOR
		tag := "GRID"
		switch info.tier {
		case .None:
			continue
		case .Manual:
			col = PROBE_MANUAL_COLOR
			tag = "MAN"
		case .EQS_Auto:
			col = PROBE_EQS_COLOR
			tag = "EQS"
		case .Fixed_Grid:
			col = PROBE_GRID_COLOR
			tag = "GRID"
		}
		if !info.in_active_set {
			col.a *= 0.45
		}

		gizmos.with_color(col)
		gizmos.wire_sphere(info.pos, info.in_active_set ? 0.30 : 0.22, segments = 14)
		gizmos.line_cross(info.pos, info.in_active_set ? 0.42 : 0.28)

		if info.dirty || !info.valid {
			gizmos.with_color(PROBE_DIRTY_COLOR)
			gizmos.wire_sphere(info.pos, 0.40, segments = 12)
		}

		if info.in_active_set && probe_debug.show_parallax_boxes && info.box_projection {
			box_col := col
			box_col.a = info.tier == .Manual ? 0.45 : 0.25
			gizmos.with_color(box_col)
			ctr := (info.box_min + info.box_max) * 0.5
			sz  := info.box_max - info.box_min
			gizmos.wire_box(ctr, sz)
		}

		if info.in_active_set && probe_debug.show_influence_radii {
			rad_col := col
			rad_col.a = 0.22
			gizmos.with_color(rad_col)
			gizmos.wire_circle(info.pos, {0, 1, 0}, info.radius, segments = 24)
		}

		if probe_debug.show_labels {
			gizmos.with_color(info.dirty ? PROBE_DIRTY_COLOR : col)
			state_str := info.valid ? (info.dirty ? "6/6*" : "6/6") : fmt.tprintf("%d/6", info.faces_captured)
			cache_tag := info.in_active_set ? "" : " [LRU]"
			gizmos.label(info.pos, fmt.tprintf("P%d [%s]%s %s", info.slot, tag, cache_tag, state_str), offset_px = {0, -14})
		}
	}

	if is_scene_view && engine.gi_probe_settings.predictive_lookahead {
		if cam_p, pred_p, ok := engine.reflection_probes_predicted_anchor(); ok {
			pred_col := [4]f32{0.35, 1.0, 0.55, 0.78}
			gizmos.with_color(pred_col)
			gizmos.line(cam_p, pred_p)
			gizmos.wire_sphere(pred_p, 0.35, segments = 12)
			gizmos.line_cross(pred_p, 0.55)
			if probe_debug.show_labels {
				gizmos.label(pred_p, "Probe Anchor (Predicted)", offset_px = {0, -14})
			}
		}
	}
}

@(private = "file")
_gi_preset_label :: proc(p: engine.GI_Probe_Quality_Preset) -> cstring {
	switch p {
	case .Low:    return "Low (2 faces/f, 14 probes, 24m)"
	case .Medium: return "Medium (3 faces/f, 24 probes, 20m)"
	case .High:   return "High (6 faces/f, 32 probes, 16m)"
	case .Custom: return "Custom"
	}
	return "Medium"
}

@(private = "file")
_void_mode_label :: proc(m: engine.Void_Environment_Mode) -> cstring {
	switch m {
	case .Void_Black:     return "Void Black (Absence of Light)"
	case .Auto_From_Sun:  return "Auto From Sun"
	case .Procedural_Sky: return "Procedural Sky Gradient"
	case .Solid_Color:    return "Solid Custom Color"
	case .Skybox_HDRI:    return "Skybox HDRI (Future Hook)"
	}
	return "Void Black"
}

@(private = "file")
_gi_solver_label :: proc(m: engine.GI_Solver_Mode) -> cstring {
	switch m {
	case .Off:                return "Off"
	case .Screen_Probe_Lumen: return "Screen-Probe Lumen (UE5 Hybrid)"
	case .Cascaded_SDFGI:     return "Cascaded SDFGI (Godot 3D Clipmap)"
	case .Radiance_Cascades:  return "Radiance Cascades (Zero-Smear)"
	}
	return "Screen-Probe Lumen (UE5 Hybrid)"
}

@(private = "file")
_tonemap_mode_label :: proc(m: engine.Tonemap_Mode) -> cstring {
	switch m {
	case .Crisp_Vulkan:  return "Crisp Vulkan (UT Punchy)"
	case .ACES_Filmic:   return "ACES Filmic"
	case .Neutral_Clamp: return "Neutral Clamp"
	}
	return "Crisp Vulkan (UT Punchy)"
}

@(private = "file")
_gi_labeled_slider :: proc(label, id: cstring, val: ^f32, lo, hi: f32, fmt_str: cstring, tip: cstring = "") {
	widgets.slider_float(id, val, lo, hi, fmt_str, 175)
	im.SameLine()
	im.TextUnformatted(label)
	if tip != "" {
		widgets.tooltip(tip)
	}
}

@(private = "file")
_draw_probe_debug_controls :: proc() {
	total, manual, eqs_cnt, grid_cnt, dirty_cnt, valid_cnt := engine.reflection_probes_stats()
	resident_cnt, cached_cnt, _ := engine.reflection_probes_cache_stats()
	obbs, hulls := engine.world_sdf_stats()
	im.TextUnformatted(fmt.ctprintf("GI: %s  |  3D SDF: %d OBBs, %d CSG Hulls", _gi_solver_label(engine.graphics_settings.gi_solver_mode), obbs, hulls))
	im.TextUnformatted("Cache: 4096 SDFGI Probes (2 Cascades)  |  Directional Surface Radiance")
	im.TextUnformatted(fmt.ctprintf("Spec: %d/32 (M:%d E:%d G:%d)  |  Pool: %d/64 (%d cached)  |  Valid: %d  Dirty: %d", total, manual, eqs_cnt, grid_cnt, resident_cnt, cached_cnt, valid_cnt, dirty_cnt))
	im.Separator()

	im.SetNextItemWidth(260)
	if im.BeginCombo("GI Solver##gi_solver", _gi_solver_label(engine.graphics_settings.gi_solver_mode)) {
		for gm in engine.GI_Solver_Mode {
			if im.Selectable(_gi_solver_label(gm), engine.graphics_settings.gi_solver_mode == gm) {
				engine.graphics_settings.gi_solver_mode = gm
			}
		}
		im.EndCombo()
	}
	widgets.tooltip("Compare Screen-Probe Lumen (UE5 hybrid), Cascaded SDFGI (360° 3D probe clipmaps), and Radiance Cascades (deterministic zero-smear).")
	if engine.gi_any_sdf_gi_is_active() {
		if engine.graphics_settings.lumen_intensity <= 0.001 {
			im.TextColored(im.Vec4{1.0, 0.78, 0.25, 1.0}, "Note: GI Brightness is 0.00x (indirect GI bounce is off)")
		}
		_gi_labeled_slider("GI Brightness", "##lumen_int", &engine.graphics_settings.lumen_intensity, 0.0, 3.0, "%.2fx",
			"Indirect bounce and emissive bleed intensity")
		_gi_labeled_slider("GI Trace Distance", "##lumen_tr", &engine.graphics_settings.lumen_max_trace_m, 4.0, 48.0, "%.1fm",
			"Maximum 3D World SDF trace distance (meters) for indirect GI")
		if engine.graphics_settings.gi_solver_mode == .Screen_Probe_Lumen {
			_gi_labeled_slider("Temporal Stability", "##lumen_tmp", &engine.graphics_settings.lumen_temporal_blend, 0.0, 0.95, "%.2f",
				"Temporal accumulation stability vs fast-motion responsiveness")
		}
	}

	im.Checkbox("HDR Bloom (SceneView)", &engine.graphics_settings.bloom_enabled)
	widgets.tooltip("Soft dual-filter HDR bloom halo on bright emissives and highlights in SceneView")
	if engine.graphics_settings.bloom_enabled {
		_gi_labeled_slider("Bloom Intensity", "##sv_bloom_int", &engine.graphics_settings.bloom_intensity, 0.0, 2.0, "%.2fx",
			"HDR bloom intensity in SceneView")
		_gi_labeled_slider("Bloom Threshold", "##sv_bloom_thr", &engine.graphics_settings.bloom_threshold, 0.0, 4.0, "%.2f",
			"Minimum linear HDR brightness to bloom")
	}

	im.SetNextItemWidth(245)
	if im.BeginCombo("Tonemap Mode##tm_mode", _tonemap_mode_label(engine.graphics_settings.tonemap_mode)) {
		for tm in engine.Tonemap_Mode {
			if im.Selectable(_tonemap_mode_label(tm), engine.graphics_settings.tonemap_mode == tm) {
				engine.graphics_settings.tonemap_mode = tm
			}
		}
		im.EndCombo()
	}
	widgets.tooltip("Crisp Vulkan preserves rich UT3/UT2004 colors and deep blacks; ACES Filmic softens bright highlights.")
	_gi_labeled_slider("Crisp Sharpness (RCAS)", "##rcas_sharp", &engine.graphics_settings.sharpen_strength, 0.0, 1.0, "%.2f",
		"AMD RCAS contrast-adaptive sharpening applied cleanly to 3D views")

	im.Checkbox("Enable Dynamic Cubemap Probes", &engine.gi_probe_settings.enabled)
	widgets.tooltip("Toggle real-time time-sliced reflection probes for glossy/metallic specular reflections")
	im.Checkbox("GTAO Contact Darkening", &engine.graphics_settings.gtao_enabled)
	widgets.tooltip("Half-res luminance-aware Horizon GTAO crevice and corner occlusion")
	im.Checkbox("Shadowed Probe Captures", &engine.graphics_settings.shadowed_probe_captures)

	im.SetNextItemWidth(245)
	if im.BeginCombo("Quality Preset##gi_preset", _gi_preset_label(engine.gi_probe_settings.quality_preset)) {
		for pr in engine.GI_Probe_Quality_Preset {
			if im.Selectable(_gi_preset_label(pr), engine.gi_probe_settings.quality_preset == pr) {
				engine.gi_probe_settings.quality_preset = pr
			}
		}
		im.EndCombo()
	}

	im.SetNextItemWidth(245)
	if im.BeginCombo("Void Mode##gi_void", _void_mode_label(engine.gi_probe_settings.void_mode)) {
		for vm in engine.Void_Environment_Mode {
			if im.Selectable(_void_mode_label(vm), engine.gi_probe_settings.void_mode == vm) {
				engine.gi_probe_settings.void_mode = vm
			}
		}
		im.EndCombo()
	}

	im.Checkbox("Predictive Look-Ahead Invoker", &engine.gi_probe_settings.predictive_lookahead)
	im.Checkbox("Auto EQS Open-Space Probes (Tier 2)", &engine.gi_probe_settings.auto_eqs_probes)
	im.Checkbox("Fixed Grid Fallback (Tier 3)", &engine.gi_probe_settings.fixed_grid_fallback)

	_gi_labeled_slider("Specular Reflections", "##gi_spec", &engine.gi_probe_settings.spec_intensity, 0.0, 3.0, "%.2fx",
		"Specular reflection intensity from cubemap probes")

	im.Separator()
	if im.Checkbox("Show Probe Gizmos", &probe_debug.show_probes) && probe_debug.show_probes {
		scene_gizmos = true
	}
	widgets.tooltip("Visualize active probes (Gold=Manual, Cyan=EQS Auto, Slate=Fixed Grid, Amber=Capturing)")

	if probe_debug.show_probes {
		im.Indent(14)
		im.Checkbox("Show Parallax Boxes", &probe_debug.show_parallax_boxes)
		im.Checkbox("Show Influence Radii", &probe_debug.show_influence_radii)
		im.Checkbox("Show Slot Labels", &probe_debug.show_labels)
		im.Checkbox("Show Cached LRU Probes", &probe_debug.show_cached_probes)
		im.Checkbox("Mirror in Game View", &probe_debug.show_in_game_view)
		im.Unindent(14)
	}

	im.Separator()
	if im.Button("Rebake All Probes") {
		engine.reflection_probes_mark_all_dirty()
	}
	im.SameLine()
	if im.Button("Refresh Auto EQS") {
		engine.reflection_probes_refresh_auto()
	}
	im.SameLine()
	if im.Button("Clear Cache") {
		engine.reflection_probes_reset()
	}
	im.SameLine()
	if im.Button("Reset GI Defaults") {
		engine.graphics_settings.gi_solver_mode       = .Cascaded_SDFGI
		engine.graphics_settings.lumen_intensity      = 1.0
		engine.graphics_settings.lumen_max_trace_m    = 20.0
		engine.graphics_settings.lumen_temporal_blend = 0.78
		engine.graphics_settings.bloom_enabled        = true
		engine.graphics_settings.bloom_intensity      = 0.35
		engine.graphics_settings.bloom_threshold      = 0.90
		engine.graphics_settings.bloom_scatter        = 0.72
		engine.graphics_settings.tonemap_mode         = .Crisp_Vulkan
		engine.graphics_settings.sharpen_strength     = 0.35
	}
}

@(scene_overlay={id="Grid", order=230})
draw_probe_debug_overlay_button :: proc(vertical: bool) {
	if !vertical do im.SameLine()
	toggled, arrow := overlay_split_button("probe_debug", icons.ICON_MD_BLUR_ON, "Toggle Reflection Probe & GI Debug Visualization", probe_debug.show_probes)
	if toggled {
		probe_debug.show_probes = !probe_debug.show_probes
		if probe_debug.show_probes {
			scene_gizmos = true
		}
	}
	if arrow do im.OpenPopup("##probe_debug_settings")
	im.SetNextWindowPos({im.GetItemRectMin().x - OVERLAY_BUTTON_SIZE - OVERLAY_SPLIT_GAP, im.GetItemRectMax().y + 2}, .Appearing)
	if im.BeginPopup("##probe_debug_settings") {
		_draw_probe_debug_controls()
		im.EndPopup()
	}
}

@(menu_item={path="GameObject/Light/Reflection Probe", order=40})
create_reflection_probe_menu :: proc() {
	scene := engine.sm_scene_get_active()
	if scene == nil do return
	parent := _hierarchy_active_or_root()
	if parent == {} do parent = engine.Transform_Handle(scene.root.handle)

	g := undo.group_begin("Create Reflection Probe")
	defer undo.group_end(&g)

	tH := undo.record_create_child("Reflection Probe", parent)
	if tH == {} do return

	engine.transform_set_world_position(tH, {0, 2.0, 0})
	owned, ptr := engine.transform_add_comp(tH, .ReflectionProbe)
	if ptr != nil {
		w := engine.ctx_world()
		if t := engine.pool_get(&w.transforms, engine.Handle(tH)); t != nil && len(t.components) > 0 {
			undo.record_add_component(tH, owned.handle, len(t.components) - 1)
		}
	}
	undo.group_commit(&g)
	sel_scene_only(tH)
	engine.inspector_request_select(tH)
	engine.reflection_probes_mark_all_dirty()
}

@(menu_item={path="GameObject/3D Object/SDF Testing Ball (Slime Lens)", order=45})
create_sdf_test_ball_menu :: proc() {
	scene := engine.sm_scene_get_active()
	if scene == nil do return
	parent := _hierarchy_active_or_root()
	if parent == {} do parent = engine.Transform_Handle(scene.root.handle)

	g := undo.group_begin("Create SDF Testing Ball")
	defer undo.group_end(&g)

	tH := undo.record_create_child("SDF Testing Ball", parent)
	if tH == {} do return

	engine.transform_set_world_position(tH, {0, 2.0, 0})
	owned, ptr := engine.transform_add_comp(tH, .SDFTestBall)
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

@(phase={key=engine.Phase.EditorInit, order=3, mode=Editor})
probe_debug_menu_install :: proc() {
	view_menu_add_dynamic("Scene", "Reflection Probes & GI", _draw_probe_debug_controls, order = 3)
	@(static) sdf_ball_pick_registered := false
	if !sdf_ball_pick_registered {
		sdf_ball_pick_registered = true
		handles.pick_register(handles.Pick_Provider{
			click  = _sdf_test_ball_pick_click,
			band   = _sdf_test_ball_pick_band,
			bounds = _sdf_test_ball_selection_bounds,
		})
	}
}

@(private = "file")
_sdf_test_ball_world_sphere :: proc(comp: ^engine.SDFTestBall) -> (center: [3]f32, radius: f32) {
	tw := engine.transform_world(engine.Transform_Handle(comp.owner))
	s := max(abs(tw.scale.x), max(abs(tw.scale.y), abs(tw.scale.z)))
	if s < 1e-4 do s = 1.0
	return tw.position, clamp(comp.radius, f32(0.15), f32(5.0)) * s
}

@(private = "file")
_sdf_test_ball_pick_click :: proc(view: engine.Render_View, ray: engine.Ray) -> (tH: engine.Transform_Handle, t: f32, ok: bool) {
	_ = view
	w := engine.ctx_world()
	if w == nil do return {}, 0, false
	sb_pool := engine.s_d_f_test_balls(w)
	if sb_pool == nil do return {}, 0, false

	dir_len := linalg.length(ray.direction)
	if dir_len < 1e-6 do return {}, 0, false
	inv_len := 1.0 / dir_len
	dir := ray.direction * inv_len

	best_t := max(f32)
	best_owner: engine.Transform_Handle
	found := false

	it := engine.pool_iterator(sb_pool)
	for comp, _ in engine.pool_next(&it) {
		if !comp.enabled do continue
		owner_h := engine.Transform_Handle(comp.owner)
		if owner_h == {} || !engine.pool_valid(&w.transforms, engine.Handle(owner_h)) do continue
		if !engine.transform_active_in_hierarchy(owner_h) do continue
		if engine.node_is_locked_in_hierarchy(owner_h) do continue

		center, radius := _sdf_test_ball_world_sphere(comp)
		v := center - ray.origin
		proj := linalg.dot(v, dir)
		d2 := linalg.length2(v) - proj * proj
		r2 := radius * radius
		if d2 > r2 do continue

		th := math.sqrt(max(f32(0), r2 - d2))
		hit_dist := proj - th
		if hit_dist <= 0.001 do hit_dist = proj + th
		if hit_dist <= 0.001 do continue

		cand_t := hit_dist * inv_len
		if cand_t < best_t {
			best_t = cand_t
			best_owner = owner_h
			found = true
		}
	}

	if !found do return {}, 0, false
	return best_owner, best_t, true
}

@(private = "file")
_sdf_test_ball_pick_band :: proc(view: engine.Render_View, rmin, rmax: [2]f32, out: ^[dynamic]engine.Transform_Handle) {
	w := engine.ctx_world()
	if w == nil do return
	sb_pool := engine.s_d_f_test_balls(w)
	if sb_pool == nil do return

	it := engine.pool_iterator(sb_pool)
	for comp, _ in engine.pool_next(&it) {
		if !comp.enabled do continue
		owner_h := engine.Transform_Handle(comp.owner)
		if owner_h == {} || !engine.pool_valid(&w.transforms, engine.Handle(owner_h)) do continue
		if !engine.transform_active_in_hierarchy(owner_h) do continue
		if engine.node_is_locked_in_hierarchy(owner_h) do continue

		center, radius := _sdf_test_ball_world_sphere(comp)
		rvec := [3]f32{radius, radius, radius}
		corners := _aabb_corners(center - rvec, center + rvec)
		if _rect_hits_points(view, rmin, rmax, corners[:]) {
			append(out, owner_h)
		}
	}
}

@(private = "file")
_sdf_test_ball_selection_bounds :: proc(tH: engine.Transform_Handle) -> (center: [3]f32, radius: f32, ok: bool) {
	w := engine.ctx_world()
	if w == nil || tH == {} do return {}, 0, false
	_, comp := engine.transform_get_comp(tH, engine.SDFTestBall)
	if comp == nil || !comp.enabled do return {}, 0, false
	c, r := _sdf_test_ball_world_sphere(comp)
	return c, max(r, f32(0.25)), true
}
