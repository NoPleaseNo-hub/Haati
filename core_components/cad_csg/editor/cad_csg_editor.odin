package cad_csg_editor

// Core CAD & CSG editor state, sketch undo/redo, WorkPlane math, OSNAP, numeric entry & brush/push-pull committers.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strconv"
import "core:strings"
import im "haati:external/odin-imgui"
import engine "haati:engine"
import input "haati:engine/input"
import "haati:editor/handles"
import "haati:editor/undo"
import cad_csg "haati:packages/cad_csg"
import hooks "haati:editor/plugin_hooks"

CAD_Sub_Tool :: enum u8 {
	Spline_Poly_Sketch = 0, // 2D Polyline / Spline Sketcher -> Editable 2D Spline -> 3D Extrude
	Box_Primitive      = 1, // 2-Stage Box / Wedge / Hex / Cylinder Pull-Push Builder
	Face_Push_Pull     = 2, // Direct Face Extrude / Push-Pull Resizer (by hand or typed offset)
	Mesh_Stamp         = 3, // Interactive Mesh Stamp Carver / Impact & Bend Tool (`u8` quality 1..255)
	Clip_Brush_Plane   = 4, // SabreCSG / RealtimeCSG 2-Point CSG Clip Plane Slicer
	Soft_Deform_Brush  = 5, // Soft Deformer Body Brush (Mesh Coord Offset Dent/Bulge/Ripple/Twist while SDF CSG Collision stays untouched!)
}

CAD_Stamp_Mode :: enum u8 {
	Normal_Stamp   = 0, // Pure geometric carve/slice (`destruct_mesh_stamp`, ignores yield, zero FX)
	Impact_Physics = 1, // Physics impact response (`destruct_mesh_stamp_impact`, honors yield/dent/bend)
	Impact_Bend    = 2, // Metallic/ductile impact bend & dent (`destruct_mesh_stamp_impact(..., force_bend=true)`)
}

Draft_Stage :: enum u8 {
	Idle               = 0,
	Drawing_Footprint  = 1, // Dragging 2D box footprint or clicking 2D polyline/spline points
	Editing_Profile_2D = 2, // Unreal-style editable 2D spline stage (Sharp/Curved/Bezier handles, insert/delete pts)
	Extruding_Height   = 3, // Pulling 3D height H perpendicular to WorkPlane
}

// Blender-style Extrude / Intrude Axis Selection (`Normal`, `World X`, `World Y`, `World Z`, `Free Cursor`)
Extrude_Axis_Mode :: enum u8 {
	Face_Normal = 0, // Extrude/Intrude along the selected face's outward normal (Default)
	World_X     = 1, // Lock extrusion to World X axis (1, 0, 0)
	World_Y     = 2, // Lock extrusion to World Y axis (0, 1, 0)
	World_Z     = 3, // Lock extrusion to World Z axis (0, 0, 1)
	Free_Cursor = 4, // Free 3D extrusion parallel to view plane
}

// CSG Extrude Mode: True Blender-style Extrude/Intrude new segment/pocket vs Move existing face plane
Extrude_CSG_Behavior :: enum u8 {
	Extrude_Intrude_Segment = 0, // Outward = Extrude new boss/segment; Inward = Intrude boolean recess/pocket!
	Move_Face_Plane         = 1, // Push/Pull existing brush face plane
}

CAD_WorkPlane :: struct {
	origin:    [3]f32,
	normal:    [3]f32,
	u_axis:    [3]f32,
	v_axis:    [3]f32,
	is_custom: bool,
}

OSNAP_Kind :: enum u8 {
	None        = 0,
	Vertex      = 1,
	Midpoint    = 2,
	Face_Center = 3,
}

CAD_Polar_Snap_Params :: struct {
	raw_uv:           [2]f32,
	anchor_uv:        [2]f32,
	has_anchor:       bool,
	has_prev_dir:     bool,
	prev_dir_uv:      [2]f32,
	snap_step:        f32,
	polar_enabled:    bool,
	polar_step_deg:   f32,
	is_box_footprint: bool,
	shift_held:       bool,
	alt_held:         bool,
}

CAD_Polar_Snap_Result :: struct {
	uv:            [2]f32,
	polar_snapped: bool,
	snapped_deg:   f32,
	radial_len:    f32,
	is_perp_prev:  bool,
	is_para_prev:  bool,
}

@(private = "package")
_ed: struct {
	initialized:        bool,
	tool_active:        bool, // True when a CAD tool (Spline, Box, Extrude Face, Blast) is active instead of Picker/Move/Rotate/Scale
	prev_viewport_mode: hooks.Scene_Viewport_Mode,
	sub_tool:           CAD_Sub_Tool,
	brush_op:           cad_csg.Brush_Op,
	primitive:          cad_csg.Brush_Primitive,
	snap_step:          f32,
	axis_snap_enabled:  bool, // Polar angle snapping enabled relative to placed anchor point
	polar_step_deg:     f32,  // Configurable polar angle step: 15, 30, 45, or 90 degrees
	polar_origin_first_pt: bool, // False = Last Vertex (P_{n-1}), True = First Point (P0)
	osnap_enabled:      bool, // Magnetic Object Snap (Vertex, Edge Midpoint, Face Center)
	plane_locked:       bool, // Manual WorkPlane lock (`F`); when false & Idle, auto-aligns to hovered surface
	spline_wall_strip:  bool, // Thickens an open polyline (>= 2 pts) into a closed corridor wall polygon
	spline_wall_thickness: f32,
	show_brush_face_grips: bool, // Direct 6-face push/pull parametric resize grips on selected CSG brush
	grid_half_ext:      f32,
	brush_color:        [4]f32,
	brush_destructible: bool,
	brush_anchored:     bool,
	blast_radius:       f32,
	blast_impulse:      f32,
	stamp_mode:         CAD_Stamp_Mode,
	stamp_shape:        cad_csg.CSG_Stamp_Shape,
	stamp_size:         [3]f32,
	stamp_yaw_deg:      f32,
	stamp_quality:      u8,

	// Zero-heap selection wireframe cache so `csg_extract_clean_polygons_from_hulls` runs ONCE on selection/edit, not every frame!
	sel_wire_vol:       rawptr,
	sel_wire_hash:      u64,
	sel_wire_count:     int,
	sel_wire_overflow:  bool,
	sel_wire_segs:      [2048][2][3]f32,

	// Active 2D Sketch WorkPlane in 3D World Space (always aligned to World X/Y/Z axes)
	plane:              CAD_WorkPlane,

	// Hover & raycast state
	hover_valid:        bool,
	hover_snapped:      [3]f32,
	hover_raw_pos:      [3]f32,
	hover_raw_normal:   [3]f32,
	hover_uv:           [2]f32,
	hover_vol_owner:    engine.Transform_Handle,
	hover_brush_idx:    int,

	// Active Polar Protractor & OSNAP visual guide state
	snap_guide_active:  bool,
	snap_guide_from:    [3]f32,
	snap_guide_dir:     [3]f32,
	snap_guide_col:     [4]f32,
	snap_guide_label:   string,
	polar_arc_active:   bool,
	polar_snapped_deg:  f32,
	polar_radial_len:   f32,
	osnap_active:       bool,
	osnap_kind:         OSNAP_Kind,
	osnap_world_pt:     [3]f32,

	// 2D Polyline / Bezier & Catmull-Rom Spline Sketch state (`Spline_Poly_Sketch`)
	sketch_points:      [dynamic]cad_csg.CSG_Profile_Point,
	sketch_next_smooth: bool, // false = Sharp CAD Corner, true = Smooth Curve / Bezier Control Point
	sketch_tension:     f32,
	sketch_drag_pt_idx: int,  // >= 0 when dragging an existing control vertex or Bezier handle
	sketch_selected_pt: int,  // Selected vertex index in Editing_Profile_2D (-1 = none)
	sketch_drag_handle: i8,   // 0 = vertex, 1 = tangent_in_uv, 2 = tangent_out_uv
	sketch_undo_stack:  [dynamic][dynamic]cad_csg.CSG_Profile_Point,
	sketch_redo_stack:  [dynamic][dynamic]cad_csg.CSG_Profile_Point,

	// 2-Stage Box / Primitive & Extrude state (3D Ray-Axis projected)
	draft_stage:         Draft_Stage,
	footprint_dragged:   bool,
	start_uv:            [2]f32,
	curr_uv:             [2]f32,
	extrude_height:      f32,
	extrude_axis_origin: [3]f32,
	extrude_start_s:     f32,

	// Blender-Style Face Extrude / Intrude + Axis Selection state (works on BOTH Polygon Meshes & CSG Volumes!)
	extrude_axis_mode:      Extrude_Axis_Mode,
	extrude_csg_behavior:   Extrude_CSG_Behavior,
	extrude_inset_margin:   f32,  // Inset margin (0.0 .. 0.80) when extruding/intruding a face
	push_active:            bool,
	push_is_poly_mesh:      bool, // True when extruding/intruding a polygon face on an Editable_Poly_Mesh / MeshFilter
	push_poly_face_idx:     int,
	push_poly_ring_verts:   [dynamic]u32,
	push_poly_base_pos:     [dynamic][3]f32,
	push_vol_owner:         engine.Transform_Handle,
	push_brush_idx:         int,
	push_spawned_brush_idx: int,  // >= 0 when extruding/intruding a new CSG segment/pocket brush
	push_face_axis:         int,  // 0=X, 1=Y, 2=Z, 3=Profile_2D top/bottom cap, 4=Profile_2D side wall
	push_face_sign:         f32,  // +1 or -1
	push_world_origin:      [3]f32,
	push_world_normal:      [3]f32,
	push_drag_axis_world:   [3]f32,
	push_local_normal:      [3]f32,
	push_wall_dir_2d:       [2]f32,
	push_start_s:           f32,
	push_current_delta:     f32,
	push_orig_center:       [3]f32,
	push_orig_size:         [3]f32,
	push_orig_height:       f32,
	push_orig_profile:      [dynamic]cad_csg.CSG_Profile_Point,
	push_face_profile:      [dynamic]cad_csg.CSG_Profile_Point, // Exact 2D polygon of the clicked CSG face
	push_face_u:            [3]f32,
	push_face_v:            [3]f32,
	push_face_center_local: [3]f32,
	push_face_color:        [4]u8,
	push_hull_idx:          int,
	push_plane_idx:         int,
	push_orig_plane_dist:   f32,

	// Selected brush index in active CSGVolume + per-brush 3D gizmo state
	selected_brush_idx:            int,
	selected_blast_idx:            int,
	show_cut_and_blast_wireframes: bool,
	show_chunk_grid:               bool, // Visualizes 8m^3 Voxel-like CSG_Chunk grid cells & telemetry in Scene3D
	show_sdf_colliders:            bool, // Visualizes live runtime SDF collider geometry (.CSG_Convex, .Box, .Compound, .Faker_Mesh, .Voxel_Grid)
	show_all_sdf_colliders:        bool, // Shows live SDF colliders on all active CSGVolumes instead of only selected
	gizmo_edits_brush:      bool, // True = W/E/R gizmo moves/rotates/scales the selected CSG_Brush; False = moves whole CSGVolume
	brush_gizmo_dragging:   bool,
	brush_gizmo_start_pos:  [3]f32,
	brush_gizmo_start_cent: [3]f32,
	brush_gizmo_start_size: [3]f32,
	brush_gizmo_start_yaw:  f32,
	brush_gizmo_rot:        quaternion128,
	brush_gizmo_rot_start:  quaternion128,
	brush_gizmo_scale:      [3]f32,

	// SabreCSG / RealtimeCSG 2-Point Clip Plane Slicer state (`Clip_Brush_Plane`)
	clip_mode:          cad_csg.CSG_Clip_Mode,
	clip_split_gap:     f32,
	clip_has_pt_a:      bool,
	clip_pt_a:          [3]f32,
	clip_pt_b:          [3]f32,
	clip_surface_norm:  [3]f32,
	clip_vol_owner:     engine.Transform_Handle,

	// Default material preset for newly created CSG volumes/brushes
	prefab_material:       cad_csg.CSG_Material_Preset,

	// Soft Deformer Brush & Renderer Math Debug state (`Soft_Deform_Brush`)
	deform_mode:           cad_csg.CSG_Soft_Deform_Mode,
	deform_radius:         f32,
	deform_amplitude:      f32,
	show_deform_vectors:   bool,

	faker_edit_inner_instance_gizmo: bool,
	faker_gizmo_dragging:            bool,
	faker_gizmo_start_pos:           [3]f32,
	faker_gizmo_start_off:           [3]f32,
	faker_gizmo_start_rot_deg:       [3]f32,
	faker_gizmo_rot_q:               quaternion128,
	faker_gizmo_rot_start_q:         quaternion128,
	faker_gizmo_scale:               [3]f32,
	faker_gizmo_start_scale:         [3]f32,
	faker_gizmo_undo_sess:           undo.Edit_Session,
	mesh_wrap_mode:                  cad_csg.CSG_Mesh_Wrap_Mode,
	line_trace_grid_res:             i32,
	mesh_wrap_multipass:             bool,
	mesh_wrap_passes:                i32,
	mesh_wrap_tightness:             f32,
	wrap_prim_override:              i32, // -1 = Auto Best-Fit, 0 = Sphere, 1 = Box, 2 = Capsule, 3 = Cylinder
	wrap_max_prims:                  i32, // 1..64 sub-primitives for Jolt-style Multi-Primitive SDF Compound
	wrap_sphere_bias:                f32, // 0.0 = Boxes/Capsules .. 1.0 = Pure Sphere-Tree
	wrap_geodesic_planes:            i32, // 14..128 Fibonacci geodesic planes for Single/Multi Hull modes
	wrap_margin:                     f32, // -0.04m .. +0.08m surface fit offset
	wrap_keep_visual_mesh:           bool,
	wrap_live_update:                bool,
	tool_cut_material_guid:          engine.Asset_GUID, // Optional weapon/tool cut material override (e.g. Magic Sword slash; empty = Blunt Impact / Mesh Fallback)
	tool_cut_tex_guid:               engine.Asset_GUID, // Texture GUID bound to the Cut / Crater Fill Material
	tool_cut_albedo:                 [4]f32,            // Albedo color tint for the Cut / Crater Fill Material
	tool_cut_albedo_enabled:         bool,              // True when custom Cut / Crater Fill Albedo color override is active

	// Godot-Style Procedural Texture & Material Studio state
	proc_tex_pattern:      cad_csg.CSG_Procedural_Tex_Pattern,
	proc_tex_size:         i32,
	proc_tex_scale:        f32,
	proc_tex_contrast:     f32,
	proc_tex_color_a:      [4]f32,
	proc_tex_color_b:      [4]f32,
	proc_tex_preview_guid: engine.Asset_GUID,
	proc_tex_dirty:        bool,
	proc_tex_export_status:string,
	deform_tex_preview_guid:engine.Asset_GUID,

	// Live keyboard numeric override buffer + `Tab` Length / Angle CAD HUD state
	num_buf:                [32]u8,
	num_len:                int,
	hud_angle_field_active: bool,
	hud_locked_len_valid:   bool,
	hud_locked_len:         f32,

	// Direct 6-Face Live Parametric Resize Grips state
	face_grip_dragging:   bool,
	face_grip_axis:       int,
	face_grip_sign:       f32,
	face_grip_accum:      f32,
	face_grip_start_cent: [3]f32,
	face_grip_start_size: [3]f32,
	face_grip_start_h:    f32,
}

// Helper for 3D Ruler (`view_scene.odin`) to query the exact world AABB of a `CSGVolume` object.
get_object_world_aabb_for_ruler :: proc(tH: engine.Transform_Handle) -> (lo, hi: [3]f32, ok: bool) {
	w := engine.ctx_world()
	if w == nil || tH == {} || !engine.pool_valid(&w.transforms, engine.Handle(tH)) do return {}, {}, false
	_, vol := engine.transform_get_comp(tH, cad_csg.CSGVolume)
	if vol != nil {
		if vlo, vhi, vok := cad_csg.csg_volume_local_aabb(vol); vok {
			tw := engine.transform_world(tH)
			m := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
			wlo := [3]f32{ 1e30,  1e30,  1e30}
			whi := [3]f32{-1e30, -1e30, -1e30}
			for cx in 0 ..< 2 {
				for cy in 0 ..< 2 {
					for cz in 0 ..< 2 {
						c := [3]f32{
							vlo.x if cx == 0 else vhi.x,
							vlo.y if cy == 0 else vhi.y,
							vlo.z if cz == 0 else vhi.z,
						}
						wp := (m * [4]f32{c.x, c.y, c.z, 1.0}).xyz
						wlo = linalg.min(wlo, wp)
						whi = linalg.max(whi, wp)
					}
				}
			}
			return wlo, whi, true
		}
	}
	return {}, {}, false
}

@(private = "package")
_ensure_init :: proc() {
	if _ed.initialized do return
	_ed.initialized            = true
	_ed.tool_active            = false
	_ed.prev_viewport_mode     = hooks.rig_get_viewport_mode()
	_ed.sub_tool               = .Spline_Poly_Sketch
	_ed.brush_op               = .Add
	_ed.primitive              = .Box
	_ed.snap_step              = 0.25
	_ed.axis_snap_enabled      = true
	_ed.polar_step_deg         = 15.0
	_ed.polar_origin_first_pt  = false
	_ed.osnap_enabled          = true
	_ed.plane_locked           = false
	_ed.spline_wall_strip      = false
	_ed.spline_wall_thickness  = 0.35
	_ed.show_brush_face_grips  = true
	_ed.grid_half_ext          = 10.0
	_ed.brush_color            = {0.78, 0.81, 0.86, 1.0}
	_ed.brush_destructible     = true
	_ed.brush_anchored         = false
	_ed.blast_radius           = 0.75
	_ed.blast_impulse          = 26.0
	_ed.stamp_mode             = .Impact_Physics
	_ed.stamp_shape            = .Sphere
	_ed.stamp_size             = {1.50, 1.50, 1.50}
	_ed.stamp_yaw_deg          = 0.0
	_ed.stamp_quality          = 160
	_ed.extrude_height         = 2.0
	_ed.extrude_axis_mode      = .Face_Normal
	_ed.extrude_csg_behavior   = .Extrude_Intrude_Segment
	_ed.extrude_inset_margin   = 0.20
	_ed.selected_brush_idx            = -1
	_ed.selected_blast_idx            = -1
	_ed.show_cut_and_blast_wireframes = true
	_ed.show_chunk_grid               = false
	_ed.show_sdf_colliders            = false
	_ed.show_all_sdf_colliders        = false
	_ed.gizmo_edits_brush      = false
	_ed.push_brush_idx         = -1
	_ed.push_spawned_brush_idx = -1
	_ed.push_poly_face_idx     = -1
	_ed.sketch_drag_pt_idx     = -1
	_ed.sketch_selected_pt     = -1
	_ed.sketch_drag_handle     = 0
	_ed.sketch_tension         = 0.25
	_ed.clip_mode              = .Split_Both
	_ed.clip_split_gap         = 0.0
	_ed.prefab_material        = .Concrete
	_ed.deform_mode            = .Dent_Inward
	_ed.deform_radius          = 1.85
	_ed.deform_amplitude       = 0.55
	_ed.show_deform_vectors    = false
	_ed.mesh_wrap_mode         = .Exact_Face_Decompose
	_ed.line_trace_grid_res    = 7
	_ed.mesh_wrap_multipass    = true
	_ed.mesh_wrap_passes       = 2
	_ed.mesh_wrap_tightness    = 0.75
	_ed.wrap_prim_override     = -1
	_ed.wrap_max_prims         = 12
	_ed.wrap_sphere_bias       = 0.72
	_ed.wrap_geodesic_planes   = 48
	_ed.wrap_margin            = 0.002
	_ed.wrap_keep_visual_mesh  = true
	_ed.wrap_live_update       = true
	_ed.tool_cut_albedo        = {1.0, 1.0, 1.0, 1.0}
	_ed.proc_tex_pattern       = .Glass_Frosted_Streaks
	_ed.proc_tex_size          = 128
	_ed.proc_tex_scale         = 4.0
	_ed.proc_tex_contrast      = 1.0
	_ed.proc_tex_color_a       = {0.58, 0.88, 0.98, 0.34}
	_ed.proc_tex_color_b       = {0.92, 0.98, 1.00, 0.86}
	_ed.proc_tex_dirty         = true
	_reset_workplane_to_ground()
	handles.pick_register({
		click = _pick_csg_volume_click,
		band  = _pick_csg_volume_band,
	})
}

// True when standard W/E/R transform mode is active on a multi-brush CSGVolume (or Faker CSG inner mesh instance)
// and the user is transforming an individual brush or the inner GPU Mesh Instance.
is_editing_csg_brush :: proc() -> bool {
	_sync_viewport_mode()
	if _ed.tool_active do return false
	w := engine.ctx_world()
	if w == nil do return false
	sel := engine.inspector_active_selection()
	if sel == {} || !engine.pool_valid(&w.transforms, engine.Handle(sel)) do return false
	_, vol := engine.transform_get_comp(sel, cad_csg.CSGVolume)
	if vol == nil || !vol.enabled do return false
	if (vol.kind == .Faker_Mesh) && _ed.faker_edit_inner_instance_gizmo do return true
	if !_ed.gizmo_edits_brush || len(vol.brushes) <= 1 do return false
	return _ed.selected_brush_idx >= 0 && _ed.selected_brush_idx < len(vol.brushes)
}

@(private = "package")
_resolve_csg_handle :: proc(h: engine.Transform_Handle) -> ^cad_csg.CSGVolume {
	w := engine.ctx_world()
	if w == nil || h == {} || !engine.pool_valid(&w.transforms, engine.Handle(h)) do return nil
	_, v := engine.transform_get_comp(h, cad_csg.CSGVolume)
	if v == nil || !v.enabled do return nil
	return v
}

@(private = "package")
_cancel_csg_face_push_pull :: proc() {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	vol := _resolve_csg_handle(_ed.push_vol_owner)
	if vol != nil {
		if _ed.push_spawned_brush_idx >= 0 && _ed.push_spawned_brush_idx < len(vol.brushes) {
			sb := vol.brushes[_ed.push_spawned_brush_idx]
			if sb.name != "" do delete(sb.name)
			if sb.profile_points != nil do delete(sb.profile_points)
			ordered_remove(&vol.brushes, _ed.push_spawned_brush_idx)
		}
		if (_ed.push_brush_idx < 0 || _ed.push_brush_idx >= len(vol.brushes)) &&
			_ed.push_hull_idx >= 0 && _ed.push_hull_idx < len(vol.runtime_hulls) {
			rh := &vol.runtime_hulls[_ed.push_hull_idx]
			if _ed.push_plane_idx >= 0 && _ed.push_plane_idx < len(rh.planes) {
				rh.planes[_ed.push_plane_idx].dist = _ed.push_orig_plane_dist
				cad_csg.convex_rebuild_bounds_and_prune(rh, false)
			}
		} else if _ed.push_brush_idx >= 0 && _ed.push_brush_idx < len(vol.brushes) {
			b := &vol.brushes[_ed.push_brush_idx]
			b.center         = _ed.push_orig_center
			b.size           = _ed.push_orig_size
			b.extrude_height = _ed.push_orig_height
			if b.primitive == .Profile_2D && _ed.push_face_axis == 4 && len(_ed.push_orig_profile) == len(b.profile_points) {
				for p, i in _ed.push_orig_profile {
					b.profile_points[i].uv = p.uv
				}
			}
		}
		cad_csg.csg_volume_rebuild(vol)
	}
	csg_history_reset(vol)
}

@(private = "package")
_finish_active_face_push_pull :: proc(delta: f32) {
	_ed.push_active = false
	if _ed.push_is_poly_mesh {
		_finish_poly_face_interactive_extrude(delta)
	} else if pv := _resolve_csg_handle(_ed.push_vol_owner); pv != nil {
		csg_history_commit(pv)
	} else {
		csg_history_reset(nil)
	}
	_ed.push_is_poly_mesh      = false
	_ed.push_vol_owner         = {}
	_ed.push_spawned_brush_idx = -1
	handles.claim_mouse(false)
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
}

@(private = "package")
_reset_transient_tool_state :: proc() {
	if (_ed.push_active && _ed.push_is_poly_mesh) || _mesh_ed.has_pre_extrude_snap {
		_cancel_poly_face_interactive_extrude()
	} else if _ed.push_active && _ed.push_vol_owner != {} {
		_cancel_csg_face_push_pull()
	}
	_ed.draft_stage            = .Idle
	_ed.footprint_dragged      = false
	_ed.push_active            = false
	_ed.push_is_poly_mesh      = false
	_ed.push_spawned_brush_idx = -1
	_ed.hover_vol_owner        = {}
	_ed.push_vol_owner         = {}
	_ed.clip_vol_owner         = {}
	_ed.brush_gizmo_dragging   = false
	_ed.face_grip_dragging     = false
	_ed.faker_gizmo_dragging   = false
	undo.edit_session_abort(&_ed.faker_gizmo_undo_sess)
	_ed.sketch_drag_pt_idx     = -1
	_ed.sketch_selected_pt     = -1
	_ed.sketch_drag_handle     = 0
	_ed.clip_has_pt_a          = false
	_ed.num_len                = 0
	_ed.hud_angle_field_active = false
	_ed.hud_locked_len_valid   = false
	_ed.snap_guide_active      = false
	_ed.polar_arc_active       = false
	_ed.osnap_active           = false
	handles.claim_mouse(false)
}

@(private = "package")
_sketch_clone_points :: proc(pts: []cad_csg.CSG_Profile_Point) -> [dynamic]cad_csg.CSG_Profile_Point {
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	out := make([dynamic]cad_csg.CSG_Profile_Point, len(pts))
	if len(pts) > 0 do copy(out[:], pts)
	return out
}

@(private = "package")
_sketch_clear_history :: proc() {
	for &s in _ed.sketch_undo_stack do delete(s)
	clear(&_ed.sketch_undo_stack)
	for &s in _ed.sketch_redo_stack do delete(s)
	clear(&_ed.sketch_redo_stack)
}

@(private = "package")
_sketch_push_undo :: proc() {
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	append(&_ed.sketch_undo_stack, _sketch_clone_points(_ed.sketch_points[:]))
	if len(_ed.sketch_undo_stack) > 64 {
		delete(_ed.sketch_undo_stack[0])
		ordered_remove(&_ed.sketch_undo_stack, 0)
	}
	for &s in _ed.sketch_redo_stack do delete(s)
	clear(&_ed.sketch_redo_stack)
}

cad_sketch_can_undo :: proc() -> bool {
	return _ed.tool_active && _ed.sub_tool == .Spline_Poly_Sketch && len(_ed.sketch_undo_stack) > 0
}

cad_sketch_can_redo :: proc() -> bool {
	return _ed.tool_active && _ed.sub_tool == .Spline_Poly_Sketch && len(_ed.sketch_redo_stack) > 0
}

cad_sketch_undo :: proc() {
	if !cad_sketch_can_undo() do return
	append(&_ed.sketch_redo_stack, _sketch_clone_points(_ed.sketch_points[:]))
	snap := pop(&_ed.sketch_undo_stack)
	clear(&_ed.sketch_points)
	if len(snap) > 0 do append(&_ed.sketch_points, ..snap[:])
	delete(snap)
	_ed.sketch_drag_pt_idx = -1
	_ed.sketch_drag_handle = 0
	if _ed.sketch_selected_pt >= len(_ed.sketch_points) {
		_ed.sketch_selected_pt = len(_ed.sketch_points) - 1
	}
	if len(_ed.sketch_points) == 0 {
		_ed.draft_stage = .Idle
	} else if _ed.draft_stage == .Idle {
		_ed.draft_stage = .Drawing_Footprint
	}
}

cad_sketch_redo :: proc() {
	if !cad_sketch_can_redo() do return
	append(&_ed.sketch_undo_stack, _sketch_clone_points(_ed.sketch_points[:]))
	snap := pop(&_ed.sketch_redo_stack)
	clear(&_ed.sketch_points)
	if len(snap) > 0 do append(&_ed.sketch_points, ..snap[:])
	delete(snap)
	_ed.sketch_drag_pt_idx = -1
	_ed.sketch_drag_handle = 0
	if _ed.sketch_selected_pt >= len(_ed.sketch_points) {
		_ed.sketch_selected_pt = len(_ed.sketch_points) - 1
	}
	if len(_ed.sketch_points) > 0 && _ed.draft_stage == .Idle {
		_ed.draft_stage = .Drawing_Footprint
	}
}

// Synchronizes `_ed.tool_active` and the CAD Mode Session Memory Cache when the user switches the `Modes:` dropdown in Scene3D.
@(private = "package")
_sync_viewport_mode :: proc() {
	_ensure_init()
	cur_mode := hooks.rig_get_viewport_mode()
	if cur_mode != _ed.prev_viewport_mode {
		if cur_mode == .CAD_Blockout {
			enter_cad_mode_memory_cache()
			_ed.tool_active = true
		} else {
			_ed.tool_active = false
			_reset_transient_tool_state()
			release_cad_mode_memory_cache()
		}
		_ed.prev_viewport_mode = cur_mode
	}
}

// True when a CAD drawing/extrude/blast tool is currently the active tool in Scene3D
// (mutually exclusive with Picker / Move / Rotate / Scale / Handles on the Tools bar).
is_cad_tool_active :: proc() -> bool {
	_sync_viewport_mode()
	return _ed.tool_active
}

// True while the user is actively mid-sketch, mid-box-draft, or mid-face-extrude.
is_cad_tool_busy :: proc() -> bool {
	_sync_viewport_mode()
	return _ed.tool_active && (_ed.draft_stage != .Idle || _ed.push_active || len(_ed.sketch_points) > 0 || _ed.num_len > 0)
}

// Activates a specific CAD sub-tool (deselecting Move/Rotate/Scale on the Scene3D Tools bar).
activate_cad_tool :: proc(tool: CAD_Sub_Tool) {
	_ensure_init()
	_ensure_mesh_ed_init()
	_reset_transient_tool_state()
	if _ed.sub_tool != tool {
		clear(&_ed.sketch_points)
		_sketch_clear_history()
	}
	if tool != .Soft_Deform_Brush && tool != .Clip_Brush_Plane {
		_mesh_ed.workspace_tab = .CSG_Editor
	}
	_ed.tool_active        = true
	_ed.sub_tool           = tool
	hooks.rig_set_viewport_mode(.CAD_Blockout)
	_ed.prev_viewport_mode = .CAD_Blockout
}

// Deactivates any active CAD drawing sub-tool so standard Picker (Q), Move (W), Rotate (E),
// Scale (R), and Handles (T) gizmos operate normally in Scene3D while staying in CAD Mode!
deactivate_cad_tool :: proc() {
	_ensure_init()
	_ed.tool_active = false
	_reset_transient_tool_state()
	clear(&_ed.sketch_points)
	_sketch_clear_history()
}


// Toggles a CAD tool from the Scene3D Tools overlay bar: clicking an already-active
// CAD tool toggles it off back to standard Move/Rotate/Scale mode.
toggle_cad_tool :: proc(tool: CAD_Sub_Tool) {
	_sync_viewport_mode()
	if _ed.tool_active && _ed.sub_tool == tool {
		deactivate_cad_tool()
	} else {
		activate_cad_tool(tool)
	}
}

@(private = "package")
_reset_workplane_to_ground :: proc() {
	_ed.plane = CAD_WorkPlane{
		origin    = {0, 0, 0},
		normal    = {0, 1, 0},
		u_axis    = {1, 0, 0}, // World +X
		v_axis    = {0, 0, 1}, // World +Z
		is_custom = false,
	}
}

// Aligns the WorkPlane strictly flush to `pos` and `normal` with an orthonormal `(u_axis, v_axis, n)` basis
// anchored to canonical World axes (never camera rotation, never floating off sloped surfaces!).
@(private = "package")
_align_workplane_to_surface :: proc(pos, normal: [3]f32) {
	n := linalg.normalize0(normal)
	if linalg.length2(n) < 1e-6 do n = {0, 1, 0}
	u, v: [3]f32
	if abs(n.y) > 0.72 {
		// Floor, ceiling, or shallow ramp: project World +X orthogonally onto the surface plane
		ref_u := [3]f32{1, 0, 0}
		u = linalg.normalize0(ref_u - n * linalg.dot(ref_u, n))
		v = linalg.normalize0(linalg.cross(n, u))
		if v.z < 0 do v = -v
	} else {
		// Vertical or steep sloped wall: keep U strictly horizontal (orthogonal to World +Y and N), V pointing up along slope
		world_up := [3]f32{0, 1, 0}
		u = linalg.normalize0(linalg.cross(world_up, n))
		if linalg.length2(u) < 1e-4 do u = {1, 0, 0}
		if abs(n.z) > 0.72 && u.x < 0 do u = -u
		if abs(n.x) > 0.72 && u.z < 0 do u = -u
		v = linalg.normalize0(linalg.cross(n, u))
		if v.y < 0 do v = -v
	}
	// Snap origin to metric grid along U and V so coordinates stay clean
	_ed.plane = CAD_WorkPlane{
		origin    = pos,
		normal    = n,
		u_axis    = u,
		v_axis    = v,
		is_custom = true,
	}
}

// Find or create the active `CSGVolume` in the scene.
// Never grabs an arbitrary unselected `CSGVolume` from the scene!
@(private = "package")
_resolve_active_volume :: proc(create_if_missing := false) -> (vol: ^cad_csg.CSGVolume, owner: engine.Transform_Handle) {
	w := engine.ctx_world()
	if w == nil do return nil, {}

	sel := engine.inspector_active_selection()
	if sel != {} && engine.pool_valid(&w.transforms, engine.Handle(sel)) {
		if _, v := engine.transform_get_comp(sel, cad_csg.CSGVolume); v != nil && v.enabled {
			return v, sel
		}
	}

	if hv := _resolve_csg_handle(_ed.hover_vol_owner); hv != nil {
		return hv, _ed.hover_vol_owner
	}

	if _mesh_ed.target_owner != {} && engine.pool_valid(&w.transforms, engine.Handle(_mesh_ed.target_owner)) {
		if _, v := engine.transform_get_comp(_mesh_ed.target_owner, cad_csg.CSGVolume); v != nil && v.enabled {
			return v, _mesh_ed.target_owner
		}
	}

	if !create_if_missing do return nil, {}
	scene := engine.sm_ensure_active_scene()
	if scene == nil do return nil, {}

	root_h := engine.Transform_Handle(scene.root.handle)
	new_h := engine.transform_new("CSG_Blockout_Volume", root_h)
	engine.transform_ensure_unique_name(new_h)
	_, ptr := engine.transform_add_comp(new_h, .CSGVolume)
	vol = cast(^cad_csg.CSGVolume)ptr
	if vol != nil {
		cad_csg.reset_CSGVolume(vol)
	}
	scene.dirty = true
	engine.inspector_request_select(new_h)
	return vol, new_h
}

@(private = "package")
_snap_scalar :: #force_inline proc(val, step: f32) -> f32 {
	if step <= 0.0001 do return val
	return math.round(val / step) * step
}

// Closest signed distance along a 3D axis `(axis_origin, axis_dir)` to the 3D mouse `ray`.
// Used for camera-independent 3D extrusion and face push/pull!
@(private = "package")
_ray_closest_dist_along_axis :: proc(ray: engine.Ray, axis_origin, axis_dir: [3]f32) -> f32 {
	w0 := ray.origin - axis_origin
	b  := linalg.dot(ray.direction, axis_dir)
	d  := linalg.dot(ray.direction, w0)
	e  := linalg.dot(axis_dir, w0)
	denom := 1.0 - b * b
	if abs(denom) < 1e-4 {
		return -e
	}
	return clamp((b * d - e) / denom, -200.0, 200.0)
}

// Helper returning the World Axis name ("X", "Y", "Z") and color for a WorkPlane tangent vector.
@(private = "package")
_world_axis_info :: proc(ax: [3]f32) -> (name: string, col: [4]f32) {
	if abs(ax.x) >= 0.7 {
		return "X", {1.0, 0.28, 0.28, 0.95} // World X = Red
	}
	if abs(ax.y) >= 0.7 {
		return "Y", {0.25, 0.95, 0.35, 0.95} // World Y = Green
	}
	return "Z", {0.30, 0.62, 1.0, 0.95}      // World Z = Blue
}

@(private = "package")
_wrap_deg_180 :: #force_inline proc(deg: f32) -> f32 {
	d := deg
	for d <= -180.0 do d += 360.0
	for d > 180.0 do d -= 360.0
	return d
}

// Pure, unit-testable True Anchor-Origin Polar & Grid Math:
// - NEVER angle-snaps to `{0, 0}` when `has_anchor == false` (before Point 1 is placed)!
// - NEVER collapses 2-corner `Box_Primitive` footprints onto `0°/90°` rays (`shift_held` locks `1:1` Square aspect)!
// - Projects radially from `anchor_uv` along exact polar angle increments (`15°/30°/45°/90°` + `⊥/∥` prev-segment inference),
//   quantizing Euclidean segment length `r` cleanly to `snap_step` (`alt_held` bypasses all snapping).
compute_cad_polar_snap :: proc(p: CAD_Polar_Snap_Params) -> (res: CAD_Polar_Snap_Result) {
	if p.alt_held {
		res.uv = p.raw_uv
		if p.has_anchor {
			res.radial_len = linalg.length(p.raw_uv - p.anchor_uv)
		}
		return res
	}

	// 1. Before Point 1 is placed (`!p.has_anchor`): ONLY snap Cartesian `(u, v)` to metric grid!
	//    Never snap angles relative to `{0, 0}`!
	if !p.has_anchor {
		res.uv = {
			_snap_scalar(p.raw_uv.x, p.snap_step),
			_snap_scalar(p.raw_uv.y, p.snap_step),
		}
		return res
	}

	// 2. 2-Corner Box / Primitive Footprint: never collapse width or depth onto 0°/90° polar rays!
	//    Quantizes `(du, dv)` relative to `anchor_uv` so OSNAP-anchored boxes have exact metric Width x Depth,
	//    and holding `Shift` locks a 1:1 Square footprint relative to `anchor_uv`.
	if p.is_box_footprint {
		du := p.raw_uv.x - p.anchor_uv.x
		dv := p.raw_uv.y - p.anchor_uv.y
		u := p.anchor_uv.x + _snap_scalar(du, p.snap_step)
		v := p.anchor_uv.y + _snap_scalar(dv, p.snap_step)
		if p.shift_held {
			min_side := max(p.snap_step, 0.10)
			side := max(_snap_scalar(max(abs(du), abs(dv)), p.snap_step), min_side)
			su: f32 = 1.0 if du >= 0 else -1.0
			sv: f32 = 1.0 if dv >= 0 else -1.0
			u = p.anchor_uv.x + su * side
			v = p.anchor_uv.y + sv * side
			res.polar_snapped = true
			res.snapped_deg   = math.atan2(sv, su) * (180.0 / math.PI)
		}
		res.uv = {u, v}
		res.radial_len = linalg.length(res.uv - p.anchor_uv)
		return res
	}

	// 3. True Radial Polar Projection strictly from `p.anchor_uv`!
	delta := p.raw_uv - p.anchor_uv
	raw_r := linalg.length(delta)
	eff_polar := p.polar_enabled || p.shift_held
	eff_step  := clamp(p.polar_step_deg, 0.5, 90.0) if p.polar_step_deg > 0.1 else f32(15.0)
	min_r     := max(p.snap_step * 0.25, 0.08)

	if eff_polar && raw_r >= min_r {
		raw_deg := math.atan2(delta.y, delta.x) * (180.0 / math.PI)
		matched := false
		chosen_deg: f32 = 0.0

		// 3a. Previous-segment Parallel (`0°/180°`) and Perpendicular (`±90°`) inference
		if p.has_prev_dir && linalg.length2(p.prev_dir_uv) > 1e-4 {
			prev_deg := math.atan2(p.prev_dir_uv.y, p.prev_dir_uv.x) * (180.0 / math.PI)
			infer_tol := min(eff_step * 0.35, 6.0)
			cands := [4]struct {
				ang:  f32,
				perp: bool,
			}{
				{_wrap_deg_180(prev_deg), false},
				{_wrap_deg_180(prev_deg + 180.0), false},
				{_wrap_deg_180(prev_deg + 90.0), true},
				{_wrap_deg_180(prev_deg - 90.0), true},
			}
			best_diff := infer_tol
			for c in cands {
				diff := abs(_wrap_deg_180(raw_deg - c.ang))
				if diff <= best_diff {
					best_diff  = diff
					chosen_deg = c.ang
					matched    = true
					res.is_perp_prev = c.perp
					res.is_para_prev = !c.perp
				}
			}
		}

		// 3b. Configurable Protractor Step (`15°`, `30°`, `45°`, `90°`)
		if !matched {
			nearest := _wrap_deg_180(math.round(raw_deg / eff_step) * eff_step)
			tol     := min(eff_step * 0.5, 15.0)
			if abs(_wrap_deg_180(raw_deg - nearest)) <= tol {
				chosen_deg = nearest
				matched    = true
			}
		}

		if matched {
			r := raw_r
			if p.snap_step > 0.0001 {
				r = max(_snap_scalar(raw_r, p.snap_step), max(p.snap_step, 0.05))
			}
			dir_2d: [2]f32
			if abs(chosen_deg) < 1e-3 {
				dir_2d = {1, 0}
			} else if abs(abs(chosen_deg) - 180.0) < 1e-3 {
				dir_2d = {-1, 0}
			} else if abs(chosen_deg - 90.0) < 1e-3 {
				dir_2d = {0, 1}
			} else if abs(chosen_deg + 90.0) < 1e-3 {
				dir_2d = {0, -1}
			} else {
				rad := chosen_deg * (math.PI / 180.0)
				dir_2d = {math.cos(rad), math.sin(rad)}
			}
			res.uv            = p.anchor_uv + dir_2d * r
			res.polar_snapped = true
			res.snapped_deg   = chosen_deg
			res.radial_len    = r
			return res
		}
	}

	res.uv = {
		_snap_scalar(p.raw_uv.x, p.snap_step),
		_snap_scalar(p.raw_uv.y, p.snap_step),
	}
	res.radial_len = linalg.length(res.uv - p.anchor_uv)
	return res
}

// Magnetic Object Snap (`OSNAP`): Vertex (`□`), Edge Midpoint (`△`), and Face Center (`◎`)
// across nearby CSG brushes and compiled hulls in world space!
@(private = "package")
_find_osnap_world_point :: proc(world_hint: [3]f32) -> (best_pt: [3]f32, best_kind: OSNAP_Kind, ok: bool) {
	if !_ed.osnap_enabled do return {}, .None, false
	w := engine.ctx_world()
	if w == nil do return {}, .None, false

	tol := max(_ed.snap_step * 0.55, 0.22)
	best_score := tol

	check_cand :: #force_inline proc(cand, hint: [3]f32, kind: OSNAP_Kind, best_s: ^f32, out_p: ^[3]f32, out_k: ^OSNAP_Kind, out_ok: ^bool) {
		d := linalg.length(cand - hint)
		// Slight priority bias toward exact corners (`Vertex`), then `Midpoint`, then `Face_Center`
		bias: f32 = 0.0 if kind == .Vertex else (0.02 if kind == .Midpoint else 0.035)
		if d <= best_s^ && d + bias < best_s^ + 0.01 {
			best_s^ = d
			out_p^  = cand
			out_k^  = kind
			out_ok^ = true
		}
	}

	v_it := engine.pool_iterator(cad_csg.csg_volumes(w))
	for vol, _ in engine.pool_next(&v_it) {
		if vol == nil || !vol.enabled || (vol.kind == .Ghoul_Bone) || !engine.transform_active_in_hierarchy(vol.owner) do continue
		tw := engine.transform_world(engine.Transform_Handle(vol.owner))
		rot_q := engine.quat_to_native(tw.rotation)

		if vlo, vhi, vok := cad_csg.csg_volume_local_aabb(vol); vok {
			lc := (vlo + vhi) * 0.5 * tw.scale
			he := (vhi - vlo) * 0.5
			le := [3]f32{abs(he.x * tw.scale.x), abs(he.y * tw.scale.y), abs(he.z * tw.scale.z)}
			rm := linalg.matrix3_from_quaternion_f32(rot_q)
			wc := tw.position + rm * lc
			pad := tol + 0.05
			we := [3]f32{
				abs(rm[0, 0])*le.x + abs(rm[0, 1])*le.y + abs(rm[0, 2])*le.z + pad,
				abs(rm[1, 0])*le.x + abs(rm[1, 1])*le.y + abs(rm[1, 2])*le.z + pad,
				abs(rm[2, 0])*le.x + abs(rm[2, 1])*le.y + abs(rm[2, 2])*le.z + pad,
			}
			w_lo := wc - we
			w_hi := wc + we
			if world_hint.x < w_lo.x || world_hint.x > w_hi.x ||
			   world_hint.y < w_lo.y || world_hint.y > w_hi.y ||
			   world_hint.z < w_lo.z || world_hint.z > w_hi.z {
				continue
			}
		}

		for b in vol.brushes {
			if b.primitive == .Profile_2D && len(b.profile_points) >= 2 {
				orig := tw.position + linalg.quaternion128_mul_vector3(rot_q, b.center * tw.scale)
				pu := linalg.quaternion128_mul_vector3(rot_q, b.plane_u)
				pv := linalg.quaternion128_mul_vector3(rot_q, b.plane_v)
				pn := linalg.quaternion128_mul_vector3(rot_q, b.plane_normal)
				n_pts := len(b.profile_points)
				for i in 0 ..< n_pts {
					pa := b.profile_points[i].uv
					pb := b.profile_points[(i + 1) % n_pts].uv
					wa0 := orig + pu * pa.x + pv * pa.y
					wa1 := wa0 + pn * b.extrude_height
					wb0 := orig + pu * pb.x + pv * pb.y
					wb1 := wb0 + pn * b.extrude_height
					check_cand(wa0, world_hint, .Vertex, &best_score, &best_pt, &best_kind, &ok)
					check_cand(wa1, world_hint, .Vertex, &best_score, &best_pt, &best_kind, &ok)
					check_cand((wa0 + wb0) * 0.5, world_hint, .Midpoint, &best_score, &best_pt, &best_kind, &ok)
					check_cand((wa1 + wb1) * 0.5, world_hint, .Midpoint, &best_score, &best_pt, &best_kind, &ok)
					check_cand((wa0 + wa1) * 0.5, world_hint, .Midpoint, &best_score, &best_pt, &best_kind, &ok)
				}
			} else {
				yaw_q := rot_q * linalg.quaternion_angle_axis_f32(math.to_radians(b.yaw_deg), [3]f32{0, 1, 0})
				bc := tw.position + linalg.quaternion128_mul_vector3(rot_q, b.center * tw.scale)
				he := b.size * tw.scale * 0.5
				ax_x := linalg.quaternion128_mul_vector3(yaw_q, [3]f32{1, 0, 0}) * he.x
				ax_y := linalg.quaternion128_mul_vector3(yaw_q, [3]f32{0, 1, 0}) * he.y
				ax_z := linalg.quaternion128_mul_vector3(yaw_q, [3]f32{0, 0, 1}) * he.z

				corners: [8][3]f32
				for k in 0 ..< 8 {
					sx: f32 = -1.0 if (k & 1) == 0 else 1.0
					sy: f32 = -1.0 if (k & 2) == 0 else 1.0
					sz: f32 = -1.0 if (k & 4) == 0 else 1.0
					corners[k] = bc + ax_x * sx + ax_y * sy + ax_z * sz
					check_cand(corners[k], world_hint, .Vertex, &best_score, &best_pt, &best_kind, &ok)
				}
				box_edges := [12][2]int{
					{0, 1}, {2, 3}, {4, 5}, {6, 7},
					{0, 2}, {1, 3}, {4, 6}, {5, 7},
					{0, 4}, {1, 5}, {2, 6}, {3, 7},
				}
				for e in box_edges {
					check_cand((corners[e[0]] + corners[e[1]]) * 0.5, world_hint, .Midpoint, &best_score, &best_pt, &best_kind, &ok)
				}
				face_offsets := [6][3]f32{ax_x, -ax_x, ax_y, -ax_y, ax_z, -ax_z}
				for fo in face_offsets {
					check_cand(bc + fo, world_hint, .Face_Center, &best_score, &best_pt, &best_kind, &ok)
				}
			}
		}

		// Fallback for converted / plane-clipped static CSG volumes without authored brushes (skip dynamic rubble piles)
		if len(vol.brushes) == 0 && (.Dynamic_Rigidbody not_in vol.flags) {
			model_m := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
			for _, ch in vol.chunks {
				if ch == nil do continue
				n_v := len(ch.verts)
				stride := max(n_v / 96, 1)
				for vi := 0; vi < n_v; vi += stride {
					v_s := ch.verts[vi]
					vw := (model_m * [4]f32{v_s.position.x, v_s.position.y, v_s.position.z, 1.0}).xyz
					check_cand(vw, world_hint, .Vertex, &best_score, &best_pt, &best_kind, &ok)
				}
			}
		}
	}
	return
}

// Resolves the current Polar Snap Anchor (`has_anchor`, `anchor_uv`, `has_prev_dir`, `prev_dir_uv`)
// strictly from placed points (NEVER `{0, 0}` when Idle!).
@(private = "package")
_resolve_active_polar_anchor :: proc() -> (has_anchor: bool, anchor_uv: [2]f32, has_prev_dir: bool, prev_dir_uv: [2]f32, is_box_footprint: bool) {
	if _ed.sub_tool == .Spline_Poly_Sketch {
		if _ed.sketch_drag_pt_idx >= 0 && _ed.sketch_drag_pt_idx < len(_ed.sketch_points) {
			if _ed.sketch_drag_pt_idx > 0 {
				return true, _ed.sketch_points[_ed.sketch_drag_pt_idx - 1].uv, false, {}, false
			} else if len(_ed.sketch_points) > 1 {
				return true, _ed.sketch_points[1].uv, false, {}, false
			}
			return false, {}, false, {}, false
		}
		if len(_ed.sketch_points) > 0 {
			if _ed.polar_origin_first_pt {
				return true, _ed.sketch_points[0].uv, false, {}, false
			}
			last_idx := len(_ed.sketch_points) - 1
			anchor_uv = _ed.sketch_points[last_idx].uv
			if last_idx >= 1 {
				has_prev_dir = true
				prev_dir_uv  = anchor_uv - _ed.sketch_points[last_idx - 1].uv
			}
			return true, anchor_uv, has_prev_dir, prev_dir_uv, false
		}
	} else if _ed.sub_tool == .Box_Primitive && _ed.draft_stage == .Drawing_Footprint {
		return true, _ed.start_uv, false, {}, true
	}
	return false, {}, false, {}, false
}

// Intersects `ray` with the active `CAD_WorkPlane`, applying Magnetic OSNAP,
// explicit 1-push Axis Locks (`X/Y/Z`), True Anchor-Origin Polar Protractor snapping, and metric grid snapping.
@(private = "package")
_raycast_workplane :: proc(ray: engine.Ray) -> (world_pt: [3]f32, uv: [2]f32, ok: bool) {
	_ed.snap_guide_active = false
	_ed.polar_arc_active  = false
	_ed.osnap_active      = false

	denom := linalg.dot(_ed.plane.normal, ray.direction)
	if abs(denom) < 1e-5 do return {}, {}, false
	t := linalg.dot(_ed.plane.origin - ray.origin, _ed.plane.normal) / denom
	if t < 0.01 || t > 500.0 do return {}, {}, false

	hit := ray.origin + ray.direction * t
	rel := hit - _ed.plane.origin
	raw_uv := [2]f32{
		linalg.dot(rel, _ed.plane.u_axis),
		linalg.dot(rel, _ed.plane.v_axis),
	}

	shift_held := im.GetIO().KeyShift || input.key_down(.LSHIFT) || input.key_down(.RSHIFT)
	alt_held   := im.GetIO().KeyAlt   || input.key_down(.LALT)   || input.key_down(.RALT)
	polar_shift := shift_held

	has_anchor, anchor_uv, has_prev_dir, prev_dir_uv, is_box_fp := _resolve_active_polar_anchor()

	// 1. Magnetic OSNAP (Vertex / Midpoint / Face Center) projected cleanly onto WorkPlane!
	if _ed.osnap_enabled && !alt_held {
		if os_pt, os_kind, os_ok := _find_osnap_world_point(hit); os_ok {
			os_rel := os_pt - _ed.plane.origin
			if abs(linalg.dot(os_rel, _ed.plane.normal)) <= max(_ed.snap_step * 2.0, 0.65) {
				uv = {
					linalg.dot(os_rel, _ed.plane.u_axis),
					linalg.dot(os_rel, _ed.plane.v_axis),
				}
				world_pt = _ed.plane.origin + _ed.plane.u_axis * uv.x + _ed.plane.v_axis * uv.y
				_ed.osnap_active   = true
				_ed.osnap_kind     = os_kind
				_ed.osnap_world_pt = world_pt
				return world_pt, uv, true
			}
		}
	}

	// 2. Explicit 1-push World Axis Lock (`[X]`, `[Y]`, `[Z]`) when an anchor exists
	ax_lock := active_axis_constraint()
	if ax_lock != .Free && has_anchor && !alt_held {
		ref_3d := _ed.plane.origin + _ed.plane.u_axis * anchor_uv.x + _ed.plane.v_axis * anchor_uv.y
		u_name, u_col := _world_axis_info(_ed.plane.u_axis)
		v_name, v_col := _world_axis_info(_ed.plane.v_axis)
		target_name := "X" if ax_lock == .X else ("Y" if ax_lock == .Y else "Z")
		if u_name == target_name {
			u_s := _snap_scalar(raw_uv.x, _ed.snap_step)
			uv = {u_s, anchor_uv.y}
			world_pt = _ed.plane.origin + _ed.plane.u_axis * uv.x + _ed.plane.v_axis * uv.y
			_ed.snap_guide_active = true
			_ed.snap_guide_from   = ref_3d
			_ed.snap_guide_dir    = _ed.plane.u_axis if u_s >= anchor_uv.x else -_ed.plane.u_axis
			_ed.snap_guide_col    = u_col
			_ed.snap_guide_label  = fmt.tprintf("LOCK %s", u_name)
			return world_pt, uv, true
		} else if v_name == target_name {
			v_s := _snap_scalar(raw_uv.y, _ed.snap_step)
			uv = {anchor_uv.x, v_s}
			world_pt = _ed.plane.origin + _ed.plane.u_axis * uv.x + _ed.plane.v_axis * uv.y
			_ed.snap_guide_active = true
			_ed.snap_guide_from   = ref_3d
			_ed.snap_guide_dir    = _ed.plane.v_axis if v_s >= anchor_uv.y else -_ed.plane.v_axis
			_ed.snap_guide_col    = v_col
			_ed.snap_guide_label  = fmt.tprintf("LOCK %s", v_name)
			return world_pt, uv, true
		}
	}

	// 3. True Anchor-Origin Polar & Grid Snap
	snap_res := compute_cad_polar_snap(CAD_Polar_Snap_Params{
		raw_uv           = raw_uv,
		anchor_uv        = anchor_uv,
		has_anchor       = has_anchor,
		has_prev_dir     = has_prev_dir,
		prev_dir_uv      = prev_dir_uv,
		snap_step        = _ed.snap_step,
		polar_enabled    = _ed.axis_snap_enabled,
		polar_step_deg   = _ed.polar_step_deg,
		is_box_footprint = is_box_fp,
		shift_held       = polar_shift,
		alt_held         = alt_held,
	})
	uv = snap_res.uv

	// 4. Honor `Tab`-locked Length during Angle entry in Spline Sketch!
	if _ed.sub_tool == .Spline_Poly_Sketch && has_anchor && _ed.hud_locked_len_valid && abs(_ed.hud_locked_len) >= 0.02 {
		dir_uv := uv - anchor_uv
		if linalg.length2(dir_uv) < 1e-5 {
			dir_uv = {1, 0}
		} else {
			dir_uv = linalg.normalize0(dir_uv)
		}
		uv = anchor_uv + dir_uv * _ed.hud_locked_len
		snap_res.radial_len = abs(_ed.hud_locked_len)
	}

	if snap_res.polar_snapped && has_anchor {
		ref_3d := _ed.plane.origin + _ed.plane.u_axis * anchor_uv.x + _ed.plane.v_axis * anchor_uv.y
		rad    := snap_res.snapped_deg * (math.PI / 180.0)
		ray_3d := linalg.normalize0(_ed.plane.u_axis * math.cos(rad) + _ed.plane.v_axis * math.sin(rad))
		_, u_col := _world_axis_info(_ed.plane.u_axis)
		_, v_col := _world_axis_info(_ed.plane.v_axis)

		col := [4]f32{1.0, 0.86, 0.24, 0.95}
		if abs(snap_res.snapped_deg) < 0.5 || abs(abs(snap_res.snapped_deg) - 180.0) < 0.5 {
			col = u_col
		} else if abs(abs(snap_res.snapped_deg) - 90.0) < 0.5 {
			col = v_col
		} else if snap_res.is_perp_prev {
			col = {0.35, 0.98, 0.72, 0.96}
		}

		_ed.snap_guide_active = true
		_ed.snap_guide_from   = ref_3d
		_ed.snap_guide_dir    = ray_3d
		_ed.snap_guide_col    = col
		if is_box_fp {
			_ed.snap_guide_label = "1:1 SQUARE"
		} else if snap_res.is_perp_prev {
			_ed.snap_guide_label = fmt.tprintf("PERP %.1f°", snap_res.snapped_deg)
		} else if snap_res.is_para_prev {
			_ed.snap_guide_label = fmt.tprintf("PARA %.1f°", snap_res.snapped_deg)
		} else {
			_ed.snap_guide_label = fmt.tprintf("Ang %.1f°", snap_res.snapped_deg)
		}
		_ed.polar_arc_active  = !is_box_fp
		_ed.polar_snapped_deg = snap_res.snapped_deg
		_ed.polar_radial_len  = snap_res.radial_len
	}

	world_pt = _ed.plane.origin + _ed.plane.u_axis * uv.x + _ed.plane.v_axis * uv.y
	return world_pt, uv, true
}

// Default extrusion height: when `- Cut Hole (Subtract)` is active, defaults to NEGATIVE (`-normal`)
// so drawing on a wall or floor immediately cuts INTO the solid volume instead of extruding into empty air!
@(private = "package")
_default_extrude_height :: proc() -> f32 {
	mag := max(abs(_ed.extrude_height), max(_ed.snap_step * 2.0, 1.0))
	return -mag if _ed.brush_op == .Subtract else mag
}

@(private = "package")
_key_just_pressed :: #force_inline proc(k: input.Key, im_k: im.Key) -> bool {
	return input.key_pressed(k) || im.IsKeyPressed(im_k, false)
}

// Appends digits / '.', ',', 'x', '-' to the live numeric override buffer during drafting,
// plus `Tab` switching between Length (`m`) and Angle (`deg`) (or `Width` and `Depth` in Box tool!).
@(private = "package")
_poll_numeric_keyboard_input :: proc() -> (committed: bool) {
	num_keys := [10]struct {
		k:     input.Key,
		kp:    input.Key,
		im_k:  im.Key,
		im_kp: im.Key,
		ch:    u8,
	}{
		{._0, .KP_0, ._0, .Keypad0, '0'},
		{._1, .KP_1, ._1, .Keypad1, '1'},
		{._2, .KP_2, ._2, .Keypad2, '2'},
		{._3, .KP_3, ._3, .Keypad3, '3'},
		{._4, .KP_4, ._4, .Keypad4, '4'},
		{._5, .KP_5, ._5, .Keypad5, '5'},
		{._6, .KP_6, ._6, .Keypad6, '6'},
		{._7, .KP_7, ._7, .Keypad7, '7'},
		{._8, .KP_8, ._8, .Keypad8, '8'},
		{._9, .KP_9, ._9, .Keypad9, '9'},
	}

	for nk in num_keys {
		if _key_just_pressed(nk.k, nk.im_k) || _key_just_pressed(nk.kp, nk.im_kp) {
			if _ed.num_len < len(_ed.num_buf) - 1 {
				_ed.num_buf[_ed.num_len] = nk.ch
				_ed.num_len += 1
			}
		}
	}
	if _key_just_pressed(.PERIOD, .Period) || _key_just_pressed(.KP_DECIMAL, .KeypadDecimal) {
		if _ed.num_len < len(_ed.num_buf) - 1 {
			_ed.num_buf[_ed.num_len] = '.'
			_ed.num_len += 1
		}
	}
	if _key_just_pressed(.MINUS, .Minus) || _key_just_pressed(.KP_MINUS, .KeypadSubtract) {
		if _ed.num_len == 0 {
			_ed.num_buf[_ed.num_len] = '-'
			_ed.num_len += 1
		}
	}
	if _key_just_pressed(.COMMA, .Comma) {
		if _ed.num_len > 0 && _ed.num_len < len(_ed.num_buf) - 1 {
			_ed.num_buf[_ed.num_len] = ','
			_ed.num_len += 1
		}
	}
	if _key_just_pressed(.X, .X) && _ed.num_len > 0 {
		if _ed.num_len < len(_ed.num_buf) - 1 {
			_ed.num_buf[_ed.num_len] = 'x'
			_ed.num_len += 1
		}
	}
	if _key_just_pressed(.BACKSPACE, .Backspace) && _ed.num_len > 0 {
		_ed.num_len -= 1
	}

	// `Tab` switches Length (`m`) <-> Angle (`deg`) in Spline Sketch, or inserts `x` for `Width x Depth` in Box Footprint!
	if _key_just_pressed(.TAB, .Tab) {
		if _ed.sub_tool == .Spline_Poly_Sketch && _ed.draft_stage != .Extruding_Height && len(_ed.sketch_points) > 0 {
			if !_ed.hud_angle_field_active {
				if _ed.num_len > 0 {
					if l_val, l_ok := strconv.parse_f32(strings.trim_space(string(_ed.num_buf[:_ed.num_len]))); l_ok && abs(l_val) >= 0.02 {
						_ed.hud_locked_len       = l_val
						_ed.hud_locked_len_valid = true
					}
					_ed.num_len = 0
				}
				_ed.hud_angle_field_active = true
			} else {
				_ed.hud_angle_field_active = false
				_ed.num_len = 0
			}
		} else if _ed.sub_tool == .Box_Primitive && _ed.draft_stage == .Drawing_Footprint && _ed.num_len > 0 {
			cur_s := string(_ed.num_buf[:_ed.num_len])
			if strings.index_byte(cur_s, 'x') < 0 && strings.index_byte(cur_s, ',') < 0 && _ed.num_len < len(_ed.num_buf) - 1 {
				_ed.num_buf[_ed.num_len] = 'x'
				_ed.num_len += 1
			}
		}
	}

	if (_key_just_pressed(.RETURN, .Enter) || _key_just_pressed(.KP_ENTER, .KeypadEnter)) && (_ed.num_len > 0 || _ed.hud_locked_len_valid) {
		str := string(_ed.num_buf[:_ed.num_len])
		_ed.num_len = 0

		// Support `WxD` or `U,V` (e.g. `4x3` or `4,3`)
		sep_idx := strings.index_byte(str, 'x')
		if sep_idx < 0 do sep_idx = strings.index_byte(str, ',')

		if sep_idx > 0 {
			w_str := strings.trim_space(str[:sep_idx])
			d_str := strings.trim_space(str[sep_idx + 1:])
			w_val, w_ok := strconv.parse_f32(w_str)
			d_val, d_ok := strconv.parse_f32(d_str)
			if w_ok && d_ok {
				if _ed.sub_tool == .Spline_Poly_Sketch && _ed.draft_stage != .Extruding_Height {
					_sketch_push_undo()
					base_uv := _ed.sketch_points[len(_ed.sketch_points) - 1].uv if len(_ed.sketch_points) > 0 else [2]f32{0, 0}
					append(&_ed.sketch_points, cad_csg.CSG_Profile_Point{
						uv      = base_uv + {w_val, d_val},
						smooth  = _ed.sketch_next_smooth,
						tension = _ed.sketch_tension,
					})
					_ed.hud_angle_field_active = false
					_ed.hud_locked_len_valid   = false
					_ed.draft_stage = .Drawing_Footprint
					return false
				} else if _ed.draft_stage == .Drawing_Footprint && abs(w_val) >= 0.05 && abs(d_val) >= 0.05 {
					su := f32(1.0) if _ed.curr_uv.x >= _ed.start_uv.x else f32(-1.0)
					sv := f32(1.0) if _ed.curr_uv.y >= _ed.start_uv.y else f32(-1.0)
					_ed.curr_uv.x = _ed.start_uv.x + su * abs(w_val)
					_ed.curr_uv.y = _ed.start_uv.y + sv * abs(d_val)
					_ed.extrude_height = _default_extrude_height()
					_ed.draft_stage = .Extruding_Height
					return false
				}
			}
		} else {
			val, ok := strconv.parse_f32(strings.trim_space(str))
			// Handle Spline Angle / Locked-Length Polar Segment Commit (`L` + `Tab` + `Angle` + `Enter`)!
			if _ed.sub_tool == .Spline_Poly_Sketch && _ed.draft_stage != .Extruding_Height && len(_ed.sketch_points) > 0 && (_ed.hud_angle_field_active || _ed.hud_locked_len_valid) {
				last_uv := _ed.sketch_points[len(_ed.sketch_points) - 1].uv
				cur_delta := _ed.hover_uv - last_uv
				seg_r := _ed.hud_locked_len if _ed.hud_locked_len_valid else linalg.length(cur_delta)
				if abs(seg_r) < 0.05 do seg_r = max(_ed.snap_step, 0.5)
				ang_deg: f32
				if _ed.hud_angle_field_active && ok {
					ang_deg = val
				} else if !_ed.hud_angle_field_active && ok {
					seg_r = val
					ang_deg = math.atan2(cur_delta.y, cur_delta.x) * (180.0 / math.PI)
				} else {
					ang_deg = math.atan2(cur_delta.y, cur_delta.x) * (180.0 / math.PI)
				}
				rad := ang_deg * (math.PI / 180.0)
				_sketch_push_undo()
				append(&_ed.sketch_points, cad_csg.CSG_Profile_Point{
					uv      = last_uv + {math.cos(rad) * seg_r, math.sin(rad) * seg_r},
					smooth  = _ed.sketch_next_smooth,
					tension = _ed.sketch_tension,
				})
				_ed.hud_angle_field_active = false
				_ed.hud_locked_len_valid   = false
				_ed.draft_stage = .Drawing_Footprint
				return false
			}

			if ok && abs(val) >= 0.02 {
				if _ed.push_active {
					_apply_face_push_pull_delta(val)
					_finish_active_face_push_pull(val)
					return true
				}
				if _ed.draft_stage == .Extruding_Height {
					_ed.extrude_height = val
					return true
				}
				if _ed.sub_tool == .Spline_Poly_Sketch {
					_sketch_push_undo()
					// Place next vertex at exact distance `val` along current cursor direction!
					if len(_ed.sketch_points) == 0 {
						append(&_ed.sketch_points, cad_csg.CSG_Profile_Point{
							uv      = _ed.hover_uv,
							smooth  = _ed.sketch_next_smooth,
							tension = _ed.sketch_tension,
						})
					} else {
						last_uv := _ed.sketch_points[len(_ed.sketch_points) - 1].uv
						dir_uv := _ed.hover_uv - last_uv
						if linalg.length2(dir_uv) < 1e-4 {
							dir_uv = {1, 0}
						} else {
							dir_uv = linalg.normalize0(dir_uv)
						}
						append(&_ed.sketch_points, cad_csg.CSG_Profile_Point{
							uv      = last_uv + dir_uv * val,
							smooth  = _ed.sketch_next_smooth,
							tension = _ed.sketch_tension,
						})
					}
					_ed.draft_stage = .Drawing_Footprint
					return false
				} else if _ed.draft_stage == .Drawing_Footprint {
					su := f32(1.0) if _ed.curr_uv.x >= _ed.start_uv.x else f32(-1.0)
					sv := f32(1.0) if _ed.curr_uv.y >= _ed.start_uv.y else f32(-1.0)
					_ed.curr_uv.x = _ed.start_uv.x + su * abs(val)
					_ed.curr_uv.y = _ed.start_uv.y + sv * abs(val)
					_ed.extrude_height = _default_extrude_height()
					_ed.draft_stage = .Extruding_Height
					return false
				}
			}
		}
	}
	return false
}

// Expands an open 2D polyline (`>= 2` points) into a mitered closed corridor wall-strip polygon of width `thickness`!
@(private = "package")
_build_wall_strip_polygon_2d :: proc(
	pts:       []cad_csg.CSG_Profile_Point,
	thickness: f32,
	allocator := context.temp_allocator,
) -> []cad_csg.CSG_Profile_Point {
	spine := cad_csg.csg_eval_profile_2d(pts, false, 6, context.temp_allocator)
	n := len(spine)
	if n < 2 do return nil

	half_t := max(thickness * 0.5, 0.04)
	out := make([dynamic]cad_csg.CSG_Profile_Point, 0, n * 2, allocator)
	right_rail := make([][2]f32, n, context.temp_allocator)

	for i in 0 ..< n {
		miter_n: [2]f32
		if i == 0 {
			d := linalg.normalize0(spine[1] - spine[0])
			if linalg.length2(d) < 1e-5 do d = {1, 0}
			miter_n = {-d.y, d.x} * half_t
		} else if i == n - 1 {
			d := linalg.normalize0(spine[n - 1] - spine[n - 2])
			if linalg.length2(d) < 1e-5 do d = {1, 0}
			miter_n = {-d.y, d.x} * half_t
		} else {
			d0 := linalg.normalize0(spine[i] - spine[i - 1])
			d1 := linalg.normalize0(spine[i + 1] - spine[i])
			n0 := [2]f32{-d0.y, d0.x}
			n1 := [2]f32{-d1.y, d1.x}
			avg_n := linalg.normalize0(n0 + n1)
			if linalg.length2(avg_n) < 1e-4 {
				miter_n = n1 * half_t
			} else {
				denom := max(linalg.dot(avg_n, n1), 0.42)
				miter_n = avg_n * min(half_t / denom, half_t * 2.2)
			}
		}
		append(&out, cad_csg.CSG_Profile_Point{uv = spine[i] + miter_n, smooth = false, tension = 0.0})
		right_rail[i] = spine[i] - miter_n
	}
	for i := n - 1; i >= 0; i -= 1 {
		append(&out, cad_csg.CSG_Profile_Point{uv = right_rail[i], smooth = false, tension = 0.0})
	}
	return out[:]
}

// Computes the world center and world size of the currently drafted Box / Primitive brush.
// When `_ed.brush_op == .Subtract`, adds a small surface penetration offset so coplanar wall cuts
// slice cleanly through the outer face!
@(private = "package")
_draft_brush_box :: proc() -> (center: [3]f32, size: [3]f32) {
	u_min := min(_ed.start_uv.x, _ed.curr_uv.x)
	u_max := max(_ed.start_uv.x, _ed.curr_uv.x)
	v_min := min(_ed.start_uv.y, _ed.curr_uv.y)
	v_max := max(_ed.start_uv.y, _ed.curr_uv.y)

	step := max(_ed.snap_step, 0.1)
	if u_max - u_min < step * 0.5 do u_max = u_min + step
	if v_max - v_min < step * 0.5 do v_max = v_min + step

	u_mid := (u_min + u_max) * 0.5
	v_mid := (v_min + v_max) * 0.5
	w_u := u_max - u_min
	d_v := v_max - v_min
	h_n := _ed.extrude_height
	if abs(h_n) < 0.05 {
		h_n = -step if _ed.brush_op == .Subtract else step
	}

	// For boolean subtraction, expand slightly along the plane normal so coplanar wall cuts never leave a skin
	cut_pad: f32 = 0.08 if _ed.brush_op == .Subtract else 0.0
	base_center := _ed.plane.origin + _ed.plane.u_axis * u_mid + _ed.plane.v_axis * v_mid
	center = base_center + _ed.plane.normal * (h_n * 0.5)

	u_abs := [3]f32{abs(_ed.plane.u_axis.x), abs(_ed.plane.u_axis.y), abs(_ed.plane.u_axis.z)}
	v_abs := [3]f32{abs(_ed.plane.v_axis.x), abs(_ed.plane.v_axis.y), abs(_ed.plane.v_axis.z)}
	n_abs := [3]f32{abs(_ed.plane.normal.x), abs(_ed.plane.normal.y), abs(_ed.plane.normal.z)}
	ext_world := u_abs * w_u + v_abs * d_v + n_abs * (abs(h_n) + cut_pad)
	size = {max(ext_world.x, 0.1), max(ext_world.y, 0.1), max(ext_world.z, 0.1)}
	return
}

// Spawns a brand-new standalone top-level `CSGVolume` GameObject centered at `world_pos`.
@(private = "file")
_spawn_standalone_csg_volume_at :: proc(name_prefix: string, world_pos: [3]f32) -> (vol: ^cad_csg.CSGVolume, owner: engine.Transform_Handle) {
	w := engine.ctx_world()
	scene := engine.sm_ensure_active_scene()
	if w == nil || scene == nil do return nil, {}

	root_h := engine.Transform_Handle(scene.root.handle)
	new_h := engine.transform_new(name_prefix, root_h)
	engine.transform_ensure_unique_name(new_h)
	if t := engine.pool_get(&w.transforms, engine.Handle(new_h)); t != nil {
		t.position = world_pos
	}
	_, ptr := engine.transform_add_comp(new_h, .CSGVolume)
	vol = cast(^cad_csg.CSGVolume)ptr
	if vol != nil {
		cad_csg.reset_CSGVolume(vol)
	}
	scene.dirty = true
	engine.inspector_request_select(new_h)
	return vol, new_h
}

@(private = "package")
_commit_drafted_box_brush :: proc() {
	world_center, size := _draft_brush_box()

	vol: ^cad_csg.CSGVolume
	owner: engine.Transform_Handle
	if _ed.brush_op == .Add {
		// Additive drafting ALWAYS creates its own standalone top-level `CSGVolume` GameObject
		// centered at `world_center` (never stuffed into an existing CSGVolume!).
		vol, owner = _spawn_standalone_csg_volume_at(fmt.tprintf("CSG_%v_Volume", _ed.primitive), world_center)
	} else {
		vol, owner = _resolve_active_volume(create_if_missing = false)
	}
	// If subtracting (`- Cut Hole`), also carve any overlapping bone-attached Ghoul CSG volumes in world space!
	if _ed.brush_op == .Subtract {
		if w := engine.ctx_world(); w != nil {
			b_wmin := world_center - size * 0.55
			b_wmax := world_center + size * 0.55
			v_it := engine.pool_iterator(cad_csg.csg_volumes(w))
			for g_vol, _ in engine.pool_next(&v_it) {
				if g_vol == nil || !g_vol.enabled || (g_vol.kind != .Ghoul_Bone) || g_vol == vol do continue
				gh := engine.Transform_Handle(g_vol.owner)
				gtw := engine.transform_world(gh)
				if !cad_csg.aabb_overlaps(gtw.position - {0.5, 0.5, 0.5}, gtw.position + {0.5, 0.5, 0.5}, b_wmin, b_wmax, 0.35) do continue
				g_m := engine.trs_matrix(gtw.position, gtw.rotation, gtw.scale)
				g_det := linalg.determinant(g_m)
				if math.is_nan(g_det) || math.is_inf(g_det, 0) || abs(g_det) < 1e-12 do continue
				inv_g := linalg.inverse(g_m)
				g_loc_c := (inv_g * [4]f32{world_center.x, world_center.y, world_center.z, 1.0}).xyz
				g_loc_s := [3]f32{
					size.x / max(abs(gtw.scale.x), f32(1e-4)),
					size.y / max(abs(gtw.scale.y), f32(1e-4)),
					size.z / max(abs(gtw.scale.z), f32(1e-4)),
				}
				_ = cad_csg.csg_volume_add_brush(g_vol, "Ghoul_Cut", .Subtract, _ed.primitive, g_loc_c, g_loc_s, 0, {155, 28, 28, 255}, true, false)
				cad_csg.csg_volume_rebuild(g_vol)
			}
		}
	}

	if vol == nil || owner == {} {
		if _ed.brush_op == .Subtract {
			fmt.println("[CAD] -Cut Subtract needs a selected or hovered CSGVolume (press X to switch to +Add Solid).")
		}
		return
	}
	created_new_vol := (_ed.brush_op == .Add)
	vol_h, _ := engine.transform_get_comp(owner, cad_csg.CSGVolume)
	edit_sess: undo.Edit_Session
	if !created_new_vol && vol_h.handle != {} {
		edit_sess = undo.edit_session_begin({undo.edit_target_whole(vol_h.handle)}, "CSG Cut Brush")
	}

	tw := engine.transform_world(owner)
	m_vol := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
	local_center := world_center - tw.position
	local_size   := size
	if m_det := linalg.determinant(m_vol); !math.is_nan(m_det) && !math.is_inf(m_det, 0) && abs(m_det) >= 1e-12 {
		inv_v := linalg.inverse(m_vol)
		local_center = (inv_v * [4]f32{world_center.x, world_center.y, world_center.z, 1.0}).xyz
		local_size = {
			size.x / max(abs(tw.scale.x), f32(1e-4)),
			size.y / max(abs(tw.scale.y), f32(1e-4)),
			size.z / max(abs(tw.scale.z), f32(1e-4)),
		}
	}

	col_u8 := [4]u8{
		u8(clamp(_ed.brush_color.r * 255.0, 0, 255)),
		u8(clamp(_ed.brush_color.g * 255.0, 0, 255)),
		u8(clamp(_ed.brush_color.b * 255.0, 0, 255)),
		255,
	}

	op_str := "Add" if _ed.brush_op == .Add else "Cut"
	b_name := fmt.tprintf("%s_%v_%d", op_str, _ed.primitive, max(vol.next_brush_id, 1))
	idx := cad_csg.csg_volume_add_brush(
		vol,
		b_name,
		_ed.brush_op,
		_ed.primitive,
		local_center,
		local_size,
		0,
		col_u8,
		_ed.brush_destructible,
		_ed.brush_anchored,
	)
	_ed.selected_brush_idx = idx
	cad_csg.csg_volume_rebuild(vol)
	if created_new_vol {
		csg_history_reset(vol)
		if sc := engine.sm_scene_get_active(); sc != nil {
			undo.record_create(owner, engine.Transform_Handle(sc.root.handle))
		}
	} else {
		if vol_h.handle != {} do undo.edit_session_end(&edit_sess)
		csg_history_reset(vol)
	}
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
}

@(private = "package")
_commit_drafted_spline_profile_brush :: proc() {
	min_pts := 2 if _ed.spline_wall_strip else 3
	if len(_ed.sketch_points) < min_pts do return

	final_pts: []cad_csg.CSG_Profile_Point
	if _ed.spline_wall_strip {
		final_pts = _build_wall_strip_polygon_2d(_ed.sketch_points[:], _ed.spline_wall_thickness, context.temp_allocator)
		if len(final_pts) < 4 do return
	} else {
		buf := make([]cad_csg.CSG_Profile_Point, len(_ed.sketch_points), context.temp_allocator)
		copy(buf, _ed.sketch_points[:])
		final_pts = buf
	}

	h_n := _ed.extrude_height
	if abs(h_n) < 0.05 {
		h_n = _default_extrude_height()
	}

	// Center the 2D spline profile around its own 2D bounding-box midpoint (`uv_mid`)
	// so the resulting CSGVolume's Transform gizmo and Center of Mass sit dead-center on the spline island
	// rather than back at the workplane/world origin `(0, 0, 0)`!
	uv_min := final_pts[0].uv
	uv_max := final_pts[0].uv
	for pt in final_pts {
		uv_min.x = min(uv_min.x, pt.uv.x)
		uv_min.y = min(uv_min.y, pt.uv.y)
		uv_max.x = max(uv_max.x, pt.uv.x)
		uv_max.y = max(uv_max.y, pt.uv.y)
	}
	uv_mid := (uv_min + uv_max) * 0.5
	for &pt in final_pts {
		pt.uv -= uv_mid
	}
	world_profile_origin := _ed.plane.origin + _ed.plane.u_axis * uv_mid.x + _ed.plane.v_axis * uv_mid.y
	world_center         := world_profile_origin + _ed.plane.normal * (h_n * 0.5)

	vol: ^cad_csg.CSGVolume
	owner: engine.Transform_Handle
	if _ed.brush_op == .Add {
		// Additive spline drafting ALWAYS creates its own standalone top-level `CSGVolume` GameObject
		// centered at the 3D centroid (`world_center`) of the extruded spline island!
		vol_name := "CSG_WallStrip_Volume" if _ed.spline_wall_strip else "CSG_Spline_Volume"
		vol, owner = _spawn_standalone_csg_volume_at(vol_name, world_center)
	} else {
		vol, owner = _resolve_active_volume(create_if_missing = false)
	}
	if vol == nil || owner == {} {
		if _ed.brush_op == .Subtract {
			fmt.println("[CAD] -Cut Subtract needs a selected or hovered CSGVolume (press X to switch to +Add Solid).")
		}
		clear(&_ed.sketch_points)
		_sketch_clear_history()
		_ed.sketch_selected_pt     = -1
		_ed.sketch_drag_handle     = 0
		_ed.draft_stage            = .Idle
		_ed.hud_angle_field_active = false
		_ed.hud_locked_len_valid   = false
		return
	}
	created_new_vol := (_ed.brush_op == .Add)
	if !created_new_vol {
		csg_history_ensure_baseline(vol)
	}

	tw := engine.transform_world(owner)
	m_vol := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
	local_origin := world_profile_origin - tw.position
	loc_u := _ed.plane.u_axis
	loc_v := _ed.plane.v_axis
	loc_n := _ed.plane.normal
	if m_det := linalg.determinant(m_vol); !math.is_nan(m_det) && !math.is_inf(m_det, 0) && abs(m_det) >= 1e-12 {
		inv_v := linalg.inverse(m_vol)
		local_origin = (inv_v * [4]f32{world_profile_origin.x, world_profile_origin.y, world_profile_origin.z, 1.0}).xyz
		u_raw := (inv_v * [4]f32{_ed.plane.u_axis.x, _ed.plane.u_axis.y, _ed.plane.u_axis.z, 0.0}).xyz
		v_raw := (inv_v * [4]f32{_ed.plane.v_axis.x, _ed.plane.v_axis.y, _ed.plane.v_axis.z, 0.0}).xyz
		n_raw := (inv_v * [4]f32{_ed.plane.normal.x, _ed.plane.normal.y, _ed.plane.normal.z, 0.0}).xyz
		u_len := linalg.length(u_raw)
		v_len := linalg.length(v_raw)
		n_len := linalg.length(n_raw)
		if u_len > 1e-4 && v_len > 1e-4 && n_len > 1e-4 {
			loc_u = u_raw / u_len
			loc_v = v_raw / v_len
			loc_n = n_raw / n_len
			for &pt in final_pts {
				pt.uv = {pt.uv.x * u_len, pt.uv.y * v_len}
			}
			h_n *= n_len
		}
	}

	// For boolean subtraction, shift origin slightly outward along +normal and extend height
	// so coplanar cuts slice cleanly through the wall's front face!
	if _ed.brush_op == .Subtract {
		pad := f32(0.05) if h_n < 0 else f32(-0.05)
		local_origin += loc_n * pad
		h_n += (-0.10 if h_n < 0 else 0.10)
	}

	col_u8 := [4]u8{
		u8(clamp(_ed.brush_color.r * 255.0, 0, 255)),
		u8(clamp(_ed.brush_color.g * 255.0, 0, 255)),
		u8(clamp(_ed.brush_color.b * 255.0, 0, 255)),
		255,
	}

	op_str := "Add" if _ed.brush_op == .Add else "Cut"
	b_name := fmt.tprintf("%s_SplineProfile_%d", op_str, max(vol.next_brush_id, 1))
	idx := cad_csg.csg_volume_add_profile_brush(
		vol,
		b_name,
		_ed.brush_op,
		local_origin,
		loc_u,
		loc_v,
		loc_n,
		final_pts,
		h_n,
		col_u8,
		_ed.brush_destructible,
		_ed.brush_anchored,
	)
	_ed.selected_brush_idx     = idx
	clear(&_ed.sketch_points)
	_sketch_clear_history()
	_ed.sketch_selected_pt     = -1
	_ed.sketch_drag_handle     = 0
	_ed.draft_stage            = .Idle
	_ed.hud_angle_field_active = false
	_ed.hud_locked_len_valid   = false
	cad_csg.csg_volume_rebuild(vol)
	if created_new_vol {
		csg_history_reset(vol)
		if sc := engine.sm_scene_get_active(); sc != nil {
			undo.record_create(owner, engine.Transform_Handle(sc.root.handle))
		}
	} else {
		csg_history_commit(vol)
	}
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
}

// Programmatic/test entry point exercising the exact interactive CAD Box commit path.
cad_commit_box_draft :: proc(
	start_uv, curr_uv: [2]f32,
	height: f32,
	op: cad_csg.Brush_Op = .Add,
	prim: cad_csg.Brush_Primitive = .Box,
) {
	_ensure_init()
	_reset_workplane_to_ground()
	_ed.sub_tool          = .Box_Primitive
	_ed.brush_op          = op
	_ed.primitive         = prim
	_ed.start_uv          = start_uv
	_ed.curr_uv           = curr_uv
	_ed.extrude_height    = height
	_ed.draft_stage       = .Extruding_Height
	_commit_drafted_box_brush()
	_ed.draft_stage       = .Idle
	_ed.footprint_dragged = false
}

// Programmatic/test entry point exercising the exact interactive CAD Spline commit path.
cad_commit_spline_draft :: proc(
	pts: []cad_csg.CSG_Profile_Point,
	height: f32,
	op: cad_csg.Brush_Op = .Add,
	wall_strip := false,
) {
	_ensure_init()
	_reset_workplane_to_ground()
	_ed.sub_tool          = .Spline_Poly_Sketch
	_ed.brush_op          = op
	_ed.spline_wall_strip = wall_strip
	_ed.extrude_height    = height
	clear(&_ed.sketch_points)
	if len(pts) > 0 {
		prev := context.allocator
		context.allocator = runtime.default_allocator()
		append(&_ed.sketch_points, ..pts)
		context.allocator = prev
	}
	_ed.draft_stage = .Extruding_Height
	_commit_drafted_spline_profile_brush()
}

// Resolve the active world-space extrusion direction for `Extrude_Axis_Mode`.
@(private = "package")
_resolve_extrude_axis_dir :: proc(face_normal: [3]f32) -> (dir: [3]f32, label: string, col: [4]f32) {
	switch _ed.extrude_axis_mode {
	case .Face_Normal:
		return linalg.normalize0(face_normal), "Face Normal (N)", {1.0, 0.85, 0.22, 1.0}
	case .World_X:
		sgn: f32 = 1.0 if face_normal.x >= -0.01 else -1.0
		return {sgn, 0, 0}, "World X Axis (X)", {1.0, 0.28, 0.28, 1.0}
	case .World_Y:
		sgn: f32 = 1.0 if face_normal.y >= -0.01 else -1.0
		return {0, sgn, 0}, "World Y Axis (Y)", {0.25, 0.95, 0.38, 1.0}
	case .World_Z:
		sgn: f32 = 1.0 if face_normal.z >= -0.01 else -1.0
		return {0, 0, sgn}, "World Z Axis (Z)", {0.32, 0.62, 1.0, 1.0}
	case .Free_Cursor:
		return linalg.normalize0(face_normal), "Free Cursor (G)", {0.88, 0.55, 1.0, 1.0}
	}
	return linalg.normalize0(face_normal), "Face Normal (N)", {1.0, 0.85, 0.22, 1.0}
}

// Extracts the exact 3D polygon (`CSG_Face_Poly`) of the hovered/clicked face on `vol` at `(local_p, local_n)`,
// whether `vol` was built from `brushes` (Box, Cylinder, Hex Pillar, Wedge, Profile_2D) OR `runtime_hulls` (converted Torus/Mesh)!
@(private = "package")
_extract_hovered_csg_face_poly :: proc(
	vol:     ^cad_csg.CSGVolume,
	b_idx:   int,
	local_p: [3]f32,
	local_n: [3]f32,
) -> (
	verts_out:    [dynamic][3]f32,
	face_n_out:   [3]f32,
	face_c_out:   [3]f32,
	col_out:      [4]u8,
	rt_hull_idx:  int,
	rt_plane_idx: int,
	ok:           bool,
) {
	rt_hull_idx  = -1
	rt_plane_idx = -1
	col_out      = {200, 210, 224, 255}
	if vol == nil do return

	match_hull_face :: proc(
		hull:    cad_csg.CSG_Convex,
		local_p: [3]f32,
		local_n: [3]f32,
		best_score: ^f32,
		best_verts: ^[dynamic][3]f32,
		best_n:     ^[3]f32,
		best_c:     ^[3]f32,
		best_col:   ^[4]u8,
		best_pi:    ^int,
	) -> bool {
		faces := make([dynamic]cad_csg.CSG_Face_Poly, 0, len(hull.planes), context.temp_allocator)
		cad_csg.convex_extract_faces(hull, &faces, context.temp_allocator)
		matched := false
		for fp in faces {
			if len(fp.verts) < 3 do continue
			nd := linalg.dot(fp.normal, local_n)
			if nd < 0.65 do continue
			// Distance of `local_p` from this face plane and from face centroid
			fc: [3]f32
			for v in fp.verts do fc += v
			fc /= f32(len(fp.verts))
			plane_err := abs(linalg.dot(fp.normal, local_p - fc))
			if plane_err > 0.35 do continue
			cent_dist := linalg.length(local_p - fc)
			score := nd * 4.0 - plane_err * 8.0 - cent_dist * 0.25
			if score > best_score^ {
				best_score^ = score
				clear(best_verts)
				append(best_verts, ..fp.verts[:])
				best_n^   = fp.normal
				best_c^   = fc
				best_col^ = fp.color
				// Find matching plane index in `hull.planes`
				best_p_dot: f32 = -1.0
				for p, pi in hull.planes {
					d := linalg.dot(p.normal, fp.normal)
					if d > best_p_dot {
						best_p_dot = d
						best_pi^ = pi
					}
				}
				matched = true
			}
		}
		return matched
	}

	verts_out  = make([dynamic][3]f32, 0, 8, context.temp_allocator)
	best_score := f32(-1e9)
	best_pi    := -1

	// 1. If we hit a non-Profile_2D authored brush, test its unsplit convex hull first so chunk grid lines don't split the face!
	if b_idx >= 0 && b_idx < len(vol.brushes) {
		b := vol.brushes[b_idx]
		col_out = b.color
		if b.primitive != .Profile_2D {
			if bh, bh_ok := cad_csg.csg_make_primitive_convex(
				b.primitive, b.center, b.size, b.yaw_deg, b.color, max(b.uv_scale, 0.5), 0, b.anchored, b.id, context.temp_allocator,
			); bh_ok {
				if match_hull_face(bh, local_p, local_n, &best_score, &verts_out, &face_n_out, &face_c_out, &col_out, &best_pi) {
					return verts_out, face_n_out, face_c_out, col_out, -1, -1, true
				}
			}
		}
	}

	// 2. Test `vol.runtime_hulls` (e.g. converted Torus / Mesh or Baked CSG hulls)
	for rh, hi in vol.runtime_hulls {
		if !cad_csg.aabb_overlaps(rh.aabb_min, rh.aabb_max, local_p, local_p, 0.25) do continue
		pi := -1
		if match_hull_face(rh, local_p, local_n, &best_score, &verts_out, &face_n_out, &face_c_out, &col_out, &pi) {
			rt_hull_idx  = hi
			rt_plane_idx = pi
			ok           = true
		}
	}
	if ok do return

	// 3. Fallback: test compiled hulls inside `vol.chunks`
	for _, ch in vol.chunks {
		if ch == nil || !cad_csg.aabb_overlaps(ch.aabb_min, ch.aabb_max, local_p, local_p, 0.25) do continue
		for dh in ch.destructible_hulls {
			pi := -1
			if match_hull_face(dh, local_p, local_n, &best_score, &verts_out, &face_n_out, &face_c_out, &col_out, &pi) {
				ok = true
			}
		}
		for ih in ch.indestructible_hulls {
			pi := -1
			if match_hull_face(ih, local_p, local_n, &best_score, &verts_out, &face_n_out, &face_c_out, &col_out, &pi) {
				ok = true
			}
		}
	}
	return
}

// Applies a Blender-style Extrude (outward `delta > 0`) or Intrude (inward `delta < 0`) offset
// along the selected axis (`Normal`, `World X`, `World Y`, `World Z`, or `Free Cursor`) to:
// - An `Editable_Poly_Mesh` / `MeshFilter` polygon face (extruding/intruding a new topological face ring!)
// - Or ANY `CSGVolume` face (brushes OR converted `runtime_hulls`! Extruding outward extrudes the exact
//   polygon face; intruding inward insets/bevels the face and carves a boolean pocket for building interiors!).
@(private = "package")
_apply_face_push_pull_delta :: proc(delta: f32, free_offset: [3]f32 = {0, 0, 0}) {
	_ed.push_current_delta = delta
	move_vec := _ed.push_drag_axis_world * delta
	if _ed.extrude_axis_mode == .Free_Cursor && linalg.length2(free_offset) > 1e-6 {
		move_vec = free_offset
	}

	// Case 1: Extruding / Intruding a Polygon Mesh face (`Editable_Poly_Mesh`)!
	if _ed.push_is_poly_mesh {
		if len(_ed.push_poly_ring_verts) > 0 && len(_ed.push_poly_ring_verts) == len(_ed.push_poly_base_pos) {
			_, inv := _mesh_model()
			local_move := _xf_vec(inv, move_vec)
			for vi, k in _ed.push_poly_ring_verts {
				if int(vi) < len(_mesh_ed.verts) {
					_mesh_ed.verts[vi] = _ed.push_poly_base_pos[k] + local_move
				}
			}
			_rebuild_editable_mesh_gpu(commit = false)
		}
		return
	}

	// Case 2: Extruding / Intruding a CSGVolume Face (works on both `brushes` AND `runtime_hulls`!)
	vol := _resolve_csg_handle(_ed.push_vol_owner)
	if vol == nil {
		vol, _ = _resolve_active_volume(false)
	}
	if vol == nil do return

	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	// Convert world-space drag delta along `_ed.push_drag_axis_world` into entity local space so
	// scaled / non-uniformly scaled CSGVolume entities extrude & push-pull 1:1 with the cursor.
	tw_vol := engine.transform_world(engine.Transform_Handle(vol.owner))
	mat_vol := engine.trs_matrix(tw_vol.position, tw_vol.rotation, tw_vol.scale)
	det_vol := linalg.determinant(mat_vol)
	local_delta := delta
	local_drag_dir := _ed.push_local_normal
	if !math.is_nan(det_vol) && !math.is_inf(det_vol, 0) && abs(det_vol) > 1e-12 {
		inv_vol := linalg.matrix4_inverse(mat_vol)
		local_move := _xf_vec(inv_vol, _ed.push_drag_axis_world * delta)
		local_delta = linalg.length(local_move) * (f32(1.0) if delta >= 0 else f32(-1.0))
		ld := linalg.normalize0(_xf_vec(inv_vol, _ed.push_drag_axis_world))
		if linalg.length2(ld) > 0.25 {
			local_drag_dir = ld
		}
	}

	// True Blender-Style Extrude/Intrude Segment on ANY CSG face using its exact 2D face polygon (`_ed.push_face_profile`):
	// - Outward (`delta >= 0`): extrudes ONLY that exact face polygon (`inset = 0.0` so non-square shapes like Cylinders,
	//   Hex Pillars, Wedges, and Torus segments extrude the clicked face instead of cloning the whole mesh!).
	// - Inward (`delta < 0`): insets/bevels the face polygon (`inset = max(_ed.extrude_inset_margin, 0.16)`) and carves
	//   an interior boolean subtract pocket so you can hollow out buildings!
	if _ed.extrude_csg_behavior == .Extrude_Intrude_Segment && len(_ed.push_face_profile) >= 3 {
		abs_d := max(abs(local_delta), 0.08)
		is_intrude := (delta < -0.02)

		if linalg.dot(local_drag_dir, _ed.push_local_normal) < 0 {
			local_drag_dir = -local_drag_dir
		}

		// Outward extrude uses the exact 1:1 face polygon (`scale = 1.0`);
		// Inward intrude insets the polygon so walls remain around the pocket!
		inset: f32 = 0.0
		if is_intrude {
			inset = clamp(max(_ed.extrude_inset_margin, 0.16), 0.08, 0.75)
		}
		scale_2d := 1.0 - inset

		if _ed.push_spawned_brush_idx < 0 || _ed.push_spawned_brush_idx >= len(vol.brushes) {
			if vol.brushes == nil {
				vol.brushes = make([dynamic]cad_csg.CSG_Brush, 0, 4)
			}
			pts := make([dynamic]cad_csg.CSG_Profile_Point, len(_ed.push_face_profile))
			for p, pi in _ed.push_face_profile {
				pts[pi] = cad_csg.CSG_Profile_Point{
					uv      = p.uv * scale_2d,
					smooth  = false,
					tension = 0.25,
				}
			}
			new_id := max(vol.next_brush_id, 1)
			vol.next_brush_id = new_id + 1
			new_b := cad_csg.CSG_Brush{
				id             = new_id,
				name           = fmt.aprintf("Intrude_Pocket_%d" if is_intrude else "Extrude_Face_%d", new_id),
				op             = .Subtract if is_intrude else .Add,
				primitive      = .Profile_2D,
				center         = _ed.push_face_center_local,
				size           = {1, 1, 1},
				color          = _ed.push_face_color,
				uv_scale       = 0.5,
				destructible   = true,
				anchored       = false,
				plane_u        = _ed.push_face_u,
				plane_v        = _ed.push_face_v,
				plane_normal   = _ed.push_local_normal,
				extrude_height = abs_d,
				profile_points = pts,
			}
			append(&vol.brushes, new_b)
			_ed.push_spawned_brush_idx = len(vol.brushes) - 1
		}

		sb := &vol.brushes[_ed.push_spawned_brush_idx]
		sb.op = .Subtract if is_intrude else .Add
		if len(sb.profile_points) == len(_ed.push_face_profile) {
			for p, pi in _ed.push_face_profile {
				sb.profile_points[pi].uv = p.uv * scale_2d
			}
		}
		if is_intrude {
			// Start slightly outside the face (+0.04) and extrude inward (-local_drag_dir) so the pocket cuts cleanly through the surface
			sb.center         = _ed.push_face_center_local + _ed.push_local_normal * 0.04
			sb.plane_normal   = local_drag_dir
			sb.extrude_height = -(abs_d + 0.06)
		} else {
			// Start slightly inside the face (-0.02) and extrude outward (+local_drag_dir) so it welds seamlessly
			sb.center         = _ed.push_face_center_local - _ed.push_local_normal * 0.02
			sb.plane_normal   = local_drag_dir
			sb.extrude_height = abs_d + 0.02
		}

		cad_csg.csg_volume_rebuild(vol)
		if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		return
	}

	// Move Face Plane mode (`Extrude_CSG_Behavior.Move_Face_Plane`) on `runtime_hulls` when no brush is hit
	if (_ed.push_brush_idx < 0 || _ed.push_brush_idx >= len(vol.brushes)) &&
	   _ed.push_hull_idx >= 0 && _ed.push_hull_idx < len(vol.runtime_hulls) {
		rh := &vol.runtime_hulls[_ed.push_hull_idx]
		if _ed.push_plane_idx >= 0 && _ed.push_plane_idx < len(rh.planes) {
			rh.planes[_ed.push_plane_idx].dist = max(_ed.push_orig_plane_dist + local_delta, -500.0)
			cad_csg.convex_rebuild_bounds_and_prune(rh, false)
			cad_csg.csg_volume_rebuild(vol)
			if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		}
		return
	}

	if _ed.push_brush_idx < 0 || _ed.push_brush_idx >= len(vol.brushes) do return

	b := &vol.brushes[_ed.push_brush_idx]
	if b.primitive == .Profile_2D {
		if _ed.push_face_axis == 3 {
			// Top or bottom cap of Profile_2D extrusion
			orig_h := _ed.push_orig_height
			h_sign: f32 = 1.0 if orig_h >= 0 else -1.0
			if _ed.push_face_sign > 0 {
				new_h := orig_h + local_delta
				if abs(new_h) < 0.1 do new_h = 0.1 * h_sign
				b.extrude_height = new_h
				b.center = _ed.push_orig_center
			} else {
				new_h := orig_h + local_delta * h_sign
				if abs(new_h) < 0.1 do new_h = 0.1 * h_sign
				actual_d := (new_h - orig_h) * h_sign
				b.extrude_height = new_h
				b.center = _ed.push_orig_center - b.plane_normal * (actual_d * h_sign)
			}
		} else if _ed.push_face_axis == 4 && len(_ed.push_orig_profile) == len(b.profile_points) {
			c2d: [2]f32
			for p in _ed.push_orig_profile do c2d += p.uv
			c2d /= f32(max(len(_ed.push_orig_profile), 1))
			w_dir := _ed.push_wall_dir_2d
			for p, i in _ed.push_orig_profile {
				rel := p.uv - c2d
				if linalg.dot(rel, w_dir) >= -0.05 {
					b.profile_points[i].uv = p.uv + w_dir * local_delta
				} else {
					b.profile_points[i].uv = p.uv
				}
			}
		}
	} else {
		ax := clamp(_ed.push_face_axis, 0, 2)
		new_sz := max(_ed.push_orig_size[ax] + local_delta, 0.1)
		actual_d := new_sz - _ed.push_orig_size[ax]
		b.size[ax] = new_sz
		b.center = _ed.push_orig_center + _ed.push_local_normal * (actual_d * 0.5)
	}
	cad_csg.csg_volume_rebuild(vol)
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
}

// ============================================================================
// SCENE3D COMPACT TOP TOOLBAR OVERLAY (`@(scene_overlay)`)
// ============================================================================
